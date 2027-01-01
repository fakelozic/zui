//! Build-time tool: reads Wayland protocol XML files and writes one Zig file of typed bindings
//! for zui's wire client (`src/wl`).
//!
//!     scanner OUT.zig [--extern REF.xml]... A.xml B.xml ...
//!
//! What comes out, per interface `x`:
//! - `x.name`, `x.version`
//! - `x.interface`: a constant descriptor (`wl.Interface`), like libwayland's `wl_interface`: each
//!   request and event with its name, opcode (its place in the list), signature, the interface of
//!   each object argument, and how many file descriptors it carries. `wl.Conn` keeps a pointer to
//!   it for every object, so bindings generated in separate runs share one connection.
//! - `x.Event`: a tagged union, one variant per event, in opcode order
//! - one function per request: `x.attach(conn, self, buffer, 1, 2)`. A request that creates an
//!   object returns its new id.
//! - each enum as a namespace of `u32` constants: `x.Anchor.top`
//!
//! The generated file imports one module, `wl` (zui's wire client). Interfaces named in the
//! `--extern` files (zui's own set, when generating an app's extra protocols) are referred to as
//! `wl.protocol.<name>`; they are read for their names only. An object argument of an interface
//! found nowhere gets no descriptor (`null`); a `new_id` of one, in a request or an event, is an
//! error, as `Conn` couldn't know what the new object is. So is an interface defined twice, or
//! defined both here and in an `--extern` file: it would get a second descriptor.
//!
//! It reads only the subset of XML that protocol files use: tags, attributes in double quotes,
//! comments. Descriptions are skipped; `summary` attributes become doc comments. The output is
//! run through Zig's own formatter, so it reads like hand-written code.

const std = @import("std");

const Arg = struct {
    name: []const u8,
    kind: Kind,
    interface: ?[]const u8,
    nullable: bool,
    summary: ?[]const u8,

    const Kind = enum { int, uint, fixed, string, object, new_id, array, fd };
};

const Message = struct {
    name: []const u8,
    destructor: bool,
    since: u32,
    summary: ?[]const u8,
    args: std.ArrayList(Arg) = .empty,
};

const Entry = struct { name: []const u8, value: []const u8, summary: ?[]const u8 };

const Enum = struct {
    name: []const u8,
    summary: ?[]const u8,
    entries: std.ArrayList(Entry) = .empty,
};

const Interface = struct {
    name: []const u8,
    version: []const u8,
    summary: ?[]const u8 = null,
    requests: std.ArrayList(Message) = .empty,
    events: std.ArrayList(Message) = .empty,
    enums: std.ArrayList(Enum) = .empty,
};

const Tag = struct {
    name: []const u8,
    attributes: []const u8,
    closing: bool,
    empty: bool,

    fn attribute(tag: Tag, wanted: []const u8) ?[]const u8 {
        var rest = tag.attributes;
        while (std.mem.findScalar(u8, rest, '=')) |equals| {
            const key = std.mem.trim(u8, rest[0..equals], " \t\r\n");
            // XML quotes a value with either sign.
            const open = std.mem.findAnyPos(u8, rest, equals, "\"'") orelse return null;
            const close = std.mem.findScalarPos(u8, rest, open + 1, rest[open]) orelse return null;
            if (std.mem.eql(u8, key, wanted)) return rest[open + 1 .. close];
            rest = rest[close + 1 ..];
        }
        return null;
    }

    fn is(tag: Tag, name: []const u8) bool {
        return std.mem.eql(u8, tag.name, name);
    }
};

/// Walks the tags of an XML text, skipping comments, declarations and text.
const Tags = struct {
    text: []const u8,
    at: usize = 0,

    fn next(self: *Tags) error{BadXml}!?Tag {
        while (true) {
            const open = std.mem.findScalarPos(u8, self.text, self.at, '<') orelse return null;
            if (std.mem.startsWith(u8, self.text[open..], "<!--")) {
                const end = std.mem.findPos(u8, self.text, open, "-->") orelse return error.BadXml;
                self.at = end + 3;
                continue;
            }
            const close = closeOf(self.text, open) orelse return error.BadXml;
            self.at = close + 1;
            var inside = self.text[open + 1 .. close];
            if (inside.len == 0 or inside[0] == '?' or inside[0] == '!') continue;
            const closing = inside[0] == '/';
            if (closing) inside = inside[1..];
            const empty = inside.len > 0 and inside[inside.len - 1] == '/';
            if (empty) inside = inside[0 .. inside.len - 1];
            const space = std.mem.findAny(u8, inside, " \t\r\n") orelse inside.len;
            return .{ .name = inside[0..space], .attributes = inside[space..], .closing = closing, .empty = empty };
        }
    }
};

/// Where the tag that starts at `open` ends: a `>` in a quoted value doesn't end it.
fn closeOf(text: []const u8, open: usize) ?usize {
    var quote: u8 = 0;
    for (text[open..], open..) |c, i| {
        if (quote != 0) {
            if (c == quote) quote = 0;
        } else if (c == '"' or c == '\'') {
            quote = c;
        } else if (c == '>') return i;
    }
    return null;
}

fn need(tag: Tag, key: []const u8) error{BadXml}![]const u8 {
    return tag.attribute(key) orelse {
        std.debug.print("scanner: <{s}> has no {s}\n", .{ tag.name, key });
        return error.BadXml;
    };
}

fn kindOf(text: []const u8) error{BadXml}!Arg.Kind {
    return std.meta.stringToEnum(Arg.Kind, text) orelse {
        std.debug.print("scanner: unknown argument type {s}\n", .{text});
        return error.BadXml;
    };
}

fn parse(gpa: std.mem.Allocator, text: []const u8, out: *std.ArrayList(Interface)) !void {
    var tags: Tags = .{ .text = text };
    // Indexes, not pointers: `out` grows while we parse.
    var interface: ?usize = null;
    var message: ?*Message = null;
    var enumeration: ?*Enum = null;
    while (try tags.next()) |tag| {
        if (tag.closing) {
            if (tag.is("interface")) interface = null;
            if (tag.is("request") or tag.is("event")) message = null;
            if (tag.is("enum")) enumeration = null;
            continue;
        }
        if (tag.is("interface")) {
            try out.append(gpa, .{ .name = try need(tag, "name"), .version = try need(tag, "version") });
            interface = out.items.len - 1;
        } else if (tag.is("description")) {
            // The summary of whatever the description sits in: a message, an enum or the interface.
            const summary = tag.attribute("summary");
            if (message) |owner| {
                if (owner.summary == null) owner.summary = summary;
            } else if (enumeration) |owner| {
                if (owner.summary == null) owner.summary = summary;
            } else if (interface) |index| {
                const owner = &out.items[index];
                if (owner.summary == null) owner.summary = summary;
            }
        } else if (tag.is("request") or tag.is("event")) {
            const owner = &out.items[interface orelse return error.BadXml];
            const list = if (tag.is("request")) &owner.requests else &owner.events;
            const kind = tag.attribute("type") orelse "";
            const since = std.fmt.parseInt(u32, tag.attribute("since") orelse "1", 10) catch return error.BadXml;
            try list.append(gpa, .{
                .name = try need(tag, "name"),
                .destructor = std.mem.eql(u8, kind, "destructor"),
                .since = since,
                .summary = tag.attribute("summary"),
            });
            message = if (tag.empty) null else &list.items[list.items.len - 1];
        } else if (tag.is("arg")) {
            const owner = message orelse return error.BadXml;
            try owner.args.append(gpa, .{
                .name = try need(tag, "name"),
                .kind = try kindOf(try need(tag, "type")),
                .interface = tag.attribute("interface"),
                .nullable = std.mem.eql(u8, tag.attribute("allow-null") orelse "false", "true"),
                .summary = tag.attribute("summary"),
            });
        } else if (tag.is("enum")) {
            const owner = &out.items[interface orelse return error.BadXml];
            try owner.enums.append(gpa, .{ .name = try need(tag, "name"), .summary = tag.attribute("summary") });
            enumeration = if (tag.empty) null else &owner.enums.items[owner.enums.items.len - 1];
        } else if (tag.is("entry")) {
            const owner = enumeration orelse return error.BadXml;
            try owner.entries.append(gpa, .{
                .name = try need(tag, "name"),
                .value = try need(tag, "value"),
                .summary = tag.attribute("summary"),
            });
        }
    }
}

/// Where an interface named in an argument is defined.
const Place = enum { here, base, nowhere };

const Names = struct {
    here: []const Interface,
    base: []const []const u8,

    fn find(n: Names, name: []const u8) Place {
        for (n.here) |one| if (std.mem.eql(u8, one.name, name)) return .here;
        for (n.base) |one| if (std.mem.eql(u8, one, name)) return .base;
        return .nowhere;
    }
};

fn zigType(arg: Arg, for_event: bool) []const u8 {
    return switch (arg.kind) {
        .int => "i32",
        .uint, .object, .new_id => "u32",
        .fixed => "wl.Fixed",
        .fd => "wl.Fd",
        .array => "wl.Array",
        .string => if (arg.nullable and !for_event) "?[]const u8" else "[]const u8",
    };
}

/// libwayland's signature letters.
fn letter(kind: Arg.Kind) u8 {
    return switch (kind) {
        .int => 'i',
        .uint => 'u',
        .fixed => 'f',
        .string => 's',
        .object => 'o',
        .new_id => 'n',
        .array => 'a',
        .fd => 'h',
    };
}

/// `keyboard_interactivity` as `KeyboardInteractivity`, so enums never clash with requests.
fn pascal(w: *std.Io.Writer, name: []const u8) !void {
    var upper = true;
    for (name) |c| {
        if (c == '_') {
            upper = true;
            continue;
        }
        try w.writeByte(if (upper) std.ascii.toUpper(c) else c);
        upper = false;
    }
}

/// A summary as one doc-comment line: XML entities decoded, whitespace folded.
fn doc(w: *std.Io.Writer, indent: []const u8, summary: ?[]const u8, comptime fallback: []const u8, name: []const u8) !void {
    try w.print("{s}/// ", .{indent});
    const text = summary orelse {
        try w.print(fallback, .{name});
        try w.writeByte('\n');
        return;
    };
    var i: usize = 0;
    var space = false;
    var first = true;
    while (i < text.len) {
        const entities = [_]struct { []const u8, u8 }{
            .{ "&lt;", '<' }, .{ "&gt;", '>' }, .{ "&amp;", '&' }, .{ "&quot;", '"' }, .{ "&apos;", '\'' },
        };
        const c: u8 = for (entities) |e| {
            if (std.mem.startsWith(u8, text[i..], e[0])) {
                i += e[0].len;
                break e[1];
            }
        } else blk: {
            i += 1;
            break :blk text[i - 1];
        };
        if (std.ascii.isWhitespace(c)) {
            space = true;
            continue;
        }
        if (space and !first) try w.writeByte(' ');
        space = false;
        try w.writeByte(c);
        first = false;
    }
    try w.writeByte('\n');
}

/// A parameter name that can't clash with a declaration of the interface's struct or the file.
fn paramName(w: *std.Io.Writer, one: Interface, names: Names, arg: Arg) !void {
    const fixed = [_][]const u8{ "c", "self", "new", "I", "wl", "name", "version", "interface", "Event", "bind_version" };
    var clash = false;
    for (fixed) |f| clash = clash or std.mem.eql(u8, f, arg.name);
    for (one.requests.items) |r| clash = clash or std.mem.eql(u8, r.name, arg.name);
    if (names.find(arg.name) != .nowhere) clash = true;
    if (clash) {
        try w.print("{s}_", .{arg.name});
    } else {
        try w.print("{f}", .{std.zig.fmtId(arg.name)});
    }
}

/// Ends a fallible call in a request function: `catch |err| { closeFds(fds); return err; }`
/// when the request carries fds (so it owns them on every path), else a plain `catch |err| return err`.
fn closeOnError(w: *std.Io.Writer, one: Interface, names: Names, request: Message, has_fds: bool) !void {
    if (!has_fds) return w.writeAll(" catch |err| return err;\n");
    try w.writeAll(" catch |err| {\n            wl.Conn.closeFds(.{");
    var first = true;
    for (request.args.items) |arg| if (arg.kind == .fd) {
        try w.writeAll(if (first) " " else ", ");
        first = false;
        try paramName(w, one, names, arg);
    };
    try w.writeAll(" });\n            return err;\n        };\n");
}

fn descriptorRef(w: *std.Io.Writer, names: Names, interface: ?[]const u8) !void {
    const name = interface orelse return w.writeAll("null");
    switch (names.find(name)) {
        .here => try w.print("&{f}.interface", .{std.zig.fmtId(name)}),
        .base => try w.print("&wl.protocol.{f}.interface", .{std.zig.fmtId(name)}),
        .nowhere => try w.writeAll("null"),
    }
}

fn messageInfo(w: *std.Io.Writer, names: Names, message: Message) !void {
    try w.print(".{{ .name = \"{s}\", .signature = \"", .{message.name});
    if (message.since > 1) try w.print("{d}", .{message.since});
    var fds: usize = 0;
    var new_ids: usize = 0;
    for (message.args.items) |arg| {
        if (arg.kind == .new_id and arg.interface == null) {
            // An untyped new_id (wl_registry.bind) goes on the wire as interface, version, id.
            try w.writeAll("sun");
            new_ids += 1;
            continue;
        }
        if (arg.nullable) try w.writeByte('?');
        try w.writeByte(letter(arg.kind));
        if (arg.kind == .fd) fds += 1;
        if (arg.kind == .new_id) new_ids += 1;
    }
    try w.writeAll("\", .types = &.{");
    var first = true;
    for (message.args.items) |arg| {
        const count: usize = if (arg.kind == .new_id and arg.interface == null) 3 else 1;
        for (0..count) |_| {
            try w.writeAll(if (first) " " else ", ");
            first = false;
            try descriptorRef(w, names, if (arg.kind == .object or arg.kind == .new_id) arg.interface else null);
        }
    }
    try w.writeAll(if (first) "}" else " }");
    if (message.since > 1) try w.print(", .since = {d}", .{message.since});
    if (message.destructor) try w.writeAll(", .destructor = true");
    if (fds > 0) try w.print(", .fds = {d}", .{fds});
    if (new_ids > 0) try w.print(", .new_ids = {d}", .{new_ids});
    try w.writeAll(" },\n");
}

/// Mistakes that would build and then fail quietly at run time (zui review, 2026-12-09):
/// - an interface defined both here and in an `--extern` file (an app that vendors a protocol
///   zui ships) would get a second descriptor, and `m.is` would tell the two apart;
/// - a `new_id` of an interface no file defines, in a request or an event, leaves `Conn` unable to
///   know what the new object is, so its events would all be dropped.
fn check(interfaces: []const Interface, names: Names) !void {
    for (interfaces, 0..) |one, i| {
        for (names.base) |theirs| if (std.mem.eql(u8, one.name, theirs)) {
            std.debug.print("scanner: {s} is defined here and in an --extern file (zui ships it already)\n", .{one.name});
            return error.DuplicateInterface;
        };
        for (interfaces[0..i]) |earlier| if (std.mem.eql(u8, one.name, earlier.name)) {
            std.debug.print("scanner: {s} is defined twice\n", .{one.name});
            return error.DuplicateInterface;
        };
        for ([_][]const Message{ one.requests.items, one.events.items }) |messages| for (messages) |message| {
            for (message.args.items) |arg| if (arg.kind == .new_id) if (arg.interface) |name| if (names.find(name) == .nowhere) {
                std.debug.print("scanner: {s}.{s} creates a {s}, which no XML given defines\n", .{ one.name, message.name, name });
                return error.UnknownInterface;
            };
        };
    }
}

fn generate(w: *std.Io.Writer, interfaces: []const Interface, base: []const []const u8, sources: []const []const u8) !void {
    const names: Names = .{ .here = interfaces, .base = base };
    try check(interfaces, names);
    try w.writeAll("//! Generated by zui's tools/scanner.zig from ");
    for (sources, 0..) |source, i| try w.print("{s}{s}", .{ if (i == 0) "" else ", ", std.Io.Dir.path.basename(source) });
    try w.writeAll(". Don't edit.\n\nconst wl = @import(\"wl\");\n\n");

    for (interfaces) |one| {
        try doc(w, "", one.summary, "The {s} interface.", one.name);
        try w.print("pub const {f} = struct {{\n", .{std.zig.fmtId(one.name)});
        try w.print(
            \\    /// The interface's name in the protocol.
            \\    pub const name = "{s}";
            \\    /// The newest version these bindings know.
            \\    pub const version: u32 = {s};
            \\    /// What `wl.Conn` keeps for each object of this interface: its messages, in opcode order.
            \\    pub const interface: wl.Interface = .{{
            \\        .name = name,
            \\        .version = version,
            \\        .requests = &.{{
            \\
        , .{ one.name, one.version });
        for (one.requests.items) |request| try messageInfo(w, names, request);
        try w.writeAll("        },\n        .events = &.{\n");
        for (one.events.items) |event| try messageInfo(w, names, event);
        try w.writeAll("        },\n    };\n\n");

        try w.writeAll("    /// The events, in opcode order; `wl.Message.decode` gives one.\n");
        try w.writeAll("    pub const Event = union(enum) {\n");
        for (one.events.items) |event| {
            try doc(w, "        ", event.summary, "The {s} event.", event.name);
            try w.print("        {f}: struct {{", .{std.zig.fmtId(event.name)});
            for (event.args.items, 0..) |arg, i| {
                try w.print("{s} {f}: {s}", .{ if (i == 0) "" else ",", std.zig.fmtId(arg.name), zigType(arg, true) });
            }
            try w.writeAll(if (event.args.items.len == 0) "},\n" else " },\n");
        }
        try w.writeAll("    };\n");

        for (one.requests.items, 0..) |request, opcode| {
            var creates: ?[]const u8 = null;
            var untyped_new = false;
            for (request.args.items) |arg| if (arg.kind == .new_id) {
                if (arg.interface) |name| creates = name else untyped_new = true;
            };
            if (creates) |name| if (names.find(name) == .nowhere) {
                std.debug.print("scanner: {s}.{s} creates a {s}, which no XML given defines\n", .{ one.name, request.name, name });
                return error.UnknownInterface;
            };
            try w.writeByte('\n');
            try doc(w, "    ", request.summary, "The {s} request.", request.name);
            if (request.since > 1) try w.print("    /// Since version {d}: `error.Unsupported` on an older object.\n", .{request.since});
            if (request.destructor) try w.writeAll("    /// Destroys the object: its events are dropped from here on.\n");
            try w.print("    pub fn {f}(c: *wl.Conn, self: u32", .{std.zig.fmtId(request.name)});
            if (untyped_new) try w.writeAll(", comptime I: type, bind_version: u32");
            for (request.args.items) |arg| {
                if (arg.kind == .new_id) continue;
                try w.writeAll(", ");
                try paramName(w, one, names, arg);
                try w.print(": {s}", .{zigType(arg, false)});
            }
            const returns = creates != null or untyped_new;
            try w.print(") wl.Error!{s} {{\n", .{if (returns) "u32" else "void"});
            // The request owns its fds on every path: a failure before `send` closes them too.
            var has_fds = false;
            for (request.args.items) |arg| if (arg.kind == .fd) {
                has_fds = true;
            };
            if (request.since > 1) {
                try w.print("        c.need(self, {d})", .{request.since});
                try closeOnError(w, one, names, request, has_fds);
            }
            if (creates) |name| {
                try w.writeAll("        const new = c.create(");
                try descriptorRef(w, names, name);
                try w.writeAll(", c.version(self))");
                try closeOnError(w, one, names, request, has_fds);
            }
            if (untyped_new) {
                try w.writeAll("        const new = c.create(&I.interface, bind_version)");
                try closeOnError(w, one, names, request, has_fds);
            }
            if (returns) try w.writeAll("        errdefer c.release(new);\n");
            try w.print("        try c.send(self, {d}, .{{", .{opcode});
            var first = true;
            for (request.args.items) |arg| {
                try w.writeAll(if (first) " " else ", ");
                first = false;
                if (arg.kind == .new_id) {
                    if (untyped_new) try w.writeAll("@as([]const u8, I.name), bind_version, new") else try w.writeAll("new");
                } else try paramName(w, one, names, arg);
            }
            try w.writeAll(if (first) "});\n" else " });\n");
            if (request.destructor) try w.writeAll("        c.forget(self);\n");
            if (returns) try w.writeAll("        return new;\n");
            try w.writeAll("    }\n");
        }

        for (one.enums.items) |enumeration| {
            try w.writeByte('\n');
            try doc(w, "    ", enumeration.summary, "The {s} enum.", enumeration.name);
            try w.writeAll("    pub const ");
            try pascal(w, enumeration.name);
            try w.writeAll(" = struct {\n");
            for (enumeration.entries.items) |entry| {
                try doc(w, "        ", entry.summary, "{s}", entry.name);
                try w.print("        pub const {f}: u32 = {s};\n", .{ std.zig.fmtId(entry.name), entry.value });
            }
            try w.writeAll("    };\n");
        }
        try w.writeAll("};\n\n");
    }
}

/// Runs the text through Zig's formatter; a syntax error here is a scanner bug.
fn format(gpa: std.mem.Allocator, source: []const u8) ![]const u8 {
    const z = try gpa.dupeSentinel(u8, source, 0);
    var tree = try std.zig.Ast.parse(gpa, z, .{});
    if (tree.errors.len > 0) {
        for (tree.errors) |e| {
            var text: std.Io.Writer.Allocating = .init(gpa);
            try tree.renderError(e, &text.writer);
            std.debug.print("scanner: generated line {d}: {s}\n", .{ tree.tokenLocation(0, e.token).line + 1, text.written() });
        }
        return error.BadOutput;
    }
    return tree.renderAlloc(gpa);
}

/// Entry point: `scanner OUT.zig [--extern REF.xml]... A.xml B.xml ...`.
pub fn main(init: std.process.Init) !void {
    const gpa = init.arena.allocator();
    const io = init.io;
    const args = try init.minimal.args.toSlice(gpa);
    if (args.len < 3) {
        std.debug.print("usage: scanner OUT.zig [--extern REF.xml]... A.xml B.xml ...\n", .{});
        return error.Usage;
    }
    var interfaces: std.ArrayList(Interface) = .empty;
    var base: std.ArrayList([]const u8) = .empty;
    var sources: std.ArrayList([]const u8) = .empty;
    var i: usize = 2;
    while (i < args.len) : (i += 1) {
        const is_extern = std.mem.eql(u8, args[i], "--extern");
        if (is_extern) i += 1;
        if (i == args.len) return error.Usage;
        const text = try std.Io.Dir.cwd().readFileAlloc(io, args[i], gpa, .limited(1 << 20));
        if (is_extern) {
            var theirs: std.ArrayList(Interface) = .empty;
            try parse(gpa, text, &theirs);
            for (theirs.items) |one| try base.append(gpa, one.name);
        } else {
            try parse(gpa, text, &interfaces);
            try sources.append(gpa, args[i]);
        }
    }
    var out: std.Io.Writer.Allocating = .init(gpa);
    try generate(&out.writer, interfaces.items, base.items, sources.items);
    const formatted = try format(gpa, out.written());
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = args[1], .data = formatted });
}

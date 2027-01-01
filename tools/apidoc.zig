//! apidoc: writes docs/api/*.json, the public names of zui with their signatures, doc comments,
//! places and tested examples, for programs and coding agents to search.
//!
//! It starts at `src/zui.zig` and follows `pub const` the way the compiler would: through the layers'
//! modules, files (`@import`), aliases (`pub const Track = track.Track;`), containers and the types
//! generic functions return (their members are named `Replay().run`). Everything comes from the
//! syntax tree and the doc comments. `tests/api.zig` checks the result against the compiler's own
//! list of declarations, so a name this tool misreads or misses fails there.
//!
//! **Examples.** A region the docs take code from (`// snippet: name`, see docsnip) can say what it
//! shows, on the line above: `// shows: Track.to Spring.snappy`. Each name must end exactly one public
//! name; the entry then links to the region as `path#name`.
//!
//! **Format** (`schema` 1): one object per file with one entry per line, sorted by name, so `grep`
//! works as well as a JSON parser. Fields that would be empty are left out:
//!
//! - `name`: the shortest name to use it by; `aliases`: its other names.
//! - `kind`: `namespace`, `struct`, `union`, `enum`, `errors`, `fn` or `const`.
//! - `signature`: the declaration without its body.
//! - `doc`: its doc comment.
//! - `fields`: of a container, or the names in an error set, each with `name`, `type`, `default` and
//!   `doc`.
//! - `source`: `path:line`; `examples`: regions of files the build compiles and tests.
//!
//! Usage: `apidoc [--check] ROOT`. With `--check` it writes nothing, and fails when a file would
//! change. `zig build api` and `zig build api-check` run it.

const std = @import("std");
const Ast = std.zig.Ast;
const Allocator = std.mem.Allocator;

/// The layers it follows, and where their modules start (build.zig). The others are listed only.
const modules = [_]struct { []const u8, []const u8 }{
    .{ "motion", "src/motion/root.zig" },
    .{ "ui", "src/ui/root.zig" },
    .{ "parts", "src/parts/root.zig" },
    .{ "run", "src/run/root.zig" },
};

/// The files it writes: each holds what is declared under its folder.
const outputs = [_]struct { file: []const u8, under: []const u8, about: []const u8 }{
    .{ .file = "docs/api/motion.json", .under = "src/motion/", .about = "zui.motion: animation as maths, usable with any renderer and loop" },
    .{ .file = "docs/api/ui.json", .under = "src/ui/", .about = "zui.Ui, the widgets and the headless test harness" },
    .{ .file = "docs/api/parts.json", .under = "src/parts/", .about = "zui.parts: ready parts made from the widgets" },
    .{ .file = "docs/api/run.json", .under = "src/run/", .about = "zui.run and zui.runner: a window on Wayland" },
};

/// Where it looks for regions that say what they show.
const example_dirs = [_][]const u8{ "src", "examples", "evals" };

const File = struct {
    path: []const u8,
    source: [:0]const u8,
    tree: Ast,
};

/// A declaration: a node of a file, or (null) the whole file as a namespace.
const Target = struct {
    file: *const File,
    node: ?Ast.Node.Index,

    fn same(a: Target, b: Target) bool {
        return a.file == b.file and a.node == b.node;
    }
};

const Field = struct { name: []const u8, type: []const u8 = "", default: []const u8 = "", doc: []const u8 = "" };

const Entry = struct {
    name: []const u8,
    aliases: std.ArrayList([]const u8) = .empty,
    kind: []const u8,
    signature: []const u8,
    doc: []const u8,
    fields: []const Field = &.{},
    target: Target,
    examples: std.ArrayList([]const u8) = .empty,

    fn line(e: *const Entry) usize {
        const node = e.target.node orelse return 1;
        return e.target.file.tree.tokenLocation(0, e.target.file.tree.firstToken(node)).line + 1;
    }
};

/// Reads a file under the root; null if there is none.
const Reader = struct {
    context: *anyopaque,
    readFn: *const fn (context: *anyopaque, arena: Allocator, path: []const u8) ?[:0]const u8,
};

const Index = struct {
    /// Everything lives as long as the program.
    arena: Allocator,
    reader: Reader,
    files: std.StringHashMapUnmanaged(*File) = .empty,
    entries: std.ArrayList(Entry) = .empty,
    problems: std.ArrayList([]const u8) = .empty,
    /// Namespaces and containers whose members are still to be listed.
    queue: std.ArrayList(struct { name: []const u8, target: Target }) = .empty,

    fn problem(x: *Index, comptime fmt: []const u8, args: anytype) !void {
        try x.problems.append(x.arena, try std.fmt.allocPrint(x.arena, fmt, args));
    }

    fn file(x: *Index, path: []const u8) !?*File {
        if (x.files.get(path)) |f| return f;
        const source = x.reader.readFn(x.reader.context, x.arena, path) orelse {
            try x.problem("{s}: can't be read", .{path});
            return null;
        };
        const f = try x.arena.create(File);
        f.* = .{ .path = try x.arena.dupe(u8, path), .source = source, .tree = try Ast.parse(x.arena, source, .{}) };
        if (f.tree.errors.len > 0) {
            try x.problem("{s}: doesn't parse", .{path});
            return null;
        }
        try x.files.put(x.arena, f.path, f);
        return f;
    }

    /// Lists everything public from `path` on, which is called `name`.
    fn walk(x: *Index, name: []const u8, path: []const u8) !void {
        const f = try x.file(path) orelse return;
        try x.queue.append(x.arena, .{ .name = name, .target = .{ .file = f, .node = null } });
        var next: usize = 0;
        // Breadth first, so a thing gets its shortest name.
        while (next < x.queue.items.len) : (next += 1) {
            const at = x.queue.items[next];
            for (try membersOf(x.arena, at.target)) |node| try x.member(at.name, at.target.file, node);
        }
    }

    fn member(x: *Index, parent: []const u8, f: *const File, node: Ast.Node.Index) !void {
        const tree = &f.tree;
        var buf: [1]Ast.Node.Index = undefined;
        if (tree.fullFnProto(&buf, node)) |proto| {
            if (proto.visib_token == null) return;
            const name = try x.join(parent, tree.tokenSlice(proto.name_token.?));
            return x.add(name, .{ .file = f, .node = node }, try docBefore(x.arena, tree, proto.visib_token.?));
        }
        const v = tree.fullVarDecl(node) orelse return;
        const visib = v.visib_token orelse return;
        const name = try x.join(parent, tree.tokenSlice(v.ast.mut_token + 1));
        const doc = try docBefore(x.arena, tree, visib);
        // An alias is the thing it names; anything else is itself.
        const init = v.ast.init_node.unwrap();
        const target = if (init) |i| try x.resolve(f, i) else null;
        try x.add(name, target orelse .{ .file = f, .node = node }, doc);
    }

    /// What an expression names, if it is a name: another declaration, or a file.
    fn resolve(x: *Index, f: *const File, node: Ast.Node.Index) error{ OutOfMemory, WriteFailed }!?Target {
        const tree = &f.tree;
        switch (tree.nodeTag(node)) {
            .identifier => return x.lookup(.{ .file = f, .node = null }, tree.tokenSlice(tree.nodeMainToken(node))),
            .field_access => {
                const left, const right = tree.nodeData(node).node_and_token;
                return x.lookup(try x.resolve(f, left) orelse return null, tree.tokenSlice(right));
            },
            .builtin_call_two, .builtin_call_two_comma => {
                if (!std.mem.eql(u8, tree.tokenSlice(tree.nodeMainToken(node)), "@import")) return null;
                const arg = tree.nodeData(node).opt_node_and_opt_node[0].unwrap() orelse return null;
                const quoted = tree.tokenSlice(tree.nodeMainToken(arg));
                const what = quoted[1 .. quoted.len - 1];
                const path = if (std.mem.endsWith(u8, what, ".zig"))
                    try std.fs.path.join(x.arena, &.{ std.fs.path.dirname(f.path) orelse "", what })
                else for (modules) |m| {
                    if (std.mem.eql(u8, m[0], what)) break m[1];
                } else return null;
                return .{ .file = try x.file(path) orelse return null, .node = null };
            },
            else => return null,
        }
    }

    /// The public declaration `name` in `in`, followed through aliases.
    fn lookup(x: *Index, in: Target, name: []const u8) error{ OutOfMemory, WriteFailed }!?Target {
        const tree = &in.file.tree;
        for (try membersOf(x.arena, in)) |node| {
            var buf: [1]Ast.Node.Index = undefined;
            if (tree.fullFnProto(&buf, node)) |proto| {
                if (proto.name_token) |t| if (std.mem.eql(u8, tree.tokenSlice(t), name)) return .{ .file = in.file, .node = node };
                continue;
            }
            const v = tree.fullVarDecl(node) orelse continue;
            if (!std.mem.eql(u8, tree.tokenSlice(v.ast.mut_token + 1), name)) continue;
            const init = v.ast.init_node.unwrap() orelse return .{ .file = in.file, .node = node };
            return try x.resolve(in.file, init) orelse .{ .file = in.file, .node = node };
        }
        return null;
    }

    fn add(x: *Index, name: []const u8, target: Target, doc: []const u8) !void {
        for (x.entries.items) |*e| if (e.target.same(target)) return e.aliases.append(x.arena, name);
        var e: Entry = .{ .name = name, .kind = "namespace", .signature = "", .doc = doc, .target = target };
        var inner: ?Target = null;
        var inner_name = name;
        if (target.node) |node| {
            const tree = &target.file.tree;
            var buf: [1]Ast.Node.Index = undefined;
            if (tree.fullFnProto(&buf, node)) |proto| {
                e.kind = "fn";
                e.signature = try signature(x.arena, tree, proto.firstToken(), tree.lastToken(proto.ast.return_type.unwrap().?));
                e.doc = try docBefore(x.arena, tree, proto.visib_token orelse proto.ast.fn_token);
                if (returnsType(target) != null) {
                    inner = target;
                    inner_name = try std.fmt.allocPrint(x.arena, "{s}()", .{name});
                    e.fields = try x.fieldsOf(tree, returnsType(target).?);
                }
            } else {
                const v = tree.fullVarDecl(node).?;
                // The declaration's own words, when it has them, rather than an alias's.
                const own = try docBefore(x.arena, tree, v.visib_token orelse v.ast.mut_token);
                if (own.len > 0) e.doc = own;
                const init = v.ast.init_node.unwrap().?;
                var two: [2]Ast.Node.Index = undefined;
                if (tree.fullContainerDecl(&two, init)) |c| {
                    e.kind = switch (tree.tokenTag(c.ast.main_token)) {
                        .keyword_struct => "struct",
                        .keyword_union => "union",
                        .keyword_enum => "enum",
                        else => "opaque",
                    };
                    e.signature = try containerHead(x.arena, tree, c);
                    e.fields = try x.fieldsOf(tree, init);
                    inner = target;
                } else switch (tree.nodeTag(init)) {
                    .error_set_decl, .merge_error_sets => {
                        e.kind = "errors";
                        e.signature = try signature(x.arena, tree, tree.firstToken(init), tree.lastToken(init));
                        e.fields = try errorsOf(x.arena, tree, init);
                    },
                    else => {
                        e.kind = "const";
                        e.signature = try signature(x.arena, tree, v.ast.mut_token, tree.lastToken(init));
                        if (e.signature.len > 240) e.signature = try std.fmt.allocPrint(x.arena, "{s}…", .{prefix(e.signature, 240)});
                    },
                }
            }
        } else inner = target;
        try x.entries.append(x.arena, e);
        if (inner) |t| try x.queue.append(x.arena, .{ .name = inner_name, .target = t });
    }

    fn fieldsOf(x: *Index, tree: *const Ast, container: Ast.Node.Index) ![]const Field {
        var two: [2]Ast.Node.Index = undefined;
        const c = tree.fullContainerDecl(&two, container).?;
        var out: std.ArrayList(Field) = .empty;
        for (c.ast.members) |node| {
            const field = tree.fullContainerField(node) orelse continue;
            const first = field.ast.main_token;
            try out.append(x.arena, .{
                .name = std.mem.trim(u8, tree.tokenSlice(first), "@\""),
                .type = if (field.ast.type_expr.unwrap()) |t| try signature(x.arena, tree, tree.firstToken(t), tree.lastToken(t)) else "",
                .default = if (field.ast.value_expr.unwrap()) |t| try signature(x.arena, tree, tree.firstToken(t), tree.lastToken(t)) else "",
                .doc = try docBefore(x.arena, tree, field.firstToken()),
            });
        }
        return out.items;
    }

    fn join(x: *Index, parent: []const u8, name: []const u8) ![]const u8 {
        return std.fmt.allocPrint(x.arena, "{s}.{s}", .{ parent, std.mem.trim(u8, name, "@\"") });
    }

    /// Links the regions of `path` that say what they show.
    fn examples(x: *Index, path: []const u8, source: []const u8) !void {
        var it = std.mem.splitScalar(u8, source, '\n');
        var number: usize = 0;
        var shows: ?struct { words: []const u8, line: usize } = null;
        while (it.next()) |raw| {
            number += 1;
            const code = std.mem.trim(u8, raw, " \t\r");
            if (after(code, "// shows:")) |words| {
                if (shows) |s| try x.problem("{s}:{d}: nothing is shown: no // snippet: line follows", .{ path, s.line });
                shows = .{ .words = words, .line = number };
                continue;
            }
            const s = shows orelse continue;
            shows = null;
            const region = after(code, "// snippet:") orelse {
                try x.problem("{s}:{d}: nothing is shown: no // snippet: line follows", .{ path, s.line });
                continue;
            };
            const link = try std.fmt.allocPrint(x.arena, "{s}#{s}", .{ path, region });
            var words = std.mem.tokenizeScalar(u8, s.words, ' ');
            while (words.next()) |word| if (try x.named(word, path, s.line)) |e| try e.examples.append(x.arena, link);
        }
        if (shows) |s| try x.problem("{s}:{d}: nothing is shown: no // snippet: line follows", .{ path, s.line });
    }

    /// The one entry whose name ends in `word`.
    fn named(x: *Index, word: []const u8, path: []const u8, at: usize) !?*Entry {
        var hit: ?*Entry = null;
        for (x.entries.items) |*e| {
            if (!ends(e.name, word)) for (e.aliases.items) |a| {
                if (ends(a, word)) break;
            } else continue;
            if (hit) |h| {
                // `ui.Options` and `testing.Options`: say which.
                try x.problem("{s}:{d}: \"{s}\" is both {s} and {s}", .{ path, at, word, h.name, e.name });
                return null;
            }
            hit = e;
        }
        if (hit == null) try x.problem("{s}:{d}: no public name ends in \"{s}\"", .{ path, at, word });
        return hit;
    }

    fn sort(x: *Index) void {
        std.mem.sort(Entry, x.entries.items, {}, struct {
            fn less(_: void, a: Entry, b: Entry) bool {
                return std.mem.lessThan(u8, a.name, b.name);
            }
        }.less);
        for (x.entries.items) |*e| for ([_][][]const u8{ e.aliases.items, e.examples.items }) |list| std.mem.sort([]const u8, list, {}, struct {
            fn less(_: void, a: []const u8, b: []const u8) bool {
                return std.mem.lessThan(u8, a, b);
            }
        }.less);
    }

    /// One output file's bytes.
    fn render(x: *const Index, under: []const u8, about: []const u8) ![]const u8 {
        var out: std.Io.Writer.Allocating = .init(x.arena);
        const w = &out.writer;
        try w.print("{{\"schema\":1,\"about\":{f},\"generated_by\":\"zig build api\",\"entries\":[\n", .{std.json.fmt(about, .{})});
        var first = true;
        for (x.entries.items) |*e| {
            if (!std.mem.startsWith(u8, e.target.file.path, under)) continue;
            if (!first) try w.writeAll(",\n");
            first = false;
            var j: std.json.Stringify = .{ .writer = w };
            try j.beginObject();
            try text(&j, "name", e.name);
            try text(&j, "kind", e.kind);
            try text(&j, "signature", e.signature);
            try text(&j, "doc", e.doc);
            if (e.fields.len > 0) {
                try j.objectField("fields");
                try j.beginArray();
                for (e.fields) |f| {
                    try j.beginObject();
                    try text(&j, "name", f.name);
                    try text(&j, "type", f.type);
                    try text(&j, "default", f.default);
                    try text(&j, "doc", f.doc);
                    try j.endObject();
                }
                try j.endArray();
            }
            try j.objectField("source");
            try j.print("\"{s}:{d}\"", .{ e.target.file.path, e.line() });
            if (e.aliases.items.len > 0) {
                try j.objectField("aliases");
                try j.write(e.aliases.items);
            }
            if (e.examples.items.len > 0) {
                try j.objectField("examples");
                try j.write(e.examples.items);
            }
            try j.endObject();
        }
        try w.writeAll("\n]}\n");
        return out.written();
    }

    fn text(j: *std.json.Stringify, name: []const u8, value: []const u8) !void {
        if (value.len == 0) return;
        try j.objectField(name);
        try j.write(value);
    }
};

/// The members of a file, a container, or the type a generic function returns.
fn membersOf(arena: Allocator, t: Target) ![]const Ast.Node.Index {
    const tree = &t.file.tree;
    const node = t.node orelse return tree.rootDecls();
    const container = returnsType(t) orelse blk: {
        const v = tree.fullVarDecl(node) orelse return &.{};
        break :blk v.ast.init_node.unwrap() orelse return &.{};
    };
    var two: [2]Ast.Node.Index = undefined;
    const c = tree.fullContainerDecl(&two, container) orelse return &.{};
    // A container of one or two members keeps them in its node, so they may be in `two`.
    return arena.dupe(Ast.Node.Index, c.ast.members);
}

/// The container a generic function returns: `return struct { … };` as its body's last statement.
fn returnsType(t: Target) ?Ast.Node.Index {
    const tree = &t.file.tree;
    const node = t.node orelse return null;
    if (tree.nodeTag(node) != .fn_decl) return null;
    var buf: [1]Ast.Node.Index = undefined;
    const proto = tree.fullFnProto(&buf, node).?;
    const result = proto.ast.return_type.unwrap() orelse return null;
    if (tree.nodeTag(result) != .identifier or !std.mem.eql(u8, tree.tokenSlice(tree.nodeMainToken(result)), "type")) return null;
    var two: [2]Ast.Node.Index = undefined;
    const statements = tree.blockStatements(&two, tree.nodeData(node).node_and_node[1]) orelse return null;
    if (statements.len == 0) return null;
    const last = statements[statements.len - 1];
    if (tree.nodeTag(last) != .@"return") return null;
    const value = tree.nodeData(last).opt_node.unwrap() orelse return null;
    var three: [2]Ast.Node.Index = undefined;
    return if (tree.fullContainerDecl(&three, value) != null) value else null;
}

/// The doc comment right before `token`, its lines joined, without the slashes.
fn docBefore(arena: Allocator, tree: *const Ast, token: Ast.TokenIndex) ![]const u8 {
    var first = token;
    while (first > 0 and tree.tokenTag(first - 1) == .doc_comment) first -= 1;
    var out: std.ArrayList(u8) = .empty;
    for (first..token) |t| {
        const line = tree.tokenSlice(@intCast(t))[3..];
        if (out.items.len > 0) try out.append(arena, '\n');
        try out.appendSlice(arena, std.mem.trimEnd(u8, if (std.mem.startsWith(u8, line, " ")) line[1..] else line, " \r"));
    }
    return out.items;
}

/// The code from token `first` to `last` on one line, without comments.
fn signature(arena: Allocator, tree: *const Ast, first: Ast.TokenIndex, last: Ast.TokenIndex) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var before: ?Ast.TokenIndex = null;
    var t = first;
    while (t <= last) : (t += 1) {
        const tag = tree.tokenTag(t);
        if (tag == .doc_comment or tag == .keyword_pub) continue;
        const words = std.mem.trimEnd(u8, tree.tokenSlice(t), "\r\n");
        if (before) |b| {
            const gap = tree.source[tree.tokenStart(b) + tree.tokenSlice(b).len .. tree.tokenStart(t)];
            const broken = std.mem.findScalar(u8, gap, '\n') != null;
            const closing = tag == .r_paren or tag == .r_bracket;
            const opened = tree.tokenTag(b) == .l_paren or tree.tokenTag(b) == .l_bracket;
            // A list written down the page: `(\n a,\n)` becomes `(a)`.
            if (broken and closing and std.mem.endsWith(u8, out.items, ",")) out.items.len -= 1;
            if (gap.len > 0 and !(broken and (closing or opened))) try out.append(arena, ' ');
        }
        // `motion_mod.Track` means nothing outside its file: `motion.Track` does.
        const import = tag == .identifier and tree.tokenTag(t + 1) == .period and (t == 0 or tree.tokenTag(t - 1) != .period);
        try out.appendSlice(arena, if (import) importName(tree, words) orelse words else words);
        before = t;
    }
    return out.items;
}

/// What the file's `const name = @import("x.zig");` brings in, without `.zig`.
fn importName(tree: *const Ast, name: []const u8) ?[]const u8 {
    for (tree.rootDecls()) |node| {
        const v = tree.fullVarDecl(node) orelse continue;
        if (!std.mem.eql(u8, tree.tokenSlice(v.ast.mut_token + 1), name)) continue;
        const init = v.ast.init_node.unwrap() orelse return null;
        const call = tree.firstToken(init);
        if (!std.mem.eql(u8, tree.tokenSlice(call), "@import")) return null;
        const path = std.mem.trim(u8, tree.tokenSlice(call + 2), "\"");
        return std.fs.path.stem(path);
    }
    return null;
}

/// `struct`, `union(enum)`, `enum(u32)`: a container's head.
fn containerHead(arena: Allocator, tree: *const Ast, c: Ast.full.ContainerDecl) ![]const u8 {
    var end = c.ast.main_token;
    while (tree.tokenTag(end + 1) != .l_brace) end += 1;
    return signature(arena, tree, c.layout_token orelse c.ast.main_token, end);
}

/// The names in an error set's braces, with their comments.
fn errorsOf(arena: Allocator, tree: *const Ast, node: Ast.Node.Index) ![]const Field {
    var out: std.ArrayList(Field) = .empty;
    var inside = false;
    for (tree.firstToken(node)..tree.lastToken(node) + 1) |i| {
        const t: Ast.TokenIndex = @intCast(i);
        switch (tree.tokenTag(t)) {
            .l_brace => inside = true,
            .r_brace => inside = false,
            .identifier => if (inside) try out.append(arena, .{ .name = tree.tokenSlice(t), .doc = try docBefore(arena, tree, t) }),
            else => {},
        }
    }
    return out.items;
}

fn after(line: []const u8, start: []const u8) ?[]const u8 {
    if (!std.mem.startsWith(u8, line, start)) return null;
    return std.mem.trim(u8, line[start.len..], " ");
}

/// Whether `name` is `word`, or ends in it after a dot.
fn ends(name: []const u8, word: []const u8) bool {
    if (!std.mem.endsWith(u8, name, word)) return false;
    return name.len == word.len or name[name.len - word.len - 1] == '.';
}

/// `bytes` cut to at most `most`, not inside a UTF-8 character.
fn prefix(bytes: []const u8, most: usize) []const u8 {
    var end = @min(bytes.len, most);
    while (end > 0 and end < bytes.len and bytes[end] & 0xc0 == 0x80) end -= 1;
    return bytes[0..end];
}

const DirReader = struct {
    io: std.Io,
    root: std.Io.Dir,

    fn read(context: *anyopaque, arena: Allocator, path: []const u8) ?[:0]const u8 {
        const self: *DirReader = @ptrCast(@alignCast(context));
        return self.root.readFileAllocOptions(self.io, path, arena, .limited(16 << 20), .of(u8), 0) catch null;
    }
};

/// Writes the files, or checks them with `--check`.
pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    var err_buf: [4096]u8 = undefined;
    var err: std.Io.File.Writer = .init(.stderr(), io, &err_buf);
    const w = &err.interface;
    const check = args.len == 3 and std.mem.eql(u8, args[1], "--check");
    if (args.len != 2 and !check) {
        try w.writeAll("usage: apidoc [--check] ROOT\n");
        try w.flush();
        std.process.exit(2);
    }
    var root = try std.Io.Dir.cwd().openDir(io, args[args.len - 1], .{});
    defer root.close(io);
    var dir: DirReader = .{ .io = io, .root = root };
    var x: Index = .{ .arena = arena, .reader = .{ .context = &dir, .readFn = DirReader.read } };
    try x.walk("zui", "src/zui.zig");

    var paths: std.ArrayList([]const u8) = .empty;
    for (example_dirs) |name| {
        var sub = root.openDir(io, name, .{ .iterate = true }) catch |e| switch (e) {
            error.FileNotFound => continue,
            else => return e,
        };
        defer sub.close(io);
        var walker = try sub.walk(arena);
        while (try walker.next(io)) |entry| {
            if (entry.kind == .file and std.mem.endsWith(u8, entry.path, ".zig")) try paths.append(arena, try std.fs.path.join(arena, &.{ name, entry.path }));
        }
    }
    std.mem.sort([]const u8, paths.items, {}, struct {
        fn less(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.lessThan(u8, a, b);
        }
    }.less);
    for (paths.items) |path| if (DirReader.read(&dir, arena, path)) |source| try x.examples(path, source);
    x.sort();

    for (outputs) |o| {
        const want = try x.render(o.under, o.about);
        const have = DirReader.read(&dir, arena, o.file) orelse "";
        if (std.mem.eql(u8, want, have)) continue;
        if (!check) {
            try root.createDirPath(io, std.fs.path.dirname(o.file).?);
            try root.writeFile(io, .{ .sub_path = o.file, .data = want });
            try w.print("{s}: written\n", .{o.file});
            continue;
        }
        const line, const now, const then = apart(want, have);
        try x.problem("{s}:{d}: is stale: run `zig build api`\n  now:  {s}\n  file: {s}", .{ o.file, line, prefix(now, 160), prefix(then, 160) });
    }
    for (x.problems.items) |p| try w.print("apidoc: {s}\n", .{p});
    try w.flush();
    if (x.problems.items.len > 0) std.process.exit(1);
}

/// The first line two different texts don't share, counted from 1, and what it is in each.
fn apart(a: []const u8, b: []const u8) struct { usize, []const u8, []const u8 } {
    var in_a = std.mem.splitScalar(u8, a, '\n');
    var in_b = std.mem.splitScalar(u8, b, '\n');
    var line: usize = 1;
    while (true) : (line += 1) {
        const x = in_a.next();
        const y = in_b.next();
        // One of them has ended: a line that is there, if only an empty one, isn't in it.
        if (x == null or y == null or !std.mem.eql(u8, x.?, y.?)) return .{ line, x orelse "(nothing)", y orelse "(nothing)" };
    }
}

// ── tests ────────────────────────────────────────────────────────────────────────────────────────

const testing = std.testing;

const MapReader = struct {
    files: []const struct { []const u8, [:0]const u8 },

    fn read(context: *anyopaque, _: Allocator, path: []const u8) ?[:0]const u8 {
        const self: *MapReader = @ptrCast(@alignCast(context));
        for (self.files) |f| if (std.mem.eql(u8, f[0], path)) return f[1];
        return null;
    }
};

test "where two texts part, if only by a line's end" {
    // zui review 2026-12-24, TB-1: a missing last line end was looked for without end.
    for ([_]struct { []const u8, []const u8, usize }{ .{ "a\nb\n", "a\nb", 3 }, .{ "a\nb", "a\nb\n", 3 }, .{ "a\nb\n", "a\nc\n", 2 }, .{ "a", "", 1 }, .{ "a\n", "a\n\n", 3 } }) |t|
        try testing.expectEqual(t[2], apart(t[0], t[1])[0]);
}

test "a signature names what a file is, not what another file calls it" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const tree = try Ast.parse(arena.allocator(),
        \\const track_mod = @import("deep/track.zig");
        \\const own = 1;
        \\fn f(a: *track_mod.Track, b: own.track_mod.X) void {}
    , .{});
    const last: Ast.TokenIndex = @intCast(tree.tokens.len - 4);
    var first = last;
    while (tree.tokenTag(first) != .keyword_fn) first -= 1;
    try testing.expectEqualStrings("fn f(a: *track.Track, b: own.track_mod.X) void", try signature(arena.allocator(), &tree, first, last));
}

const sample = [_]struct { []const u8, [:0]const u8 }{
    .{
        "src/zui.zig",
        \\/// Animation.
        \\pub const motion = @import("motion");
        \\/// Not followed.
        \\pub const os = @import("os");
        \\/// The short name.
        \\pub const Track = motion.Track;
    },
    .{
        "src/motion/root.zig",
        \\/// The file.
        \\pub const track = @import("track.zig");
        \\/// Short.
        \\pub const Track = track.Track;
        \\const hidden = 1;
        \\/// What can go wrong.
        \\pub const Error = error{
        \\    /// Not a number.
        \\    BadValue,
        \\    Empty,
        \\};
        \\/// A generic thing.
        \\pub fn Box(comptime T: type) type {
        \\    return struct {
        \\        item: T,
        \\        /// Takes it out.
        \\        pub fn take(b: @This()) T {
        \\            return b.item;
        \\        }
        \\    };
        \\}
    },
    .{
        "src/motion/track.zig",
        \\/// One number.
        \\///
        \\/// Two paragraphs.
        \\pub const Track = struct {
        \\    /// Where.
        \\    target: f64 = 0,
        \\    /// Goes there.
        \\    pub fn to(
        \\        t: *Track,
        \\        /// The place.
        \\        target: f64,
        \\    ) error{Bad}!void {
        \\        t.target = target;
        \\    }
        \\    fn private() void {}
        \\};
        \\/// Only by its file's name.
        \\pub const limit: u32 = 5;
    },
};

fn indexed(arena: Allocator, map: *MapReader) !Index {
    var x: Index = .{ .arena = arena, .reader = .{ .context = map, .readFn = MapReader.read } };
    try x.walk("zui", "src/zui.zig");
    return x;
}

test "names are the shortest, aliases are kept, and private things aren't there" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var map: MapReader = .{ .files = &sample };
    var x = try indexed(arena.allocator(), &map);
    x.sort();
    const want = [_][3][]const u8{
        .{ "zui.Track", "struct", "struct" },
        .{ "zui.Track.to", "fn", "fn to(t: *Track, target: f64) error{Bad}!void" },
        .{ "zui.motion", "namespace", "" },
        .{ "zui.motion.Box", "fn", "fn Box(comptime T: type) type" },
        .{ "zui.motion.Box().take", "fn", "fn take(b: @This()) T" },
        .{ "zui.motion.Error", "errors", "error{ BadValue, Empty, }" },
        .{ "zui.motion.track", "namespace", "" },
        .{ "zui.motion.track.limit", "const", "const limit: u32 = 5" },
        .{ "zui.os", "const", "const os = @import(\"os\")" },
    };
    try testing.expectEqual(want.len, x.entries.items.len);
    for (want, x.entries.items) |w, e| for (w, [_][]const u8{ e.name, e.kind, e.signature }) |a, b| try testing.expectEqualStrings(a, b);
    const track = x.entries.items[0];
    try testing.expectEqualStrings("One number.\n\nTwo paragraphs.", track.doc);
    try testing.expectEqualStrings("zui.motion.Track", track.aliases.items[0]);
    try testing.expectEqualStrings("f64", track.fields[0].type);
    try testing.expectEqualStrings("Where.", track.fields[0].doc);
    try testing.expectEqualStrings("Not a number.", x.entries.items[5].fields[0].doc);
    try testing.expectEqual(@as(usize, 0), x.problems.items.len);
    // And it is JSON.
    const bytes = try x.render("src/motion/", "a \"test\"");
    const doc = try std.json.parseFromSliceLeaky(std.json.Value, arena.allocator(), bytes, .{});
    try testing.expectEqual(@as(usize, 8), doc.object.get("entries").?.array.items.len);
}

test "examples link to what they show; a name that is wrong or means two things is a problem" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var map: MapReader = .{ .files = &sample };
    var x = try indexed(arena.allocator(), &map);
    try x.examples("e.zig",
        \\// shows: Track.to motion.Error
        \\// snippet: good
        \\// end-snippet
        \\// shows: Track.fly
        \\// snippet: gone
        \\// shows: Track
        \\const lost = 1;
        \\// shows: Track
    );
    try testing.expectEqualStrings("e.zig#good", (try x.named("Track.to", "", 0)).?.examples.items[0]);
    try testing.expectEqual(@as(usize, 3), x.problems.items.len);
    try testing.expectEqualStrings("e.zig:4: no public name ends in \"Track.fly\"", x.problems.items[0]);
    try testing.expect(std.mem.startsWith(u8, x.problems.items[1], "e.zig:6: nothing is shown"));
    try testing.expect(std.mem.startsWith(u8, x.problems.items[2], "e.zig:8: nothing is shown"));
    // "rack" ends "Track", but isn't a name.
    _ = try x.named("rack", "e.zig", 9);
    try testing.expectEqual(@as(usize, 4), x.problems.items.len);
}

test "a layer whose file is gone is a problem, not silence" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var map: MapReader = .{ .files = sample[0..2] };
    const x = try indexed(arena.allocator(), &map);
    try testing.expect(x.problems.items.len > 0);
    try testing.expectEqualStrings("src/motion/track.zig: can't be read", x.problems.items[0]);
}

//! The desktop's own window for opening and saving files, in front of the app's (the portal
//! `org.freedesktop.portal.FileChooser`). KDE, GNOME and the others each show the one the person knows, with their
//! places and bookmarks, and an app in a sandbox gets to the files that were chosen in it and to no others.
//!
//! Nothing waits: the app goes on drawing while the window is open, however long the desktop takes for it. The
//! connection is there only as long, so an app that never asks pays nothing. Closing it closes the window.
//!
//! `zui.run` does this for `Ui.chooseFiles`; `run.FileWindow` does for an app with its own loop.

const std = @import("std");
const os = @import("os");
const wire = @import("wire.zig");
const conn_file = @import("conn.zig");
const bus = @import("bus.zig");
const portal = @import("portal.zig");

const Conn = conn_file.Conn;
const sys = os.sys;

/// The interface that is asked.
pub const interface = "org.freedesktop.portal.FileChooser";
/// The one that answers.
pub const request_interface = "org.freedesktop.portal.Request";
const requests = portal.portal_path ++ "/request/";

/// What is to be chosen.
pub const What = enum {
    /// One file that is there.
    file,
    /// One or more of them.
    files,
    /// A folder.
    folder,
    /// Where to save: the file may be there or not. The desktop asks before one is written over.
    save,
};

/// Files that belong together, for the list in the window that leaves out the others.
pub const Type = struct {
    /// What the list says: "Pictures".
    name: []const u8,
    /// How their names end, without the dot: "png". Large and small letters are the same. None: every file.
    endings: []const []const u8 = &.{},
};

/// How the window asks.
pub const Ask = struct {
    what: What = .file,
    /// Its title. Empty: plain English words for `what`, as KDE's shows the name of a program of its own then.
    title: []const u8 = "",
    /// What the button says. Empty: the desktop's own word, in the person's language.
    button: []const u8 = "",
    /// What can be chosen of; the first is on. The person can still come back with another file. None: every file.
    types: []const Type = &.{},
    /// For `.save`: the name that stands there already.
    name: []const u8 = "",
    /// Where it opens, from "/" on. Empty: where the desktop likes.
    folder: []const u8 = "",
};

/// How it ended.
pub const Answer = union(enum) {
    /// These, from "/" on. One, but for `.files`.
    files: []const [:0]const u8,
    /// The person closed the window.
    none,
    /// There is no such window here: no desktop portal, or it broke down.
    failed,
};

/// One window, from the question to the answer.
pub const Choose = struct {
    gpa: std.mem.Allocator,
    /// What was chosen.
    arena: std.heap.ArenaAllocator,
    buffers: conn_file.Buffers,
    /// Its `fd` goes in the app's loop, for `Conn.pollEvents`.
    conn: Conn,
    ask: Ask,
    parent: []const u8,
    asked: bool = false,
    pending: bus.Pending(enum { owner, window }, 2) = .{},
    owner_buf: [255]u8 = undefined,
    owner_len: u8 = 0,
    path_buf: [requests.len + 255 + 32]u8 = undefined,
    path_len: usize = 0,

    /// Room for some 50,000 files chosen at once. Only what comes is ever touched.
    const room_for_many = 4 << 20;

    /// Asks the desktop at the session bus of `env`. `parent` is the window to be in front of
    /// (`surface.Toplevel.exportedHandle`), or empty. `ask` and `parent` stay as they are until the answer.
    pub fn open(gpa: std.mem.Allocator, env: os.Environ, ask: Ask, parent: []const u8) (conn_file.Error || error{OutOfMemory})!*Choose {
        const c = try make(gpa, ask, parent);
        errdefer c.close();
        try c.conn.connectSession(env);
        return c;
    }

    fn make(gpa: std.mem.Allocator, ask: Ask, parent: []const u8) error{OutOfMemory}!*Choose {
        const c = try gpa.create(Choose);
        errdefer gpa.destroy(c);
        const buffers: conn_file.Buffers = try .alloc(gpa, .{
            .in = if (ask.what == .files) room_for_many else 64 << 10,
            .out = 32 << 10,
            .scratch = 24 << 10,
        });
        c.* = .{ .gpa = gpa, .arena = .init(gpa), .buffers = buffers, .conn = .init(buffers), .ask = ask, .parent = parent };
        return c;
    }

    /// Frees it and the answer. The window goes too, if it is still open.
    pub fn close(c: *Choose) void {
        c.conn.close();
        c.buffers.free(c.gpa);
        c.arena.deinit();
        c.gpa.destroy(c);
    }

    /// Goes on, after the loop woke for `conn.fd`. The answer, once it is there: then `close` it, after reading it.
    pub fn step(c: *Choose) ?Answer {
        return c.hear() catch .failed;
    }

    fn hear(c: *Choose) (conn_file.Error || error{OutOfMemory})!?Answer {
        while (true) {
            const more = try c.conn.fill();
            while (try c.conn.next()) |m| if (try c.take(&m)) |answer| return answer;
            // Too much for the buffer, so it is thrown away, and nothing else is coming.
            if (c.conn.discard > 0) return error.TooBig;
            if (!c.asked and c.conn.ready()) try c.put();
            if (!more) break;
        }
        try c.conn.flush();
        return null;
    }

    fn owner(c: *const Choose) []const u8 {
        return c.owner_buf[0..c.owner_len];
    }

    fn path(c: *const Choose) []const u8 {
        return c.path_buf[0..c.path_len];
    }

    /// Puts the question. The answer comes as a signal from an object whose path is known before, and is listened for
    /// before: a quick one would be missed otherwise.
    fn put(c: *Choose) !void {
        c.asked = true;
        const conn = &c.conn;
        var token_buf: [24]u8 = undefined;
        const token = std.fmt.bufPrint(&token_buf, "zui{x}", .{sys.monoNs()}) catch unreachable;
        var w: std.Io.Writer = .fixed(&c.path_buf);
        w.writeAll(requests) catch unreachable;
        // ":1.42" becomes "1_42".
        for (conn.uniqueName().?[1..]) |ch| w.writeByte(if (ch == '.') '_' else ch) catch unreachable;
        w.print("/{s}", .{token}) catch unreachable;
        c.path_len = w.buffered().len;

        const heard = bus.addMatch(conn, .{ .sender = portal.portal_name, .path = c.path(), .interface = request_interface, .member = "Response" }) != null and
            bus.addMatch(conn, .{ .sender = bus.bus_name, .interface = bus.bus_name, .member = "NameOwnerChanged", .arg0 = portal.portal_name }) != null and
            c.pending.expectFromBus(bus.getNameOwner(conn, portal.portal_name), .owner);
        if (!heard) return error.TooBig;
        // The bus starts the portal for it where it doesn't run yet.
        var serial: u32 = 0;
        var m = conn.beginCall(portal.portal_name, portal.portal_path, interface, if (c.ask.what == .save) "SaveFile" else "OpenFile", "ssa{sv}", &serial);
        c.write(&m, token);
        if (!conn.send(&m) or !c.pending.expect(serial, .window)) return error.TooBig;
    }

    fn write(c: *const Choose, w: *wire.Writer, token: []const u8) void {
        const ask = &c.ask;
        var parent: [256]u8 = undefined;
        w.string(if (c.parent.len == 0) "" else std.fmt.bufPrint(&parent, "wayland:{s}", .{c.parent}) catch "");
        w.string(if (words(ask.title).len > 0) ask.title else switch (ask.what) {
            .file => "Open a file",
            .files => "Open files",
            .folder => "Choose a folder",
            .save => "Save as",
        });
        const options = w.beginArray(8);
        w.entry("handle_token", "s", token);
        if (words(ask.button).len > 0) w.entry("accept_label", "s", ask.button);
        switch (ask.what) {
            .files => w.entry("multiple", "b", true),
            .folder => w.entry("directory", "b", true),
            .save => if (words(ask.name).len > 0) w.entry("current_name", "s", ask.name),
            .file => {},
        }
        if (ask.folder.len > 0 and ask.folder[0] == '/') {
            w.beginStruct();
            w.string("current_folder");
            w.variant("ay");
            const all = w.beginArray(1);
            w.raw(ask.folder);
            w.byte(0);
            w.endArray(all);
        }
        if (ask.what != .folder and ask.types.len > 0) {
            w.beginStruct();
            w.string("filters");
            w.variant("a(sa(us))");
            const all = w.beginArray(8);
            for (ask.types) |t| {
                w.beginStruct();
                w.string(words(t.name));
                const globs = w.beginArray(8);
                if (t.endings.len == 0) glob(w, null) else for (t.endings) |e| glob(w, e);
                w.endArray(globs);
            }
            w.endArray(all);
        }
        w.endArray(options);
    }

    /// One pattern: "*" or, as large and small letters count there, "*.[pP][nN][gG]".
    fn glob(w: *wire.Writer, ending: ?[]const u8) void {
        var buf: [256]u8 = undefined;
        var p: std.Io.Writer = .fixed(&buf);
        p.writeByte('*') catch unreachable;
        if (ending) |e| {
            p.writeByte('.') catch unreachable;
            for (words(e)) |ch| (if (std.ascii.isAlphabetic(ch))
                p.print("[{c}{c}]", .{ std.ascii.toLower(ch), std.ascii.toUpper(ch) })
            else
                p.writeByte(ch)) catch {
                w.overflow = true;
                return;
            };
        }
        w.beginStruct();
        w.uint32(0);
        w.string(p.buffered());
    }

    fn take(c: *Choose, m: *const wire.Message) !?Answer {
        // The bus says who the portal is before the portal can have said anything, so what someone else says before
        // is nobody's.
        if (c.pending.takeFrom(m, c.owner())) |what| switch (what) {
            .owner => if (m.kind == .reply and std.mem.eql(u8, m.signature, "s")) {
                var r = m.body();
                c.setOwner(try r.string());
            },
            .window => {
                if (m.kind == .failure) return .failed;
                var r = m.body();
                // Portals from before 2017 choose the path themselves.
                if (!std.mem.eql(u8, m.signature, "o") or !std.mem.eql(u8, try r.objectPath(), c.path())) return .failed;
            },
        } else if (bus.nameOwnerChanged(m)) |change| {
            if (!std.mem.eql(u8, change.name, portal.portal_name)) return null;
            // It went away with our window, or someone else took its place, who knows nothing of it.
            if (c.owner_len > 0) return .failed;
            c.setOwner(change.new);
        } else if (m.kind == .signal and m.is(request_interface, "Response") and std.mem.eql(u8, m.path, c.path())) {
            if (c.owner_len == 0 or !std.mem.eql(u8, m.sender, c.owner()) or !std.mem.eql(u8, m.signature, "ua{sv}")) return null;
            var r = m.body();
            // 1: it was called off. 2: "ended in some other way", which is what GTK's says when its window is closed.
            if (try r.uint32() != 0) return .none;
            return try c.read(&r);
        }
        return null;
    }

    fn setOwner(c: *Choose, name: []const u8) void {
        if (name.len > c.owner_buf.len) return;
        @memcpy(c.owner_buf[0..name.len], name);
        c.owner_len = @intCast(name.len);
    }

    fn read(c: *Choose, r: *wire.Reader) !Answer {
        const a = c.arena.allocator();
        var files: std.ArrayList([:0]const u8) = .empty;
        const end = try r.arrayEnd(8);
        while (r.pos < end) {
            try r.alignTo(8);
            const key = try r.string();
            const kind = try r.variant();
            if (!std.mem.eql(u8, key, "uris") or !std.mem.eql(u8, kind, "as")) {
                try r.skip(kind);
                continue;
            }
            const last = try r.arrayEnd(4);
            // One that can't be read would be missed by the person, so then it is none of them.
            while (r.pos < last) try files.append(a, try pathOf(a, try r.string()) orelse return .failed);
        }
        return if (files.items.len == 0) .failed else .{ .files = files.items };
    }
};

/// What can go as a string over the bus, which hangs up on an app that sends anything else: `s`, or nothing.
fn words(s: []const u8) []const u8 {
    return if (std.unicode.utf8ValidateSlice(s) and std.mem.findScalar(u8, s, 0) == null) s else "";
}

/// The path that a `file:` address stands for, in `a`; null: it isn't one of a file here. A folder comes without a
/// "/" at its end, which KDE puts there and others don't.
pub fn pathOf(a: std.mem.Allocator, uri: []const u8) error{OutOfMemory}!?[:0]const u8 {
    const start = "file://";
    if (!std.ascii.startsWithIgnoreCase(uri, start)) return null;
    var rest = uri[start.len..];
    if (std.mem.startsWith(u8, rest, "localhost/")) rest = rest["localhost".len..];
    if (rest.len == 0 or rest[0] != '/') return null;
    const out = try a.allocSentinel(u8, rest.len, 0);
    var n: usize = 0;
    var i: usize = 0;
    while (i < rest.len) : (n += 1) {
        out[n] = rest[i];
        i += 1;
        if (out[n] == '%') {
            if (i + 2 > rest.len) return null;
            const high = std.fmt.charToDigit(rest[i], 16) catch return null;
            const low = std.fmt.charToDigit(rest[i + 1], 16) catch return null;
            out[n] = high << 4 | low;
            i += 2;
        }
        if (out[n] == 0) return null;
    }
    while (n > 1 and out[n - 1] == '/') n -= 1;
    out[n] = 0;
    return out[0..n :0];
}

// ---- tests ----

const testing = std.testing;
const fake_bus = @import("testing.zig");
var fake: fake_bus.FakeBus = .{};

/// A question put to the fake desktop, up to where its portal has it. The portal is `:1.20`.
const Asked = struct {
    c: *Choose,
    call: wire.Message,
    path: [256]u8 = undefined,
    path_len: usize = 0,

    fn start(ask: Ask, parent: []const u8) !Asked {
        fake = .{};
        const pair = try sys.socketPair();
        fake.fd = pair[1];
        const c = try Choose.make(testing.allocator, ask, parent);
        errdefer c.close();
        try c.conn.adopt(pair[0]);
        try fake.handshake(&c.conn);
        // The first step finds it signed in and puts the question.
        try testing.expectEqual(null, c.step());
        var s: Asked = .{ .c = c, .call = undefined };
        s.call = try fake.receiveOther();
        try testing.expectEqualStrings(portal.portal_name, s.call.destination);
        @memcpy(s.path[0..c.path_len], c.path());
        s.path_len = c.path_len;
        return s;
    }

    /// The portal runs, and has opened the window.
    fn opened(s: *Asked) !void {
        var w = fake.signal(bus.bus_name, bus.bus_path, bus.bus_name, "NameOwnerChanged", "sss");
        w.string(portal.portal_name);
        w.string("");
        w.string(":1.20");
        fake.send(&w);
        w = fake.replyFrom(":1.20", &s.call, "o");
        w.path(s.path[0..s.path_len]);
        fake.send(&w);
        try testing.expectEqual(null, s.c.step());
    }

    fn answer(s: *Asked, from: []const u8, code: u32, uris: []const []const u8) void {
        var w = fake.signal(from, s.path[0..s.path_len], request_interface, "Response", "ua{sv}");
        w.uint32(code);
        const all = w.beginArray(8);
        w.entry("choices", "s", "something newer");
        if (uris.len > 0) w.entry("uris", "as", uris);
        w.endArray(all);
        fake.send(&w);
    }

    fn stop(s: *Asked) void {
        s.c.close();
        if (fake.fd >= 0) sys.close(fake.fd);
        fake.fd = -1;
    }
};

test "the question says what is to be chosen, and in front of which window" {
    var s: Asked = try .start(.{
        .what = .save,
        .title = "Save “x”",
        .button = "Keep",
        .name = "a b.png",
        .folder = "/h\xff",
        .types = &.{ .{ .name = "Pictures", .endings = &.{ "png", "tar.7z" } }, .{ .name = "All" } },
    }, "a-window");
    defer s.stop();
    try testing.expect(s.call.is(interface, "SaveFile"));
    try testing.expectEqualStrings("ssa{sv}", s.call.signature);
    var r = s.call.body();
    try testing.expectEqualStrings("wayland:a-window", try r.string());
    try testing.expectEqualStrings("Save “x”", try r.string());
    const end = try r.arrayEnd(8);
    var seen: usize = 0;
    while (r.pos < end) : (seen += 1) {
        try r.alignTo(8);
        const key = try r.string();
        const kind = try r.variant();
        const is = struct {
            fn is(a: []const u8, b: []const u8) bool {
                return std.mem.eql(u8, a, b);
            }
        }.is;
        if (is(key, "handle_token")) {
            try testing.expect(std.mem.endsWith(u8, s.c.path(), try r.string()));
        } else if (is(key, "accept_label")) {
            try testing.expectEqualStrings("Keep", try r.string());
        } else if (is(key, "current_name")) {
            try testing.expectEqualStrings("a b.png", try r.string());
        } else if (is(key, "current_folder")) {
            try testing.expectEqualStrings("ay", kind);
            const last = try r.arrayEnd(1);
            for ("/h\xff\x00") |ch| try testing.expectEqual(ch, try r.byte());
            try testing.expectEqual(last, r.pos);
        } else if (is(key, "filters")) {
            try testing.expectEqualStrings("a(sa(us))", kind);
            const last = try r.arrayEnd(8);
            for ([_][]const u8{ "Pictures", "All" }, [_][]const []const u8{ &.{ "*.[pP][nN][gG]", "*.[tT][aA][rR].7[zZ]" }, &.{"*"} }) |name, globs| {
                try r.alignTo(8);
                try testing.expectEqualStrings(name, try r.string());
                const stop = try r.arrayEnd(8);
                for (globs) |g| {
                    try r.alignTo(8);
                    try testing.expectEqual(0, try r.uint32());
                    try testing.expectEqualStrings(g, try r.string());
                }
                try testing.expectEqual(stop, r.pos);
            }
            try testing.expectEqual(last, r.pos);
        } else return error.Unexpected;
    }
    try testing.expectEqual(5, seen);
}

test "several files, a folder, and words the bus would hang up for" {
    for ([_]What{ .files, .folder, .file }, [_]?[]const u8{ "multiple", "directory", null }, [_][]const u8{ "Open files", "Choose a folder", "Open a file" }) |what, want, title| {
        var s: Asked = try .start(.{ .what = what, .title = "\xff", .button = "a\x00b", .folder = "here", .types = if (what == .folder) &.{.{ .name = "All" }} else &.{} }, "");
        defer s.stop();
        try testing.expect(s.call.is(interface, "OpenFile"));
        var r = s.call.body();
        try testing.expectEqualStrings("", try r.string());
        try testing.expectEqualStrings(title, try r.string());
        const end = try r.arrayEnd(8);
        try r.alignTo(8);
        try testing.expectEqualStrings("handle_token", try r.string());
        try r.skip(try r.variant());
        if (want) |key| {
            try r.alignTo(8);
            try testing.expectEqualStrings(key, try r.string());
            try testing.expectEqualStrings("b", try r.variant());
            try testing.expect(try r.boolean());
        }
        try testing.expectEqual(end, r.pos);
    }
}

test "what was chosen comes back as paths, and only from the desktop" {
    var s: Asked = try .start(.{ .what = .files }, "");
    defer s.stop();
    // Nobody is believed before the bus has said who the portal is, and nobody else after that.
    s.answer(":1.66", 0, &.{"file:///etc/passwd"});
    try s.opened();
    s.answer(":1.66", 0, &.{"file:///etc/passwd"});
    try testing.expectEqual(null, s.c.step());
    s.answer(":1.20", 0, &.{ "file:///a%20b/%C3%BC.txt", "file://localhost/c" });
    const got = (s.c.step() orelse return error.NoAnswer).files;
    try testing.expectEqual(2, got.len);
    try testing.expectEqualStrings("/a b/ü.txt", got[0]);
    try testing.expectEqualStrings("/c", got[1]);
}

test "a window that was closed gives nothing, and one that broke down says so" {
    for ([_]u32{ 1, 2, 0, 0 }, [_][]const u8{ "", "", "", "https://example.org/a" }, [_]std.meta.Tag(Answer){ .none, .none, .failed, .failed }) |code, uri, want| {
        var s: Asked = try .start(.{}, "");
        defer s.stop();
        try s.opened();
        s.answer(":1.20", code, if (uri.len > 0) &.{uri} else &.{});
        try testing.expectEqual(want, std.meta.activeTag(s.c.step() orelse return error.NoAnswer));
    }
    // No portal is installed.
    {
        var s: Asked = try .start(.{}, "");
        defer s.stop();
        fake.failWith(&s.call, bus.errors.service_unknown, "no");
        try testing.expectEqual(Answer.failed, s.c.step().?);
    }
    // It crashes while the window is open.
    {
        var s: Asked = try .start(.{}, "");
        defer s.stop();
        try s.opened();
        var w = fake.signal(bus.bus_name, bus.bus_path, bus.bus_name, "NameOwnerChanged", "sss");
        w.string(portal.portal_name);
        w.string(":1.20");
        w.string("");
        fake.send(&w);
        try testing.expectEqual(Answer.failed, s.c.step().?);
    }
    // The bus hangs up.
    {
        var s: Asked = try .start(.{}, "");
        defer s.stop();
        try s.opened();
        sys.close(fake.fd);
        fake.fd = -1;
        try testing.expectEqual(Answer.failed, s.c.step().?);
    }
}

test "more than there is room for ends it, instead of leaving the app to wait for ever" {
    var s: Asked = try .start(.{}, "");
    defer s.stop();
    try s.opened();
    var long: [3000]u8 = @splat('a');
    @memcpy(long[0..8], "file:///");
    const many: [30][]const u8 = @splat(&long);
    // More than the fake's own room, so it is written by hand: the head of a big signal and the start of its body.
    var w: wire.Writer = .{ .buf = &fake.scratch };
    wire.begin(&w, .signal, wire.no_reply, 99, .{ .sender = ":1.20", .path = s.path[0..s.path_len], .interface = request_interface, .member = "Response", .signature = "ua{sv}" });
    w.uint32(0);
    const all = w.beginArray(8);
    w.entry("uris", "as", @as([]const []const u8, many[0..15]));
    w.endArray(all);
    wire.finish(&w);
    // Its length says twice as much as is sent.
    std.mem.writeInt(u32, w.buf[4..8], std.mem.readInt(u32, w.buf[4..8], .little) * 2, .little);
    try fake.writeAll(w.buf[0..w.len]);
    try testing.expectEqual(Answer.failed, s.c.step().?);
}

test "without a session bus it fails at once" {
    try testing.expectError(error.NoBus, Choose.open(testing.allocator, .empty, .{}, ""));
}

test "addresses that aren't of a file here" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    for ([_][]const u8{ "", "file:", "file://", "file://server/a", "smb://a/b", "file:///a%0", "file:///a%zz", "file:///a%+5", "file:///a%00b" }) |uri| {
        try testing.expectEqual(null, try pathOf(arena.allocator(), uri));
    }
    for ([_][]const u8{ "file:///", "file:///a%20b//", "file:///a" }, [_][]const u8{ "/", "/a b", "/a" }) |uri, path| {
        try testing.expectEqualStrings(path, (try pathOf(arena.allocator(), uri)).?);
    }
    try testing.expectEqualStrings("/%", (try pathOf(arena.allocator(), "FILE:///%25")).?);
}

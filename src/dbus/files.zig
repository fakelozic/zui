//! Files for apps in a sandbox (Flatpak). They can't open a path from outside it, so the desktop
//! hands the files over (org.freedesktop.portal.FileTransfer): it is given them opened, and gives a
//! key, which goes to the other app in place of the paths. Put it into `input.clipboard.Content.transfer`,
//! beside the paths, when files are copied or dragged.
//!
//! From ryos's Files.

const std = @import("std");
const os = @import("os");
const wire = @import("wire.zig");
const conn_file = @import("conn.zig");

const Conn = conn_file.Conn;
const linux = std.os.linux;
const sys = os.sys;

const documents = "org.freedesktop.portal.Documents";
const object = "/org/freedesktop/portal/documents";
const interface = "org.freedesktop.portal.FileTransfer";
/// It answers in a few milliseconds. Past this the files go without a key: apps outside a sandbox
/// don't need one.
const patience_ns = 250 * std.time.ns_per_ms;

/// What an app in a sandbox may do with the files it is handed. An app outside one, or one that was allowed to see
/// the folder anyway, isn't bound by it: it opens the file itself.
pub const Access = enum {
    /// It reads them. What it makes of them it saves somewhere else.
    read,
    /// It may also change them where they are. Only when the person asked for that: a choice in the app's settings,
    /// or files that were cut. Where one of the files can't be written by us, all of them are only read.
    change,
};

/// Asks the desktop for keys. The last key is good until the next one, or `deinit`.
pub const Share = struct {
    /// For the connection's buffers, while there is one.
    gpa: std.mem.Allocator,
    /// Where the session bus is.
    env: sys.Environ,
    buffers: ?conn_file.Buffers = null,
    conn: Conn = undefined,

    /// Closes the connection. The desktop forgets the files then.
    pub fn deinit(s: *Share) void {
        const b = s.buffers orelse return;
        s.conn.close();
        b.free(s.gpa);
        s.buffers = null;
    }

    /// The key for the files at `paths`, in `a`; null: there is none. Give `.read` unless the person wants more.
    /// Waits for the desktop, a few milliseconds and never more than a quarter of a second.
    pub fn key(s: *Share, a: std.mem.Allocator, paths: []const [:0]const u8, access: Access) ?[]const u8 {
        return s.ask(a, paths, access) catch null;
    }

    fn ask(s: *Share, a: std.mem.Allocator, paths: []const [:0]const u8, access: Access) ![]const u8 {
        if (s.buffers == null) {
            s.buffers = try .alloc(s.gpa, .{ .in = 4096, .out = 4096, .scratch = 4096 });
            s.conn = .init(s.buffers.?);
        }
        const c = &s.conn;
        errdefer c.close();
        // A new connection: the desktop forgets the files of the one before.
        c.files = .ask;
        try c.connectSession(s.env);
        const until = sys.monoNs() + patience_ns;
        try c.waitReady(patience_ns);
        return hand(c, a, paths, access, until);
    }

    /// `ask`, once the connection is there.
    fn hand(c: *Conn, a: std.mem.Allocator, paths: []const [:0]const u8, access: Access, until: u64) ![]const u8 {
        var serial: u32 = 0;
        var w = c.beginCall(documents, object, interface, "StartTransfer", "a{sv}", &serial);
        const o = w.beginArray(8);
        // The desktop refuses files that aren't.
        w.entry("writable", "b", access == .change and for (paths) |p| {
            if (linux.errno(linux.faccessat(linux.AT.FDCWD, p, linux.W_OK, 0)) != .SUCCESS) break false;
        } else true);
        // Some apps read it when it comes over them, and again when it is dropped.
        w.entry("autostop", "b", false);
        w.endArray(o);
        if (!c.send(&w)) return error.TooBig;
        const started = try answer(c, serial, until);
        var r = started.body();
        const k = try a.dupe(u8, try r.string());
        errdefer a.free(k);

        var rest = paths;
        while (rest.len > 0) {
            const n = @min(rest.len, Conn.most_files);
            try add(c, k, rest[0..n], until);
            rest = rest[n..];
        }
        return k;
    }

    fn add(c: *Conn, k: []const u8, paths: []const [:0]const u8, until: u64) !void {
        var files: [Conn.most_files]sys.fd_t = undefined;
        var n: usize = 0;
        defer for (files[0..n]) |fd| sys.close(fd);
        for (paths) |p| {
            files[n] = try sys.open(p, .{ .PATH = true, .CLOEXEC = true }, 0);
            n += 1;
        }
        var w = c.writer();
        const serial = c.nextSerial();
        wire.begin(&w, .call, 0, serial, .{ .destination = documents, .path = object, .interface = interface, .member = "AddFiles", .signature = "saha{sv}", .files = @intCast(n) });
        w.string(k);
        const all = w.beginArray(4);
        for (0..n) |i| w.uint32(@intCast(i));
        w.endArray(all);
        w.endArray(w.beginArray(8));
        if (!c.sendFiles(&w, files[0..n])) return error.TooBig;
        _ = try answer(c, serial, until);
    }

    fn answer(c: *Conn, serial: u32, until: u64) !wire.Message {
        const m = try c.waitReply(serial, until -| sys.monoNs());
        return if (m.kind == .reply) m else error.Refused;
    }
};

test "without a desktop that hands files over there is no key, and nothing stays open" {
    var s: Share = .{ .gpa = std.testing.allocator, .env = .empty };
    defer s.deinit();
    var twice: usize = 0;
    while (twice < 2) : (twice += 1) try std.testing.expectEqual(null, s.key(std.testing.allocator, &.{"/etc/hostname"}, .read));
    try std.testing.expect(s.conn.fd < 0);
}

const fake_bus = @import("testing.zig");
var fake: fake_bus.FakeBus = .{};
var mem: fake_bus.TestBuffers = .{};

/// `hand` with a desktop that has answered already: with `accepted` of the messages that carry files, then with no.
fn handed(c: *Conn, paths: []const [:0]const u8, access: Access, accepted: usize) ![]const u8 {
    fake = .{};
    const pair = try sys.socketPair();
    fake.fd = pair[1];
    fake.takes_files = true;
    c.* = .init(mem.buffers());
    c.files = .ask;
    try c.adopt(pair[0]);
    try fake.handshake(c);
    // It is asked and waited for in one go, so the answers lie there before the questions.
    var question: wire.Message = undefined;
    question.serial = c.serial + 1;
    var w = fake.reply(&question, "s");
    w.string("a key");
    fake.send(&w);
    for (0..accepted) |_| {
        question.serial += 1;
        w = fake.reply(&question, "");
        fake.send(&w);
    }
    question.serial += 1;
    fake.failWith(&question, "org.freedesktop.portal.Error.NotAllowed", "no");
    return Share.hand(c, std.testing.allocator, paths, access, sys.monoNs() + std.time.ns_per_s);
}

/// Whether the desktop was asked to let the files be changed.
fn askedToChange() !bool {
    const m = try fake.receive();
    try std.testing.expect(m.is(interface, "StartTransfer"));
    var r = m.body();
    const end = try r.arrayEnd(8);
    while (r.pos < end) {
        try r.alignTo(8);
        const name = try r.string();
        const kind = try r.variant();
        if (std.mem.eql(u8, name, "writable")) return r.boolean();
        try r.skip(kind);
    }
    return error.NotSaid;
}

test "an app in a sandbox only reads the files it is handed, unless more is allowed and possible" {
    const testing_dir = os.private_file.testing_dir;
    const dir = try testing_dir.make("zui-share");
    defer testing_dir.removeTree(dir.slice()) catch {};
    const ours = try sys.Path.join(&.{ dir.slice(), "ours" });
    try os.private_file.replace(ours.slice(), "words");
    const mine = std.mem.span(ours.z());
    // `/proc/version` can't be written, not even by root.
    for ([_]struct { []const [:0]const u8, Access, bool }{
        .{ &.{mine}, .read, false },
        .{ &.{mine}, .change, true },
        .{ &.{ mine, "/proc/version" }, .change, false },
    }) |case| {
        const paths, const access, const change = case;
        var c: Conn = undefined;
        const k = try handed(&c, paths, access, 1);
        defer std.testing.allocator.free(k);
        defer fake.stop(&c);
        try std.testing.expectEqualStrings("a key", k);
        try std.testing.expectEqual(change, try askedToChange());
    }
}

test "a key that came to nothing is freed: a file that is gone, a desktop that says no, also halfway" {
    var c: Conn = undefined;
    try std.testing.expectError(error.NotFound, handed(&c, &.{"/nowhere/at/all"}, .read, 0));
    fake.stop(&c);
    try std.testing.expectError(error.Refused, handed(&c, &.{"/etc/passwd"}, .read, 0));
    fake.stop(&c);
    // More than go with one message: the second one is refused.
    const many: [Conn.most_files + 1][:0]const u8 = @splat("/etc/passwd");
    try std.testing.expectError(error.Refused, handed(&c, &many, .read, 1));
    fake.stop(&c);
}

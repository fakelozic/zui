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

    /// The key for the files at `paths`, in `a`; null: there is none. Waits for the desktop, a few milliseconds and
    /// never more than a quarter of a second.
    pub fn key(s: *Share, a: std.mem.Allocator, paths: []const [:0]const u8) ?[]const u8 {
        return s.ask(a, paths) catch null;
    }

    fn ask(s: *Share, a: std.mem.Allocator, paths: []const [:0]const u8) ![]const u8 {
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

        var serial: u32 = 0;
        var w = c.beginCall(documents, object, interface, "StartTransfer", "a{sv}", &serial);
        const o = w.beginArray(8);
        w.entry("writable", "b", for (paths) |p| {
            if (linux.errno(linux.faccessat(linux.AT.FDCWD, p, linux.W_OK, 0)) != .SUCCESS) break false;
        } else true);
        // Some apps read it when it comes over them, and again when it is dropped.
        w.entry("autostop", "b", false);
        w.endArray(o);
        if (!c.send(&w)) return error.TooBig;
        const started = try answer(c, serial, until);
        var r = started.body();
        const k = try a.dupe(u8, try r.string());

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
    while (twice < 2) : (twice += 1) try std.testing.expectEqual(null, s.key(std.testing.allocator, &.{"/etc/hostname"}));
    try std.testing.expect(s.conn.fd < 0);
}

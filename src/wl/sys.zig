//! The few Linux calls the wire client needs, made directly (no libc).
//!
//! A stand-in while `zui.os` is being written: lull's `sys.zig` has the same functions, and they
//! move to `os` once it lands (see docs/concepts/protocols.md, "Where the code came from").

const std = @import("std");
const linux = std.os.linux;

/// A file descriptor.
pub const fd_t = linux.fd_t;

/// What a failed system call means to the wire client.
pub const Error = error{ NotFound, WouldBlock, Interrupted, Failed };

/// The errno of the last failed call on this thread, for logs (Zig errors carry no data).
pub threadlocal var last: linux.E = .SUCCESS;

/// The result of a raw syscall, or an error.
pub fn check(rc: usize) Error!usize {
    const e = linux.errno(rc);
    if (e == .SUCCESS) return rc;
    last = e;
    return switch (e) {
        .NOENT => error.NotFound,
        .AGAIN => error.WouldBlock,
        .INTR => error.Interrupted,
        else => error.Failed,
    };
}

/// Closes `fd`, ignoring errors (there is nothing useful to do about them).
pub fn close(fd: fd_t) void {
    _ = linux.close(fd);
}

/// Monotonic time, in nanoseconds. Only for measuring waits.
pub fn monoNs() u64 {
    var ts: linux.timespec = undefined;
    _ = linux.clock_gettime(.MONOTONIC, &ts);
    return @as(u64, @intCast(ts.sec)) * std.time.ns_per_s + @as(u64, @intCast(ts.nsec));
}

/// Waits on `fds` for up to `timeout_ns` (null: no limit). A signal counts as an ordinary wake.
pub fn poll(fds: []linux.pollfd, timeout_ns: ?u64) Error!void {
    var ts: linux.timespec = undefined;
    if (timeout_ns) |ns| ts = .{
        .sec = @intCast(@min(ns / std.time.ns_per_s, std.math.maxInt(i32))),
        .nsec = @intCast(ns % std.time.ns_per_s),
    };
    _ = check(linux.ppoll(fds.ptr, fds.len, if (timeout_ns != null) &ts else null, null)) catch |err| switch (err) {
        error.Interrupted => {},
        else => return err,
    };
}

/// Turns O_NONBLOCK on or off.
pub fn setNonblocking(fd: fd_t, on: bool) Error!void {
    const flags = try check(linux.fcntl(fd, linux.F.GETFL, 0));
    const nonblock: usize = 1 << @bitOffsetOf(linux.O, "NONBLOCK");
    const next = if (on) flags | nonblock else flags & ~nonblock;
    _ = try check(linux.fcntl(fd, linux.F.SETFL, next));
}

/// A pair of connected stream sockets, close-on-exec.
pub fn socketPair() Error![2]fd_t {
    var fds: [2]fd_t = undefined;
    _ = try check(linux.socketpair(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.CLOEXEC, 0, &fds));
    return fds;
}

/// A Unix socket address for `dir` + "/" + `name`, or for `name` alone when `dir` is null.
pub fn unixAddress(dir: ?[]const u8, name: []const u8) error{NameTooLong}!linux.sockaddr.un {
    var addr: linux.sockaddr.un = .{ .path = @splat(0) };
    const head = if (dir) |d| d.len + 1 else 0;
    // The last byte stays 0: the kernel wants a terminated path.
    if (head + name.len >= addr.path.len) return error.NameTooLong;
    if (dir) |d| {
        @memcpy(addr.path[0..d.len], d);
        addr.path[d.len] = '/';
    }
    @memcpy(addr.path[head..][0..name.len], name);
    return addr;
}

/// A shared-memory file of `size` bytes, close-on-exec.
pub fn sharedMemory(name: [*:0]const u8, size: usize) Error!fd_t {
    const fd: fd_t = @intCast(try check(linux.memfd_create(name, linux.MFD.CLOEXEC)));
    errdefer close(fd);
    _ = try check(linux.ftruncate(fd, @intCast(size)));
    return fd;
}

test "a socket address joins its folder and name, and must leave room for the NUL" {
    const addr = try unixAddress("/run/user/1000", "wayland-0");
    try std.testing.expectEqualStrings("/run/user/1000/wayland-0", std.mem.sliceTo(&addr.path, 0));
    const absolute = try unixAddress(null, "/tmp/w");
    try std.testing.expectEqualStrings("/tmp/w", std.mem.sliceTo(&absolute.path, 0));
    // 108 bytes of path: 107 characters and the NUL fit, 108 characters don't.
    const long: [108]u8 = @splat('a');
    try std.testing.expectError(error.NameTooLong, unixAddress(null, &long));
    _ = try unixAddress(null, long[0..107]);
}

/// ThreadSanitizer's view of a socket. A socket orders its two ends: what a thread did before a
/// send happens before what another does after the receive that takes it. ThreadSanitizer learns
/// that only through libc's calls, and these are raw syscalls, so under it a send `released` and a
/// receive `acquired` say so, keyed by `key`. Only tests ever put both ends of a socket in one
/// process (the fake compositor's thread and the test's); without this, `zig build test
/// -Dsanitize-thread=true` gave 835 false races (2026-12-11). In other builds these are nothing.
pub const order = struct {
    extern fn __tsan_acquire(addr: *const anyopaque) void;
    extern fn __tsan_release(addr: *const anyopaque) void;

    /// Before a send.
    pub inline fn released(key: *const anyopaque) void {
        if (@import("builtin").sanitize_thread) __tsan_release(key);
    }

    /// After a receive that got something.
    pub inline fn acquired(key: *const anyopaque) void {
        if (@import("builtin").sanitize_thread) __tsan_acquire(key);
    }
};

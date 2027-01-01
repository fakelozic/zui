//! The few Linux calls the wire client needs, made directly (no libc).
//!
//! The calls that can fail stay here rather than in `os.sys`: their `Error` is part of `wl.Error`
//! (and so of `input.Error`) and has no `AlreadyExists`, and their errno goes into this file's
//! `last`, so a Wayland failure never overwrites `os.sys.last`. The rest are `os.sys`'s own.

const std = @import("std");
const os = @import("os");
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

/// Closes `fd`, ignoring errors (`os.sys.close`).
pub const close = os.sys.close;

/// Monotonic time, in nanoseconds (`os.sys.monoNs`). Only for measuring waits.
pub const monoNs = os.sys.monoNs;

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

/// A Unix socket address for `dir` + "/" + `name`, or for `name` alone when `dir` is null
/// (`os.sys.unixAddressIn`).
pub const unixAddress = os.sys.unixAddressIn;

/// A shared-memory file of `size` bytes, close-on-exec.
pub fn sharedMemory(name: [*:0]const u8, size: usize) Error!fd_t {
    const fd: fd_t = @intCast(try check(linux.memfd_create(name, linux.MFD.CLOEXEC | os.sys.memfd_noexec_seal)));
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

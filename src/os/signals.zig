//! Stop signals as a readable descriptor (signalfd), so they wake `poll` like any other input.
//! signalfd needs no handler at all. From lull (tape's copy is the same).
//!
//! Call `block` first thing in `main`, before any thread starts, so every thread inherits the
//! block and no thread can be killed by a signal meant for the main loop.

const std = @import("std");
const sys = @import("sys.zig");
const linux = std.os.linux;

/// The signals `block` turns into a descriptor: the ways a person or a session asks a program
/// to stop.
pub const watched = [_]linux.SIG{ .TERM, .INT, .HUP };

fn set() linux.sigset_t {
    var s = linux.sigemptyset();
    for (watched) |sig| linux.sigaddset(&s, sig);
    return s;
}

/// Blocks the `watched` signals and returns a descriptor that becomes readable when one arrives.
pub fn block() sys.Error!sys.fd_t {
    const s = set();
    var old: linux.sigset_t = undefined;
    _ = try sys.check(linux.sigprocmask(linux.SIG.BLOCK, &s, &old));
    // Without the descriptor, blocked signals could never be read: put the old mask back.
    const fd = sys.check(linux.signalfd(-1, &s, linux.SFD.NONBLOCK | linux.SFD.CLOEXEC)) catch |err| {
        _ = linux.sigprocmask(linux.SIG.SETMASK, &old, null);
        return err;
    };
    return @intCast(fd);
}

/// The signal that came, if one did. Takes it, so it isn't seen twice.
pub fn take(fd: sys.fd_t) ?u32 {
    var info: linux.signalfd_siginfo = undefined;
    const got = sys.read(fd, std.mem.asBytes(&info)) catch return null;
    if (got != @sizeOf(linux.signalfd_siginfo)) return null;
    return info.signo;
}

/// In a forked child, before `execve`: SIGPIPE behaves normally again and no signal is blocked.
/// (Handlers reset themselves at exec; an ignored signal and the blocked mask don't.)
pub fn unblockForChild() void {
    const default: linux.Sigaction = .{ .handler = .{ .handler = linux.SIG.DFL }, .mask = linux.sigemptyset(), .flags = 0 };
    _ = linux.sigaction(.PIPE, &default, null);
    const none = linux.sigemptyset();
    _ = linux.sigprocmask(linux.SIG.SETMASK, &none, null);
}

/// A peer that hangs up mid-write must not kill the process: the write fails with EPIPE instead.
/// Rust and Go runtimes do the same before `main`.
pub fn ignorePipe() void {
    const ignore: linux.Sigaction = .{ .handler = .{ .handler = linux.SIG.IGN }, .mask = linux.sigemptyset(), .flags = 0 };
    _ = linux.sigaction(.PIPE, &ignore, null);
}

/// Puts SIGCHLD back to its default. A parent can hand a program SIGCHLD set to "ignore", which
/// survives `execve`; the kernel then reaps children itself and every wait fails with ECHILD.
/// Call it before the first `spawn` (lesson from rite, 2026-12-06).
pub fn defaultChildSignal() void {
    const default: linux.Sigaction = .{ .handler = .{ .handler = linux.SIG.DFL }, .mask = linux.sigemptyset(), .flags = 0 };
    _ = linux.sigaction(.CHLD, &default, null);
}

test "a blocked stop signal is read from the descriptor, once" {
    // Block in this thread only for the test, then restore the old mask.
    var old: linux.sigset_t = undefined;
    _ = linux.sigprocmask(linux.SIG.BLOCK, null, &old);
    defer _ = linux.sigprocmask(linux.SIG.SETMASK, &old, null);
    const fd = try block();
    defer sys.close(fd);
    try std.testing.expectEqual(@as(?u32, null), take(fd));
    // To this thread alone, so no other thread of the test runner can take it.
    _ = linux.tkill(linux.gettid(), .HUP);
    try std.testing.expectEqual(@as(?u32, @backingInt(linux.SIG.HUP)), take(fd));
    try std.testing.expectEqual(@as(?u32, null), take(fd));
}

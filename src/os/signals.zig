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

/// A thread that no signal is ever given to, for work nobody outside knows of: what asks the app to end goes to its main thread,
/// also when `block` is only called later. Its own faults still end the app as they should.
pub fn thread(config: std.Thread.SpawnConfig, comptime work: anytype, args: anytype) std.Thread.SpawnError!std.Thread {
    // It begins with what is blocked here, so there is no moment without.
    var old: linux.sigset_t = undefined;
    const all = deaf();
    _ = linux.sigprocmask(linux.SIG.BLOCK, &all, &old);
    defer _ = linux.sigprocmask(linux.SIG.SETMASK, &old, null);
    return std.Thread.spawn(config, work, args);
}

/// All but what a thread does to itself. Those above 31 are the C library's and the app's own.
fn deaf() linux.sigset_t {
    var s = linux.sigemptyset();
    for (1..32) |n| {
        const sig: linux.SIG = @fromBackingInt(@intCast(n));
        switch (sig) {
            .SEGV, .BUS, .FPE, .ILL, .TRAP, .ABRT, .SYS => {},
            else => linux.sigaddset(&s, sig),
        }
    }
    return s;
}

/// A peer that hangs up mid-write must not kill the process: the write fails with EPIPE instead.
/// Rust and Go runtimes do the same before `main`.
pub fn ignorePipe() void {
    const ignore: linux.Sigaction = .{ .handler = .{ .handler = linux.SIG.IGN }, .mask = linux.sigemptyset(), .flags = 0 };
    _ = linux.sigaction(.PIPE, &ignore, null);
}

test "a thread of zui's own takes no signal, and the one that started it still does" {
    const T = struct {
        fn run(got: *linux.sigset_t) void {
            _ = linux.sigprocmask(linux.SIG.BLOCK, null, got);
        }
    };
    var before: linux.sigset_t = undefined;
    _ = linux.sigprocmask(linux.SIG.BLOCK, null, &before);
    var inside: linux.sigset_t = undefined;
    (try thread(.{}, T.run, .{&inside})).join();
    for (watched) |sig| try std.testing.expect(linux.sigismember(&inside, sig));
    try std.testing.expect(!linux.sigismember(&inside, .SEGV));
    var after: linux.sigset_t = undefined;
    _ = linux.sigprocmask(linux.SIG.BLOCK, null, &after);
    for (1..32) |n| {
        const sig: linux.SIG = @fromBackingInt(@intCast(n));
        try std.testing.expectEqual(linux.sigismember(&before, sig), linux.sigismember(&after, sig));
    }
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

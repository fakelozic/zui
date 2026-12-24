//! A check that `os.confine.lock` holds: what the process had open still works, and it can open, reach and start
//! nothing. Its own program, because a lock can't be taken off again. Run by `zig build test-os`.
//!
//! Exit 0: a pass, or a kernel without these locks. Other codes name the first case that failed.

const std = @import("std");
const os = @import("os");
const linux = std.os.linux;

var second_thread_opened: bool = true;
var go: std.atomic.Value(u32) = .init(0);

/// A thread that was there before the lock has to be locked in too.
fn earlier() void {
    while (go.load(.acquire) == 0) std.atomic.spinLoopHint();
    second_thread_opened = opens();
    go.store(2, .release);
}

fn opens() bool {
    // `openat`, which the filter lets through below: `linux.open` is another call on some machines.
    const rc = linux.openat(linux.AT.FDCWD, "/etc/passwd", .{ .ACCMODE = .RDONLY }, 0);
    if (linux.errno(rc) != .SUCCESS) return false;
    _ = linux.close(@intCast(rc));
    return true;
}

fn refused(rc: usize) bool {
    return switch (linux.errno(rc)) {
        .PERM, .ACCES => true,
        else => false,
    };
}

/// Locks itself in, then tries what an attacker would.
pub fn main() u8 {
    if (!opens()) return 10;
    const had = linux.open("/etc/passwd", .{ .ACCMODE = .RDONLY }, 0);
    if (linux.errno(had) != .SUCCESS) return 11;
    const thread = std.Thread.spawn(.{ .stack_size = 1 << 20 }, earlier, .{}) catch return 12;
    thread.detach();
    const parent = linux.getppid();

    const held = os.confine.lock(.{ .calls = &.{ .read, .close, .mmap, .munmap, .mprotect, .futex, .openat, .socket, .connect, .kill, .exit, .exit_group, .getpid, .sched_yield }, .files = &.{ "/dev/null", "/dev/no such thing" } });
    // An old kernel, or a build in a sandbox that has no locks to give.
    if (!held.calls) return 0;

    // `openat` and `socket` are named on purpose, so that Landlock has to refuse them by itself.
    if (held.files and opens()) return 20;
    // But for the one that was left out.
    const spared = linux.openat(linux.AT.FDCWD, "/dev/null", .{ .ACCMODE = .RDWR }, 0);
    if (linux.errno(spared) != .SUCCESS) return 19;
    if (held.files) {
        const s = linux.socket(linux.AF.INET, linux.SOCK.STREAM, 0);
        if (linux.errno(s) == .SUCCESS) {
            const to: linux.sockaddr.in = .{ .port = std.mem.nativeToBig(u16, 9), .addr = std.mem.nativeToBig(u32, 0x7f000001) };
            if (!refused(linux.connect(@intCast(s), @ptrCast(&to), @sizeOf(linux.sockaddr.in)))) return 21;
        }
        go.store(1, .release);
        while (go.load(.acquire) != 2) std.atomic.spinLoopHint();
        if (second_thread_opened) return 22;
    }
    if (!refused(linux.kill(parent, @fromBackingInt(0)))) return 23;
    if (!refused(linux.fork())) return 24;
    const argv = [_:null]?[*:0]const u8{"true"};
    if (!refused(linux.execve("/bin/true", &argv, &[_:null]?[*:0]const u8{}))) return 25;
    if (!refused(linux.memfd_create("x", 0))) return 26;
    if (!refused(linux.mmap(null, 4096, .{ .READ = true, .EXEC = true }, .{ .TYPE = .PRIVATE, .ANONYMOUS = true }, -1, 0))) return 27;
    const page = linux.mmap(null, 4096, .{ .READ = true, .WRITE = true }, .{ .TYPE = .PRIVATE, .ANONYMOUS = true }, -1, 0);
    if (linux.errno(page) != .SUCCESS) return 28;
    if (!refused(linux.mprotect(@ptrFromInt(page), 4096, .{ .READ = true, .EXEC = true }))) return 29;
    // What was open still works.
    var byte: [1]u8 = undefined;
    if (linux.read(@intCast(had), &byte, 1) != 1) return 30;
    return 0;
}

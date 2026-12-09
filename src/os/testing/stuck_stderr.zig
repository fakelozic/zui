//! A check that logging never blocks when stderr is stuck (zui review, 2026-12-09): with
//! `echo = .on_failure`, a log file that opened fine, and stderr a full pipe nobody reads, filling
//! the day's file makes the logger say "log.full". It used to write that to stderr directly while
//! holding its lock, so the logging thread hung. Its own program, because it replaces fd 2 and starts
//! the process-wide logger. Run by `zig build test-os` with an empty folder as its argument.
//!
//! Exit 0: logging returned. Exit 3: still stuck after 3 s. Other codes: the setup failed.

const std = @import("std");
const os = @import("os");
const linux = std.os.linux;

fn watchdog() void {
    os.sys.sleepNs(3 * std.time.ns_per_s);
    linux.exit_group(3);
}

/// Makes stderr a full pipe, fills today's log past its limit, and exits 0 if that returned.
pub fn main(init: std.process.Init.Minimal) u8 {
    var args = init.args.iterate();
    _ = args.next();
    const folder = args.next() orelse return 10;

    var pipe: [2]i32 = undefined;
    if (linux.errno(linux.pipe2(&pipe, .{ .NONBLOCK = true })) != .SUCCESS) return 11;
    var junk: [4096]u8 = @splat('x');
    while (linux.errno(linux.write(pipe[1], &junk, junk.len)) == .SUCCESS) {}
    os.sys.setNonblocking(pipe[1], false) catch return 12;
    if (linux.errno(linux.dup2(pipe[1], 2)) != .SUCCESS) return 13;

    os.log.start(.{ .app = "zuicheck", .run = "r", .folder = folder, .echo = .on_failure });
    const thread = std.Thread.spawn(.{ .stack_size = 512 * 1024 }, watchdog, .{}) catch return 14;
    thread.detach();

    // Distinct names, so the rate limit doesn't drop them: past the day's 1.5 MB for ordinary lines.
    var detail: [8000]u8 = @splat('d');
    for (0..400) |i| {
        var name: [32]u8 = undefined;
        os.log.note(std.fmt.bufPrint(&name, "fill.{d}", .{i % 90}) catch unreachable, &detail);
    }
    return 0;
}

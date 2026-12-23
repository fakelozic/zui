//! A check that logging outlives stderr's reader (zui review 2026-12-23, OSWL-01 and OSWL-04): with stderr
//! a pipe nobody holds the other end of, a line there raises SIGPIPE, whose default ends the app. Then
//! that the log's folder is made again when it goes, and that a warning the file can't take is
//! said on stderr though `echo` is `.on_failure`. Its own program, because it replaces fd 2 and
//! starts the process-wide logger. Run by `zig build test-os` with an empty folder as its argument.
//!
//! Exit 0: a pass. A signal: SIGPIPE got through. Other codes: see below.

const std = @import("std");
const os = @import("os");
const linux = std.os.linux;

/// Logs to a stderr nobody reads, then to a folder that goes, then to a folder that can't come back.
pub fn main(init: std.process.Init.Minimal) u8 {
    var args = init.args.iterate();
    _ = args.next();
    const parent = args.next() orelse return 10;
    var folder_buf: [4096]u8 = undefined;
    const folder = std.fmt.bufPrintSentinel(&folder_buf, "{s}/logs", .{parent}, 0) catch return 10;
    // Zig's own start code ignores SIGPIPE; an app that starts from C, or resets it, has the default.
    const default: linux.Sigaction = .{ .handler = .{ .handler = linux.SIG.DFL }, .mask = linux.sigemptyset(), .flags = 0 };
    _ = linux.sigaction(.PIPE, &default, null);

    var pipe: [2]i32 = undefined;
    if (linux.errno(linux.pipe2(&pipe, .{})) != .SUCCESS) return 11;
    if (linux.errno(linux.dup2(pipe[1], 2)) != .SUCCESS) return 11;
    os.sys.close(pipe[0]);
    os.sys.close(pipe[1]);
    os.log.setApp("zuicheck");
    // Before `start`: written by this thread.
    os.log.event("gone.direct", "");
    os.log.start(.{ .app = "zuicheck", .run = "r", .folder = folder, .echo = .on_failure });

    // The folder goes, and a file lies where it was: it can't be made again.
    os.private_file.testing_dir.removeTree(folder) catch return 12;
    os.log.note("gone.folder", "");
    if (os.sys.stat(folder.ptr, true)) |_| {} else |_| return 13;
    os.private_file.testing_dir.removeTree(folder) catch return 14;
    os.private_file.replace(folder, "in the way") catch return 15;
    if (linux.errno(linux.pipe2(&pipe, .{ .NONBLOCK = true })) != .SUCCESS) return 16;
    // A line to the stderr nobody reads, from the logger's thread this time.
    os.log.warn("gone.unread", "");
    os.log.flush();
    if (linux.errno(linux.dup2(pipe[1], 2)) != .SUCCESS) return 16;
    os.log.note("gone.detail", "");
    os.log.warn("gone.warning", "said here");
    os.log.flush();
    var buf: [1024]u8 = undefined;
    const n = os.sys.read(pipe[0], &buf) catch return 17;
    return if (std.mem.eql(u8, buf[0..n], "zuicheck: gone.warning said here\n")) 0 else 18;
}

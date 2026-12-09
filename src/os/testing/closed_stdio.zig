//! A check that `os.spawn` works when the parent started with fds 0, 1 and 2 closed (zui review,
//! 2026-12-09). It runs as its own program, from `zig build test-os`, because a Zig test can't close
//! 0–2 in its own process: the test runner talks to `zig build` over stdin and stdout.
//!
//! Exit 0 means every case passed; any other status names the first case that failed.

const std = @import("std");
const os = @import("os");
const linux = std.os.linux;

/// Closes 0–2, then checks that a missing program is reported as not started, and that a child's
/// stdout can be a pipe end that landed on fd 0–2.
pub fn main(init: std.process.Init.Minimal) u8 {
    for ([_]i32{ 0, 1, 2 }) |fd| _ = linux.close(fd);
    const environ = os.Environ.of(init.environ);

    // 1. The exec-error pipe could take 0–2. The child must still report the failed exec.
    const missing = "/nonexistent/zui-closed-stdio-check";
    const argv = [_][*:0]const u8{missing};
    if (os.spawn.spawn(missing, &argv, .{ .environ = environ })) |pid| {
        _ = os.spawn.wait(pid) catch {};
        return 11;
    } else |err| if (err != error.NotStarted) return 12;

    // 2. With 0–2 closed, a new pipe lands on 0 and 1. Its write end becomes the child's stdout.
    var pipe: [2]i32 = undefined;
    if (linux.errno(linux.pipe2(&pipe, .{ .CLOEXEC = true })) != .SUCCESS) return 21;
    if (pipe[0] > 2 or pipe[1] > 2) return 22; // the case this check is for didn't happen
    const sh = [_][*:0]const u8{ "/bin/sh", "-c", "echo hi" };
    const pid = os.spawn.spawn("/bin/sh", &sh, .{ .environ = environ, .stdout = pipe[1] }) catch return 23;
    _ = linux.close(pipe[1]);
    var buf: [16]u8 = undefined;
    var len: usize = 0;
    while (len < buf.len) {
        const rc = linux.read(pipe[0], buf[len..].ptr, buf.len - len);
        if (linux.errno(rc) == .INTR) continue;
        if (linux.errno(rc) != .SUCCESS) return 24;
        if (rc == 0) break;
        len += rc;
    }
    const exit = os.spawn.wait(pid) catch return 25;
    if (!exit.success()) return 26;
    if (!std.mem.eql(u8, buf[0..len], "hi\n")) return 27;
    return 0;
}

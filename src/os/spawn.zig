//! Starting other programs with fork and exec, and collecting them afterwards.
//! From lull (which took it from tomat), with tape's additions: the child's stdout, several
//! variables set, 64 arguments, `signalGroup`, and `runnable` asking the kernel (`faccessat`).
//! After fork the child makes only system calls, so no other thread's lock can trip it.
//! The child keeps fds 0–2 and the ones in `Options.keep`; every other descriptor is closed when it
//! starts, close-on-exec or not, as GLib's `g_spawn` and CPython's `subprocess` do by default.
//! Nothing is allocated: arguments and the environment are built in fixed buffers on the stack.

const std = @import("std");
const sys = @import("sys.zig");
const signals = @import("signals.zig");
const linux = std.os.linux;

/// A process id.
pub const pid_t = linux.pid_t;

/// How to start the child.
pub const Options = struct {
    /// The child's environment, before `remove` and `set`. Usually the app's own (see `sys.Environ`).
    environ: sys.Environ,
    /// Given to the child as its stdin; null means /dev/null.
    stdin: ?sys.fd_t = null,
    /// Given to the child as its stdout; null means /dev/null.
    stdout: ?sys.fd_t = null,
    /// Given to the child as its stderr; null means /dev/null.
    stderr: ?sys.fd_t = null,
    /// Environment variables taken away.
    remove: []const []const u8 = &.{},
    /// Variables set, after the removals.
    set: []const Var = &.{},
    /// Its own process group, so a Ctrl-C meant for us doesn't reach it.
    own_group: bool = false,
    /// Its own session (setsid).
    own_session: bool = false,
    /// Descriptors the child keeps, at the same numbers (a socket for a helper process, say).
    /// Each must be above 2: give 0–2 as `stdin`, `stdout` and `stderr`. Every other descriptor
    /// above 2 is closed when the child starts, even one opened without close-on-exec.
    keep: []const sys.fd_t = &.{},
};

/// One environment variable to set in the child.
pub const Var = struct { name: []const u8, value: []const u8 };

/// `TooBig`: more than 64 arguments, 512 variables or 4 KiB of set variables.
/// `NotStarted`: `execve` failed, or a descriptor in `keep` isn't open; `sys.last` says why.
/// `KeptStdio`: a descriptor in `keep` is 0, 1 or 2.
pub const Error = sys.Error || error{ TooBig, NotStarted, KeptStdio };

/// Starts `path` with `argv` (argv[0] included). Fails if the program could not be executed.
pub fn spawn(path: [*:0]const u8, argv: []const [*:0]const u8, options: Options) Error!pid_t {
    // Everything the child needs is built before fork: after it, only system calls.
    var args: [64:null]?[*:0]const u8 = @splat(null);
    if (argv.len > args.len) return error.TooBig;
    for (argv, 0..) |arg, i| args[i] = arg;
    for (options.keep) |fd| if (fd <= 2) return error.KeptStdio;
    // Each kept descriptor must be open now, before /dev/null and the error pipe below are made:
    // a closed number could be handed to one of them, and the child would then keep the pipe's
    // write end open across exec, so the parent would wait for the child to exit and take that
    // for a start (zui review 2026-12-09).
    for (options.keep) |fd| {
        const rc = linux.fcntl(fd, linux.F.GETFD, 0);
        if (linux.errno(rc) != .SUCCESS) {
            sys.last = linux.errno(rc);
            return error.NotStarted;
        }
    }

    var env: [512:null]?[*:0]const u8 = @splat(null);
    var count: usize = 0;
    var extra: [4096]u8 = undefined;
    var extra_len: usize = 0;
    for (options.environ.block) |maybe| {
        const entry = maybe orelse continue;
        const text = std.mem.span(entry);
        const name = text[0 .. std.mem.findScalar(u8, text, '=') orelse text.len];
        // A Wayland socket handed to us is ours alone: a child must open its own connection.
        var drop = std.mem.eql(u8, name, "WAYLAND_SOCKET");
        for (options.remove) |gone| if (std.mem.eql(u8, name, gone)) {
            drop = true;
        };
        for (options.set) |s| if (std.mem.eql(u8, name, s.name)) {
            drop = true;
        };
        if (drop) continue;
        if (count == env.len) return error.TooBig;
        env[count] = entry;
        count += 1;
    }
    for (options.set) |s| {
        if (count == env.len) return error.TooBig;
        const text = std.mem.printSentinel(extra[extra_len..], "{s}={s}", .{ s.name, s.value }, 0) catch return error.TooBig;
        env[count] = text.ptr;
        count += 1;
        extra_len += text.len + 1;
    }

    const devnull = try sys.open("/dev/null", .{ .ACCMODE = .RDWR }, 0);
    defer sys.close(devnull);
    // A pipe that closes on exec: if exec fails, the child writes its errno into it.
    var report: [2]sys.fd_t = undefined;
    _ = try sys.check(linux.pipe2(&report, .{ .CLOEXEC = true }));
    // With the parent's 0–2 closed, `pipe2` can hand out 0, 1 or 2 here, and the child's dup2
    // onto 0–2 would then close its own end: a failed exec would look like a start (zui review
    // 2026-12-09). So both ends move above 2 first.
    for (&report, 0..) |*end, i| end.* = aboveStdio(end.*) catch |err| {
        // `aboveStdio` already closed report[i]; the others are still open.
        for (report, 0..) |fd, j| if (j != i) sys.close(fd);
        return err;
    };
    defer sys.close(report[0]);

    var child: Child = .{
        .path = path,
        .args = &args,
        .env = &env,
        .options = &options,
        .sources = .{ options.stdin orelse devnull, options.stdout orelse devnull, options.stderr orelse devnull },
        .report = report[1],
    };
    const forked = sys.check(child.start()) catch |err| {
        sys.close(report[1]);
        return err;
    };
    sys.close(report[1]);
    const pid: pid_t = @intCast(forked);
    // Waits for the exec itself, as posix_spawn does: the child makes only system calls before it,
    // so this lasts as long as execve of a program that is already running here.
    var errno: u32 = 0;
    const got = while (true) break sys.read(report[0], std.mem.asBytes(&errno)) catch |err| switch (err) {
        error.Interrupted => continue,
        else => 0,
    };
    if (got != 0) {
        // Collected here, so a failed start leaves no zombie (`wait` retries an interrupted wait).
        _ = wait(pid) catch {};
        sys.last = @fromBackingInt(@intCast(errno));
        return error.NotStarted;
    }
    return pid;
}

/// What the child needs until exec, on the parent's stack.
const Child = struct {
    path: [*:0]const u8,
    args: [*:null]const ?[*:0]const u8,
    env: [*:null]const ?[*:0]const u8,
    options: *const Options,
    sources: [3]sys.fd_t,
    report: sys.fd_t,

    /// Starts it as posix_spawn does: it works in the parent's memory, on a stack of its own, and the calling
    /// thread waits until exec. `fork` copies the page tables instead, and leaves every page the parent holds
    /// write-protected: in an app of 100 MB that is 2 ms for the start, and 12 ms more spread over the next
    /// writes to its own memory (measured 2026-12-30).
    fn start(c: *const Child) usize {
        const size = 64 << 10;
        const page = std.heap.pageSize();
        const mapped = linux.mmap(null, size + page, .{ .READ = true, .WRITE = true }, .{ .TYPE = .PRIVATE, .ANONYMOUS = true }, -1, 0);
        if (linux.errno(mapped) != .SUCCESS) return mapped;
        defer _ = linux.munmap(@ptrFromInt(mapped), size + page);
        // Past its end it stops, instead of writing into what lies below.
        _ = linux.mprotect(@ptrFromInt(mapped), page, .{});
        // No handler of the app's may run in the child, whose memory is the app's: none can come until `run` has
        // taken them away.
        const all: linux.sigset_t = linux.sigfillset();
        var old: linux.sigset_t = undefined;
        _ = linux.sigprocmask(linux.SIG.SETMASK, &all, &old);
        defer _ = linux.sigprocmask(linux.SIG.SETMASK, &old, null);
        return linux.clone(enter, mapped + page + size, linux.CLONE.VM | linux.CLONE.VFORK | @backingInt(linux.SIG.CHLD), @intFromPtr(c), null, 0, null);
    }

    fn enter(arg: usize) callconv(.c) u8 {
        @as(*const Child, @ptrFromInt(arg)).run();
    }

    fn run(c: *const Child) noreturn {
        const options = c.options;
        for (1..linux.NSIG) |n| {
            const sig: linux.SIG = @fromBackingInt(@intCast(n));
            // Nobody can have one for these two.
            if (sig == .KILL or sig == .STOP) continue;
            var action: linux.Sigaction = undefined;
            if (linux.errno(linux.sigaction(sig, null, &action)) != .SUCCESS) continue;
            const at = action.handler.handler;
            if (at == linux.SIG.DFL or at == linux.SIG.IGN) continue;
            const default: linux.Sigaction = .{ .handler = .{ .handler = linux.SIG.DFL }, .mask = linux.sigemptyset(), .flags = 0 };
            _ = linux.sigaction(sig, &default, null);
        }
        // Group or session first, so a Ctrl-C can't reach it in between, then the signals.
        if (options.own_session) _ = linux.setsid() else if (options.own_group) {
            const rc = linux.setpgid(0, 0);
            if (linux.errno(rc) != .SUCCESS) childFailed(c.report, rc);
        }
        signals.unblockForChild();
        // Every source is copied above 2 first (close-on-exec), then onto 0, 1, 2. Done straight,
        // a source that is itself 0, 1 or 2 (the parent started with those closed, so `pipe2`
        // handed them out) could be overwritten by an earlier dup2, and dup2 onto itself would
        // keep close-on-exec. Lesson from rite, 2026-12-06.
        var copies: [3]sys.fd_t = undefined;
        for (c.sources, &copies) |from, *copy| {
            const rc = linux.fcntl(from, linux.F.DUPFD_CLOEXEC, 3);
            if (linux.errno(rc) != .SUCCESS) childFailed(c.report, rc);
            copy.* = @intCast(rc);
        }
        for (copies, 0..) |copy, target| {
            const rc = linux.dup2(copy, @intCast(target));
            if (linux.errno(rc) != .SUCCESS) childFailed(c.report, rc);
        }
        // Everything above 2 closes at exec, then `keep` is let through. Marked, not closed, so
        // `report` still works if exec fails (Qt's way; zui decision 2026-12-09).
        if (!closeRangeOnExec()) eachOnExec();
        for (options.keep) |fd| {
            const rc = linux.fcntl(fd, linux.F.SETFD, 0);
            if (linux.errno(rc) != .SUCCESS) childFailed(c.report, rc);
        }
        // After the fallback above, which goes up to the limit. Not worth a failed start.
        if (usual) |*limit| _ = linux.setrlimit(.NOFILE, limit);
        childFailed(c.report, linux.execve(c.path, c.args, c.env));
    }
};

/// What a program started by us gets back: how many files this one could have open before `openMore`.
var usual: ?linux.rlimit = null;

/// Lets this program have as many files open as the system allows, mostly half a million instead of 1024. For one that
/// serves many others, such as a compositor; most apps don't need it. Programs started with `spawn` get the usual number
/// back: some still use `select`, which breaks above 1024. Call it once, at the start, before there are threads.
pub fn openMore() void {
    var limit: linux.rlimit = undefined;
    if (linux.errno(linux.getrlimit(.NOFILE, &limit)) != .SUCCESS or limit.cur >= limit.max) return;
    const more: linux.rlimit = .{ .cur = limit.max, .max = limit.max };
    if (linux.errno(linux.setrlimit(.NOFILE, &more)) == .SUCCESS and usual == null) usual = limit;
}

/// `fd` itself if it is above 2; otherwise a close-on-exec copy above 2, with `fd` closed.
fn aboveStdio(fd: sys.fd_t) sys.Error!sys.fd_t {
    if (fd > 2) return fd;
    const copy = sys.check(linux.fcntl(fd, linux.F.DUPFD_CLOEXEC, 3)) catch |err| {
        sys.close(fd);
        return err;
    };
    sys.close(fd);
    return @intCast(copy);
}

/// Marks every descriptor above 2 close-on-exec in one call (`close_range` with
/// `CLOSE_RANGE_CLOEXEC`). False where a seccomp sandbox refuses it (Linux always
/// has it, but a sandbox can still say no).
fn closeRangeOnExec() bool {
    const rc = linux.close_range(3, std.math.maxInt(sys.fd_t), .{ .UNSHARE = false, .CLOEXEC = true });
    return linux.errno(rc) == .SUCCESS;
}

/// The fallback: marks descriptors 3 up to the soft `RLIMIT_NOFILE` close-on-exec one at a time,
/// as Qt does. It stops at 65536, so a descriptor above that would still reach the child (only
/// where a sandbox refuses `close_range` and that many descriptors are allowed).
fn eachOnExec() void {
    var limit: linux.rlimit = .{ .cur = 1024, .max = 1024 };
    _ = linux.getrlimit(.NOFILE, &limit);
    const end: usize = @intCast(@min(limit.cur, 65536));
    var fd: usize = 3;
    while (fd < end) : (fd += 1) _ = linux.fcntl(@intCast(fd), linux.F.SETFD, linux.FD_CLOEXEC);
}

/// In the child: tells the parent why it couldn't start, and leaves.
fn childFailed(report: sys.fd_t, rc: usize) noreturn {
    const errno: u32 = @backingInt(linux.errno(rc));
    _ = linux.write(report, std.mem.asBytes(&errno), 4);
    linux.exit_group(127);
}

/// How a child ended.
pub const Exit = union(enum) {
    /// It exited with this status.
    code: u8,
    /// A signal ended it.
    signal: u32,

    /// Exit status 0.
    pub fn success(self: Exit) bool {
        return self == .code and self.code == 0;
    }

    /// As Rust prints an `ExitStatus`: `exit status: 1` or `signal: 11 (SIGSEGV)`.
    pub fn format(self: Exit, w: *std.Io.Writer) std.Io.Writer.Error!void {
        switch (self) {
            .code => |c| try w.print("exit status: {d}", .{c}),
            .signal => |s| {
                const name = std.enums.tagName(linux.SIG, @fromBackingInt(@intCast(s))) orelse "?";
                try w.print("signal: {d} (SIG{s})", .{ s, name });
            },
        }
    }
};

/// Whether `pid` has exited, without waiting. null while it runs; error.Failed if it isn't ours.
pub fn tryWait(pid: pid_t) sys.Error!?Exit {
    var status: i32 = 0;
    const rc = try sys.check(linux.waitpid(pid, &status, linux.W.NOHANG));
    if (rc == 0) return null;
    return exitOf(@bitCast(status));
}

/// Waits for `pid` to exit.
pub fn wait(pid: pid_t) sys.Error!Exit {
    var status: i32 = 0;
    while (true) {
        _ = sys.check(linux.waitpid(pid, &status, 0)) catch |err| switch (err) {
            error.Interrupted => continue,
            else => return err,
        };
        return exitOf(@bitCast(status));
    }
}

fn exitOf(status: u32) Exit {
    if (linux.W.IFEXITED(status)) return .{ .code = linux.W.EXITSTATUS(status) };
    return .{ .signal = @backingInt(linux.W.TERMSIG(status)) };
}

/// Sends SIGKILL to `pid`.
pub fn kill(pid: pid_t) void {
    _ = linux.kill(pid, .KILL);
}

/// Sends `sig` to every process in the group that `pid` leads (one started with `own_group`).
pub fn signalGroup(pid: pid_t, sig: linux.SIG) void {
    _ = linux.kill(-pid, sig);
}

/// Whether `path` is a file we may run (an x bit for someone else isn't enough).
pub fn runnable(path: [*:0]const u8) bool {
    const s = sys.stat(path, true) catch return false;
    if (s.kind != .file) return false;
    return linux.errno(linux.faccessat(linux.AT.FDCWD, path, linux.X_OK, 0)) == .SUCCESS;
}

/// Finds `name` in `env`'s `$PATH`, as a shell would, but only in folders with a whole path: `.` is wherever the app was started, and a
/// program lying there by chance, or on purpose, isn't meant.
pub fn onPath(env: sys.Environ, name: []const u8) ?sys.Path {
    const path = env.get("PATH") orelse return null;
    var dirs = std.mem.splitScalar(u8, path, ':');
    while (dirs.next()) |dir| {
        if (dir.len == 0 or dir[0] != '/') continue;
        const candidate = sys.Path.join(&.{ dir, name }) catch continue;
        if (runnable(candidate.z())) return candidate;
    }
    return null;
}

/// A descriptor that becomes readable when `pid` exits, for `poll`: no sleep loop. Still `wait`
/// for it afterwards, to reap it. An unreaped child's pid can't be reused, so there is no race.
/// Fails where a seccomp filter refuses `pidfd_open`; then poll with a timeout instead (`poll`
/// skips an fd of -1). Android's app filter at API 29 traps the call instead of failing, so the
/// Android side doesn't use this (docs/archive/research-2026-12-09-android.md).
pub fn exitFd(pid: pid_t) sys.Error!sys.fd_t {
    return @intCast(try sys.check(linux.pidfd_open(pid, 0)));
}

const test_env = struct {
    fn get() sys.Environ {
        return .of(std.testing.environ);
    }
};

/// Where the tests find a shell and the small tools. Android keeps them in /system/bin (toybox),
/// not /bin and /usr/bin; the tests run there over adb (scripts/android-tests.sh).
const bin = if (@import("builtin").target.abi.isAndroid()) struct {
    const sh = "/system/bin/sh";
    const @"true" = "/system/bin/true";
    const @"false" = "/system/bin/false";
    const env = "/system/bin/env";
} else struct {
    const sh = "/bin/sh";
    const @"true" = "/usr/bin/true";
    const @"false" = "/usr/bin/false";
    const env = "/usr/bin/env";
};

test "a child's output comes through a pipe, and a group can be signalled" {
    var fds: [2]sys.fd_t = undefined;
    _ = try sys.check(linux.pipe2(&fds, .{ .CLOEXEC = true }));
    const pid = try spawn(bin.sh, &.{ "sh", "-c", "echo out; exec sleep 30" }, .{ .environ = test_env.get(), .stdout = fds[1], .own_group = true });
    sys.close(fds[1]);
    defer sys.close(fds[0]);
    var buf: [16]u8 = undefined;
    const n = try sys.read(fds[0], &buf);
    try std.testing.expectEqualStrings("out\n", buf[0..n]);
    signalGroup(pid, .TERM);
    try std.testing.expectEqual(Exit{ .signal = 15 }, try wait(pid));
}

test "only files we may run count as runnable" {
    try std.testing.expect(runnable(bin.sh));
    try std.testing.expect(!runnable("/"));
    try std.testing.expect(!runnable("/nonexistent/program"));
    try std.testing.expect(!runnable("/etc/passwd"));
}

test "it runs a program and sees how it ended" {
    const ok = try spawn(bin.true, &.{"true"}, .{ .environ = test_env.get() });
    try std.testing.expect((try wait(ok)).success());
    const bad = try spawn(bin.false, &.{"false"}, .{ .environ = test_env.get() });
    try std.testing.expectEqual(Exit{ .code = 1 }, try wait(bad));
    try std.testing.expectError(error.NotStarted, spawn("/nonexistent/program", &.{"x"}, .{ .environ = test_env.get() }));
}

test "the child gets the environment it was given, minus removals, plus what was set" {
    const block = [_:null]?[*:0]const u8{ "KEEP=1", "DROP=2", "WAYLAND_SOCKET=5", "CHANGE=old", "PATH=/usr/bin:/bin" };
    var fds: [2]sys.fd_t = undefined;
    _ = try sys.check(linux.pipe2(&fds, .{ .CLOEXEC = true }));
    const pid = try spawn(bin.env, &.{"env"}, .{
        .environ = .{ .block = &block },
        .stdout = fds[1],
        .remove = &.{"DROP"},
        .set = &.{ .{ .name = "CHANGE", .value = "new" }, .{ .name = "ADDED", .value = "yes" } },
    });
    sys.close(fds[1]);
    defer sys.close(fds[0]);
    var buf: [256]u8 = undefined;
    var len: usize = 0;
    while (true) {
        const n = try sys.read(fds[0], buf[len..]);
        if (n == 0) break;
        len += n;
    }
    try std.testing.expect((try wait(pid)).success());
    try std.testing.expectEqualStrings("KEEP=1\nPATH=/usr/bin:/bin\nCHANGE=new\nADDED=yes\n", buf[0..len]);
}

test "stdout and stderr can be swapped onto each other's descriptor numbers" {
    // The parent's 1 and 2 are not touched: the sources are pipe ends handed to the child crossed.
    var out: [2]sys.fd_t = undefined;
    var err_pipe: [2]sys.fd_t = undefined;
    _ = try sys.check(linux.pipe2(&out, .{ .CLOEXEC = true }));
    _ = try sys.check(linux.pipe2(&err_pipe, .{ .CLOEXEC = true }));
    const pid = try spawn(bin.sh, &.{ "sh", "-c", "echo o; echo e >&2" }, .{
        .environ = test_env.get(),
        .stdout = err_pipe[1],
        .stderr = out[1],
    });
    sys.close(out[1]);
    sys.close(err_pipe[1]);
    defer sys.close(out[0]);
    defer sys.close(err_pipe[0]);
    try std.testing.expect((try wait(pid)).success());
    var buf: [16]u8 = undefined;
    try std.testing.expectEqualStrings("e\n", buf[0..try sys.read(out[0], &buf)]);
    try std.testing.expectEqualStrings("o\n", buf[0..try sys.read(err_pipe[0], &buf)]);
}

test "an exit descriptor wakes poll when the child ends, and programs are found on PATH" {
    const pid = try spawn(bin.sh, &.{ "sh", "-c", "exit 3" }, .{ .environ = test_env.get() });
    const fd = try exitFd(pid);
    defer sys.close(fd);
    var fds = [_]linux.pollfd{.{ .fd = fd, .events = linux.POLL.IN, .revents = 0 }};
    try sys.poll(&fds, 10 * std.time.ns_per_s);
    try std.testing.expect(fds[0].revents & linux.POLL.IN != 0);
    try std.testing.expectEqual(Exit{ .code = 3 }, try wait(pid));
    const sh = onPath(test_env.get(), "sh") orelse return error.TestUnexpectedResult;
    try std.testing.expect(std.mem.endsWith(u8, sh.slice(), "/sh"));
    try std.testing.expect(onPath(test_env.get(), "zui-no-such-program") == null);
    try std.testing.expect(onPath(.empty, "sh") == null);
    // The same folder, said from where we are: up past the root, and down again.
    const near = [_:null]?[*:0]const u8{"PATH=./../../../../../../../../../../../../../../../../../../usr/bin"};
    try std.testing.expect(onPath(.{ .block = &near }, "sh") == null);
}

test "the child keeps only its stdio and the descriptors in keep" {
    // A pipe without close-on-exec, as a careless library might leave one.
    var loose: [2]sys.fd_t = undefined;
    _ = try sys.check(linux.pipe2(&loose, .{}));
    defer for (loose) |fd| sys.close(fd);
    var out: [2]sys.fd_t = undefined;
    _ = try sys.check(linux.pipe2(&out, .{ .CLOEXEC = true }));
    defer sys.close(out[0]);
    // `[` is built into sh, so /proc/self is the child itself.
    var script: [160]u8 = undefined;
    const text = try std.mem.printSentinel(&script, "if [ -e /proc/self/fd/{d} ]; then echo leaked; fi; echo kept >&{d}", .{ loose[0], loose[1] }, 0);
    const pid = try spawn(bin.sh, &.{ "sh", "-c", text }, .{ .environ = test_env.get(), .stdout = out[1], .keep = &.{loose[1]} });
    sys.close(out[1]);
    try std.testing.expect((try wait(pid)).success());
    var buf: [16]u8 = undefined;
    try std.testing.expectEqualStrings("kept\n", buf[0..try sys.read(loose[0], &buf)]);
    try std.testing.expectEqual(@as(usize, 0), try sys.read(out[0], &buf));
}

test "keep refuses 0 to 2, and a kept descriptor that isn't open stops the start" {
    try std.testing.expectError(error.KeptStdio, spawn(bin.true, &.{"true"}, .{ .environ = test_env.get(), .keep = &.{1} }));
    // Nothing is open this high in a test process.
    try std.testing.expectError(error.NotStarted, spawn(bin.true, &.{"true"}, .{ .environ = test_env.get(), .keep = &.{999} }));
    try std.testing.expectEqual(linux.E.BADF, sys.last);
}

test "a kept descriptor that isn't open is refused before spawn's own descriptors can take its number" {
    // The next three free numbers, closed again: spawn's /dev/null and its error pipe would get
    // them. Kept, the pipe's write end would lose close-on-exec in the child, and the parent would
    // wait for the child to exit and call that a start (zui review 2026-12-09).
    var free: [3]sys.fd_t = undefined;
    for (&free) |*fd| fd.* = @intCast(try sys.check(linux.fcntl(0, linux.F.DUPFD_CLOEXEC, 3)));
    for (free) |fd| sys.close(fd);
    const started = spawn(bin.true, &.{"true"}, .{ .environ = test_env.get(), .keep = &free });
    if (started) |pid| _ = try wait(pid) else |_| {}
    try std.testing.expectError(error.NotStarted, started);
    try std.testing.expectEqual(linux.E.BADF, sys.last);
}

test "a program that may open more files starts others with the usual number" {
    var was: linux.rlimit = undefined;
    _ = linux.getrlimit(.NOFILE, &was);
    defer {
        _ = linux.setrlimit(.NOFILE, &was);
        usual = null;
    }
    const low: linux.rlimit = .{ .cur = @min(was.max, 777), .max = was.max };
    try std.testing.expectEqual(.SUCCESS, linux.errno(linux.setrlimit(.NOFILE, &low)));
    openMore();
    openMore();
    var now: linux.rlimit = undefined;
    _ = linux.getrlimit(.NOFILE, &now);
    try std.testing.expectEqual(was.max, now.cur);
    var pipe: [2]sys.fd_t = undefined;
    _ = try sys.check(linux.pipe2(&pipe, .{ .CLOEXEC = true }));
    defer sys.close(pipe[0]);
    const block = [_:null]?[*:0]const u8{};
    const pid = try spawn("/bin/sh", &.{ "sh", "-c", "ulimit -Sn; ulimit -Hn" }, .{ .stdout = pipe[1], .environ = .{ .block = &block } });
    sys.close(pipe[1]);
    _ = try wait(pid);
    var buf: [64]u8 = undefined;
    const got = buf[0..try sys.read(pipe[0], &buf)];
    var want: [64]u8 = undefined;
    const hard = if (was.max == linux.RLIM.INFINITY) "unlimited" else try std.mem.print(want[32..], "{d}", .{was.max});
    try std.testing.expectEqualStrings(try std.mem.print(want[0..32], "{d}\n{s}\n", .{ low.cur, hard }), got);
}

test "without close_range, the fallback marks every descriptor above 2 close-on-exec" {
    // In a child of its own: the fallback changes the whole process's descriptors.
    const forked = try sys.check(linux.fork());
    if (forked == 0) {
        const rc = linux.fcntl(0, linux.F.DUPFD, 40);
        if (linux.errno(rc) != .SUCCESS) linux.exit_group(2);
        const fd: sys.fd_t = @intCast(rc);
        if (linux.fcntl(fd, linux.F.GETFD, 0) & linux.FD_CLOEXEC != 0) linux.exit_group(3);
        eachOnExec();
        linux.exit_group(if (linux.fcntl(fd, linux.F.GETFD, 0) & linux.FD_CLOEXEC != 0) 0 else 1);
    }
    try std.testing.expectEqual(Exit{ .code = 0 }, try wait(@intCast(forked)));
}

test "the exit status prints as Rust prints it" {
    var buf: [64]u8 = undefined;
    try std.testing.expectEqualStrings("exit status: 1", try std.mem.print(&buf, "{f}", .{Exit{ .code = 1 }}));
    try std.testing.expectEqualStrings("signal: 11 (SIGSEGV)", try std.mem.print(&buf, "{f}", .{Exit{ .signal = 11 }}));
}

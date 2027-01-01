//! The logger: JSON lines in one file a day (`<folder>/<app>-2026-12-09.log`), 7 days kept,
//! 2 MB a day at most, private to the user. Several processes of one app share the files. The day
//! is the UTC day, like the timestamps: in India a new file starts at 05:30 local time.
//!
//! It never fails and never stops the app: stderr or the disk can vanish and the app must still
//! run. Lines may come from any thread. A repeated event is limited to 30 lines a minute, and the
//! last 512 KB of each day are kept for warnings, errors and the "vital" events below, so chatter
//! can't crowd out the line that explains a crash.
//!
//! Event names are short constants, `area.what` (`log.unavailable`, `window.crashed`). Three
//! prefixes are special: `process.panic` and `shutdown.*` are never limited, and those plus
//! `app.start` may use the reserved room.
//!
//! From lull and tape (the same code; tape's `fit` keeps a cut line instead of its format, and
//! tape's unit tests stay quiet). The app's name, the process name and lull's "the window's
//! stderr is itself logged" are now `Options`.

const std = @import("std");
const builtin = @import("builtin");
const linux = std.os.linux;
const sys = @import("sys.zig");
const sync = @import("sync.zig");
const signals = @import("signals.zig");
const record = @import("log/record.zig");
const Files = @import("log/files.zig").Files;
const Limit = @import("log/limit.zig").Limit;

/// When lines also go to stderr.
pub const Echo = enum {
    /// Important lines always go to stderr too (lull's sound process: the terminal and the
    /// journal read them).
    always,
    /// Only when the file can't be written (tape: the terminal shows the app's own messages).
    on_failure,
};

/// What `start` needs to know.
pub const Options = struct {
    /// The app's name: each file's name starts with it, and stderr lines read `<app>: ...`.
    /// At most 32 bytes.
    app: []const u8,
    /// Which of the app's processes writes (`window`, `cli`, `sound`). At most 32 bytes.
    process: []const u8 = "main",
    /// The launch's id, shared by all its processes (`newRun`). At most 16 bytes.
    run: []const u8,
    /// The folder for the files, usually `appFolder(env, "XDG_STATE_HOME", ".local/state", app)`
    /// plus `/logs`. Created owner-only if it isn't there.
    folder: []const u8,
    /// The home folder, written as `~` in every line so logs can be shared without the user's
    /// name. Empty for none.
    home: []const u8 = "",
    /// When lines also go to stderr.
    echo: Echo = .on_failure,
    /// stderr is itself captured into a log (lull's window child): then "today's log is full" is
    /// only said there when echoing, or it would fill the reserve.
    stderr_logged: bool = false,
};

const Log = struct {
    writer: record.Writer,
    files: ?Files,
    echo: bool,
    stderr_logged: bool,
    home: sys.Path,
    run: [16]u8,
    process: [record.prefix_limit]u8,
};

var log: ?Log = null;
/// The app's name, for file names and stderr; empty before `setApp` or `start`.
var app_buf: [record.prefix_limit]u8 = undefined;
var app_len: std.atomic.Value(usize) = .init(0);
/// Lines come from more than one thread.
var mutex: sync.Mutex = .{};
var limit: Limit = .{};
var pruned_on: i64 = -1;
var said_full = false;
var said_broken = false;
/// A panic while writing a line would log, and must not wait for itself.
threadlocal var writing = false;

/// Names the app on stderr (`name: ...`) before `start` can run: an app that must first find its
/// folders, or a command that keeps no log. Call it first thing in `main`. `start` sets its own.
pub fn setApp(name: []const u8) void {
    mutex.lock();
    defer mutex.unlock();
    setAppLocked(name);
}

fn setAppLocked(name: []const u8) void {
    const new = name[0..@min(name.len, app_buf.len)];
    // The thread that writes stderr reads it without the lock, and most often it is the same name again.
    if (std.mem.eql(u8, new, app_buf[0..app_len.load(.monotonic)])) return;
    @memcpy(app_buf[0..new.len], new);
    app_len.store(new.len, .release);
}

/// Starts logging. Call once, first thing, before other threads log. If the folder can't be
/// used, logging carries on to stderr alone. Nothing is allocated; the options are copied.
pub fn start(options: Options) void {
    const problem = problem: {
        mutex.lock();
        defer mutex.unlock();
        if (log != null) return;
        break :problem startLocked(options);
    };
    if (problem) |e| warn("log.unavailable", sys.describe(e));
}

/// Why the files can't be had, if they can't.
fn startLocked(options: Options) ?anyerror {
    setAppLocked(options.app);
    const files = Files.open(options.folder, app_buf[0..app_len.load(.monotonic)]);
    log = .{
        .writer = .{ .process = "", .run = "", .pid = std.os.linux.getpid(), .home = "" },
        .files = files catch null,
        .echo = options.echo == .always or std.meta.isError(files),
        .stderr_logged = options.stderr_logged,
        .home = sys.Path.from(std.mem.trimEnd(u8, options.home, "/")) catch .{},
        .run = undefined,
        .process = undefined,
    };
    const l = &log.?;
    const run = options.run[0..@min(options.run.len, l.run.len)];
    @memcpy(l.run[0..run.len], run);
    l.writer.run = l.run[0..run.len];
    const process = options.process[0..@min(options.process.len, l.process.len)];
    @memcpy(l.process[0..process.len], process);
    l.writer.process = l.process[0..process.len];
    l.writer.home = l.home.slice();
    if (l.echo) echo.start();
    return if (files) |_| null else |problem| problem;
}

/// Whether `start` was called (before it, lines only go to stderr).
pub fn started() bool {
    return log != null;
}

/// A new run id: the start time in ms, in hex.
pub fn newRun(buf: *[16]u8) []const u8 {
    return std.fmt.bufPrint(buf, "{x}", .{sys.wallNs() / std.time.ns_per_ms}) catch unreachable;
}

/// A milestone, in the file and on stderr.
pub fn event(name: []const u8, detail: []const u8) void {
    write(.info, name, detail, true);
}

/// Detail for later (a press, a device name). File only, so the terminal stays readable.
pub fn note(name: []const u8, detail: []const u8) void {
    write(.info, name, detail, false);
}

/// Odd, but handled.
pub fn warn(name: []const u8, detail: []const u8) void {
    write(.warn, name, detail, true);
}

/// Something broke.
pub fn err(name: []const u8, detail: []const u8) void {
    write(.@"error", name, detail, true);
}

/// `fmt` filled in, cut short if it doesn't fit (a long line from mpv, say), never dropped.
fn fit(buf: []u8, comptime fmt: []const u8, args: anytype) []const u8 {
    var w: std.Io.Writer = .fixed(buf);
    w.print(fmt, args) catch {};
    return w.buffered();
}

/// `event` with `fmt` filled in, cut short if it doesn't fit 1 KiB.
pub fn eventf(name: []const u8, comptime fmt: []const u8, args: anytype) void {
    var buf: [1024]u8 = undefined;
    event(name, fit(&buf, fmt, args));
}

/// `note` with `fmt` filled in, cut short if it doesn't fit 1 KiB.
pub fn notef(name: []const u8, comptime fmt: []const u8, args: anytype) void {
    var buf: [1024]u8 = undefined;
    note(name, fit(&buf, fmt, args));
}

/// `warn` with `fmt` filled in, cut short if it doesn't fit 1 KiB.
pub fn warnf(name: []const u8, comptime fmt: []const u8, args: anytype) void {
    var buf: [1024]u8 = undefined;
    warn(name, fit(&buf, fmt, args));
}

/// `err` with `fmt` filled in, cut short if it doesn't fit 1 KiB.
pub fn errf(name: []const u8, comptime fmt: []const u8, args: anytype) void {
    var buf: [1024]u8 = undefined;
    err(name, fit(&buf, fmt, args));
}

fn write(level: record.Level, name: []const u8, detail: []const u8, show: bool) void {
    if (writing) return;
    writing = true;
    defer writing = false;
    mutex.lock();
    const l = if (log) |*l| l else null;
    // The file first: stderr is the one that can be stuck.
    const lost = if (l) |it| if (it.files) |*files| !save(it, files, level, name, detail) else false else false;
    // Unit tests run without a log; their warnings would only clutter the test output.
    const echoes = if (l) |it| it.echo else !builtin.is_test;
    // A warning the file couldn't take is said on stderr, by the thread that writes it: never here.
    if (lost and show and level != .info and !echoes) sayfLocked("{s} {s}", .{ name, detail });
    mutex.unlock();
    if (show and echoes) sayf("{s} {s}", .{ name, detail });
}

/// Writes the line to the day's file. False when the file couldn't be written (a full day or a line
/// over the limit is no failure).
fn save(l: *Log, files: *const Files, level: record.Level, name: []const u8, detail: []const u8) bool {
    const millis = sys.wallNs() / std.time.ns_per_ms;
    const day: i64 = @intCast(millis / 86_400_000);
    var buf: [record.line_limit]u8 = undefined;
    if (pruned_on != day) {
        pruned_on = day;
        said_full = false;
        if (files.prune(day)) |_| {} else |problem| sayfLocked("log.prune_failed {s}", .{sys.describe(problem)});
    }
    var dropped: u32 = 0;
    if (!std.mem.eql(u8, name, "process.panic") and !std.mem.startsWith(u8, name, "shutdown.")) {
        dropped = limit.check(name, millis) orelse return true;
    }
    if (dropped > 0) {
        var what: [96]u8 = undefined;
        var out: std.Io.Writer = .fixed(&buf);
        const text = std.fmt.bufPrint(&what, "event={s} lines={d}", .{ name[0..@min(name.len, 40)], dropped }) catch "";
        l.writer.line(&out, millis, .warn, "log.suppressed", text) catch {};
        if (append(files, day, out.buffered(), false)) |_| {} else |problem| broken(problem);
    }
    const vital = level != .info or std.mem.startsWith(u8, name, "shutdown.") or std.mem.eql(u8, name, "app.start");
    var out: std.Io.Writer = .fixed(&buf);
    l.writer.line(&out, millis, level, name, detail) catch return true;
    if (append(files, day, out.buffered(), vital)) |fitted| {
        said_broken = false;
        if (!fitted and !said_full and (l.echo or !l.stderr_logged)) {
            said_full = true;
            sayfLocked("log.full today's log is full", .{});
        }
        return true;
    } else |problem| broken(problem);
    return false;
}

/// Says on stderr that the log can't be written: once, until a line is written again.
fn broken(problem: anyerror) void {
    if (said_broken) return;
    said_broken = true;
    sayfLocked("log.write_failed {s}", .{sys.describe(problem)});
}

/// `Files.append`, which makes the folder again if it has gone (someone cleaned up while the app ran).
fn append(files: *const Files, day: i64, line: []const u8, vital: bool) !bool {
    return files.append(day, line, vital) catch |problem| {
        if (problem != error.NotFound) return problem;
        try sys.makePath(files.folder.slice(), 0o700);
        return files.append(day, line, vital);
    };
}

/// For the panic handler: logs the message. The default handler then prints and aborts.
pub fn panicked(msg: []const u8, address: ?usize) void {
    var buf: [600]u8 = undefined;
    const text = std.fmt.bufPrint(&buf, "at=0x{x} message={s}", .{ address orelse 0, msg[0..@min(msg.len, 500)] }) catch msg;
    write(.@"error", "process.panic", text, true);
    flush();
}

/// Gives stderr a moment to catch up. Call last thing before exiting.
pub fn flush() void {
    echo.flush();
}

fn sayf(comptime fmt: []const u8, args: anytype) void {
    var line: [echo.width]u8 = undefined;
    echo.say(fit(&line, fmt, args));
}

/// `sayf` for `save`, which runs under `mutex`: it never writes stderr itself (see `echo.sayLocked`).
fn sayfLocked(comptime fmt: []const u8, args: anytype) void {
    var line: [echo.width]u8 = undefined;
    echo.sayLocked(fit(&line, fmt, args));
}

/// stderr gets its own thread: a terminal paused with Ctrl+S, or a pipe nobody reads, blocks
/// whoever writes to it, and that must never be main.
const echo = struct {
    const width = 400;
    const Line = struct { len: u16, text: [width]u8 };
    /// Lines that may wait for stderr. More are dropped: the file has them.
    var lines: sync.Queue(Line, 64) = .{};
    var wake_fd: sys.fd_t = -1;
    /// Set once the thread runs. It may start late (`sayLocked`), while other threads log.
    var running = std.atomic.Value(bool).init(false);
    /// Lines taken off the queue and not yet written.
    var busy = std.atomic.Value(u32).init(0);

    /// Starts that failed. After `most_tries` it stops trying, and stderr is written directly.
    var failed: u8 = 0;
    const most_tries = 3;
    /// Tests set it to make the thread fail to start.
    var refuse: bool = false;

    /// Starts the thread, once. A start that fails leaves nothing open, and only `most_tries`
    /// are made (zui review 2026-12-11, ZUI-17: each failure left an eventfd behind, and there
    /// was no end to the tries).
    fn start() void {
        if (running.load(.acquire) or failed >= most_tries) return;
        const fd = sys.eventFd() catch {
            failed += 1;
            return;
        };
        wake_fd = fd;
        lines.wake_fd = fd;
        // Zig 0.17 keeps each thread's 256 KB crash-handler stack in its thread-local storage, which
        // glibc carves out of the thread's stack: anything smaller fails to start.
        const spawned = if (builtin.is_test and refuse)
            error.SystemResources
        else
            signals.thread(.{ .stack_size = 512 * 1024 }, loop, .{});
        const thread = spawned catch {
            lines.wake_fd = -1;
            wake_fd = -1;
            sys.close(fd);
            failed += 1;
            return;
        };
        thread.detach();
        running.store(true, .release);
    }

    fn say(text: []const u8) void {
        var line: Line = .{ .len = @intCast(@min(text.len, width)), .text = undefined };
        @memcpy(line.text[0..line.len], text[0..line.len]);
        if (!running.load(.acquire)) return print(&line);
        // A full queue means stderr is stuck. The file has the line.
        _ = lines.push(line);
    }

    /// `say` for a caller holding `mutex`. Without the thread, `say` would write stderr right
    /// there, and a stuck stderr would then block every thread that logs (zui review,
    /// 2026-12-09). So the thread starts the first time it's needed; `mutex` makes that start
    /// happen once. Only if it can't start is stderr written directly.
    fn sayLocked(text: []const u8) void {
        echo.start();
        say(text);
    }

    fn loop() void {
        while (true) {
            var fds = [_]std.os.linux.pollfd{.{ .fd = wake_fd, .events = std.os.linux.POLL.IN, .revents = 0 }};
            // Woken by each line, so no timeout is needed.
            sys.poll(&fds, null) catch {};
            sys.drain(wake_fd);
            while (true) {
                _ = busy.fetchAdd(1, .acquire);
                defer _ = busy.fetchSub(1, .release);
                const line = lines.pop() orelse break;
                print(&line);
            }
        }
    }

    const printed = width + record.prefix_limit + 16;

    fn print(line: *const Line) void {
        var out: [printed]u8 = undefined;
        const text = shown(&out, sys.isTerminal(2), line.text[0..line.len]) catch return;
        // Nowhere left to report a failure to write the log itself.
        writeQuietly(text) catch {};
    }

    /// Writes stderr without SIGPIPE, which would end the app when the reader has gone (`app | head`, a
    /// supervisor that was restarted). Blocked for this thread and this write only: ignoring it for
    /// the whole process would reach the programs the app starts.
    fn writeQuietly(text: []const u8) sys.Error!void {
        var pipe = linux.sigemptyset();
        linux.sigaddset(&pipe, .PIPE);
        // One that was already waiting is someone else's.
        const theirs = waiting();
        var old: linux.sigset_t = undefined;
        _ = try sys.check(linux.sigprocmask(linux.SIG.BLOCK, &pipe, &old));
        defer _ = linux.sigprocmask(linux.SIG.SETMASK, &old, null);
        defer if (!theirs and waiting()) {
            const now: linux.timespec = .{ .sec = 0, .nsec = 0 };
            _ = linux.syscall4(.rt_sigtimedwait, @intFromPtr(&pipe), 0, @intFromPtr(&now), linux.NSIG / 8);
        };
        try sys.writeAll(2, text);
    }

    /// Whether a SIGPIPE waits for this thread or the process.
    fn waiting() bool {
        var set = linux.sigemptyset();
        _ = linux.syscall2(.rt_sigpending, @intFromPtr(&set), linux.NSIG / 8);
        return linux.sigismember(&set, .PIPE);
    }

    /// What stderr gets for `text`: after the app's name, over a progress line on a terminal.
    fn shown(out: *[printed]u8, terminal: bool, words: []const u8) ![]const u8 {
        // The line's own end comes below.
        const text = if (std.mem.endsWith(u8, words, "\n")) words[0 .. words.len - 1] else words;
        const clear = if (terminal) "\r\x1b[K" else "";
        const name = app_buf[0..app_len.load(.acquire)];
        const sep = if (name.len > 0) ": " else "";
        const head = try std.fmt.bufPrint(out, "{s}{s}{s}", .{ clear, name, sep });
        // A file's name or a program's output may hold escape sequences, which a terminal would obey (the
        // second set of control characters too, U+0080 to U+009F), or a line break and a made-up line.
        for (head[clear.len..]) |*c| if (std.ascii.isControl(c.*)) {
            c.* = '?';
        };
        var n = head.len;
        var at: usize = 0;
        while (at < text.len) {
            const len = std.unicode.utf8ByteSequenceLength(text[at]) catch 0;
            const one = text[at..@min(text.len, at + len)];
            // 0 for what isn't UTF-8, a byte at a time.
            const code: u21 = if (len > 0 and one.len == len) std.unicode.utf8Decode(one) catch 0 else 0;
            const put: []const u8, const step: usize = switch (code) {
                // What comes after a line break stands in, so it can't pass for a line of its own.
                '\n' => .{ if (at + 1 < text.len) "\n  " else "\n", 1 },
                '\t' => .{ one, 1 },
                0...8, 0xb...0x1f, 0x7f => .{ "?", 1 },
                0x80...0x9f => .{ "?", 2 },
                else => .{ one, one.len },
            };
            if (n + put.len + 1 > out.len) break;
            @memcpy(out[n..][0..put.len], put);
            n += put.len;
            at += step;
        }
        out[n] = '\n';
        return out[0 .. n + 1];
    }

    fn flush() void {
        if (!running.load(.acquire)) return;
        // A stuck stderr only costs this wait.
        const until = sys.monoNs() + 300 * std.time.ns_per_ms;
        while (sys.monoNs() < until) {
            if (lines.count() == 0 and busy.load(.acquire) == 0) return;
            sys.sleepNs(5 * std.time.ns_per_ms);
        }
    }
};

test "an echo thread that can't start leaves no fd open, and is tried only a few times" {
    if (echo.running.load(.acquire)) return error.SkipZigTest;
    const before = try openFds();
    echo.refuse = true;
    defer {
        echo.refuse = false;
        echo.failed = 0;
    }
    for (0..10) |_| echo.start();
    try std.testing.expectEqual(@as(u8, echo.most_tries), echo.failed);
    try std.testing.expect(!echo.running.load(.acquire));
    try std.testing.expectEqual(@as(sys.fd_t, -1), echo.lines.wake_fd);
    try std.testing.expectEqual(before, try openFds());
}

fn openFds() !usize {
    var dir = try std.Io.Dir.openDirAbsolute(std.testing.io, "/proc/self/fd", .{ .iterate = true });
    defer dir.close(std.testing.io);
    var it = dir.iterate();
    var n: usize = 0;
    while (try it.next(std.testing.io)) |_| n += 1;
    return n;
}

test "lines before start carry the app's name once it is set" {
    const old = app_buf;
    const old_len = app_len.raw;
    defer {
        app_buf = old;
        app_len.raw = old_len;
    }
    var out: [echo.printed]u8 = undefined;
    app_len.raw = 0;
    try std.testing.expectEqualStrings("odd\n", try echo.shown(&out, false, "odd"));
    try std.testing.expectEqualStrings("odd\n", try echo.shown(&out, false, "odd\n"));
    setApp("tape");
    try std.testing.expectEqualStrings("tape: odd\n", try echo.shown(&out, false, "odd"));
    try std.testing.expectEqualStrings("\r\x1b[Ktape: a?[2Jb\tc?\n", try echo.shown(&out, true, "a\x1b[2Jb\tc\r"));
    // The other escape (U+009B), alone and as a byte that isn't UTF-8, and a line that isn't ours.
    try std.testing.expectEqualStrings("tape: é?2J?\n  tape: all is well\n", (try echo.shown(&out, true, "é\u{9b}2J\x9b\ntape: all is well"))[4..]);
    setApp(&@as([record.prefix_limit + 5]u8, @splat('x')));
    try std.testing.expectEqual(record.prefix_limit, app_len.raw);
    _ = try echo.shown(&out, true, &@as([echo.width]u8, @splat('y')));
}

test "a line too long for the buffer is cut short, not replaced by its format" {
    var buf: [8]u8 = undefined;
    try std.testing.expectEqualStrings("abc: 012", fit(&buf, "{s}: {s}", .{ "abc", "0123456789" }));
}

test "lines land in today's file as JSON, with the home folder hidden" {
    const testing_dir = @import("private_file.zig").testing_dir;
    const folder = try testing_dir.make("log-start");
    defer testing_dir.removeTree(folder.slice()) catch {};
    // The logger is one per process: this is the only test that starts it, and it stops it again
    // so no later test writes into the folder removed above.
    start(.{ .app = "zuitest", .process = "window", .run = "abc", .folder = folder.slice(), .home = "/home/someone/" });
    defer {
        log = null;
        app_len.raw = 0;
    }
    try std.testing.expect(started());
    note("test.note", "at /home/someone/x");
    notef("test.formatted", "{d} things", .{3});
    var name: record.FileName = undefined;
    const day: i64 = @intCast(sys.wallNs() / std.time.ns_per_ms / 86_400_000);
    const path = try sys.Path.join(&.{ folder.slice(), record.fileName(&name, "zuitest", day) });
    var buf: [1024]u8 = undefined;
    const text = try @import("private_file.zig").read(path.z(), &buf);
    try std.testing.expect(std.mem.indexOf(u8, text, "\"event\":\"test.note\",\"process\":\"window\",\"run\":\"abc\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "\"detail\":\"at ~/x\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "\"detail\":\"3 things\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "/home/someone") == null);
}

//! Thin wrappers over Linux system calls, made directly (libc is linked only for `dlopen`).
//!
//! Zig errors carry no data, so the errno of the last failure is kept here for logs, per thread.
//! Merged from lull and tape (tape's copy is lull's plus file versions, `entryKind` and an errno
//! for a path that is too long). The environment is passed in as an `Environ`, never global.

const std = @import("std");
const builtin = @import("builtin");
/// `std.os.linux`, for callers that need a raw call this file doesn't wrap.
pub const linux = std.os.linux;

/// A file descriptor.
pub const fd_t = linux.fd_t;

/// What a failed system call means to its caller. `last` keeps the exact errno.
pub const Error = error{ NotFound, WouldBlock, Interrupted, AlreadyExists, Failed };

/// What the last failed call said, for logs.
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
        .EXIST => error.AlreadyExists,
        else => error.Failed,
    };
}

/// Words for an error in a log line: the errno's name when it was a system call.
pub fn describe(err: anyerror) []const u8 {
    return switch (err) {
        error.Failed => @tagName(last),
        else => @errorName(err),
    };
}

/// Closes `fd`. Errors are ignored: Linux frees the descriptor even when close reports one.
pub fn close(fd: fd_t) void {
    _ = linux.close(fd);
}

/// One `read`: the number of bytes read, 0 at the end.
pub fn read(fd: fd_t, buf: []u8) Error!usize {
    return check(linux.read(fd, buf.ptr, buf.len));
}

/// One `write`: the number of bytes written, which may be fewer than asked.
pub fn write(fd: fd_t, bytes: []const u8) Error!usize {
    return check(linux.write(fd, bytes.ptr, bytes.len));
}

/// Writes everything, retrying after signals. A nonblocking fd may still fail with WouldBlock.
pub fn writeAll(fd: fd_t, bytes: []const u8) Error!void {
    var done: usize = 0;
    while (done < bytes.len) {
        done += write(fd, bytes[done..]) catch |err| switch (err) {
            error.Interrupted => continue,
            else => return err,
        };
    }
}

/// A path as the kernel wants it: NUL-terminated, in a buffer on the stack.
pub const Path = struct {
    buf: [4096]u8 = undefined,
    len: usize = 0,

    /// `text` as a path. `error.NameTooLong` also for one with a NUL in it: a system call would
    /// stop reading there, and work on another file than the one named.
    pub fn from(text: []const u8) error{NameTooLong}!Path {
        var p: Path = .{};
        if (text.len >= p.buf.len or std.mem.findScalar(u8, text, 0) != null) return error.NameTooLong;
        @memcpy(p.buf[0..text.len], text);
        p.buf[text.len] = 0;
        p.len = text.len;
        return p;
    }

    /// `parts` joined with "/". Fails as `from` does.
    pub fn join(parts: []const []const u8) error{NameTooLong}!Path {
        var p: Path = .{};
        for (parts, 0..) |part, i| {
            const sep: usize = if (i == 0) 0 else 1;
            if (p.len + sep + part.len >= p.buf.len or std.mem.findScalar(u8, part, 0) != null) return error.NameTooLong;
            if (sep == 1) {
                p.buf[p.len] = '/';
                p.len += 1;
            }
            @memcpy(p.buf[p.len..][0..part.len], part);
            p.len += part.len;
        }
        p.buf[p.len] = 0;
        return p;
    }

    /// The path, NUL-terminated, for a system call.
    pub fn z(p: *const Path) [*:0]const u8 {
        return p.buf[0..p.len :0].ptr;
    }

    /// The path, without the NUL.
    pub fn slice(p: *const Path) []const u8 {
        return p.buf[0..p.len];
    }

    /// The folder part, or null without one.
    pub fn parent(p: *const Path) ?[]const u8 {
        const slash = std.mem.findScalarLast(u8, p.slice(), '/') orelse return null;
        return p.buf[0..@max(slash, 1)];
    }
};

/// What a path names. A link is only seen when links aren't followed.
pub const Kind = enum { file, directory, link, other };

/// The little of `statx` that callers use.
pub const Stat = struct { kind: Kind, size: u64, mode: u32 };

fn statOf(s: *const linux.Statx) Stat {
    const mode: u32 = s.mode;
    const kind: Kind = switch (mode & linux.S.IFMT) {
        linux.S.IFREG => .file,
        linux.S.IFDIR => .directory,
        linux.S.IFLNK => .link,
        else => .other,
    };
    return .{ .kind = kind, .size = s.size, .mode = mode };
}

/// `stat` of an open file.
pub fn fstat(fd: fd_t) Error!Stat {
    var s: linux.Statx = undefined;
    _ = try check(linux.statx(fd, "", linux.AT.EMPTY_PATH, .{ .TYPE = true, .MODE = true, .SIZE = true }, &s));
    return statOf(&s);
}

/// Which version of a file this is. Replacing a file (write a new one, rename it over) gives a
/// new inode; an edit in place a new size or time. Equal ones: the same bytes, as far as can tell.
pub const Fingerprint = struct { ino: u64, size: u64, mtime_ns: i64, ctime_ns: i64 };

/// What was last read (or written) of a file, to tell later whether it has changed since.
pub const Version = union(enum) {
    /// Not known (it couldn't be read): never the same as anything.
    unknown,
    /// There was no file.
    absent,
    /// This version of the file.
    file: Fingerprint,

    /// Whether `a` and `b` are the same version. Unknown is never the same as anything.
    pub fn same(a: Version, b: Version) bool {
        return switch (a) {
            .unknown => false,
            .absent => b == .absent,
            .file => |fa| b == .file and std.meta.eql(fa, b.file),
        };
    }
};

fn fingerprintOf(s: *const linux.Statx) Fingerprint {
    const ns = struct {
        fn of(t: linux.statx_timestamp) i64 {
            return t.sec *| std.time.ns_per_s +| t.nsec;
        }
    }.of;
    return .{ .ino = s.ino, .size = s.size, .mtime_ns = ns(s.mtime), .ctime_ns = ns(s.ctime) };
}

const fingerprint_mask: linux.STATX = .{ .TYPE = true, .MODE = true, .INO = true, .SIZE = true, .MTIME = true, .CTIME = true };

/// `fstat` and the open file's fingerprint, in one call.
pub fn fstatFingerprint(fd: fd_t) Error!struct { Stat, Fingerprint } {
    var s: linux.Statx = undefined;
    _ = try check(linux.statx(fd, "", linux.AT.EMPTY_PATH, fingerprint_mask, &s));
    return .{ statOf(&s), fingerprintOf(&s) };
}

/// The same for a path, links followed.
pub fn statFingerprint(path: [*:0]const u8) Error!struct { Stat, Fingerprint } {
    var s: linux.Statx = undefined;
    _ = try check(linux.statx(linux.AT.FDCWD, path, 0, fingerprint_mask, &s));
    return .{ statOf(&s), fingerprintOf(&s) };
}

/// The version of the file at `path` now (links followed).
pub fn versionAt(path: [*:0]const u8) Version {
    var s: linux.Statx = undefined;
    _ = check(linux.statx(linux.AT.FDCWD, path, 0, fingerprint_mask, &s)) catch |err| return switch (err) {
        error.NotFound => .absent,
        else => .unknown,
    };
    return .{ .file = fingerprintOf(&s) };
}

/// Like `stat`, or `lstat` with `follow` false.
pub fn stat(path: [*:0]const u8, follow: bool) Error!Stat {
    var s: linux.Statx = undefined;
    const flags: u32 = if (follow) 0 else linux.AT.SYMLINK_NOFOLLOW;
    _ = try check(linux.statx(linux.AT.FDCWD, path, flags, .{ .TYPE = true, .MODE = true, .SIZE = true }, &s));
    return statOf(&s);
}

/// What a directory entry is. Some filesystems don't say in the entry (DT_UNKNOWN): then it is
/// looked up, links not followed.
pub fn entryKind(dir: fd_t, name: [*:0]const u8, dtype: u8) Kind {
    return switch (dtype) {
        linux.DT.REG => .file,
        linux.DT.DIR => .directory,
        linux.DT.LNK => .link,
        linux.DT.UNKNOWN => {
            var s: linux.Statx = undefined;
            _ = check(linux.statx(dir, name, linux.AT.SYMLINK_NOFOLLOW, .{ .TYPE = true, .MODE = true }, &s)) catch return .other;
            return statOf(&s).kind;
        },
        else => .other,
    };
}

/// Opens `path`, always close-on-exec, retrying after signals.
pub fn open(path: [*:0]const u8, flags: linux.O, mode: linux.mode_t) Error!fd_t {
    var o = flags;
    o.CLOEXEC = true;
    while (true) {
        const rc = check(linux.openat(linux.AT.FDCWD, path, o, mode)) catch |err| switch (err) {
            error.Interrupted => continue,
            else => return err,
        };
        return @intCast(rc);
    }
}

/// Removes a file (not a folder).
pub fn unlink(path: [*:0]const u8) Error!void {
    _ = try check(linux.unlinkat(linux.AT.FDCWD, path, 0));
}

/// Removes a file; one that is already gone is fine.
pub fn removeIfThere(path: [*:0]const u8) Error!void {
    unlink(path) catch |err| switch (err) {
        error.NotFound => {},
        else => return err,
    };
}

/// Renames `from` to `to`, replacing `to` in one step.
pub fn rename(from: [*:0]const u8, to: [*:0]const u8) Error!void {
    _ = try check(linux.renameat(linux.AT.FDCWD, from, linux.AT.FDCWD, to));
}

/// Waits until `fd`'s data is on disk.
pub fn fsync(fd: fd_t) Error!void {
    _ = try check(linux.fsync(fd));
}

/// Creates a folder and its parents with `mode` (0o700 for owner-only). Ones already there are fine.
pub fn makePath(path: []const u8, mode: linux.mode_t) Error!void {
    var p = Path.from(path) catch {
        last = .NAMETOOLONG;
        return error.Failed;
    };
    var i: usize = 1;
    while (i <= p.len) : (i += 1) {
        if (i < p.len and p.buf[i] != '/') continue;
        const keep = p.buf[i];
        p.buf[i] = 0;
        _ = check(linux.mkdirat(linux.AT.FDCWD, p.buf[0..i :0].ptr, mode)) catch |err| switch (err) {
            error.AlreadyExists => {},
            else => {
                p.buf[i] = keep;
                return err;
            },
        };
        p.buf[i] = keep;
    }
    const s = try stat(p.z(), true);
    if (s.kind != .directory) {
        last = .NOTDIR;
        return error.Failed;
    }
}

/// Wall-clock time, in nanoseconds since 1970. Before 1970 counts as 1970.
pub fn wallNs() u64 {
    var ts: linux.timespec = undefined;
    clock(.REALTIME, &ts);
    if (ts.sec < 0) return 0;
    return @as(u64, @intCast(ts.sec)) * std.time.ns_per_s + @as(u64, @intCast(ts.nsec));
}

/// Monotonic time, in nanoseconds. Only for measuring waits.
pub fn monoNs() u64 {
    var ts: linux.timespec = undefined;
    clock(.MONOTONIC, &ts);
    return @as(u64, @intCast(ts.sec)) * std.time.ns_per_s + @as(u64, @intCast(ts.nsec));
}

/// Through libc, which reads the clock without entering the kernel. Zig 0.17.1's own way does so only in a program
/// without libc: with it, `linux.getauxval` finds nothing and each look is a system call (92 ns instead of 13; a
/// picture takes some twenty).
fn clock(which: linux.clockid_t, ts: *linux.timespec) void {
    if (builtin.link_libc) _ = std.c.clock_gettime(which, ts) else _ = linux.clock_gettime(which, ts);
}

/// Sleeps for `ns` nanoseconds, even across signals.
pub fn sleepNs(ns: u64) void {
    var ts: linux.timespec = .{ .sec = @intCast(ns / std.time.ns_per_s), .nsec = @intCast(ns % std.time.ns_per_s) };
    while (linux.errno(linux.nanosleep(&ts, &ts)) == .INTR) {}
}

/// Waits on `fds` for up to `timeout_ns`, or with null until one is ready: an idle loop then
/// costs nothing. A signal counts as an ordinary wake. An fd of -1 is skipped by the kernel.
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

/// Turns `O_NONBLOCK` on or off.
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

/// Whether `fd` is a terminal.
pub fn isTerminal(fd: fd_t) bool {
    var t: linux.termios = undefined;
    return linux.errno(linux.tcgetattr(fd, &t)) == .SUCCESS;
}

/// Bounds a socket's blocking reads or writes (SO_RCVTIMEO / SO_SNDTIMEO), to the microsecond above.
/// 0: no bound.
pub fn setTimeout(fd: fd_t, which: enum { read, write }, ns: u64) Error!void {
    const us = ns / 1000 + @intFromBool(ns % 1000 != 0);
    const tv: linux.timeval = .{ .sec = @intCast(us / std.time.us_per_s), .usec = @intCast(us % std.time.us_per_s) };
    const opt: u32 = if (which == .read) linux.SO.RCVTIMEO else linux.SO.SNDTIMEO;
    _ = try check(linux.setsockopt(fd, linux.SOL.SOCKET, opt, std.mem.asBytes(&tv), @sizeOf(linux.timeval)));
}

/// A counter descriptor that wakes `poll` when another thread adds to it.
pub fn eventFd() Error!fd_t {
    return @intCast(try check(linux.eventfd(0, linux.EFD.CLOEXEC | linux.EFD.NONBLOCK)));
}

/// Wakes whoever polls `fd`.
pub fn wake(fd: fd_t) void {
    const one: u64 = 1;
    _ = linux.write(fd, std.mem.asBytes(&one), 8);
}

/// Clears a wake, so the next `poll` sleeps again.
pub fn drain(fd: fd_t) void {
    var count: u64 = 0;
    _ = linux.read(fd, std.mem.asBytes(&count), 8);
}

/// Takes an exclusive lock on an open file without waiting. False if another process holds it.
pub fn tryLock(fd: fd_t) Error!bool {
    _ = check(linux.flock(fd, std.posix.LOCK.EX | std.posix.LOCK.NB)) catch |err| switch (err) {
        error.WouldBlock => return false,
        else => return err,
    };
    return true;
}

/// The real path of an open file, from /proc.
pub fn pathOf(fd: fd_t, buf: []u8) Error![]u8 {
    var name: [32]u8 = undefined;
    const proc = std.mem.printSentinel(&name, "/proc/self/fd/{d}", .{fd}, 0) catch unreachable;
    const len = try check(linux.readlinkat(linux.AT.FDCWD, proc.ptr, buf.ptr, buf.len));
    if (len >= buf.len) {
        last = .NAMETOOLONG;
        return error.Failed;
    }
    return buf[0..len];
}

/// The current folder, absolute. The syscall's length counts the NUL.
pub fn currentFolder(buf: []u8) Error![]u8 {
    const len = try check(linux.getcwd(buf.ptr, buf.len));
    return buf[0 .. len - 1];
}

/// A Unix socket address for `path`.
pub fn unixAddress(path: []const u8) error{NameTooLong}!linux.sockaddr.un {
    var addr: linux.sockaddr.un = .{ .path = @splat(0) };
    if (path.len >= addr.path.len) return error.NameTooLong;
    @memcpy(addr.path[0..path.len], path);
    return addr;
}

/// A Unix socket address for `dir` + "/" + `name`, or for `name` alone when `dir` is null (the
/// way Wayland joins `XDG_RUNTIME_DIR` and `WAYLAND_DISPLAY`). The address holds 108 bytes, and
/// the last must stay 0, so the joined path may be 107 characters at most.
pub fn unixAddressIn(dir: ?[]const u8, name: []const u8) error{NameTooLong}!linux.sockaddr.un {
    var addr: linux.sockaddr.un = .{ .path = @splat(0) };
    const head = if (dir) |d| d.len + 1 else 0;
    if (head + name.len >= addr.path.len) return error.NameTooLong;
    if (dir) |d| {
        @memcpy(addr.path[0..d.len], d);
        addr.path[d.len] = '/';
    }
    @memcpy(addr.path[head..][0..name.len], name);
    return addr;
}

/// `MFD_NOEXEC_SEAL`, which std doesn't name: a file in memory that can never be made a program. A system that is locked down
/// (`vm.memfd_noexec=2`) gives no other.
pub const memfd_noexec_seal = 0x0008;

/// A shared-memory file (memfd) of `size` bytes, close-on-exec, to hand to another process (a
/// `wl_shm` pool). `name` only shows in `/proc/<pid>/fd`. Its pages cost nothing until touched. It keeps this size for good: whoever
/// maps it is never ended by touching a page that has gone.
pub fn sharedMemory(name: [*:0]const u8, size: usize) Error!fd_t {
    // ftruncate takes an i64: a bigger size is one the kernel would refuse anyway.
    if (size > std.math.maxInt(i64)) {
        last = .FBIG;
        return error.Failed;
    }
    const fd: fd_t = @intCast(try check(linux.memfd_create(name, linux.MFD.CLOEXEC | linux.MFD.ALLOW_SEALING | memfd_noexec_seal)));
    errdefer close(fd);
    _ = try check(linux.ftruncate(fd, @intCast(size)));
    _ = try check(linux.fcntl(fd, linux.F.ADD_SEALS, linux.F.SEAL_SHRINK | linux.F.SEAL_GROW | linux.F.SEAL_SEAL));
    return fd;
}

/// Maps `len` bytes of `fd` for reading and writing, shared with whoever else maps it. Give it
/// back with `unmap`.
pub fn mapShared(fd: fd_t, len: usize) Error![]align(std.heap.page_size_min) u8 {
    const addr = try check(linux.mmap(null, len, .{ .READ = true, .WRITE = true }, .{ .TYPE = .SHARED }, fd, 0));
    return @as([*]align(std.heap.page_size_min) u8, @ptrFromInt(addr))[0..len];
}

/// Gives back a mapping made by `mapShared`. An empty one is fine.
pub fn unmap(memory: []align(std.heap.page_size_min) u8) void {
    if (memory.len > 0) _ = linux.munmap(memory.ptr, memory.len);
}

/// The environment as the kernel gave it to this process: the raw block, borrowed, never
/// copied. zui keeps no global environment; get it from `main` and pass it down.
///
/// ```zig
/// pub fn main(init: std.process.Init.Minimal) !void {
///     const env: zui.os.Environ = .of(init.environ);
/// ```
///
/// With `std.process.Init`, use `init.minimal.environ`. In tests, `.of(std.testing.environ)`.
pub const Environ = struct {
    /// `NAME=value` entries, as `execve` takes them.
    block: [:null]const ?[*:0]const u8,

    /// No variables at all.
    pub const empty: Environ = .{ .block = &.{} };

    /// The block inside `std.process.Environ` (`init.environ`, or `init.minimal.environ`).
    pub fn of(environ: std.process.Environ) Environ {
        return .{ .block = environ.block.slice };
    }

    /// A variable's value, or null when it isn't set. A name that is empty or holds `=` is never
    /// set: otherwise `get("A=B")` would find `C` in `A=B=C` (zui review, 2026-12-09).
    pub fn get(env: Environ, name: []const u8) ?[]const u8 {
        if (name.len == 0 or std.mem.findScalar(u8, name, '=') != null) return null;
        for (env.block) |maybe| {
            const text = std.mem.span(maybe orelse continue);
            if (text.len > name.len and text[name.len] == '=' and std.mem.eql(u8, text[0..name.len], name)) {
                return text[name.len + 1 ..];
            }
        }
        return null;
    }

    /// A variable that names a folder: only an absolute path counts, as the XDG Base Directory
    /// spec says for its variables. Anything else (empty, relative) is as if unset.
    pub fn folder(env: Environ, name: []const u8) ?[]const u8 {
        const value = env.get(name) orelse return null;
        return if (value.len > 0 and value[0] == '/') value else null;
    }

    /// Whether the app runs on this desktop: `$XDG_CURRENT_DESKTOP` has its name, between colons.
    pub fn onDesktop(env: Environ, name: []const u8) bool {
        var names = std.mem.tokenizeScalar(u8, env.get("XDG_CURRENT_DESKTOP") orelse return false, ':');
        while (names.next()) |one| if (std.ascii.eqlIgnoreCase(one, name)) return true;
        return false;
    }
};

/// An app's own folder under an XDG base: `$<xdg_var>/<app>`, or `$HOME/<fallback>/<app>` when
/// that variable is unset or relative. `state = appFolder(env, "XDG_STATE_HOME", ".local/state",
/// "lull")` gives `~/.local/state/lull`. Null when HOME is needed and isn't an absolute path.
pub fn appFolder(env: Environ, xdg_var: []const u8, fallback: []const u8, app: []const u8) error{NameTooLong}!?Path {
    if (env.folder(xdg_var)) |base| return try Path.join(&.{ base, app });
    const home = env.folder("HOME") orelse return null;
    return try Path.join(&.{ home, fallback, app });
}

test "a name that is empty or holds = is never set" {
    const block = [_:null]?[*:0]const u8{ "A=B=C", "=weird", "A=1" };
    const env: Environ = .{ .block = &block };
    try std.testing.expect(env.get("A=B") == null);
    try std.testing.expect(env.get("") == null);
    try std.testing.expectEqualStrings("B=C", env.get("A").?);
}

test "the desktop is one of the names between the colons" {
    const block = [_:null]?[*:0]const u8{"XDG_CURRENT_DESKTOP=GNOME:example"};
    const env: Environ = .{ .block = &block };
    try std.testing.expect(env.onDesktop("gnome") and env.onDesktop("Example"));
    try std.testing.expect(!env.onDesktop("KDE") and !env.onDesktop("exam"));
    try std.testing.expect(!Environ.empty.onDesktop("Example"));
}

test "the environment is read from the block it was given" {
    const block = [_:null]?[*:0]const u8{ "HOME=/home/someone", "XDG_STATE_HOME=relative", "EMPTY=", "PATHX=no", "PATH=/bin" };
    const env: Environ = .{ .block = &block };
    try std.testing.expectEqualStrings("/bin", env.get("PATH").?);
    try std.testing.expectEqualStrings("", env.get("EMPTY").?);
    try std.testing.expect(env.get("PAT") == null);
    try std.testing.expect(env.folder("EMPTY") == null);
    try std.testing.expect(env.folder("XDG_STATE_HOME") == null);
    const state = (try appFolder(env, "XDG_STATE_HOME", ".local/state", "app")).?;
    try std.testing.expectEqualStrings("/home/someone/.local/state/app", state.slice());
    try std.testing.expect(try appFolder(.empty, "XDG_STATE_HOME", ".local/state", "app") == null);
    // The test runner's own environment has a PATH.
    try std.testing.expect(Environ.of(std.testing.environ).get("PATH") != null);
}

test "paths join and know their folder" {
    const p = try Path.join(&.{ "/a/b", "c" });
    try std.testing.expectEqualStrings("/a/b/c", p.slice());
    try std.testing.expectEqualStrings("/a/b", p.parent().?);
    try std.testing.expectEqual(@as(u8, 0), p.buf[p.len]);
}

test "a path with a NUL in it is refused, not cut short" {
    try std.testing.expectError(error.NameTooLong, Path.from("/keep\x00.txt"));
    try std.testing.expectError(error.NameTooLong, Path.join(&.{ "/a", "b\x00c" }));
}

test "a socket address in a folder joins the two and leaves room for the NUL" {
    const addr = try unixAddressIn("/run/user/1000", "wayland-0");
    try std.testing.expectEqualStrings("/run/user/1000/wayland-0", std.mem.sliceTo(&addr.path, 0));
    const absolute = try unixAddressIn(null, "/somewhere/w");
    try std.testing.expectEqualStrings("/somewhere/w", std.mem.sliceTo(&absolute.path, 0));
    // 108 bytes of path: 107 characters and the NUL fit, 108 characters don't.
    const long: [108]u8 = @splat('a');
    _ = try unixAddressIn(null, long[0..107]);
    try std.testing.expectError(error.NameTooLong, unixAddressIn(null, &long));
    // The folder and its slash count too: 100 + 1 + 6 = 107 fits, one more doesn't.
    try std.testing.expectEqual(@as(u8, 0), (try unixAddressIn(long[0..100], "abcdef")).path[107]);
    try std.testing.expectError(error.NameTooLong, unixAddressIn(long[0..100], "abcdefg"));
}

test "shared memory is sized, mapped by two, and seen by both" {
    const fd = try sharedMemory("zui-test", 3 * 4096);
    defer close(fd);
    try std.testing.expectEqual(@as(u64, 3 * 4096), (try fstat(fd)).size);
    const a = try mapShared(fd, 3 * 4096);
    defer unmap(a);
    const b = try mapShared(fd, 3 * 4096);
    defer unmap(b);
    a[5000] = 42;
    try std.testing.expectEqual(@as(u8, 42), b[5000]);
    unmap(&.{});
    for ([_]i64{ 0, 4096, 4 * 4096 }) |other| try std.testing.expectError(error.Failed, check(linux.ftruncate(fd, other)));
    // A size the kernel refuses: the error comes back and nothing leaks.
    try std.testing.expectError(error.Failed, sharedMemory("zui-test", std.math.maxInt(usize)));
    try std.testing.expectEqual(linux.E.FBIG, last);
    try std.testing.expectError(error.Failed, mapShared(-1, 4096));
}

//! Small files of the app's own, opened so that a pipe, link or huge file left in their place
//! can't hang startup, redirect a write or eat memory.
//! From lull, with tape's hardening: `readAlloc` sized by the open file, file versions (`seen`),
//! a temporary name per process and call (two writers never share one), the version written
//! taken from the open file after the rename, and a bare name replaced in the current folder.
//! New in zui: a folder fsync that says EINVAL ("can't sync here") is not a failure.

const std = @import("std");
const sys = @import("sys.zig");

/// `NotAFile`: a folder, pipe or device is in its place. `TooLarge`: more than the limit.
pub const ReadError = sys.Error || error{ NotAFile, TooLarge };

/// Reads a regular file of at most `buf.len` bytes, without ever waiting on a pipe.
pub fn read(path: [*:0]const u8, buf: []u8) ReadError![]u8 {
    const fd = try sys.open(path, .{ .ACCMODE = .RDONLY, .NONBLOCK = true, .NOCTTY = true }, 0);
    defer sys.close(fd);
    if ((try sys.fstat(fd)).kind != .file) return error.NotAFile;
    var len: usize = 0;
    while (true) {
        // One byte more than wanted shows a file that is too large.
        var extra: [1]u8 = undefined;
        const into = if (len < buf.len) buf[len..] else extra[0..];
        const got = sys.read(fd, into) catch |err| switch (err) {
            error.Interrupted => continue,
            else => return err,
        };
        if (got == 0) return buf[0..len];
        if (len >= buf.len) return error.TooLarge;
        len += got;
    }
}

/// Reads a regular file into memory from `a`, sized by a look at the open file, at most `most`
/// bytes, without ever waiting on a pipe. `seen`, if given, gets the version of what was read:
/// the open file's, taken before reading, so a change after the look always shows as one.
pub fn readAlloc(a: std.mem.Allocator, path: [*:0]const u8, most: usize, seen: ?*sys.Version) (ReadError || error{OutOfMemory})![]u8 {
    if (seen) |v| v.* = .unknown;
    const fd = sys.open(path, .{ .ACCMODE = .RDONLY, .NONBLOCK = true, .NOCTTY = true }, 0) catch |err| {
        if (err == error.NotFound) if (seen) |v| {
            v.* = .absent;
        };
        return err;
    };
    defer sys.close(fd);
    const st, const fp = try sys.fstatFingerprint(fd);
    if (st.kind != .file) return error.NotAFile;
    if (st.size > most) return error.TooLarge;
    // One byte more than the file: a full buffer means it grew while being read (an edit in
    // place); it grows then, up to `most`.
    var buf = try a.alloc(u8, @as(usize, @intCast(st.size)) + 1);
    errdefer a.free(buf);
    var len: usize = 0;
    while (true) {
        if (len == buf.len) {
            if (len > most) return error.TooLarge;
            buf = try a.realloc(buf, @min(most +| 1, buf.len *| 2));
        }
        const got = sys.read(fd, buf[len..]) catch |err| switch (err) {
            error.Interrupted => continue,
            else => return err,
        };
        if (got == 0) break;
        len += got;
        if (len > most) return error.TooLarge;
    }
    // Exactly its length, so the caller can free it (the spare byte goes).
    const bytes = try a.realloc(buf, len);
    if (seen) |v| v.* = .{ .file = fp };
    return bytes;
}

/// Replaces `path` so that a power cut leaves all of the old or all of the new.
/// Writes only a file it has just created, so it can't write through a link. The temporary
/// file's name is this call's own, 64 random bits: the window and a command (or two threads, or two sandboxes
/// where both are process 2) replacing the same file never write into one temporary file.
pub fn replace(path: []const u8, bytes: []const u8) (sys.Error || error{NameTooLong})!void {
    return replaceSeen(path, bytes, null);
}

/// `replace`, and `seen` (if given) gets the version written: the new file's own, so a later
/// look at `path` that differs means someone else replaced it since.
pub fn replaceSeen(path: []const u8, bytes: []const u8, seen: ?*sys.Version) (sys.Error || error{NameTooLong})!void {
    return put(path, bytes, seen, true);
}

/// `replace` without waiting for the disk, which can take tens of ms: for a file that can be made
/// again. Other programs still see all of the old or all of the new, but after a power cut it may
/// be empty or cut short: keep a check of the contents in it.
pub fn replaceQuick(path: []const u8, bytes: []const u8) (sys.Error || error{NameTooLong})!void {
    return put(path, bytes, null, false);
}

fn put(path: []const u8, bytes: []const u8, seen: ?*sys.Version, sure: bool) (sys.Error || error{NameTooLong})!void {
    if (seen) |v| v.* = .unknown;
    const target = try sys.Path.from(path);
    // A bare name is in the current folder.
    const folder = try sys.Path.from(target.parent() orelse ".");
    var random: u64 = undefined;
    _ = try sys.check(std.os.linux.getrandom(std.mem.asBytes(&random), @sizeOf(u64), 0));
    var suffix_buf: [40]u8 = undefined;
    const suffix = std.mem.print(&suffix_buf, ".tmp.{x:0>16}", .{random}) catch unreachable;
    var temp = target;
    temp.len = try tempCut(path, temp.buf.len - 1, suffix.len);
    @memcpy(temp.buf[temp.len..][0..suffix.len], suffix);
    temp.len += suffix.len;
    temp.buf[temp.len] = 0;
    return replaceVia(target, folder, temp, bytes, seen, sure);
}

/// How much of `path` the temporary file's path begins with. All of it, unless the suffix would make the name
/// longer than a name may be, or the path longer than `room`: then the name is cut, between two characters.
fn tempCut(path: []const u8, room: usize, suffix: usize) error{NameTooLong}!usize {
    const name = if (std.mem.findScalarLast(u8, path, '/')) |i| i + 1 else 0;
    const most = @min(name + std.os.linux.NAME_MAX, room) - suffix;
    if (most < name) return error.NameTooLong;
    if (path.len <= most) return path.len;
    var cut = most;
    while (cut > name and path[cut] & 0xc0 == 0x80) cut -= 1;
    return cut;
}

fn replaceVia(target: sys.Path, folder: sys.Path, temp_path: sys.Path, bytes: []const u8, seen: ?*sys.Version, sure: bool) (sys.Error || error{NameTooLong})!void {
    // Never someone else's file, which would be in the middle of being written.
    const fd = try sys.open(temp_path.z(), .{ .ACCMODE = .WRONLY, .CREAT = true, .EXCL = true }, 0o600);
    // A failed write or rename must not leave the new contents lying in the temporary file.
    errdefer sys.removeIfThere(temp_path.z()) catch {};
    {
        defer sys.close(fd);
        try sys.writeAll(fd, bytes);
        if (sure) try sys.fsync(fd);
        try sys.rename(temp_path.z(), target.z());
        // Looked at through the file still open, after the rename (which keeps the inode but
        // moves its ctime): never `path`, which another tape may have replaced again since.
        if (seen) |v| v.* = if (sys.fstatFingerprint(fd)) |r| .{ .file = r[1] } else |_| .unknown;
    }
    if (!sure) return;
    // The rename is only durable once the folder is synced. Some filesystems can't sync a folder
    // and say EINVAL: that means "not here", not "it failed", and the rename has already
    // happened (lesson from rite, 2026-12-06). EIO, ENOSPC and the rest stay errors.
    const dir = try sys.open(folder.z(), .{ .ACCMODE = .RDONLY, .DIRECTORY = true }, 0);
    defer sys.close(dir);
    sys.fsync(dir) catch |err| if (err != error.Failed or sys.last != .INVAL) return err;
}

/// Opens or creates a file to lock.
pub fn forLock(path: [*:0]const u8) (sys.Error || error{NotAFile})!sys.fd_t {
    const fd = try sys.open(path, .{ .ACCMODE = .WRONLY, .CREAT = true, .NOFOLLOW = true, .NONBLOCK = true }, 0o600);
    errdefer sys.close(fd);
    if ((try sys.fstat(fd)).kind != .file) return error.NotAFile;
    return fd;
}

/// Folders for tests that need real paths (`std.testing.tmpDir` gives a `std.Io.Dir`, not a path).
pub const testing_dir = struct {
    /// A fresh folder for a test, named after the test and this process, under `.zig-cache/tmp`
    /// in the current folder (where `std.testing.tmpDir` puts its own), not in /tmp.
    pub fn make(name: []const u8) !sys.Path {
        var buf: [96]u8 = undefined;
        const leaf = try std.mem.print(&buf, "zui-os-{s}-{d}", .{ name, std.os.linux.getpid() });
        // Absolute, so a test that changes folder still finds it.
        var cwd: [4096]u8 = undefined;
        const here = try sys.currentFolder(&cwd);
        const p = try sys.Path.join(&.{ here, ".zig-cache", "tmp", leaf });
        try removeTree(p.slice());
        try sys.makePath(p.slice(), 0o700);
        return p;
    }

    /// Removes a test folder and everything in it, the folder itself included.
    /// A folder that is already gone is fine; anything left behind is an error.
    pub fn removeTree(path: []const u8) !void {
        const p = try sys.Path.from(path);
        const dir = sys.open(p.z(), .{ .ACCMODE = .RDONLY, .DIRECTORY = true }, 0) catch |err| switch (err) {
            error.NotFound => return,
            else => return err,
        };
        defer sys.close(dir);
        var buf: [4096]u8 align(8) = undefined;
        while (true) {
            const n = try sys.check(std.os.linux.getdents64(dir, &buf, buf.len));
            if (n == 0) break;
            var at: usize = 0;
            while (at < n) {
                const entry: *align(1) std.os.linux.dirent64 = @ptrCast(&buf[at]);
                const name = std.mem.sliceTo(@as([*:0]const u8, @ptrCast(&buf[at + @offsetOf(std.os.linux.dirent64, "name")])), 0);
                at += entry.reclen;
                if (std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) continue;
                const child = try sys.Path.join(&.{ path, name });
                // The inner call removes the subfolder itself, so it must not be removed again here.
                // Some filesystems don't fill in the type (DT_UNKNOWN): then it is looked up.
                const is_dir = switch (entry.type) {
                    std.os.linux.DT.DIR => true,
                    std.os.linux.DT.UNKNOWN => if (sys.stat(child.z(), false)) |st| st.kind == .directory else |_| false,
                    else => false,
                };
                if (is_dir) try removeTree(child.slice()) else try sys.unlink(child.z());
            }
        }
        _ = try sys.check(std.os.linux.unlinkat(std.os.linux.AT.FDCWD, p.z(), std.os.linux.AT.REMOVEDIR));
    }
};

test "test folders are removed with what is in them" {
    const folder = try testing_dir.make("remove-tree");
    const inner = try sys.Path.join(&.{ folder.slice(), "a", "b" });
    try sys.makePath(inner.slice(), 0o700);
    for ([_][]const u8{ "first", "a/second", "a/b/third", "last" }) |leaf| {
        const file = try sys.Path.join(&.{ folder.slice(), leaf });
        try replace(file.slice(), "x");
    }
    try testing_dir.removeTree(folder.slice());
    try std.testing.expectError(error.NotFound, sys.open(folder.z(), .{ .ACCMODE = .RDONLY, .DIRECTORY = true }, 0));
    try testing_dir.removeTree(folder.slice());
}

test "a bare name is replaced in the current folder, through its own temporary file" {
    const folder = try testing_dir.make("private-relative");
    defer testing_dir.removeTree(folder.slice()) catch {};
    const here = try sys.open(".", .{ .ACCMODE = .RDONLY, .DIRECTORY = true }, 0);
    defer {
        _ = std.os.linux.fchdir(here);
        sys.close(here);
    }
    _ = try sys.check(std.os.linux.chdir(folder.z()));
    try replace("bare.json", "one");
    // A temporary name like the one an older tape used is never touched.
    try replace("bare.json.tmp", "theirs");
    try replace("bare.json", "two");
    var buf: [16]u8 = undefined;
    try std.testing.expectEqualStrings("two", try read("bare.json", &buf));
    try std.testing.expectEqualStrings("theirs", try read("bare.json.tmp", &buf));
}

test "a name as long as a name may be is replaced, whatever its letters" {
    const folder = try testing_dir.make("private-long");
    defer testing_dir.removeTree(folder.slice()) catch {};
    const most = std.os.linux.NAME_MAX;
    // "é" is two bytes: cut in the middle of one, some file systems would refuse the name.
    const accents: [most / 2][2]u8 = @splat("é".*);
    const plain: [most]u8 = @splat('n');
    var buf: [16]u8 = undefined;
    for ([_][]const u8{ &plain, std.mem.asBytes(&accents), plain[0 .. most - 21], plain[0 .. most - 20] }) |name| {
        const file = try sys.Path.join(&.{ folder.slice(), name });
        try replace(file.slice(), "one");
        try replace(file.slice(), "two");
        try std.testing.expectEqualStrings("two", try read(file.z(), &buf));
        try sys.unlink(file.z());
    }
    // Nothing else is left behind.
    _ = try sys.check(std.os.linux.unlinkat(std.os.linux.AT.FDCWD, folder.z(), std.os.linux.AT.REMOVEDIR));
    try sys.makePath(folder.slice(), 0o700);

    try std.testing.expectEqual(5, try tempCut("/a/bc", 4000, 21));
    // Between two letters, in the name and never in the folder.
    try std.testing.expectEqual(3 + 234, try tempCut("/a/" ++ plain, 4000, 21));
    const accented = "/a/ééééé";
    for ([_]usize{ 3, 4, 5, 12, 13, 14 }, [_]usize{ 3, 3, 5, 11, 13, 13 }) |room, cut| try std.testing.expectEqual(cut, try tempCut(accented, room + 21, 21));
    try std.testing.expectError(error.NameTooLong, tempCut("/folder/name", 7 + 21, 21));
}

/// Makes a FIFO for a test, or says it can't: Android's SELinux refuses one to the adb shell
/// (`mkfifo` there: permission denied), where these tests also run.
fn testFifo(path: [*:0]const u8) !bool {
    const rc = std.os.linux.mknodat(std.os.linux.AT.FDCWD, path, std.os.linux.S.IFIFO | 0o600, 0);
    if (@import("builtin").target.abi.isAndroid() and std.os.linux.errno(rc) == .ACCES) return false;
    _ = try sys.check(rc);
    return true;
}

test "where the disk takes no more, the file is the old one and nothing else is left" {
    const linux = std.os.linux;
    const folder = try testing_dir.make("private-full");
    defer testing_dir.removeTree(folder.slice()) catch {};
    const path = try sys.Path.join(&.{ folder.slice(), "notes" });
    try replace(path.slice(), "what was there");
    // In a copy of the process, as its limit for files can't be taken back: the write stops in the middle, as on a full disk.
    const child: i32 = @intCast(try sys.check(linux.fork()));
    if (child == 0) {
        const ignore: linux.Sigaction = .{ .handler = .{ .handler = linux.SIG.IGN }, .mask = linux.sigemptyset(), .flags = 0 };
        _ = linux.sigaction(.XFSZ, &ignore, null);
        const most: linux.rlimit = .{ .cur = 4096, .max = 4096 };
        if (linux.errno(linux.setrlimit(.FSIZE, &most)) != .SUCCESS) linux.exit_group(2);
        const much: [10_000]u8 = @splat('x');
        if (replace(path.slice(), &much)) linux.exit_group(3) else |_| {}
        if (replaceQuick(path.slice(), &much)) linux.exit_group(4) else |_| {}
        linux.exit_group(0);
    }
    var status: i32 = 0;
    _ = try sys.check(linux.waitpid(child, &status, 0));
    try std.testing.expectEqual(0, status);
    var buf: [32]u8 = undefined;
    try std.testing.expectEqualStrings("what was there", try read(path.z(), &buf));
    try sys.unlink(path.z());
    // Empty now, or it couldn't be removed: no half of the new one lies beside it.
    _ = try sys.check(linux.unlinkat(linux.AT.FDCWD, folder.z(), linux.AT.REMOVEDIR));
}

test "links, pipes and huge files are harmless" {
    const folder = try testing_dir.make("private-file");
    defer testing_dir.removeTree(folder.slice()) catch {};
    const victim = try sys.Path.join(&.{ folder.slice(), "victim" });
    const state = try sys.Path.join(&.{ folder.slice(), "state" });
    const state_tmp = try sys.Path.join(&.{ folder.slice(), "state.tmp" });
    try replace(victim.slice(), "untouched");
    _ = try sys.check(std.os.linux.symlinkat(victim.z(), std.os.linux.AT.FDCWD, state_tmp.z()));
    try replace(state.slice(), "new");
    var buf: [16]u8 = undefined;
    try std.testing.expectEqualStrings("new", try read(state.z(), buf[0..10]));
    try std.testing.expectEqualStrings("untouched", try read(victim.z(), buf[0..16]));
    try std.testing.expectError(error.TooLarge, read(victim.z(), buf[0..4]));
    // The old fixed temporary name is left as it was: still a link, its target untouched.
    try std.testing.expectEqual(sys.Kind.link, (try sys.stat(state_tmp.z(), false)).kind);
    const pipe = try sys.Path.join(&.{ folder.slice(), "pipe" });
    if (!try testFifo(pipe.z())) return;
    try std.testing.expectError(error.NotAFile, read(pipe.z(), buf[0..10]));
    // No reader, so the kernel refuses to open it at all: any error will do.
    if (forLock(pipe.z())) |fd| {
        sys.close(fd);
        return error.TestUnexpectedResult;
    } else |_| {}
}

test "a file read into memory is sized by itself, and says which version it was" {
    const gpa = std.testing.allocator;
    const folder = try testing_dir.make("private-read-alloc");
    defer testing_dir.removeTree(folder.slice()) catch {};
    const path = try sys.Path.join(&.{ folder.slice(), "f" });
    var seen: sys.Version = .unknown;
    try std.testing.expectError(error.NotFound, readAlloc(gpa, path.z(), 64, &seen));
    try std.testing.expect(seen == .absent);
    var wrote: sys.Version = .unknown;
    try replaceSeen(path.slice(), "twelve bytes", &wrote);
    const got = try readAlloc(gpa, path.z(), 64, &seen);
    defer gpa.free(got);
    try std.testing.expectEqualStrings("twelve bytes", got);
    try std.testing.expect(seen.same(wrote));
    try std.testing.expect(seen.same(sys.versionAt(path.z())));
    try std.testing.expectError(error.TooLarge, readAlloc(gpa, path.z(), 11, null));
    const exact = try readAlloc(gpa, path.z(), 12, null);
    gpa.free(exact);
    const pipe = try sys.Path.join(&.{ folder.slice(), "pipe" });
    if (try testFifo(pipe.z())) try std.testing.expectError(error.NotAFile, readAlloc(gpa, pipe.z(), 64, null));
    // Never the same as anything: what couldn't be read.
    try std.testing.expect(!(sys.Version{ .unknown = {} }).same(.unknown));
}

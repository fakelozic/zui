//! Which icon is in which folder of a theme, without asking for every file: one name that no theme has took 3000 questions and up
//! to 7 ms. Most themes come with an index (icon-theme.cache, which GTK's tools write), which answers with five small reads. It is
//! not mapped: a mapped file that somebody makes shorter ends the program. Where there is none, or an old one, the folders are
//! listed once, and a byte or so is kept for each file.

const std = @import("std");
const os = @import("os");
const sys = os.sys;
const linux = sys.linux;

/// One of a theme's folders, as far as this needs to know it.
pub const Folder = struct {
    /// Relative to the theme's.
    path: []const u8,
    /// When something in it last changed, in seconds.
    changed: i64,
    /// Its number in the index. Set by `Names.of`.
    number: u16 = none,

    const none = std.math.maxInt(u16);
};

/// What is known about one theme in one place.
pub const Names = union(enum) {
    /// Nothing: every file has to be asked for.
    unknown,
    index: Index,
    sieve: Sieve,

    /// For the folders `f` of the theme in `root`. Close it after use. What stays is from `a`. `by_index` is
    /// whether to believe an index.
    pub fn of(a: std.mem.Allocator, temp: std.mem.Allocator, root: []const u8, f: []Folder, by_index: bool) error{OutOfMemory}!Names {
        if (f.len == 0) return .{ .sieve = .{ .bits = &.{} } };
        if (by_index) if (try Index.open(temp, root, f)) |x| return .{ .index = x };
        return if (try Sieve.of(a, temp, root, f)) |s| .{ .sieve = s } else .unknown;
    }

    /// Lets go of the file.
    pub fn close(n: *Names) void {
        if (n.* == .index) sys.close(n.index.fd);
        n.* = .unknown;
    }

    /// What is asked about one name: first `look`, then `in` for each folder.
    pub const Asked = struct {
        of: *const Names,
        name: []const u8,
        /// The folders the index names.
        numbers: [64]u16 = undefined,
        /// Null when it could be in any.
        many: ?usize = null,

        /// False when it is surely not in folder `i`, which is `f`.
        pub fn in(k: *const Asked, i: usize, f: Folder) bool {
            return switch (k.of.*) {
                .unknown => true,
                .index => if (k.many) |n| std.mem.findScalar(u16, k.numbers[0..n], f.number) != null else true,
                .sieve => |s| s.may(i, k.name),
            };
        }
    };

    /// Looks `name` up, an icon's without its ending.
    pub fn look(n: *const Names, name: []const u8) Asked {
        var k: Asked = .{ .of = n, .name = name };
        if (n.* == .index) k.many = n.index.find(name, &k.numbers) catch null;
        return k;
    }
};

/// icon-theme.cache, all numbers with the large part first: a table of names by their hash, each with the folders it is in
/// (gtk/docs/iconcache.txt).
const Index = struct {
    fd: sys.fd_t,
    table: u32,
    buckets: u32,

    const Bad = error{Bad};
    /// A theme has fewer folders, and the list of their paths is shorter.
    const most_folders = 8192;
    const most_paths = 1 << 20;
    /// As many names may share a bucket, and no file makes this go on for ever.
    const most_steps = 64;

    fn open(temp: std.mem.Allocator, root: []const u8, f: []Folder) error{OutOfMemory}!?Index {
        const path = sys.Path.join(&.{ root, "icon-theme.cache" }) catch return null;
        const fd = sys.open(path.z(), .{ .ACCMODE = .RDONLY, .CLOEXEC = true, .NONBLOCK = true }, 0) catch return null;
        return (read(temp, fd, root, f) catch |e| {
            sys.close(fd);
            return if (e == error.OutOfMemory) error.OutOfMemory else null;
        });
    }

    fn read(temp: std.mem.Allocator, fd: sys.fd_t, root: []const u8, f: []Folder) (Bad || error{OutOfMemory})!Index {
        const s, const print = sys.fstatFingerprint(fd) catch return error.Bad;
        if (s.kind != .file) return error.Bad;
        const written = @divFloor(print.mtime_ns, std.time.ns_per_s);
        // Older than the theme, or than one of its folders: somebody put an icon there and told nobody.
        const at_root = sys.Path.from(root) catch return error.Bad;
        _, const place = sys.statFingerprint(at_root.z()) catch return error.Bad;
        if (@divFloor(place.mtime_ns, std.time.ns_per_s) > written) return error.Bad;
        for (f) |one| if (one.changed > written) return error.Bad;
        const head = try words(3, fd, 0);
        if (head[0] >> 16 != 1) return error.Bad;
        const x: Index = .{ .fd = fd, .table = head[1], .buckets = (try words(1, fd, head[1]))[0] };
        if (x.buckets == 0) return error.Bad;

        const count = (try words(1, fd, head[2]))[0];
        if (count > most_folders) return error.Bad;
        const places = try temp.alloc(u32, count);
        defer temp.free(places);
        try all(fd, std.mem.sliceAsBytes(places), @as(u64, head[2]) + 4);
        var first: u32 = std.math.maxInt(u32);
        var last: u32 = 0;
        for (places) |*p| {
            p.* = std.mem.bigToNative(u32, p.*);
            first = @min(first, p.*);
            last = @max(last, p.*);
        }
        for (f) |*one| one.number = Folder.none;
        if (count == 0) return x;
        if (last - first > most_paths) return error.Bad;
        const text = try temp.alloc(u8, last - first + 256);
        defer temp.free(text);
        const got = try some(fd, text, first);
        // Both are mostly in the same order.
        var next: usize = 0;
        for (places, 0..) |p, number| {
            const rest = got[@min(p - first, got.len)..];
            const name = rest[0 .. std.mem.findScalar(u8, rest, 0) orelse continue];
            for (0..f.len) |_| {
                const one = &f[next];
                next = if (next + 1 == f.len) 0 else next + 1;
                if (!std.mem.eql(u8, one.path, name)) continue;
                one.number = @intCast(number);
                break;
            }
        }
        return x;
    }

    /// The numbers of the folders `name` is in, into `out`: how many.
    fn find(x: Index, name: []const u8, out: []u16) Bad!usize {
        var h: u32 = 0;
        // Its letters are signed in C, and the first counts like the rest.
        for (name) |c| h = (h << 5) -% h +% @as(u32, @bitCast(@as(i32, @as(i8, @bitCast(c)))));
        var at = (try words(1, x.fd, @as(u64, x.table) + 4 + 4 * @as(u64, h % x.buckets)))[0];
        for (0..most_steps) |_| {
            if (at == std.math.maxInt(u32)) return 0;
            const icon = try words(3, x.fd, at);
            var buf: [256]u8 = undefined;
            if (name.len >= buf.len) return error.Bad;
            const here = try some(x.fd, buf[0 .. name.len + 1], icon[1]);
            if (here.len == name.len + 1 and here[name.len] == 0 and std.mem.eql(u8, here[0..name.len], name)) {
                const count = (try words(1, x.fd, icon[2]))[0];
                if (count > out.len) return error.Bad;
                var list: [64 * 2]u32 = undefined;
                const two = list[0 .. 2 * @as(usize, count)];
                try all(x.fd, std.mem.sliceAsBytes(two), @as(u64, icon[2]) + 4);
                for (out[0..count], 0..) |*o, i| o.* = @intCast(std.mem.bigToNative(u32, two[2 * i]) >> 16);
                return count;
            }
            at = icon[0];
        }
        return error.Bad;
    }

    fn words(comptime n: usize, fd: sys.fd_t, at: u64) Bad![n]u32 {
        var v: [n]u32 = undefined;
        try all(fd, std.mem.sliceAsBytes(&v), at);
        for (&v) |*one| one.* = std.mem.bigToNative(u32, one.*);
        return v;
    }
    fn all(fd: sys.fd_t, buf: []u8, at: u64) Bad!void {
        if ((try some(fd, buf, at)).len != buf.len) return error.Bad;
    }
    fn some(fd: sys.fd_t, buf: []u8, at: u64) Bad![]u8 {
        var n: usize = 0;
        while (n < buf.len) {
            const got = sys.check(linux.pread(fd, buf[n..].ptr, buf.len - n, @intCast(at + n))) catch return error.Bad;
            if (got == 0) break;
            n += got;
        }
        return buf[0..n];
    }
};

/// Says for sure that a name isn't in a folder, and nearly always when it is not (a Bloom filter: four of ten bits for a name; one
/// in eighty is asked for in vain).
const Sieve = struct {
    bits: []u32,

    const each = 4;
    /// More files than any theme has.
    const most = 1 << 20;

    fn of(a: std.mem.Allocator, temp: std.mem.Allocator, root: []const u8, f: []const Folder) error{OutOfMemory}!?Sieve {
        var found: std.ArrayList(u64) = .empty;
        defer found.deinit(temp);
        const listed = 32 << 10;
        const buf = try temp.alignedAlloc(u8, .@"8", listed);
        defer temp.free(buf);
        for (f, 0..) |one, i| {
            const path = sys.Path.join(&.{ root, one.path }) catch return null;
            const dir = sys.open(path.z(), .{ .ACCMODE = .RDONLY, .DIRECTORY = true, .CLOEXEC = true }, 0) catch return null;
            defer sys.close(dir);
            while (true) {
                const n = sys.check(linux.getdents64(dir, buf.ptr, listed)) catch return null;
                if (n == 0) break;
                var at: usize = 0;
                while (at < n) {
                    const entry: *align(1) linux.dirent64 = @ptrCast(&buf[at]);
                    const name = std.mem.sliceTo(@as([*:0]const u8, @ptrCast(&buf[at + @offsetOf(linux.dirent64, "name")])), 0);
                    at += entry.reclen;
                    const dot = std.mem.findScalarLast(u8, name, '.') orelse continue;
                    if (dot == 0) continue;
                    if (found.items.len == most) return null;
                    try found.append(temp, key(i, name[0..dot]));
                }
            }
        }
        const bits = try a.alloc(u32, found.items.len * 10 / 32 + 1);
        @memset(bits, 0);
        const s: Sieve = .{ .bits = bits };
        for (found.items) |k| for (0..each) |i| {
            const b = s.bit(k, i);
            bits[b >> 5] |= @as(u32, 1) << @truncate(b);
        };
        return s;
    }

    fn may(s: Sieve, folder: usize, name: []const u8) bool {
        if (s.bits.len == 0) return false;
        const k = key(folder, name);
        for (0..each) |i| {
            const b = s.bit(k, i);
            if (s.bits[b >> 5] >> @truncate(b) & 1 == 0) return false;
        }
        return true;
    }

    fn key(folder: usize, name: []const u8) u64 {
        return std.hash.Wyhash.hash(folder, name);
    }
    fn bit(s: Sieve, k: u64, i: usize) usize {
        const low: u32 = @truncate(k);
        const step: u32 = @truncate(k >> 32);
        return @intCast(@as(u64, low +% step *% @as(u32, @intCast(i))) * (s.bits.len * 32) >> 32);
    }
};

const testing = std.testing;

/// An index as GTK's tool writes it, for a test: each name with the numbers of its folders.
fn made(a: std.mem.Allocator, folders: []const []const u8, icons: []const struct { []const u8, []const u16 }) ![]u8 {
    var b: std.ArrayList(u8) = .empty;
    const put = struct {
        fn word(l: *std.ArrayList(u8), al: std.mem.Allocator, v: u32) !void {
            try l.appendSlice(al, &std.mem.toBytes(std.mem.nativeToBig(u32, v)));
        }
        fn set(l: *std.ArrayList(u8), at: usize, v: usize) void {
            l.items[at..][0..4].* = std.mem.toBytes(std.mem.nativeToBig(u32, @intCast(v)));
        }
    };
    const buckets = 3;
    for ([_]u32{ 1 << 16, 12, 0, buckets }) |v| try put.word(&b, a, v);
    for (0..buckets) |_| try put.word(&b, a, std.math.maxInt(u32));
    for (icons) |icon| {
        var h: u32 = 0;
        for (icon[0]) |c| h = h *% 31 +% c;
        const slot = 16 + 4 * (h % buckets);
        const at = b.items.len;
        try b.appendSlice(a, b.items[slot..][0..4]);
        put.set(&b, slot, at);
        try put.word(&b, a, 0);
        try put.word(&b, a, 0);
        put.set(&b, at + 4, b.items.len);
        try b.appendSlice(a, icon[0]);
        try b.append(a, 0);
        while (b.items.len % 4 != 0) try b.append(a, 0);
        put.set(&b, at + 8, b.items.len);
        try put.word(&b, a, @intCast(icon[1].len));
        for (icon[1]) |f| {
            try put.word(&b, a, @as(u32, f) << 16 | 4);
            try put.word(&b, a, 0);
        }
    }
    put.set(&b, 8, b.items.len);
    const list = b.items.len;
    try put.word(&b, a, @intCast(folders.len));
    for (folders) |_| try put.word(&b, a, 0);
    for (folders, 0..) |f, i| {
        put.set(&b, list + 4 + 4 * i, b.items.len);
        try b.appendSlice(a, f);
        try b.append(a, 0);
    }
    return b.items;
}

test "an index says where an icon is, and a damaged or an old one is never believed" {
    const theme = @import("theme.zig");
    var fx = try theme.Fixture.create("icon-names");
    defer fx.destroy();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_][]const u8{ "T/16/a.png", "T/16/b.svg", "T/32/a.png" }) |f| try fx.file(f, "x");
    const root = fx.abs("T");
    defer testing.allocator.free(root);
    var folders = [_]Folder{ .{ .path = "16", .changed = 0 }, .{ .path = "32", .changed = 0 } };

    // Without an index, from the folders.
    {
        var n: Names = try .of(a, testing.allocator, root, &folders, true);
        defer n.close();
        try testing.expect(n == .sieve);
        for ([_]struct { []const u8, bool, bool }{ .{ "a", true, true }, .{ "b", true, false }, .{ "c", false, false } }) |w| {
            const k = n.look(w[0]);
            try testing.expectEqual(w[1], k.in(0, folders[0]));
            try testing.expectEqual(w[2], k.in(1, folders[1]));
        }
    }
    const good = try made(a, &.{ "more", "32", "16" }, &.{ .{ "a", &.{ 1, 2 } }, .{ "b", &.{2} }, .{ "dd", &.{} }, .{ "e\xc3\xa4", &.{0} } });
    try fx.file("T/icon-theme.cache", good);
    {
        var n: Names = try .of(a, testing.allocator, root, &folders, true);
        defer n.close();
        try testing.expect(n == .index);
        for ([_]struct { []const u8, bool, bool }{ .{ "a", true, true }, .{ "b", true, false }, .{ "c", false, false }, .{ "dd", false, false } }) |w| {
            const k = n.look(w[0]);
            try testing.expect(k.many != null);
            try testing.expectEqual(w[1], k.in(0, folders[0]));
            try testing.expectEqual(w[2], k.in(1, folders[1]));
        }
    }
    // Something came into a folder after it was written.
    {
        var later = folders;
        later[1].changed = std.math.maxInt(i64);
        var n: Names = try .of(a, testing.allocator, root, &later, true);
        defer n.close();
        try testing.expect(n == .sieve);
    }
    var prng: std.Random.DefaultPrng = .init(2027_01_01);
    const r = prng.random();
    for (0..400) |_| {
        const bad = try testing.allocator.dupe(u8, good);
        defer testing.allocator.free(bad);
        for (0..r.intRangeAtMost(usize, 1, 5)) |_| bad[r.uintLessThan(usize, bad.len)] = if (r.boolean()) r.int(u8) else 0xff;
        try fx.file("T/icon-theme.cache", bad[0..if (r.boolean()) bad.len else r.uintLessThan(usize, bad.len)]);
        var n: Names = try .of(testing.failing_allocator, testing.allocator, root, folders[0..0], true);
        n.close();
        n = Names.of(a, testing.allocator, root, &folders, true) catch unreachable;
        defer n.close();
        for ([_][]const u8{ "a", "b", "c", "e\xc3\xa4" }) |name| {
            const k = n.look(name);
            _ = k.in(0, folders[0]);
        }
    }
}

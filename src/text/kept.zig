//! fontconfig's answers, kept between starts for `desktop.load`: asking costs each app about 9 ms
//! at every start (42 on a processor that was asleep), and the answer is nearly always the same.
//!
//! One small file, `zui/fonts` in the person's cache folder, is shared by all of a person's zui
//! apps: a line for each question (a fontconfig pattern) with the file that was its answer, and which
//! face of it. The
//! answers are used only while everything they came from is as it was:
//!
//! - fontconfig's settings, its own caches and the folders fonts are in. Whatever installs a font
//!   touches one of these, or the next program to use fontconfig does. All of it is looked at with
//!   a few `statx` calls, some 20 µs.
//! - the font file itself, and the variables that change what fontconfig answers.
//! - and for a day at most, for anything the rest doesn't show.
//!
//! The question holds the desktop's settings, so another font chosen there is a new question. A file
//! that is damaged, or from another version, is as good as none. Deleting it is always safe.

const std = @import("std");
const os = @import("os");

const sys = os.sys;
const Hash = std.hash.Wyhash;

/// How long an answer is believed.
const day_ns: u64 = std.time.ns_per_day;
/// The most the file may be: some 80 answers.
const max_bytes = 16384;
/// The most a list may be: some 200 fonts.
pub const max_long = 16384;
const mark = "zui fonts 2";

/// One answer: a font file and its family's name.
pub const Answer = struct {
    /// The question's number (`Kept.question`).
    question: u64,
    path: []const u8,
    /// Which face of the file: above 0 in a collection.
    index: u16 = 0,
    family: []const u8,
    /// The font file as it was when the answer came (`versionOf`).
    version: u64,
};

/// The answers that hold now.
pub const Kept = struct {
    /// Null: nowhere to keep them.
    file: ?sys.Path = null,
    /// What the answers depend on, as it is now.
    stamp: u64 = 0,
    /// When the oldest of them came, on the wall clock.
    since: u64 = 0,
    /// The variables fontconfig answers by.
    said: u64 = 0,
    buf: [max_bytes]u8 = undefined,
    /// Where the answers' lines are in `buf`.
    from: usize = 0,
    to: usize = 0,

    /// Reads the file. `now` is the wall clock (`os.sys.wallNs`).
    pub fn open(k: *Kept, env: sys.Environ, now: u64) void {
        k.* = .{ .since = now };
        const folder = (sys.appFolder(env, "XDG_CACHE_HOME", ".cache", "zui") catch return) orelse return;
        k.file = sys.Path.join(&.{ folder.slice(), "fonts" }) catch return;
        k.stamp = stampOf(env);
        k.said = saidOf(env);
        const text = os.private_file.read(k.file.?.z(), &k.buf) catch return;
        const head, const lines = std.mem.cutScalar(u8, text, '\n') orelse return;
        // The mark, a check of the rest, what the answers depend on, and when they came.
        if (!std.mem.startsWith(u8, head, mark ++ " ")) return;
        const check, const rest = std.mem.cutScalar(u8, head[mark.len + 1 ..], ' ') orelse return;
        const stamp, const time = std.mem.cutScalar(u8, rest, ' ') orelse return;
        if (number(check) != Hash.hash(3, text[mark.len + 1 + check.len ..])) return;
        const since = number(time) orelse return;
        if (number(stamp) != k.stamp or since > now or now - since > day_ns) return;
        k.since = since;
        k.from = text.len - lines.len;
        k.to = text.len;
    }

    /// A pattern's number: with the variables that change its answer.
    pub fn question(k: *const Kept, pattern: []const u8) u64 {
        return Hash.hash(k.said, pattern);
    }

    /// The answer to `asked`, if there is one. It points into `k`. Whoever uses it sees that the
    /// file still is that version.
    pub fn find(k: *const Kept, asked: u64) ?Answer {
        var lines = std.mem.splitScalar(u8, k.buf[k.from..k.to], '\n');
        while (lines.next()) |line| {
            const a = answerOf(line) orelse continue;
            if (a.question == asked) return a;
        }
        return null;
    }

    /// Adds `fresh` and writes the file. Answers it doesn't have room for are left out, the oldest
    /// first. Failing is harmless: they are asked for again.
    pub fn add(k: *const Kept, fresh: []const Answer) void {
        const file = k.file orelse return;
        var out: [max_bytes]u8 = undefined;
        // The check goes in once the rest is known; it is always 16 digits.
        const start = mark.len + 1 + 16;
        var w: std.Io.Writer = .fixed(out[start..]);
        w.print(" {x} {x}\n", .{ k.stamp, k.since }) catch return;
        for (fresh) |a| {
            // A name that would break the line isn't kept.
            if (std.mem.findAny(u8, a.path, "\t\n") != null or std.mem.findAny(u8, a.family, "\t\n") != null) continue;
            put(&w, "{x} {x} {x} {s}\t{s}\n", .{ a.question, a.version, a.index, a.family, a.path });
        }
        var lines = std.mem.splitScalar(u8, k.buf[k.from..k.to], '\n');
        next: while (lines.next()) |line| {
            const old = answerOf(line) orelse continue;
            for (fresh) |a| if (a.question == old.question) continue :next;
            put(&w, "{s}\n", .{line});
        }
        const rest = w.buffered();
        _ = std.fmt.bufPrint(out[0..start], mark ++ " {x:0>16}", .{Hash.hash(3, rest)}) catch return;
        sys.makePath(file.parent().?, 0o700) catch return;
        os.private_file.replaceQuick(file.slice(), out[0 .. start + rest.len]) catch {};
    }

    /// Writes all of a line or none of it.
    fn put(w: *std.Io.Writer, comptime fmt: []const u8, args: anytype) void {
        const had = w.end;
        w.print(fmt, args) catch {
            w.end = had;
        };
    }
};

/// The variables fontconfig answers by, as one number.
fn saidOf(env: sys.Environ) u64 {
    var h: Hash = .init(2);
    for ([_][]const u8{ "FONTCONFIG_FILE", "FONTCONFIG_PATH", "FONTCONFIG_SYSROOT", "FC_LANG", "LC_ALL", "LC_CTYPE", "LANG" }) |name| {
        h.update(env.get(name) orelse "");
        h.update("\n");
    }
    return h.final();
}

/// One long answer in a file of its own: all the fonts of the machine in the order fontconfig would use them. It
/// holds as long as the others do.
pub const Long = struct {
    file: sys.Path,
    now: u64,
    /// What it depends on, the question included.
    stamp: u64,

    const long_mark = "zui font list 1";

    /// Null: nowhere to keep it.
    pub fn of(env: sys.Environ, name: []const u8, now: u64, asked: []const u8) ?Long {
        const folder = (sys.appFolder(env, "XDG_CACHE_HOME", ".cache", "zui") catch return null) orelse return null;
        const file = sys.Path.join(&.{ folder.slice(), name }) catch return null;
        return .{ .file = file, .now = now, .stamp = Hash.hash(stampOf(env) ^ saidOf(env), asked) };
    }

    /// The answer, if it is kept and holds. In `buf`.
    pub fn read(l: *const Long, buf: []u8) ?[]const u8 {
        const text = os.private_file.read(l.file.z(), buf) catch return null;
        const head, const rest = std.mem.cutScalar(u8, text, '\n') orelse return null;
        if (!std.mem.startsWith(u8, head, long_mark ++ " ")) return null;
        const check, const more = std.mem.cutScalar(u8, head[long_mark.len + 1 ..], ' ') orelse return null;
        const stamp, const time = std.mem.cutScalar(u8, more, ' ') orelse return null;
        if (number(check) != Hash.hash(3, text[long_mark.len + 1 + check.len ..])) return null;
        const since = number(time) orelse return null;
        if (number(stamp) != l.stamp or since > l.now or l.now - since > day_ns) return null;
        return rest;
    }

    /// Keeps `text`. Failing is harmless: it is asked for again.
    pub fn write(l: *const Long, text: []const u8) void {
        var out: [max_long]u8 = undefined;
        const start = long_mark.len + 1 + 16;
        var w: std.Io.Writer = .fixed(out[start..]);
        w.print(" {x} {x}\n{s}", .{ l.stamp, l.now, text }) catch return;
        const rest = w.buffered();
        _ = std.fmt.bufPrint(out[0..start], long_mark ++ " {x:0>16}", .{Hash.hash(3, rest)}) catch return;
        sys.makePath(l.file.parent().?, 0o700) catch return;
        os.private_file.replaceQuick(l.file.slice(), out[0 .. start + rest.len]) catch {};
    }
};

/// Which version of a file this is, as a number; null when it isn't there.
pub fn versionOf(path: [*:0]const u8) ?u64 {
    return switch (sys.versionAt(path)) {
        .file => |f| Hash.hash(1, std.mem.asBytes(&[4]u64{ f.ino, f.size, @bitCast(f.mtime_ns), @bitCast(f.ctime_ns) })),
        else => null,
    };
}

fn number(text: []const u8) ?u64 {
    return std.fmt.parseInt(u64, text, 16) catch null;
}

/// A line: the question, the file's version, the face in it, the family, a tab and the path.
fn answerOf(line: []const u8) ?Answer {
    const asked, const a = std.mem.cutScalar(u8, line, ' ') orelse return null;
    const version, const b = std.mem.cutScalar(u8, a, ' ') orelse return null;
    const index, const c = std.mem.cutScalar(u8, b, ' ') orelse return null;
    const family, const path = std.mem.cutScalar(u8, c, '\t') orelse return null;
    return .{ .question = number(asked) orelse return null, .version = number(version) orelse return null, .index = std.math.cast(u16, number(index) orelse return null) orelse return null, .family = family, .path = path };
}

/// The versions of everything that decides which font is found, as one number.
fn stampOf(env: sys.Environ) u64 {
    var h: Hash = .init(1);
    for ([_][]const u8{
        "/etc/fonts",            "/etc/fonts/fonts.conf",     "/etc/fonts/local.conf", "/etc/fonts/conf.d",
        "/var/cache/fontconfig", "/usr/lib/fontconfig/cache", "/usr/share/fonts",      "/usr/local/share/fonts",
    }) |path| look(&h, &.{path});
    if (env.get("FONTCONFIG_FILE")) |file| look(&h, &.{file});
    if (env.folder("HOME")) |home| for ([_][]const u8{ ".fonts", ".fonts.conf", ".fonts.conf.d", ".fontconfig" }) |rest| look(&h, &.{ home, rest });
    inline for (.{
        .{ "XDG_CONFIG_HOME", ".config", .{ "fontconfig", "fontconfig/fonts.conf", "fontconfig/conf.d" } },
        .{ "XDG_CACHE_HOME", ".cache", .{"fontconfig"} },
        .{ "XDG_DATA_HOME", ".local/share", .{"fonts"} },
    }) |base| inline for (base[2]) |rest| {
        if (sys.appFolder(env, base[0], base[1], rest) catch null) |path| look(&h, &.{path.slice()});
    };
    return h.final();
}

fn look(h: *Hash, parts: []const []const u8) void {
    const path = sys.Path.join(parts) catch return;
    const version: u64 = versionOf(path.z()) orelse 0;
    h.update(std.mem.asBytes(&version));
}

const testing = std.testing;

/// A home of its own.
const Home = struct {
    dir: sys.Path,
    vars: [2][4200]u8 = undefined,
    block: [2:null]?[*:0]const u8 = @splat(null),

    fn init(h: *Home, name: []const u8) !void {
        h.* = .{ .dir = try os.private_file.testing_dir.make(name) };
        h.block[0] = (try std.fmt.bufPrintSentinel(&h.vars[0], "HOME={s}", .{h.dir.slice()}, 0)).ptr;
        try h.lang("C");
    }

    fn lang(h: *Home, l: []const u8) !void {
        h.block[1] = (try std.fmt.bufPrintSentinel(&h.vars[1], "LANG={s}", .{l}, 0)).ptr;
    }

    fn path(h: *const Home, rest: []const u8) sys.Path {
        return sys.Path.join(&.{ h.dir.slice(), rest }) catch unreachable;
    }

    fn deinit(h: *Home) void {
        os.private_file.testing_dir.removeTree(h.dir.slice()) catch {};
    }
};

test "answers are kept, added to and found again, and no others" {
    var home: Home = undefined;
    try home.init("kept-add");
    defer home.deinit();
    const env: sys.Environ = .{ .block = &home.block };
    var k: Kept = undefined;
    k.open(env, 100);
    const one = k.question("Inter:weight=bold");
    const two = k.question("Hack:weight=bold");
    try testing.expect(one != two and k.find(one) == null);
    k.add(&.{.{ .question = one, .path = "/a b/c.ttf", .index = 12, .family = "In ter", .version = 7 }});
    k.open(env, 200);
    try testing.expectEqual(100, k.since);
    k.add(&.{.{ .question = two, .path = "/d.ttf", .family = "", .version = 8 }});
    k.open(env, 300);
    const a = k.find(one).?;
    try testing.expectEqualStrings("/a b/c.ttf", a.path);
    try testing.expectEqualStrings("In ter", a.family);
    try testing.expectEqual(7, a.version);
    try testing.expectEqual(12, a.index);
    try testing.expectEqual(0, k.find(two).?.index);
    try testing.expectEqualStrings("/d.ttf", k.find(two).?.path);
    try testing.expect(k.find(one +% 1) == null);
    // A new answer takes the old one's place.
    k.add(&.{.{ .question = one, .path = "/new.ttf", .family = "N", .version = 9 }});
    k.open(env, 300);
    try testing.expectEqualStrings("/new.ttf", k.find(one).?.path);
    try testing.expectEqualStrings("/d.ttf", k.find(two).?.path);
    // Another language is another question.
    try home.lang("ja_JP.UTF-8");
    k.open(env, 300);
    try testing.expect(k.question("Inter:weight=bold") != one);
}

test "answers go when a font, a setting or a day has come, and when the file is damaged" {
    var home: Home = undefined;
    try home.init("kept-stale");
    defer home.deinit();
    const env: sys.Environ = .{ .block = &home.block };
    var k: Kept = undefined;
    const keep: Answer = .{ .question = 5, .path = "/f.ttf", .family = "F", .version = 1 };
    // A user's font, fontconfig's cache after an install, its settings: each a new or changed entry.
    for ([_][]const u8{ ".local/share/fonts", ".fonts", ".cache/fontconfig", ".config/fontconfig", ".config/fontconfig/conf.d" }) |folder| {
        k.open(env, 1000);
        k.add(&.{keep});
        k.open(env, 1000);
        try testing.expect(k.find(5) != null);
        try sys.makePath(home.path(folder).slice(), 0o700);
        k.open(env, 1000);
        try testing.expect(k.find(5) == null);
    }
    k.add(&.{keep});
    try os.private_file.replace(home.path(".local/share/fonts/new.ttf").slice(), "x");
    k.open(env, 1000);
    try testing.expect(k.find(5) == null);

    // Settings of the person's own, named by the environment.
    const own = home.path("own.conf");
    var said: [4200]u8 = undefined;
    const named = [_:null]?[*:0]const u8{ home.block[0], home.block[1], try std.fmt.bufPrintSentinel(&said, "FONTCONFIG_FILE={s}", .{own.slice()}, 0) };
    const own_env: sys.Environ = .{ .block = &named };
    k.open(own_env, 1000);
    k.add(&.{keep});
    k.open(own_env, 1000);
    try testing.expect(k.find(5) != null);
    try os.private_file.replace(own.slice(), "x");
    k.open(own_env, 1000);
    try testing.expect(k.find(5) == null);

    k.open(env, 1000);
    k.add(&.{keep});
    k.open(env, 1000 + day_ns);
    try testing.expect(k.find(5) != null);
    k.open(env, 1001 + day_ns);
    try testing.expect(k.find(5) == null);
    // The clock was set back.
    k.open(env, 999);
    try testing.expect(k.find(5) == null);

    // Any byte wrong, or any length cut off.
    var buf: [max_bytes]u8 = undefined;
    const file = home.path(".cache/zui/fonts");
    const good = try os.private_file.read(file.z(), &buf);
    for (0..good.len) |i| {
        good[i] ^= 1;
        try os.private_file.replaceQuick(file.slice(), good);
        good[i] ^= 1;
        k.open(env, 1000);
        try testing.expect(k.find(5) == null);
        try os.private_file.replaceQuick(file.slice(), good[0..i]);
        k.open(env, 1000);
        try testing.expect(k.find(5) == null);
    }
    try os.private_file.replaceQuick(file.slice(), good);
    k.open(env, 1000);
    try testing.expect(k.find(5) != null);
}

test "more answers than fit: the newest stay, and names that would break a line are left out" {
    var home: Home = undefined;
    try home.init("kept-full");
    defer home.deinit();
    const env: sys.Environ = .{ .block = &home.block };
    var k: Kept = undefined;
    const long: [900]u8 = @splat('p');
    for (0..30) |i| {
        k.open(env, 1000);
        k.add(&.{.{ .question = i, .path = &long, .family = "F", .version = 1 }});
    }
    k.open(env, 1000);
    try testing.expect(k.find(29) != null and k.find(25) != null and k.find(0) == null);
    k.add(&.{ .{ .question = 50, .path = "/a\nb", .family = "F", .version = 1 }, .{ .question = 51, .path = "/a", .family = "F\tG", .version = 1 } });
    k.open(env, 1000);
    try testing.expect(k.find(50) == null and k.find(51) == null and k.find(29) != null);
}

test "without a home there is nothing to keep, and a folder in the file's place is harmless" {
    var k: Kept = undefined;
    k.open(.empty, 1000);
    try testing.expect(k.file == null and k.find(1) == null);
    k.add(&.{.{ .question = 1, .path = "/f", .family = "F", .version = 1 }});
    var home: Home = undefined;
    try home.init("kept-folder");
    defer home.deinit();
    const env: sys.Environ = .{ .block = &home.block };
    try sys.makePath(home.path(".cache/zui/fonts").slice(), 0o700);
    k.open(env, 1000);
    k.add(&.{.{ .question = 1, .path = "/f", .family = "F", .version = 1 }});
    k.open(env, 1000);
    try testing.expect(k.find(1) == null);
}

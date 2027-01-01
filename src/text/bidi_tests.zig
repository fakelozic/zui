//! Unicode's two test files for the direction of text, and what is quick about it.

const std = @import("std");
const testing = std.testing;
const builtin = @import("builtin");
const bidi = @import("bidi.zig");
const tables = @import("bidi_tables.zig");
const unicode = @import("unicode.zig");

/// The files are 15 MB, so they aren't with zui: Fedora's `unicode-ucd` has them. Without them, or with those of
/// another version, the tests that read them are skipped.
fn unicodeFile(comptime name: []const u8) ![]const u8 {
    const data = std.Io.Dir.cwd().readFileAlloc(testing.io, "/usr/share/unicode/ucd/" ++ name, testing.allocator, .limited(32 << 20)) catch return error.SkipZigTest;
    errdefer testing.allocator.free(data);
    if (std.mem.find(u8, data[0..@min(100, data.len)], "-18.0.0.txt") == null) return error.SkipZigTest;
    return data;
}

/// In debug mode one line in so many: all of them take 20 seconds there and one in the others.
const each: usize = if (builtin.mode == .debug) 16 else 1;

/// Compares levels and the order with what a file says. `want` has null for what rule X9 takes out.
fn expectLine(codes: []const u21, base: bidi.Level, want: []const ?u8, seen: []const usize) !void {
    var got: [200]bidi.Level = undefined;
    bidi.levels(codes, base, got[0..codes.len]);
    var kept: [200]bidi.Level = undefined;
    var from: [200]usize = undefined;
    var n: usize = 0;
    for (want, got[0..codes.len], 0..) |w, g, i| {
        const level = w orelse continue;
        try testing.expectEqual(level, g);
        kept[n] = g;
        from[n] = i;
        n += 1;
    }
    var places: [200]u16 = undefined;
    bidi.order(kept[0..n], places[0..n]);
    try testing.expectEqual(seen.len, n);
    for (seen, places[0..n]) |s, p| try testing.expectEqual(s, from[p]);
}

fn numbers(text: []const u8, buf: []usize) ![]usize {
    var n: usize = 0;
    var it = std.mem.tokenizeAny(u8, text, " \t\r");
    while (it.next()) |t| : (n += 1) buf[n] = try std.fmt.parseInt(usize, t, 10);
    return buf[0..n];
}

fn levelsOf(text: []const u8, buf: []?u8) ![]?u8 {
    var n: usize = 0;
    var it = std.mem.tokenizeAny(u8, text, " \t\r");
    while (it.next()) |t| : (n += 1) buf[n] = if (std.mem.eql(u8, t, "x")) null else try std.fmt.parseInt(u8, t, 10);
    return buf[0..n];
}

test "every line of Unicode's BidiCharacterTest.txt" {
    const file = try unicodeFile("BidiCharacterTest.txt");
    defer testing.allocator.free(file);
    var lines = std.mem.splitScalar(u8, file, '\n');
    var tried: usize = 0;
    while (lines.next()) |line| {
        if (line.len == 0 or line[0] == '#') continue;
        tried += 1;
        // The first hundreds are the ones written by hand.
        if (tried > 1000 and tried % each != 0) continue;
        var fields = std.mem.splitScalar(u8, line, ';');
        var codes: [200]u21 = undefined;
        var n: usize = 0;
        var parts = std.mem.tokenizeScalar(u8, fields.next().?, ' ');
        while (parts.next()) |p| : (n += 1) codes[n] = try std.fmt.parseInt(u21, p, 16);
        const way = fields.next().?[0];
        const base = fields.next().?[0] - '0';
        if (way == '2') try testing.expectEqual(base, bidi.baseOf(codes[0..n]));
        var want: [200]?u8 = undefined;
        var seen: [200]usize = undefined;
        expectLine(codes[0..n], base, try levelsOf(fields.next().?, &want), try numbers(fields.next().?, &seen)) catch |err| {
            std.debug.print("in {s}\n", .{line});
            return err;
        };
    }
    // As many as the file has.
    try testing.expectEqual(@as(usize, 91707), tried);
}

test "every line of Unicode's BidiTest.txt" {
    const file = try unicodeFile("BidiTest.txt");
    defer testing.allocator.free(file);
    // One character of each class.
    var of: [@typeInfo(bidi.Class).@"enum".field_names.len]u21 = undefined;
    for (tables.runs) |r| of[@backingInt(r.class)] = r.first;
    var lines = std.mem.splitScalar(u8, file, '\n');
    var want_buf: [200]?u8 = undefined;
    var want: []?u8 = &.{};
    var seen_buf: [200]usize = undefined;
    var seen: []usize = &.{};
    var tried: usize = 0;
    while (lines.next()) |line| {
        if (line.len == 0 or line[0] == '#') continue;
        if (std.mem.startsWith(u8, line, "@Levels:")) {
            want = try levelsOf(line["@Levels:".len..], &want_buf);
            continue;
        }
        if (std.mem.startsWith(u8, line, "@Reorder:")) {
            seen = try numbers(line["@Reorder:".len..], &seen_buf);
            continue;
        }
        if (line[0] == '@') continue;
        tried += 1;
        if (tried % each != 0) continue;
        const semicolon = std.mem.findScalar(u8, line, ';').?;
        var codes: [200]u21 = undefined;
        var n: usize = 0;
        var parts = std.mem.tokenizeAny(u8, line[0..semicolon], " \t");
        while (parts.next()) |p| : (n += 1) {
            var small: [4]u8 = undefined;
            codes[n] = of[@backingInt(std.meta.stringToEnum(bidi.Class, std.ascii.lowerString(&small, p)).?)];
        }
        const ways = try std.fmt.parseInt(u8, std.mem.trim(u8, line[semicolon + 1 ..], " \r"), 16);
        for ([_]bidi.Level{ bidi.baseOf(codes[0..n]), 0, 1 }, 0..) |base, bit| {
            if (ways >> @intCast(bit) & 1 == 0) continue;
            expectLine(codes[0..n], base, want, seen) catch |err| {
                std.debug.print("in {s}, level {d}\n", .{ line, base });
                return err;
            };
        }
    }
    try testing.expect(tried > 400_000);
}

test "the quick look at a text sees every character that runs from the right" {
    var c: u21 = 0;
    while (c < 0x110000) : (c += 1) {
        if (c >= 0xd800 and c < 0xe000) continue;
        var buf: [40]u8 = @splat('a');
        const len: usize = try std.unicode.utf8Encode(c, buf[20..]);
        const there = bidi.any(buf[0..@max(20 + len, 33)]);
        switch (bidi.class(c)) {
            .r, .al, .an, .rle, .rlo, .rli, .fsi => try testing.expect(there),
            // Nor in vain, for the letters of any other language but some Armenian signs.
            .l => if (c < 0x560 or c > 0x58f) try testing.expect(!there or unicode.ignorable(c) or c > 0xe000),
            else => {},
        }
    }
    // Wherever it is, in a text of any length.
    for (1..50) |len| {
        var buf: [50]u8 = @splat('z');
        try testing.expect(bidi.plain(buf[0..len]));
        for (0..len) |at| {
            buf[at] = 0xd6;
            try testing.expect(!bidi.plain(buf[0..len]));
            buf[at] = 0xd5;
            try testing.expect(bidi.plain(buf[0..len]));
            buf[at] = 'z';
        }
    }
    try testing.expect(!bidi.any("") and !bidi.any("Zażółć gęślą jaźń – «Привет» 漢字 हिन्दी ไทย 😀"));
    try testing.expect(bidi.any("ש") and bidi.any("a\u{202e}b"));
}

test "a class and a mirror for every character, as the tables have them" {
    var run: usize = 0;
    var c: u21 = 0;
    while (c < 0x110000) : (c += 1) {
        while (run + 1 < tables.runs.len and tables.runs[run + 1].first <= c) run += 1;
        try testing.expectEqual(tables.runs[run].class, bidi.class(c));
    }
    try testing.expectEqual(@as(?u21, ')'), bidi.mirror('('));
    try testing.expectEqual(@as(?u21, '('), bidi.mirror(')'));
    try testing.expectEqual(@as(?u21, null), bidi.mirror('a'));
    for (tables.mirrors) |m| try testing.expectEqual(@as(?u21, m[1]), bidi.mirror(m[0]));
}

test "directions: any characters at all, and as many as fit, never stop it" {
    var prng: std.Random.DefaultPrng = .init(testing.random_seed);
    const r = prng.random();
    const signs = [_]u21{ 0x202a, 0x202b, 0x202c, 0x202d, 0x202e, 0x2066, 0x2067, 0x2068, 0x2069, 0x5d0, 0x627, '(', ')', '1', 'a', ' ', '\n', 0x660, 0x301 };
    for (0..400) |round| {
        var codes: [bidi.most]u21 = undefined;
        const n = if (round % 8 == 0) bidi.most else r.uintLessThan(usize, 60);
        // Some are one sign over and over.
        const one = signs[r.uintLessThan(usize, signs.len)];
        for (codes[0..n]) |*c| c.* = if (round % 3 == 0) one else signs[r.uintLessThan(usize, signs.len)];
        var got: [bidi.most]bidi.Level = undefined;
        for ([_]bidi.Level{ 0, 1 }) |base| {
            bidi.levels(codes[0..n], base, got[0..n]);
            for (got[0..n]) |l| try testing.expect(l >= 0 and l <= 126);
            var places: [bidi.most]u16 = undefined;
            bidi.order(got[0..n], places[0..n]);
            // Each part once.
            var there: [bidi.most]bool = @splat(false);
            for (places[0..n]) |p| {
                try testing.expect(!there[p]);
                there[p] = true;
            }
        }
    }
}

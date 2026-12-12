//! One log line and the rules about dates and privacy. Pure. Identical in lull and tape but for
//! the app's name in the file names, which is now the `prefix` parameter.

const std = @import("std");

/// Days of log files kept, today included.
pub const keep_days: i64 = 7;
/// Most of one message that is written.
const message_limit = 8_192;

/// How bad a line is.
pub const Level = enum {
    /// A milestone or a detail.
    info,
    /// Odd, but handled.
    warn,
    /// Something broke.
    @"error",
};

/// The longest file-name prefix (the app's name) that `fileName` takes.
pub const prefix_limit = 32;

/// Who is writing.
pub const Writer = struct {
    /// Which of the app's processes: lull's `sound` or `window`, tape's `cli` or `window`.
    process: []const u8,
    /// Shared by all processes of one launch.
    run: []const u8,
    /// The writing process's id.
    pid: i32,
    /// The home folder, written as `~` so logs can be shared without the user's name.
    home: []const u8,

    /// One JSON line, newline included, into `out`. `millis` is milliseconds since 1970, UTC.
    pub fn line(self: Writer, out: *std.Io.Writer, millis: u64, level: Level, event: []const u8, detail: []const u8) std.Io.Writer.Error!void {
        var stamp: [32]u8 = undefined;
        try out.print("{{\"time\":\"{s}\",\"level\":\"{s}\",\"event\":", .{ timestamp(&stamp, millis), @tagName(level) });
        try quote(out, event);
        // The process name is the app's own text now (it was an enum in lull and tape), so it is
        // quoted like the rest: a `"` in it would break the line (zui review, 2026-12-09).
        try out.writeAll(",\"process\":");
        try quote(out, self.process);
        try out.writeAll(",\"run\":");
        try quote(out, self.run);
        try out.print(",\"pid\":{d},\"detail\":", .{self.pid});
        try self.quoteDetail(out, detail);
        try out.writeAll("}\n");
    }

    /// The detail, with the home folder as `~`, cut at the limit on a character boundary.
    fn quoteDetail(self: Writer, out: *std.Io.Writer, detail: []const u8) std.Io.Writer.Error!void {
        // A few bytes past the limit are kept, to see where the character there starts.
        var replaced: [message_limit + 8]u8 = undefined;
        var len: usize = 0;
        var i: usize = 0;
        var more = false;
        while (i < detail.len) {
            // The whole folder only: /home/someone2 is another user's, not `~2`.
            const is_home = self.home.len > 1 and std.mem.startsWith(u8, detail[i..], self.home) and
                endsName(detail[i + self.home.len ..]);
            const piece = if (is_home) "~" else detail[i .. i + 1];
            if (len + piece.len > message_limit + 4) {
                more = true;
                break;
            }
            @memcpy(replaced[len..][0..piece.len], piece);
            len += piece.len;
            i += if (is_home) self.home.len else 1;
        }
        if (more or len > message_limit) {
            var cut: usize = message_limit;
            while (cut > 0 and (replaced[cut] & 0xc0) == 0x80) cut -= 1;
            @memcpy(replaced[cut..][0..6], " [cut]");
            len = cut + 6;
        }
        try quote(out, replaced[0..len]);
    }
};

/// Whether a folder's name ends where `rest` starts: at the end, or at anything that doesn't go on
/// with a name. Programs write paths in quotes, before a colon or at the end of a sentence
/// (`Permission denied: '/home/someone'`), and those must be hidden too.
fn endsName(rest: []const u8) bool {
    const dots = for (rest, 0..) |c, i| {
        if (c != '.') break i;
    } else return true;
    return switch (rest[dots]) {
        'a'...'z', 'A'...'Z', '0'...'9', '_', '-', 0x80...0xff => false,
        else => true,
    };
}

/// The longest a line can get: every byte of a message escaped as `\u00XX`, plus the fields.
pub const line_limit = (message_limit + 8) * 6 + 1024;

/// A JSON string. A file name can hold any bytes, so invalid UTF-8 becomes U+FFFD, which
/// keeps every line readable by a strict JSON reader.
fn quote(out: *std.Io.Writer, text: []const u8) std.Io.Writer.Error!void {
    try out.writeByte('"');
    var i: usize = 0;
    while (i < text.len) {
        const c = text[i];
        if (c >= 0x80) {
            const len = std.unicode.utf8ByteSequenceLength(c) catch 0;
            if (len == 0 or i + len > text.len or !std.unicode.utf8ValidateSlice(text[i..][0..len])) {
                try out.writeAll("\u{fffd}");
                i += 1;
            } else {
                try out.writeAll(text[i..][0..len]);
                i += len;
            }
            continue;
        }
        switch (c) {
            '"' => try out.writeAll("\\\""),
            '\\' => try out.writeAll("\\\\"),
            '\n' => try out.writeAll("\\n"),
            0...9, 11...0x1f, 0x7f => try out.print("\\u00{x:0>2}", .{c}),
            else => try out.writeByte(c),
        }
        i += 1;
    }
    try out.writeByte('"');
}

test "any bytes give valid JSON" {
    var buf: [256]u8 = undefined;
    var out: std.Io.Writer = .fixed(&buf);
    try quote(&out, "a\xffb\xe2\x82c\xc3\xa9\x01\"");
    const text = out.buffered();
    try std.testing.expect(std.unicode.utf8ValidateSlice(text));
    try std.testing.expectEqualStrings("\"a\u{fffd}b\u{fffd}\u{fffd}c\u{e9}\\u0001\\\"\"", text);
}

/// `2026-01-02T03:04:05.123Z`.
pub fn timestamp(buf: *[32]u8, millis: u64) []const u8 {
    const seconds = millis / 1000;
    const d = date(@intCast(seconds / 86_400));
    return std.fmt.bufPrint(buf, "{d:0>4}-{d:0>2}-{d:0>2}T{d:0>2}:{d:0>2}:{d:0>2}.{d:0>3}Z", .{
        @as(u64, @intCast(d.year)), @as(u64, @intCast(d.month)), @as(u64, @intCast(d.day)),
        seconds / 3600 % 24,        seconds / 60 % 60,           seconds % 60,
        millis % 1000,
    }) catch unreachable;
}

/// Room for any `fileName`.
pub const FileName = [prefix_limit + 32]u8;

/// The file for a day, counted from 1970-01-01: `<prefix>-2026-12-09.log`. `prefix` is at most
/// `prefix_limit` bytes (longer is cut).
pub fn fileName(buf: *FileName, prefix: []const u8, day: i64) []const u8 {
    const d = date(day);
    const p = prefix[0..@min(prefix.len, prefix_limit)];
    return std.fmt.bufPrint(buf, "{s}-{d:0>4}-{d:0>2}-{d:0>2}.log", .{ p, @as(u64, @intCast(d.year)), @as(u64, @intCast(d.month)), @as(u64, @intCast(d.day)) }) catch unreachable;
}

/// True only for one of our own files (named by `fileName` with this `prefix`) that is older
/// than the last `keep_days` days.
pub fn isExpired(name: []const u8, prefix: []const u8, today: i64) bool {
    const day = dayOf(name, prefix) orelse return false;
    return day <= today - keep_days;
}

fn dayOf(name: []const u8, prefix_in: []const u8) ?i64 {
    const prefix = prefix_in[0..@min(prefix_in.len, prefix_limit)];
    if (name.len < prefix.len + 1 + ".log".len) return null;
    if (!std.mem.startsWith(u8, name, prefix) or name[prefix.len] != '-' or !std.mem.endsWith(u8, name, ".log")) return null;
    const text = name[prefix.len + 1 .. name.len - ".log".len];
    var parts = std.mem.splitScalar(u8, text, '-');
    const year = int(parts.next() orelse return null) orelse return null;
    const month = int(parts.next() orelse return null) orelse return null;
    const day = int(parts.next() orelse return null) orelse return null;
    if (year < 1970 or year > 9999 or month < 1 or month > 12 or day < 1 or day > 31) return null;
    const days = daysSince1970(year, month, day);
    // Round trip, so impossible dates and odd spellings never count as ours.
    var buf: FileName = undefined;
    return if (std.mem.eql(u8, fileName(&buf, prefix, days), name)) days else null;
}

fn int(text: []const u8) ?i64 {
    return std.fmt.parseInt(i64, text, 10) catch null;
}

const Date = struct { year: i64, month: i64, day: i64 };

/// Howard Hinnant's `civil_from_days`.
fn date(days: i64) Date {
    const z = days + 719_468;
    const era = @divFloor(z, 146_097);
    const of_era = @mod(z, 146_097);
    const year_of_era = @divTrunc(of_era - @divTrunc(of_era, 1460) + @divTrunc(of_era, 36_524) - @divTrunc(of_era, 146_096), 365);
    const of_year = of_era - (365 * year_of_era + @divTrunc(year_of_era, 4) - @divTrunc(year_of_era, 100));
    const m = @divTrunc(5 * of_year + 2, 153);
    const month = if (m < 10) m + 3 else m - 9;
    return .{
        .year = year_of_era + era * 400 + @as(i64, @intFromBool(month <= 2)),
        .month = month,
        .day = of_year - @divTrunc(153 * m + 2, 5) + 1,
    };
}

/// Howard Hinnant's `days_from_civil`.
pub fn daysSince1970(year_in: i64, month: i64, day: i64) i64 {
    const year = year_in - @as(i64, @intFromBool(month <= 2));
    const era = @divFloor(year, 400);
    const year_of_era = @mod(year, 400);
    const shifted = if (month > 2) month - 3 else month + 9;
    const of_year = @divTrunc(153 * shifted + 2, 5) + day - 1;
    const of_era = year_of_era * 365 + @divTrunc(year_of_era, 4) - @divTrunc(year_of_era, 100) + of_year;
    return era * 146_097 + of_era - 719_468;
}

const testing = std.testing;

test "times are UTC ISO" {
    var buf: [32]u8 = undefined;
    try testing.expectEqualStrings("1970-01-01T00:00:00.000Z", timestamp(&buf, 0));
    try testing.expectEqualStrings("2000-02-29T00:00:00.000Z", timestamp(&buf, 951_782_400_000));
    try testing.expectEqualStrings("2026-11-22T07:12:52.123Z", timestamp(&buf, 1_795_331_572_123));
}

test "every day for 80 years survives the round trip" {
    var buf: FileName = undefined;
    var day: i64 = 0;
    while (day < 30_000) : (day += 1) try testing.expectEqual(@as(?i64, day), dayOf(fileName(&buf, "tape", day), "tape"));
}

test "keeps exactly seven days" {
    var buf: FileName = undefined;
    const today = daysSince1970(2026, 11, 22);
    var kept: usize = 0;
    var back: i64 = 0;
    while (back < 30) : (back += 1) {
        if (!isExpired(fileName(&buf, "tape", today - back), "tape", today)) kept += 1;
    }
    try testing.expectEqual(@as(usize, 7), kept);
    try testing.expect(!isExpired("tape-2026-11-16.log", "tape", today) and isExpired("tape-2026-11-15.log", "tape", today));
    try testing.expect(!isExpired("tape-2027-01-01.log", "tape", today));
}

test "never claims files that are not ours" {
    const today = daysSince1970(2026, 11, 22);
    for ([_][]const u8{ "state", "notes.log", "tape-2020-02-30.log", "tape-2020-1-01.log", "tape-2020-01-01.log.bak", "../tape-2020-01-01.log", "lull-2020-01-01.log", "tapes-2020-01-01.log", "tape2020-01-01.log", "tape-.log", "-" }) |name| {
        try testing.expect(!isExpired(name, "tape", today));
    }
    // Another app's files in the same folder are never ours.
    try testing.expect(isExpired("lull-2020-01-01.log", "lull", today));
    try testing.expect(!isExpired("lull-2020-01-01.log", "lul", today));
}

test "lines are JSON and hide the home folder" {
    const writer: Writer = .{ .process = "sound", .run = "abc", .pid = 7, .home = "/home/someone" };
    var buf: [20_000]u8 = undefined;
    var out: std.Io.Writer = .fixed(&buf);
    try writer.line(&out, 0, .@"error", "app.failed", "/home/someone/\"a\"\\\n\x1b");
    try testing.expectEqualStrings(
        "{\"time\":\"1970-01-01T00:00:00.000Z\",\"level\":\"error\",\"event\":\"app.failed\"," ++
            "\"process\":\"sound\",\"run\":\"abc\",\"pid\":7,\"detail\":\"~/\\\"a\\\"\\\\\\n\\u001b\"}\n",
        out.buffered(),
    );
    var long: [18_000]u8 = undefined;
    for (0..9000) |i| @memcpy(long[i * 2 ..][0..2], "é");
    var out2: std.Io.Writer = .fixed(&buf);
    try writer.line(&out2, 0, .info, "x", &long);
    try testing.expect(out2.buffered().len < 9000);
}

test "a quote in the process name, and a folder that only starts like home" {
    const writer: Writer = .{ .process = "win\"dow", .run = "r", .pid = 1, .home = "/home/x" };
    var buf: [512]u8 = undefined;
    var out: std.Io.Writer = .fixed(&buf);
    try writer.line(&out, 0, .info, "e", "/home/x2/a and /home/x/b and /home/x");
    const parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, out.buffered(), .{});
    defer parsed.deinit();
    try testing.expectEqualStrings("win\"dow", parsed.value.object.get("process").?.string);
    try testing.expectEqualStrings("/home/x2/a and ~/b and ~", parsed.value.object.get("detail").?.string);
}

test "home is hidden wherever its name ends, and no other folder is" {
    const writer: Writer = .{ .process = "p", .run = "r", .pid = 1, .home = "/home/x" };
    for ([_][2][]const u8{
        .{ "denied: '/home/x'", "denied: '~'" },
        .{ "/home/x: full", "~: full" },
        .{ "in /home/x, (/home/x) \"/home/x\"\n/home/x\n", "in ~, (~) \"~\"\n~\n" },
        .{ "can't read /home/x. Or /home/x...", "can't read ~. Or ~..." },
        .{ "/home/x:/home/x/bin", "~:~/bin" },
        .{ "/home/x-old /home/x_1 /home/x.old /home/xé /home/x2", "/home/x-old /home/x_1 /home/x.old /home/xé /home/x2" },
    }) |case| {
        var buf: [512]u8 = undefined;
        var out: std.Io.Writer = .fixed(&buf);
        try writer.line(&out, 0, .info, "e", case[0]);
        const parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, out.buffered(), .{});
        defer parsed.deinit();
        try testing.expectEqualStrings(case[1], parsed.value.object.get("detail").?.string);
    }
}

/// Several words joined, half the time filled to near the cut, so the home folder, escaping and
/// the cut meet in one line (one word alone almost never reached the cut).
fn sentence(rng: *@import("../fuzz.zig").Rng, buf: []u8, words: []const []const u8) []u8 {
    const target = @min(buf.len, if (rng.chance(50)) message_limit - 24 + rng.below(64) else rng.below(400));
    var len: usize = 0;
    while (len < target) {
        const piece = if (rng.chance(30)) rng.pick([]const u8, words) else "ab ";
        const n = @min(piece.len, buf.len - len);
        @memcpy(buf[len..][0..n], piece[0..n]);
        len += n;
    }
    return rng.damage(buf, len);
}

test "fuzz: any detail, event, process and run give one valid JSON line" {
    const fuzz = @import("../fuzz.zig");
    var rng: fuzz.Rng = .init(0x2001);
    var line_buf: [line_limit]u8 = undefined;
    var detail: [message_limit + 200]u8 = undefined;
    var event: [64]u8 = undefined;
    var process: [prefix_limit]u8 = undefined;
    var run: [16]u8 = undefined;
    const words = [_][]const u8{ "/home/x/a", "/home/x", "/home/x2", "\"\\", "\u{e9}\u{1f600}", "\xff\xfe", "\n\t\x00" };
    for (0..fuzz.rounds) |_| {
        const writer: Writer = .{
            .process = rng.text(&process, &words),
            .run = rng.text(&run, &words),
            .pid = 1,
            .home = "/home/x",
        };
        const d = if (rng.chance(50)) sentence(&rng, &detail, &words) else rng.text(&detail, &words);
        const e = rng.text(&event, &words);
        var out: std.Io.Writer = .fixed(&line_buf);
        try writer.line(&out, rng.random().int(u40), .warn, e, d);
        const text = out.buffered();
        try testing.expect(std.unicode.utf8ValidateSlice(text));
        try testing.expectEqual(@as(usize, 1), std.mem.count(u8, text, "\n"));
        try testing.expect(text[text.len - 1] == '\n');
        const parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, text, .{});
        parsed.deinit();
    }
}

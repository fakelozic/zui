//! The pure parts of Tempo's gestures and reminder times, tested on the PC (`zig build test`).
//!
//! interaction-intent, applied: a tap acts at once and a double tap layers on top (§1); a drag
//! near the list's edge scrolls with a speed that rises the closer it gets (§2, recipe 4); a
//! long press and a hold commit over the length of the press and can be backed out of (§4).

const std = @import("std");

const ms: u64 = std.time.ns_per_ms;

/// Press-and-hold until the 3D Touch menu blooms.
pub const long_press_ns: u64 = 270 * ms;
/// A press shows no buildup before this, so taps and scrolls never flash.
pub const press_delay_ns: u64 = 90 * ms;
/// Two taps closer than this on the same target are a double tap.
pub const double_tap_ns: u64 = 280 * ms;
/// Hold-to-reset and hold-to-clear.
pub const hold_ns: u64 = 600 * ms;

/// Recipe 4, gradient edge auto-scroll: pixels per second, negative upwards, 0 outside the two
/// `edge`-tall zones inside [`top`, `bottom`]. Quadratic: slow at the zone's start, `most` at
/// (or past) the edge itself.
pub fn edgeScrollSpeed(y: f32, top: f32, bottom: f32, edge: f32, most: f32) f32 {
    const from_top = y - top;
    const from_bottom = bottom - y;
    if (from_top < edge and from_top <= from_bottom) return -ramp(from_top, edge, most);
    if (from_bottom < edge) return ramp(from_bottom, edge, most);
    return 0;
}

fn ramp(d: f32, edge: f32, most: f32) f32 {
    const k = 1 - std.math.clamp(d, 0, edge) / edge;
    return most * k * k;
}

/// Taps on the same target in quick succession. The first tap has already acted when the
/// second arrives (it was correct either way), so nothing ever waits.
pub const Taps = struct {
    key: u32 = none,
    t: u64 = 0,
    x: f32 = 0,
    y: f32 = 0,

    pub const none: u32 = std.math.maxInt(u32);

    /// Records a tap on `key` at `t`; true when it completes a double tap.
    pub fn tap(s: *Taps, target: u32, t: u64, x: f32, y: f32, slop: f32) bool {
        const near = (x - s.x) * (x - s.x) + (y - s.y) * (y - s.y) <= slop * slop;
        if (s.key == target and t >= s.t and t - s.t <= double_tap_ns and near) {
            s.key = none;
            return true;
        }
        s.* = .{ .key = target, .t = t, .x = x, .y = y };
        return false;
    }
};

pub const Placement = struct { y: f32, below: bool };

/// Where a `h`-tall menu goes for a row spanning [`top`, `bottom`]: below it if it fits in
/// [`lo`, `hi`], else above, else on the roomier side, pulled inside the bounds. Never clipped.
pub fn placeMenu(top: f32, bottom: f32, h: f32, gap: f32, lo: f32, hi: f32) Placement {
    if (bottom + gap + h <= hi) return .{ .y = bottom + gap, .below = true };
    if (top - gap - h >= lo) return .{ .y = top - gap - h, .below = false };
    const below = hi - bottom >= top - lo;
    const y = if (below) bottom + gap else top - gap - h;
    return .{ .y = std.math.clamp(y, lo, @max(lo, hi - h)), .below = below };
}

// ---------------------------------------------------------------------------------------------
// Reminder times. Wall-clock milliseconds; `offset` is the local zone's offset from UTC (ms),
// so the logic stays pure.

pub const day_ms: i64 = 24 * 60 * 60 * 1000;

pub fn localDay(wall: i64, offset: i64) i64 {
    return @divFloor(wall + offset, day_ms);
}

/// Wall-clock ms of local `minute` (minutes after midnight) `days` days after today.
pub fn atLocal(now: i64, offset: i64, days: i64, minute: i64) i64 {
    return (localDay(now, offset) + days) * day_ms - offset + minute * 60_000;
}

pub const Section = enum(u8) { today = 0, upcoming = 1, completed = 2 };

pub fn sectionOf(done: bool, due: i64, now: i64, offset: i64) Section {
    if (done) return .completed;
    if (due == 0 or localDay(due, offset) <= localDay(now, offset)) return .today;
    return .upcoming;
}

pub const DueKind = enum { anytime, overdue, soon, today, later };

pub const Due = struct { text: []const u8, kind: DueKind };

/// The due pill's words: "Anytime", "Overdue", "In 15m", "18:30", "Tomorrow 09:00", "Fri 09:00",
/// "12 Dec".
pub fn dueLabel(buf: []u8, due: i64, now: i64, offset: i64) Due {
    if (due == 0) return .{ .text = "Anytime", .kind = .anytime };
    if (due <= now) return .{ .text = "Overdue", .kind = .overdue };
    const left = due - now;
    if (left < 60 * 60_000) {
        const mins = @divFloor(left + 59_999, 60_000);
        return .{ .text = std.fmt.bufPrint(buf, "In {d}m", .{mins}) catch "Soon", .kind = .soon };
    }
    const local = due + offset;
    const minute_of_day = @divFloor(@mod(local, day_ms), 60_000);
    const hh: u32 = @intCast(@divFloor(minute_of_day, 60));
    const mm: u32 = @intCast(@mod(minute_of_day, 60));
    const days = localDay(due, offset) - localDay(now, offset);
    if (days <= 0) return .{ .text = std.fmt.bufPrint(buf, "{d:0>2}:{d:0>2}", .{ hh, mm }) catch "", .kind = .today };
    if (days == 1) return .{ .text = std.fmt.bufPrint(buf, "Tomorrow {d:0>2}:{d:0>2}", .{ hh, mm }) catch "", .kind = .later };
    const day = localDay(due, offset);
    if (days < 7) {
        const names = [_][]const u8{ "Sun", "Mon", "Tue", "Wed", "Thu", "Fri", "Sat" };
        // 1970-01-01 was a Thursday.
        const wd: usize = @intCast(@mod(day + 4, 7));
        return .{ .text = std.fmt.bufPrint(buf, "{s} {d:0>2}:{d:0>2}", .{ names[wd], hh, mm }) catch "", .kind = .later };
    }
    const months = [_][]const u8{ "Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec" };
    const yd = (std.time.epoch.EpochDay{ .day = @intCast(@max(day, 0)) }).calculateYearDay();
    const md = yd.calculateMonthDay();
    return .{ .text = std.fmt.bufPrint(buf, "{d} {s}", .{ @as(u32, md.day_index) + 1, months[md.month.numeric() - 1] }) catch "", .kind = .later };
}

// ---------------------------------------------------------------------------------------------
// Typing into the Quick-Add field from Android key events (the soft keyboard sends them to a
// NativeActivity). Codes from <android/keycodes.h>.

pub const key = struct {
    pub const num_0 = 7;
    pub const num_9 = 16;
    pub const a = 29;
    pub const z = 54;
    pub const comma = 55;
    pub const period = 56;
    pub const space = 62;
    pub const enter = 66;
    pub const del = 67;
    pub const minus = 69;
    pub const equals = 70;
    pub const semicolon = 74;
    pub const apostrophe = 75;
    pub const slash = 76;
    pub const at = 77;
    pub const plus = 81;
    pub const escape = 111;
    pub const forward_del = 112;
};

/// The character a key types, or null for keys that don't type.
pub fn keyChar(code: i32, shift: bool) ?u8 {
    if (code >= key.a and code <= key.z) {
        const ch: u8 = @intCast('a' + (code - key.a));
        return if (shift) std.ascii.toUpper(ch) else ch;
    }
    if (code >= key.num_0 and code <= key.num_9) {
        const d: usize = @intCast(code - key.num_0);
        return if (shift) ")!@#$%^&*("[d] else @intCast('0' + d);
    }
    return switch (code) {
        key.space => ' ',
        key.comma => if (shift) '<' else ',',
        key.period => if (shift) '>' else '.',
        key.minus => if (shift) '_' else '-',
        key.equals => if (shift) '+' else '=',
        key.semicolon => if (shift) ':' else ';',
        key.apostrophe => if (shift) '"' else '\'',
        key.slash => if (shift) '?' else '/',
        key.at => '@',
        key.plus => '+',
        else => null,
    };
}

/// Appends `ch` to the field, capitalising the first letter (as a keyboard's sentence case
/// would); false when it doesn't fit.
pub fn typeInto(buf: []u8, len: *usize, ch: u8) bool {
    if (len.* >= buf.len) return false;
    if (ch == ' ' and len.* == 0) return true;
    buf[len.*] = if (len.* == 0) std.ascii.toUpper(ch) else ch;
    len.* += 1;
    return true;
}

/// Deletes the last UTF-8 character.
pub fn backspace(buf: []const u8, len: *usize) void {
    if (len.* == 0) return;
    var n = len.* - 1;
    while (n > 0 and (buf[n] & 0xC0) == 0x80) n -= 1;
    len.* = n;
}

const testing = std.testing;

test "edge scroll speed ramps quadratically toward each edge" {
    const top: f32 = 100;
    const bottom: f32 = 1100;
    try testing.expectEqual(@as(f32, 0), edgeScrollSpeed(600, top, bottom, 64, 1000));
    try testing.expectApproxEqAbs(@as(f32, -1000), edgeScrollSpeed(100, top, bottom, 64, 1000), 1e-3);
    try testing.expectApproxEqAbs(@as(f32, -1000), edgeScrollSpeed(40, top, bottom, 64, 1000), 1e-3);
    try testing.expectApproxEqAbs(@as(f32, -250), edgeScrollSpeed(132, top, bottom, 64, 1000), 1e-3);
    try testing.expectApproxEqAbs(@as(f32, 250), edgeScrollSpeed(1068, top, bottom, 64, 1000), 1e-3);
    try testing.expect(edgeScrollSpeed(1090, top, bottom, 64, 1000) > edgeScrollSpeed(1080, top, bottom, 64, 1000));
}

test "a double tap needs the same target, quick, and close" {
    var t: Taps = .{};
    try testing.expect(!t.tap(3, 0, 10, 10, 20));
    try testing.expect(t.tap(3, 200 * ms, 14, 12, 20));
    // The pair is used up: a third tap starts over.
    try testing.expect(!t.tap(3, 300 * ms, 14, 12, 20));
    // Too slow.
    try testing.expect(!t.tap(3, 700 * ms, 14, 12, 20));
    // Another target.
    try testing.expect(!t.tap(4, 800 * ms, 14, 12, 20));
    // Too far.
    try testing.expect(!t.tap(4, 900 * ms, 140, 12, 20));
}

test "the menu goes below the row, else above, and is never clipped" {
    const below = placeMenu(200, 260, 300, 8, 50, 1000);
    try testing.expect(below.below);
    try testing.expectEqual(@as(f32, 268), below.y);
    const above = placeMenu(800, 860, 300, 8, 50, 1000);
    try testing.expect(!above.below);
    try testing.expectEqual(@as(f32, 492), above.y);
    const squeezed = placeMenu(400, 460, 700, 8, 50, 1000);
    try testing.expect(squeezed.y >= 50 and squeezed.y + 700 <= 1000);
}

test "due labels" {
    var buf: [32]u8 = undefined;
    const offset: i64 = 0;
    // 2026-12-10 12:00 UTC, a Thursday.
    const now: i64 = 1_796_904_000_000;
    try testing.expectEqualStrings("Anytime", dueLabel(&buf, 0, now, offset).text);
    try testing.expectEqualStrings("Overdue", dueLabel(&buf, now - 1, now, offset).text);
    try testing.expectEqualStrings("In 15m", dueLabel(&buf, now + 15 * 60_000, now, offset).text);
    try testing.expectEqualStrings("In 1m", dueLabel(&buf, now + 1_000, now, offset).text);
    try testing.expectEqualStrings("18:30", dueLabel(&buf, now + 6 * 3_600_000 + 30 * 60_000, now, offset).text);
    try testing.expectEqualStrings("Tomorrow 09:00", dueLabel(&buf, atLocal(now, offset, 1, 9 * 60), now, offset).text);
    try testing.expectEqualStrings("Sat 09:00", dueLabel(&buf, atLocal(now, offset, 2, 9 * 60), now, offset).text);
    try testing.expectEqualStrings("25 Dec", dueLabel(&buf, atLocal(now, offset, 15, 9 * 60), now, offset).text);
    // A zone east of UTC moves the day boundary.
    const ist: i64 = (5 * 60 + 30) * 60_000;
    try testing.expectEqualStrings("Tomorrow 09:00", dueLabel(&buf, atLocal(now, ist, 1, 9 * 60), now, ist).text);
}

test "sections follow the local day" {
    const now: i64 = 1_796_904_000_000;
    try testing.expectEqual(Section.today, sectionOf(false, 0, now, 0));
    try testing.expectEqual(Section.today, sectionOf(false, now - day_ms, now, 0));
    try testing.expectEqual(Section.today, sectionOf(false, now + 3_600_000, now, 0));
    try testing.expectEqual(Section.upcoming, sectionOf(false, now + day_ms, now, 0));
    try testing.expectEqual(Section.completed, sectionOf(true, now + day_ms, now, 0));
}

test "keys type characters, sentence case, backspace by character" {
    try testing.expectEqual(@as(?u8, 'q'), keyChar(key.a + 16, false));
    try testing.expectEqual(@as(?u8, 'Q'), keyChar(key.a + 16, true));
    try testing.expectEqual(@as(?u8, '!'), keyChar(key.num_0 + 1, true));
    try testing.expectEqual(@as(?u8, '7'), keyChar(key.num_0 + 7, false));
    try testing.expectEqual(@as(?u8, '?'), keyChar(key.slash, true));
    try testing.expectEqual(@as(?u8, null), keyChar(key.enter, false));
    var buf: [8]u8 = undefined;
    var len: usize = 0;
    for ("  walk") |ch| _ = typeInto(&buf, &len, ch);
    try testing.expectEqualStrings("Walk", buf[0..len]);
    for ("ing!") |ch| _ = typeInto(&buf, &len, ch);
    try testing.expect(!typeInto(&buf, &len, 'x'));
    backspace(&buf, &len);
    try testing.expectEqualStrings("Walking", buf[0..len]);
}

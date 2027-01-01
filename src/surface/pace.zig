//! `Pace`: for which time a picture of something that moves is made.
//!
//! The screen shows pictures at even steps, but an app wakes for each a little sooner or later, as the compositor and the processor have
//! time: on a real KWin by 0.5 ms for one picture in twenty and by 3 for one in a hundred, on a PC at work. Made for the time the app
//! woke, each picture is that much off its place: 3 pixels for a list that rolls 1000 pixels a second. So while something moves, each picture is made
//! for one screen's step after the last, or for two where one was missed, and only slowly follows the clock.
//!
//! The times given are never before the clock, and up to a step ahead of it: the picture isn't seen sooner than that.

const std = @import("std");

/// The times of one surface's pictures.
pub const Pace = struct {
    /// The time of the last picture.
    given: u64 = 0,
    /// How far ahead of the clock it means to be: nothing at first, so that a motion begins without a jump, and half a step in the end. There
    /// a picture that wakes the app late is as far from the one before as from the one after.
    ahead: f64 = 0,
    /// How far off the steps are, of a step, lately. Where a screen has no even steps (one of variable rate) they don't fit, and the clock is as good.
    off: f64 = 0,

    /// How much of what it is off by it takes back with each picture.
    const pull = 1.0 / 16.0;
    /// Further off than this, the steps don't fit.
    const fits = 0.25;
    /// After so many steps without a picture it begins anew.
    const pause = 10;

    /// The time to make a picture for that is begun at `now`, on a screen that shows one each `beat` ns (null: nobody says). `moving`: the
    /// last one asked for this one. Never earlier than the last.
    pub fn time(p: *Pace, now: u64, beat: ?u64, moving: bool) u64 {
        const step: f64 = @floatFromInt(beat orelse 0);
        const since: f64 = @as(f64, @floatFromInt(now)) - @as(f64, @floatFromInt(p.given));
        if (!moving or step == 0 or p.given == 0 or since > pause * step) {
            p.* = .{ .given = @max(now, p.given) };
            return p.given;
        }
        p.ahead = @min(p.ahead + step * pull / 2, step / 2);
        const want = since + p.ahead;
        const steps = @max(@round(want / step), 0) * step;
        const off = want - steps;
        p.off += (@abs(off) / step - p.off) * pull;
        const on = if (p.off > fits) want else steps + off * pull;
        p.given = @max(now, p.given +| @as(u64, @intFromFloat(@max(on, 0))));
        return p.given;
    }
};

const testing = std.testing;
const ms = std.time.ns_per_ms;

/// How far from even the steps of some hundred pictures are, in ns: the worst, after the first few. The app wakes up to `late` ns after each
/// of the screen's steps of `beat`; each picture `missed(i)` is left out.
fn worst(beat: u64, late: u64, comptime missed: fn (usize) bool) !u64 {
    var prng: std.Random.DefaultPrng = .init(7);
    var p: Pace = .{};
    var last: ?struct { u64, u64 } = null;
    var most: u64 = 0;
    for (0..600) |i| {
        if (missed(i)) continue;
        const shown = 1_000 * ms + i * beat;
        const now = shown + prng.random().uintAtMost(u64, late);
        const t = p.time(now, beat, i > 0);
        try testing.expect(t >= now and t <= now + beat + late);
        if (last) |l| {
            try testing.expect(t >= l[0]);
            const moved = t - l[0];
            const should = shown - l[1];
            if (i > 40) most = @max(most, if (moved > should) moved - should else should - moved);
        }
        last = .{ t, shown };
    }
    return most;
}

fn never(_: usize) bool {
    return false;
}

fn seventh(i: usize) bool {
    return i % 7 == 3;
}

test "pictures of something that moves are for even times, however unevenly the app wakes" {
    for ([_]u64{ 60, 120, 144, 240 }) |hz| {
        const beat = std.time.ns_per_s / hz;
        // Awake up to a third of a step late: a sixteenth of that is left, and where a picture is missed it is two whole steps.
        try testing.expect(try worst(beat, beat / 3, never) < beat / 20);
        try testing.expect(try worst(beat, beat / 3, seventh) < beat / 20);
    }
}

test "without even steps, or without knowing them, pictures are for the time they are made at" {
    // A screen that shows each picture when it comes, 1.4 steps after the last.
    var p: Pace = .{};
    const beat = 7 * ms;
    var last: u64 = 0;
    for (0..200) |i| {
        const now = 1_000 * ms + i * 98 * ms / 10;
        const t = p.time(now, beat, i > 0);
        if (i > 60) try testing.expectApproxEqAbs(9.8 * ms, @as(f64, @floatFromInt(t - last)), 1000);
        last = t;
    }
    var q: Pace = .{};
    for ([_]u64{ 5, 9, 30 }) |now| try testing.expectEqual(now * ms, q.time(now * ms, null, true));
}

test "a motion begins where the clock is, several pictures for one step are for one time, and after a pause the clock counts" {
    var p: Pace = .{};
    const beat = 16 * ms;
    try testing.expectEqual(1000 * ms, p.time(1000 * ms, beat, false));
    // The first step is at most a sixteenth longer than the clock's.
    try testing.expect(p.time(1016 * ms, beat, true) <= 1017 * ms);
    const t = p.time(1032 * ms, beat, true);
    try testing.expect(p.time(1034 * ms, beat, true) - t < 2 * ms);
    try testing.expectEqual(9000 * ms, p.time(9000 * ms, beat, true));
    // And never back, also where nothing moves any more.
    for (1..40) |i| _ = p.time(9000 * ms + i * beat, beat, true);
    const end = p.given;
    try testing.expect(end > 9000 * ms + 39 * beat);
    try testing.expectEqual(end, p.time(9000 * ms + 39 * beat + 1, beat, false));
}

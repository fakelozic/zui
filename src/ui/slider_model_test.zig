//! Tests for `slider_model.zig`: worked cases, gestures, invalid input, and a randomized comparison
//! against a brute-force reference that lists every stop. Run with `zig test src/ui/slider_model.zig`.

const std = @import("std");
const slider = @import("slider_model.zig");

const Model = slider.Model;
const Rail = slider.Rail;
const Gesture = slider.Gesture;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;

const inf = std.math.inf(f32);
const nan = std.math.nan(f32);
const big = std.math.floatMax(f32);

fn press(m: Model, v: *f32, k: slider.Key) bool {
    return slider.key(m, v, k, .pressed);
}

/// Presses `k` `n` times and returns how many presses changed the value.
fn pressN(m: Model, v: *f32, k: slider.Key, n: usize) usize {
    var changes: usize = 0;
    for (0..n) |_| {
        if (press(m, v, k)) changes += 1;
    }
    return changes;
}

// ---------------------------------------------------------------------------------------------
// Values and fractions

test "default range is 0 to 1, continuous" {
    const m: Model = .{};
    try expectEqual([2]f32{ 0, 1 }, m.bounds().?);
    try expectEqual(@as(?f32, null), m.stepOf());
    try expectEqual(@as(f32, 0.25), m.fraction(0.25));
    try expectEqual(@as(f32, 0), m.at(0).?);
    try expectEqual(@as(f32, 1), m.at(1).?);
    try expectEqual(@as(f32, 0.5), m.at(0.5).?);
    try expectEqual(@as(f32, 0.123), m.at(0.123).?);
    try expectEqual(@as(f32, 0), m.at(-3).?);
    try expectEqual(@as(f32, 1), m.at(7).?);
    try expectEqual(@as(f32, 0), m.at(nan).?);
    try expectEqual(@as(f32, 1), m.at(inf).?);
}

test "ends are exact on an awkward range" {
    const m: Model = .{ .min = -3.7, .max = 12.9 };
    try expectEqual(@as(f32, -3.7), m.at(0).?);
    try expectEqual(@as(f32, 12.9), m.at(1).?);
    try expectEqual(@as(f32, 0), m.fraction(-3.7));
    try expectEqual(@as(f32, 1), m.fraction(12.9));
    var v: f32 = 0;
    try expect(press(m, &v, .end));
    try expectEqual(@as(f32, 12.9), v);
    try expect(press(m, &v, .home));
    try expectEqual(@as(f32, -3.7), v);
}

test "values outside the range show at the nearer end" {
    const m: Model = .{};
    try expectEqual(@as(f32, 1), m.fraction(5));
    try expectEqual(@as(f32, 0), m.fraction(-5));
    try expectEqual(@as(f32, 1), m.fraction(inf));
    try expectEqual(@as(f32, 0), m.fraction(-inf));
    try expectEqual(@as(f32, 0), m.fraction(nan));
}

// ---------------------------------------------------------------------------------------------
// Steps

test "a range that isn't a whole number of steps still ends at max" {
    const m: Model = .{ .min = 0, .max = 100, .step = 30 };
    try expectEqual(@as(?f32, 30), m.stepOf());
    // The pointer snaps to 0, 30, 60, 90 and 100.
    try expectEqual(@as(f32, 30), m.at(0.44).?);
    try expectEqual(@as(f32, 60), m.at(0.46).?);
    try expectEqual(@as(f32, 90), m.at(0.94).?);
    try expectEqual(@as(f32, 100), m.at(0.96).?);
    // Keys walk the same stops, and End is one of them.
    var v: f32 = 0;
    const seen = [_]f32{ 30, 60, 90, 100 };
    for (seen) |want| {
        try expect(press(m, &v, .increase));
        try expectEqual(want, v);
    }
    try expect(!press(m, &v, .increase));
    try expect(press(m, &v, .decrease));
    try expectEqual(@as(f32, 90), v);
}

test "halfway between stops goes up, also in the last, shorter gap" {
    // 0 to 64 by 24: stops 0, 24, 48 and 64. Fractions that are exact in binary.
    const m: Model = .{ .max = 64, .step = 24 };
    try expectEqual(@as(f32, 24), m.at(0.5624).?);
    try expectEqual(@as(f32, 48), m.at(0.5625).?); // 36
    try expectEqual(@as(f32, 48), m.at(0.8749).?);
    try expectEqual(@as(f32, 64), m.at(0.875).?); // 56
    try expectEqual(@as(f32, 0), m.at(0.1874).?);
    try expectEqual(@as(f32, 24), m.at(0.1875).?); // 12
}

test "a nearly whole last step snaps at the midpoint of the actual stops" {
    // The whole-step tolerance merges the stop at 1 with max. Only the two ends remain.
    for ([_]f32{ 1.0000007, 0.9999993 }) |end| {
        const m: Model = .{ .max = end, .step = 1 };
        try expectEqual(@as(f32, 0), m.at(0.4999999).?);
        try expectEqual(end, m.at(0.5).?);
    }
}

test "a long range retains its last whole stop before a distinct maximum" {
    const m: Model = .{ .max = 1_000_000.25, .step = 1 };
    var v = m.max;
    try expect(press(m, &v, .decrease));
    try expectEqual(@as(f32, 1_000_000), v);
    try expectEqual(v, m.at(m.fraction(v)).?);
    try expect(press(m, &v, .increase));
    try expectEqual(m.max, v);
}

test "a step bigger than the range leaves the two ends" {
    const m: Model = .{ .step = 5 };
    try expectEqual(@as(f32, 0), m.at(0.49).?);
    try expectEqual(@as(f32, 1), m.at(0.5).?);
    var v: f32 = 0;
    try expect(press(m, &v, .increase));
    try expectEqual(@as(f32, 1), v);
    try expect(press(m, &v, .decrease));
    try expectEqual(@as(f32, 0), v);
}

test "0 to 0.1 by 0.01 has eleven stops, not a sliver before the end" {
    // In f32 the range is 10.0000004 steps: without the whole-number tolerance there would be a
    // stop at 0.09999999 as well as 0.1.
    const m: Model = .{ .max = 0.1, .step = 0.01 };
    var v: f32 = 0;
    try expectEqual(@as(usize, 10), pressN(m, &v, .increase, 20));
    try expectEqual(@as(f32, 0.1), v);
    try expect(press(m, &v, .decrease));
    try expect(@abs(v - 0.09) < 1e-7);
    try expectEqual(@as(f32, 0.1), m.at(0.99).?);
}

test "0 to 1 by 0.1 has eleven stops" {
    const m: Model = .{ .step = 0.1 };
    var v: f32 = 0;
    try expectEqual(@as(usize, 10), pressN(m, &v, .increase, 20));
    try expectEqual(@as(f32, 1), v);
    try expect(press(m, &v, .decrease));
    try expect(@abs(v - 0.9) < 1e-6);
    try expectEqual(@as(usize, 9), pressN(m, &v, .decrease, 20));
    try expectEqual(@as(f32, 0), v);
}

test "negative ranges" {
    {
        const m: Model = .{ .min = -10, .max = -2, .step = 3 };
        try expectEqual(@as(f32, -4), m.at(0.74).?); // -4.08
        try expectEqual(@as(f32, -2), m.at(0.875).?); // -3: halfway between -4 and -2
        var v: f32 = -10;
        for ([_]f32{ -7, -4, -2 }) |want| {
            try expect(press(m, &v, .increase));
            try expectEqual(want, v);
        }
    }
    {
        const m: Model = .{ .min = -1, .max = 1, .step = 0.5 };
        try expectEqual(@as(f32, 0), m.at(0.5).?);
        try expectEqual(@as(f32, -0.5), m.at(0.3).?);
        try expectEqual(@as(f32, 0.5), m.fraction(0));
    }
}

test "invalid steps make a continuous slider with 1% keys" {
    for ([_]f32{ 0, -1, nan, inf, -inf }) |s| {
        const m: Model = .{ .step = s };
        try expectEqual(@as(?f32, null), m.stepOf());
        try expectEqual(@as(f32, 0.123), m.at(0.123).?);
        var v: f32 = 0;
        try expect(press(m, &v, .increase));
        try expectEqual(@as(f32, 0.01), v);
    }
}

// ---------------------------------------------------------------------------------------------
// Keys

test "keys land on exact hundredths: no drift either way" {
    const m: Model = .{};
    var v: f32 = 0;
    for (1..101) |i| {
        try expect(press(m, &v, .increase));
        try expectEqual(@as(f32, @floatCast(@as(f64, @floatFromInt(i)) / 100)), v);
    }
    try expectEqual(@as(f32, 1), v);
    try expect(!press(m, &v, .increase));
    var down: usize = 100;
    while (down > 0) {
        down -= 1;
        try expect(press(m, &v, .decrease));
        try expectEqual(@as(f32, @floatCast(@as(f64, @floatFromInt(down)) / 100)), v);
    }
    try expect(!press(m, &v, .decrease));

    // What adding 0.01 each time would do, so this test can tell the two apart.
    var naive: f32 = 0;
    for (0..37) |_| naive += 0.01;
    try expect(naive != @as(f32, 0.37));
}

test "a key between stops goes to the neighbouring stop" {
    {
        const m: Model = .{};
        var v: f32 = 0.505;
        try expect(press(m, &v, .increase));
        try expectEqual(@as(f32, 0.51), v);
        v = 0.505;
        try expect(press(m, &v, .decrease));
        try expectEqual(@as(f32, 0.5), v);
    }
    {
        const m: Model = .{ .max = 10, .step = 2 };
        var v: f32 = 3;
        try expect(press(m, &v, .increase));
        try expectEqual(@as(f32, 4), v);
        v = 3;
        try expect(press(m, &v, .decrease));
        try expectEqual(@as(f32, 2), v);
    }
}

test "repeats move like presses, releases do nothing" {
    const m: Model = .{ .max = 10, .step = 1 };
    var v: f32 = 5;
    try expect(slider.key(m, &v, .increase, .pressed));
    try expect(slider.key(m, &v, .increase, .repeated));
    try expect(slider.key(m, &v, .increase, .repeated));
    try expect(!slider.key(m, &v, .increase, .released));
    try expectEqual(@as(f32, 8), v);
    try expect(slider.key(m, &v, .home, .repeated));
    try expect(!slider.key(m, &v, .home, .repeated));
    try expectEqual(@as(f32, 0), v);
}

test "keys on a value outside the range start from the nearer end" {
    const m: Model = .{};
    var v: f32 = 5;
    try expect(press(m, &v, .increase));
    try expectEqual(@as(f32, 1), v);
    v = 5;
    try expect(press(m, &v, .decrease));
    try expectEqual(@as(f32, 0.99), v);
    v = -5;
    try expect(press(m, &v, .decrease));
    try expectEqual(@as(f32, 0), v);
    v = nan;
    try expect(press(m, &v, .increase));
    try expectEqual(@as(f32, 0.01), v);
    v = nan;
    try expect(press(m, &v, .decrease));
    try expectEqual(@as(f32, 0), v);
    v = inf;
    try expect(press(m, &v, .end));
    try expectEqual(@as(f32, 1), v);
}

test "0 and -0 are the same value" {
    const m: Model = .{};
    var v: f32 = -0.0;
    try expect(!press(m, &v, .home));
    try expect(!press(m, &v, .decrease));
}

// ---------------------------------------------------------------------------------------------
// Odd ranges

test "max below min leaves only min" {
    const m: Model = .{ .min = 2, .max = 1 };
    try expectEqual([2]f32{ 2, 2 }, m.bounds().?);
    try expectEqual(@as(f32, 0), m.fraction(2));
    var v: f32 = 0;
    try expect(press(m, &v, .end));
    try expectEqual(@as(f32, 2), v);
    try expect(!press(m, &v, .increase));
}

test "a range of one value: every action sets it" {
    const m: Model = .{ .min = 3, .max = 3, .step = 1 };
    try expectEqual(@as(?f32, null), m.stepOf());
    try expectEqual(@as(f32, 0), m.fraction(3));
    try expectEqual(@as(f32, 3), m.at(0.7).?);
    var v: f32 = 9;
    try expect(press(m, &v, .increase));
    try expectEqual(@as(f32, 3), v);
    try expect(!press(m, &v, .decrease));
    const rail: Rail = .{ .start = 0, .travel = 100, .thumb = 10 };
    v = 1;
    const p = Gesture.press(m, rail, &v, 80).?;
    try expect(p.changed);
    try expectEqual(@as(f32, 3), v);
}

test "bounds that aren't finite make an inert slider" {
    const bad = [_]Model{
        .{ .min = nan },
        .{ .max = nan },
        .{ .min = -inf },
        .{ .max = inf },
        .{ .min = -inf, .max = inf },
    };
    const rail: Rail = .{ .start = 0, .travel = 100, .thumb = 10 };
    for (bad) |m| {
        try expectEqual(@as(?[2]f32, null), m.bounds());
        try expectEqual(@as(?f32, null), m.at(0.5));
        try expectEqual(@as(f32, 0), m.fraction(0.5));
        for ([_]f32{ 0.5, nan, inf }) |start| {
            var v = start;
            for ([_]slider.Key{ .increase, .decrease, .home, .end }) |k| try expect(!press(m, &v, k));
            try expectEqual(@as(?Gesture.Pressed, null), Gesture.press(m, rail, &v, 50));
            try expect(std.mem.eql(u8, std.mem.asBytes(&start), std.mem.asBytes(&v)));
        }
    }
}

test "the widest range f32 allows" {
    const m: Model = .{ .min = -big, .max = big };
    try expectEqual(@as(f32, 0), m.at(0.5).?);
    try expectEqual(big, m.at(1).?);
    try expectEqual(-big, m.at(0).?);
    try expectEqual(@as(f32, 0.5), m.fraction(0));
    var v: f32 = 0;
    try expect(press(m, &v, .increase));
    try expect(std.math.isFinite(v) and v > 6e36 and v < 7e36);
    try expectEqual(@as(usize, 49), pressN(m, &v, .increase, 200)); // 51 of 100 to go: one done
    try expectEqual(big, v);
    try expectEqual(@as(usize, 100), pressN(m, &v, .decrease, 200));
    try expectEqual(-big, v);
    // A step of 1 here would be 6.8e38 stops: more than f64 counts, so no step.
    const stepped: Model = .{ .min = -big, .max = big, .step = 1 };
    try expectEqual(@as(?f32, null), stepped.stepOf());
}

test "a range one f32 wide" {
    const top = std.math.nextAfter(f32, 1, 2);
    const m: Model = .{ .min = 1, .max = top };
    try expectEqual(@as(f32, 1), m.at(0.25).?);
    try expectEqual(top, m.at(0.75).?);
    var v: f32 = 1;
    try expect(press(m, &v, .increase));
    try expectEqual(top, v);
    try expect(!press(m, &v, .increase));
    try expect(press(m, &v, .decrease));
    try expectEqual(@as(f32, 1), v);
}

test "steps too fine for f32 still move a key, one f32 at a time" {
    const m: Model = .{ .step = 1e-9 };
    try expectEqual(@as(?f32, 1e-9), m.stepOf());
    var v: f32 = 0.5;
    try expect(press(m, &v, .increase));
    try expectEqual(std.math.nextAfter(f32, 0.5, 1), v);
    v = 0.5;
    try expect(press(m, &v, .decrease));
    try expectEqual(std.math.nextAfter(f32, 0.5, 0), v);
    // Always forwards, never stuck, never past the end.
    v = 0.999;
    var last = v;
    for (0..20000) |_| {
        if (!press(m, &v, .increase)) break;
        try expect(v > last and v <= 1);
        last = v;
    }
    try expectEqual(@as(f32, 1), v);
}

test "a subnormal range" {
    const tiny = std.math.floatTrueMin(f32);
    const m: Model = .{ .min = 0, .max = tiny * 8, .step = tiny * 2 };
    var v: f32 = 0;
    try expectEqual(@as(usize, 4), pressN(m, &v, .increase, 10));
    try expectEqual(tiny * 8, v);
    try expectEqual(tiny * 4, m.at(0.5).?);
}

// ---------------------------------------------------------------------------------------------
// Rails

test "a rail inside a track" {
    const r = Rail.inside(10, 110, 10);
    try expectEqual(@as(f32, 15), r.start);
    try expectEqual(@as(f32, 100), r.travel);
    try expectEqual(@as(f32, 15), r.centre(0));
    try expectEqual(@as(f32, 115), r.centre(1));
    try expectEqual(@as(f32, 65), r.centre(0.5));
    try expectEqual(@as(f32, 0.5), r.fractionAt(65));
    try expectEqual(@as(f32, 0), r.fractionAt(-1000));
    try expectEqual(@as(f32, 1), r.fractionAt(1000));
    try expectEqual(@as(f32, 0), r.fractionAt(nan));
    try expectEqual(@as(f32, 0), Rail.inside(0, 100, nan).thumb);
    try expectEqual(@as(f32, 0.25), (Rail{ .start = 0.5, .travel = 2 }).fractionAt(1));
}

test "a rail with an overflowing end cannot return an infinite centre or start a drag" {
    const r: Rail = .{ .start = big * 0.75, .travel = big * 0.75 };
    var v: f32 = 0.5;
    try expectEqual(r.start, r.centre(1));
    try expect(Gesture.press(.{}, r, &v, big) == null);
    try expectEqual(@as(f32, 0.5), v);
}

test "an unusable rail takes no drag" {
    const m: Model = .{};
    const rails = [_]Rail{
        .{ .start = 0, .travel = 0, .thumb = 10 },
        .{ .start = 0, .travel = -5, .thumb = 10 },
        .{ .start = 0, .travel = nan },
        .{ .start = 0, .travel = inf },
        .{ .start = nan, .travel = 100 },
    };
    for (rails) |r| {
        var v: f32 = 0.5;
        try expectEqual(@as(?Gesture.Pressed, null), Gesture.press(m, r, &v, 10));
        try expect(std.math.isFinite(r.centre(0.5)));
        try expectEqual(@as(f32, 0), r.fractionAt(10));
        // A drag that started on a good rail stops changing when the rail goes bad.
        const good: Rail = .{ .start = 0, .travel = 100, .thumb = 10 };
        var g = Gesture.press(m, good, &v, 50).?.gesture;
        try expect(!g.move(m, r, &v, 90));
        try expectEqual(@as(f32, 0.5), v);
    }
}

// ---------------------------------------------------------------------------------------------
// Gestures

const rail100: Rail = .{ .start = 0, .travel = 100, .thumb = 10 };

test "a track press jumps the thumb to the pointer, then drags" {
    const m: Model = .{};
    var v: f32 = 0.2;
    const p = Gesture.press(m, rail100, &v, 70).?;
    try expect(p.changed);
    try expectEqual(@as(f32, 0.7), v);
    try expectEqual(@as(f32, 0), p.gesture.grab);
    var g = p.gesture;
    try expect(g.move(m, rail100, &v, 80));
    try expectEqual(@as(f32, 0.8), v);
    try expect(!g.release(m, rail100, &v, 80));
    try expectEqual(@as(f32, 0.8), v);
}

test "without a thumb even a press at its nominal centre is a track press" {
    const m: Model = .{ .step = 0.25 };
    for ([_]f32{ 0, -1, inf, nan }) |thumb| {
        var v: f32 = 0.375;
        const r: Rail = .{ .start = 0, .travel = 100, .thumb = thumb };
        const p = Gesture.press(m, r, &v, r.centre(v)).?;
        try expect(p.changed);
        try expectEqual(@as(f32, 0.5), v);
    }
}

test "a thumb press keeps its offset and doesn't jump" {
    const m: Model = .{};
    var v: f32 = 0.2; // centre at 20
    const p = Gesture.press(m, rail100, &v, 24).?;
    try expect(!p.changed);
    try expectEqual(@as(f32, 0.2), v);
    var g = p.gesture;
    try expect(g.move(m, rail100, &v, 34));
    try expectEqual(@as(f32, 0.3), v); // not 0.34
    try expect(g.move(m, rail100, &v, 15));
    try expectEqual(@as(f32, 0.11), v);
    // The thumb's very edge is still the thumb.
    v = 0.2;
    try expect(!Gesture.press(m, rail100, &v, 25).?.changed);
    try expect(!Gesture.press(m, rail100, &v, 15).?.changed);
    try expect(Gesture.press(m, rail100, &v, 25.01).?.changed);
}

test "grabbing an off-stop thumb changes nothing until it moves" {
    const m: Model = .{ .step = 0.1 };
    var v: f32 = 0.33;
    const p = Gesture.press(m, rail100, &v, 33).?;
    try expect(!p.changed);
    var g = p.gesture;
    try expect(!g.release(m, rail100, &v, 33));
    try expectEqual(@as(f32, 0.33), v);
    // The first real move snaps.
    g = Gesture.press(m, rail100, &v, 33).?.gesture;
    try expect(g.move(m, rail100, &v, 34));
    try expectEqual(@as(f32, 0.3), v);
    try expect(!g.move(m, rail100, &v, 35)); // 0.32 snaps to 0.3 again: no change
    try expect(g.move(m, rail100, &v, 39)); // 0.36 → 0.4
    try expect(@abs(v - 0.4) < 1e-6);
}

test "a drag past either end stays at the end and comes back with its offset" {
    const m: Model = .{};
    var v: f32 = 0.5;
    var g = Gesture.press(m, rail100, &v, 53).?.gesture; // grab 3
    try expect(g.move(m, rail100, &v, -500));
    try expectEqual(@as(f32, 0), v);
    try expect(!g.move(m, rail100, &v, -900)); // further out: no change
    try expect(g.move(m, rail100, &v, 900));
    try expectEqual(@as(f32, 1), v);
    try expect(!g.move(m, rail100, &v, 1e30));
    try expect(g.move(m, rail100, &v, 43));
    try expectEqual(@as(f32, 0.4), v);
    try expect(g.move(m, rail100, &v, 0.5)); // fractional positions
    try expectEqual(@as(f32, 0), v); // -2.5 is past the start
    try expect(g.move(m, rail100, &v, 3.75));
    try expectEqual(@as(f32, 0.0075), v);
}

test "press, moves and release between two frames: the release point counts" {
    const m: Model = .{};
    var v: f32 = 0.5;
    var g = Gesture.press(m, rail100, &v, 50).?.gesture;
    _ = g.move(m, rail100, &v, 60);
    _ = g.move(m, rail100, &v, 70);
    try expect(g.release(m, rail100, &v, 72.5));
    try expectEqual(@as(f32, 0.725), v);
    // A release where the last move was: nothing more.
    v = 0.5;
    g = Gesture.press(m, rail100, &v, 50).?.gesture;
    try expect(g.move(m, rail100, &v, 90));
    try expect(!g.release(m, rail100, &v, 90));
    try expectEqual(@as(f32, 0.9), v);
    // A track press and its release in one frame.
    v = 0.5;
    const p = Gesture.press(m, rail100, &v, 10).?;
    try expect(p.changed);
    g = p.gesture;
    try expect(!g.release(m, rail100, &v, 10));
    try expectEqual(@as(f32, 0.1), v);
}

test "a rail that moves or resizes under a drag" {
    const m: Model = .{};
    var v: f32 = 0.5;
    var g = Gesture.press(m, rail100, &v, 50).?.gesture;
    // The window grew: the rail is now 200 long and starts at 200. The pointer hasn't moved, so
    // nothing changes; the next move maps by the new rail.
    const wide: Rail = .{ .start = 200, .travel = 200, .thumb = 10 };
    try expect(!g.move(m, wide, &v, 50));
    try expectEqual(@as(f32, 0.5), v);
    try expect(!g.move(m, wide, &v, 300)); // the middle of the new rail
    try expectEqual(@as(f32, 0.5), v);
    try expect(g.move(m, wide, &v, 350));
    try expectEqual(@as(f32, 0.75), v);
    // A thumb that shrank: the grab is cut to the new half-thumb.
    v = 0.5;
    g = Gesture.press(m, rail100, &v, 54).?.gesture; // grab 4
    const thin: Rail = .{ .start = 0, .travel = 100, .thumb = 2 };
    try expect(g.move(m, thin, &v, 61));
    try expectEqual(@as(f32, 0.6), v); // 61 - 1, not 61 - 4
}

test "cancel puts back the value from before the press" {
    const m: Model = .{};
    var v: f32 = 0.2;
    var g = Gesture.press(m, rail100, &v, 70).?.gesture;
    _ = g.move(m, rail100, &v, 90);
    try expect(g.cancel(&v));
    try expectEqual(@as(f32, 0.2), v);
    try expect(!g.cancel(&v)); // already back

    // Nothing moved: nothing to undo.
    v = 0.2;
    g = Gesture.press(m, rail100, &v, 20).?.gesture;
    try expect(!g.cancel(&v));

    // An out-of-range value the app had is put back exactly.
    v = 5;
    g = Gesture.press(m, rail100, &v, 30).?.gesture;
    try expectEqual(@as(f32, 0.3), v);
    try expect(g.cancel(&v));
    try expectEqual(@as(f32, 5), v);
}

test "cancel never puts back a value that isn't finite" {
    const m: Model = .{ .min = -1, .max = 1 };
    for ([_][2]f32{ .{ nan, -1 }, .{ -inf, -1 }, .{ inf, 1 } }) |c| {
        var v = c[0];
        var g = Gesture.press(m, rail100, &v, 60).?.gesture;
        try expect(std.math.isFinite(v));
        try expect(g.cancel(&v));
        try expectEqual(c[1], v);
    }
    // NaN pressed on its thumb (shown at min, centre 0) and cancelled: untouched.
    var v: f32 = nan;
    var g = Gesture.press(m, rail100, &v, 2).?.gesture;
    try expect(std.math.isNan(v));
    try expect(!g.cancel(&v));
    try expect(std.math.isNan(v));
    // ... and moved, then cancelled: min, not NaN.
    g = Gesture.press(m, rail100, &v, 2).?.gesture;
    try expect(g.move(m, rail100, &v, 52));
    try expect(g.cancel(&v));
    try expectEqual(@as(f32, -1), v);
}

test "the app's own change during a drag" {
    const m: Model = .{};
    var v: f32 = 0.2;
    var g = Gesture.press(m, rail100, &v, 70).?.gesture;
    // The app sets 0.4 while the pointer holds still: it stands, and cancel leaves it.
    v = 0.4;
    try expect(!g.move(m, rail100, &v, 70));
    try expectEqual(@as(f32, 0.4), v);
    try expect(!g.cancel(&v));
    try expectEqual(@as(f32, 0.4), v);
    // Once the pointer moves, the drag owns the value again, and cancel undoes the drag.
    v = 0.2;
    g = Gesture.press(m, rail100, &v, 70).?.gesture;
    v = 0.4;
    try expect(g.move(m, rail100, &v, 75));
    try expectEqual(@as(f32, 0.75), v);
    try expect(g.cancel(&v));
    try expectEqual(@as(f32, 0.2), v);
    // A key during the drag is a change by the app too.
    v = 0.2;
    g = Gesture.press(m, rail100, &v, 70).?.gesture;
    try expect(press(m, &v, .increase));
    try expect(!g.cancel(&v));
    try expectEqual(@as(f32, 0.71), v);
}

test "a move that snaps to the app's own value cannot take it back on cancel" {
    const m: Model = .{ .step = 0.25 };
    for ([_]f32{ 25, 50 }) |press_x| {
        var v: f32 = 0.25;
        var g = Gesture.press(m, rail100, &v, press_x).?.gesture;
        // A keyboard step or an external update wins until the drag makes a real change.
        v = 0.75;
        try expect(!g.move(m, rail100, &v, 74));
        try expect(!g.cancel(&v));
        try expectEqual(@as(f32, 0.75), v);
    }
}

test "disabled: no press, no keys, no moves; cancel still undoes" {
    const on: Model = .{};
    const off: Model = .{ .enabled = false };
    var v: f32 = 0.2;
    try expectEqual(@as(?Gesture.Pressed, null), Gesture.press(off, rail100, &v, 70));
    for ([_]slider.Key{ .increase, .decrease, .home, .end }) |k| try expect(!press(off, &v, k));
    try expectEqual(@as(f32, 0.2), v);
    try expectEqual(@as(f32, 0.2), off.fraction(0.2)); // still shown where it is
    // Disabled in the middle of a drag.
    var g = Gesture.press(on, rail100, &v, 70).?.gesture;
    try expect(!g.move(off, rail100, &v, 90));
    try expect(!g.release(off, rail100, &v, 95));
    try expectEqual(@as(f32, 0.7), v);
    try expect(g.cancel(&v));
    try expectEqual(@as(f32, 0.2), v);
}

test "positions that aren't finite are ignored" {
    const m: Model = .{};
    var v: f32 = 0.2;
    for ([_]f32{ nan, inf, -inf }) |pos| {
        try expectEqual(@as(?Gesture.Pressed, null), Gesture.press(m, rail100, &v, pos));
    }
    var g = Gesture.press(m, rail100, &v, 20).?.gesture;
    for ([_]f32{ nan, inf, -inf }) |pos| try expect(!g.move(m, rail100, &v, pos));
    try expectEqual(@as(f32, 0.2), v);
    try expect(g.move(m, rail100, &v, 30)); // and the drag goes on
}

test "a vertical slider with min at the bottom, by negated y" {
    // Track from y = 50 (top, max) to y = 250 (bottom, min), thumb 20 tall.
    const m: Model = .{ .max = 10, .step = 1 };
    const rail = Rail.inside(-250, 200, 20); // along -y
    var v: f32 = 0;
    try expectEqual(@as(f32, -240), rail.centre(0)); // y = 240
    const p = Gesture.press(m, rail, &v, -(150)).?; // the middle
    try expect(p.changed);
    try expectEqual(@as(f32, 5), v);
    var g = p.gesture;
    try expect(g.move(m, rail, &v, -(60))); // near the top
    try expectEqual(@as(f32, 10), v);
}

test "the harness recipe: press the thumb, move to the fraction's centre" {
    const m: Model = .{ .min = 0, .max = 100, .step = 1 };
    const rail = Rail.inside(12.5, 237.25, 18);
    var v: f32 = 33;
    var g = Gesture.press(m, rail, &v, rail.centre(m.fraction(v))).?.gesture;
    _ = g.move(m, rail, &v, rail.centre(0.8));
    _ = g.release(m, rail, &v, rail.centre(0.8));
    try expectEqual(@as(f32, 80), v);
    try expectEqual(m.at(0.8).?, v);
}

// ---------------------------------------------------------------------------------------------
// Randomized: a brute-force reference that lists every stop

const Ref = struct {
    lo: f64,
    hi: f64,
    stops: [4096]f64 = undefined,
    n: usize = 0,

    /// List every stop below `hi`, merging the last into `hi` within the specified tolerance.
    fn init(min: f32, max: f32, step: f64) ?Ref {
        var r: Ref = .{ .lo = min, .hi = max };
        const count = (r.hi - r.lo) / step;
        var i: usize = 0;
        while (true) : (i += 1) {
            const fi: f64 = @floatFromInt(i);
            if (i >= 1 and @abs(count - fi) <= @min(1e-6 * fi, 0.001)) break;
            const x = r.lo + fi * step;
            if (x >= r.hi) break;
            if (r.n == r.stops.len - 1) return null;
            r.stops[r.n] = x;
            r.n += 1;
        }
        r.stops[r.n] = r.hi;
        r.n += 1;
        return r;
    }

    fn nearest(r: *const Ref, x: f64) f32 {
        var best: f64 = r.stops[0];
        for (r.stops[1..r.n]) |s| {
            if (@abs(s - x) <= @abs(best - x)) best = s; // ties go up: stops ascend
        }
        return @floatCast(best);
    }

    fn above(r: *const Ref, v: f32) f32 {
        for (r.stops[0..r.n]) |s| {
            const c: f32 = @floatCast(s);
            if (c > v) return c;
        }
        return @floatCast(r.hi);
    }

    fn below(r: *const Ref, v: f32) f32 {
        var i = r.n;
        while (i > 0) {
            i -= 1;
            const c: f32 = @floatCast(r.stops[i]);
            if (c < v) return c;
        }
        return @floatCast(r.lo);
    }
};

fn randomRange(rand: std.Random) struct { min: f32, max: f32, step: ?f32 } {
    const scale = std.math.pow(f32, 10, @floatFromInt(rand.intRangeAtMost(i32, -3, 6)));
    const a = (rand.float(f32) * 2 - 1) * scale;
    const span = (rand.float(f32) + 0.01) * scale * @as(f32, if (rand.boolean()) 1 else 0.05);
    const b = a + span;
    const step: ?f32 = switch (rand.intRangeLessThan(u8, 0, 4)) {
        0 => null,
        1 => span / @as(f32, @floatFromInt(rand.intRangeAtMost(u32, 1, 400))), // about whole
        2 => span * (rand.float(f32) * 0.3 + 0.002), // usually not whole
        else => span * (rand.float(f32) * 2 + 0.01), // sometimes bigger than the range
    };
    return .{ .min = a, .max = b, .step = step };
}

/// f32 stops this far apart (in ulps of the bigger end) are told apart, so the reference's
/// "next f32 stop" and the model agree.
fn distinguishable(min: f32, max: f32, step: f64) bool {
    const mag = @max(@abs(min), @abs(max));
    return step >= 8 * @as(f64, std.math.floatEps(f32)) * mag;
}

test "randomized: snapping and keys match a list of every stop" {
    var prng: std.Random.DefaultPrng = .init(0x5117_de12_2026);
    const rand = prng.random();
    var cases: usize = 0;
    var compared: usize = 0;
    while (cases < 3000) {
        const c = randomRange(rand);
        if (!(c.max > c.min)) continue;
        const m: Model = .{ .min = c.min, .max = c.max, .step = c.step };
        const span = @as(f64, c.max) - c.min;
        const pointer_step: ?f64 = if (m.stepOf()) |s| s else null;
        const key_step: f64 = pointer_step orelse span / 100;
        if (!distinguishable(c.min, c.max, key_step)) continue;
        const ref_key = Ref.init(c.min, c.max, key_step) orelse continue;
        const ref_ptr: ?Ref = if (pointer_step) |s| Ref.init(c.min, c.max, s) orelse continue else null;
        cases += 1;

        for (0..40) |_| {
            // Pointer: the value at a fraction.
            const f = rand.float(f32) * 1.2 - 0.1;
            const x: f64 = if (f <= 0) c.min else if (f >= 1) c.max else @min(@as(f64, c.min) + f * span, c.max);
            const want_at: f32 = if (ref_ptr) |*r| r.nearest(x) else @floatCast(x);
            try expectEqual(want_at, m.at(f).?);

            // Keys from a value on a stop, between stops, or outside the range.
            var v: f32 = switch (rand.intRangeLessThan(u8, 0, 3)) {
                0 => @floatCast(ref_key.stops[rand.uintLessThan(usize, ref_key.n)]),
                1 => @floatCast(@as(f64, c.min) + rand.float(f64) * span),
                else => @floatCast(@as(f64, c.min) + (rand.float(f64) * 3 - 1) * span),
            };
            const clamped = std.math.clamp(v, c.min, c.max);
            const up = v;
            _ = press(m, &v, .increase);
            try expectEqual(ref_key.above(clamped), v);
            v = up;
            _ = press(m, &v, .decrease);
            try expectEqual(ref_key.below(clamped), v);
            compared += 3;
        }
    }
    try expect(compared >= 3000 * 40 * 3);
}

test "randomized: drags match the reference mapping" {
    var prng: std.Random.DefaultPrng = .init(0xd2a6_0e);
    const rand = prng.random();
    var cases: usize = 0;
    while (cases < 2000) {
        const c = randomRange(rand);
        if (!(c.max > c.min)) continue;
        const m: Model = .{ .min = c.min, .max = c.max, .step = c.step };
        const ref: ?Ref = if (m.stepOf()) |s| Ref.init(c.min, c.max, s) orelse continue else null;
        cases += 1;
        const span = @as(f64, c.max) - c.min;
        const toValue = struct {
            fn f(r: ?Ref, lo: f32, hi: f32, sp: f64, fr: f64) f32 {
                const x: f64 = if (fr <= 0) lo else if (fr >= 1) hi else @min(@as(f64, lo) + fr * sp, hi);
                return if (r) |*rr| rr.nearest(x) else @floatCast(x);
            }
        }.f;

        const rail: Rail = .{
            .start = (rand.float(f32) - 0.5) * 2000,
            .travel = rand.float(f32) * 900 + 0.5,
            .thumb = rand.float(f32) * 30,
        };
        var v: f32 = @floatCast(@as(f64, c.min) + rand.float(f64) * span);
        const before = v;
        const pos0 = rail.start + (rand.float(f32) * 1.4 - 0.2) * rail.travel;

        // Reference press.
        const centre: f64 = @as(f64, rail.start) + @as(f64, m.fraction(v)) * rail.travel;
        const on_thumb = @abs(@as(f64, pos0) - centre) <= @as(f64, rail.thumb) / 2;
        const grab: f64 = if (on_thumb) @as(f64, pos0) - @as(f32, @floatCast(centre)) else 0;
        var want = if (on_thumb) v else toValue(ref, c.min, c.max, span, std.math.clamp((@as(f64, pos0) - rail.start) / rail.travel, 0, 1));

        const p = Gesture.press(m, rail, &v, pos0).?;
        try expectEqual(want, v);
        try expectEqual(want != before, p.changed);
        var g = p.gesture;
        for (0..8) |_| {
            const pos = rail.start + (rand.float(f32) * 1.6 - 0.3) * rail.travel;
            if (pos == g.last) continue;
            const old = v;
            want = toValue(ref, c.min, c.max, span, std.math.clamp((@as(f64, pos) - grab - rail.start) / rail.travel, 0, 1));
            try expectEqual(want != old, g.move(m, rail, &v, pos));
            try expectEqual(want, v);
        }
        if (rand.boolean()) {
            _ = g.cancel(&v);
            try expectEqual(before, v);
        }
    }
}

test "randomized: at and fraction are monotonic and round-trip" {
    var prng: std.Random.DefaultPrng = .init(0x0f_ac7);
    const rand = prng.random();
    for (0..2000) |_| {
        const c = randomRange(rand);
        if (!(c.max > c.min)) continue;
        const m: Model = .{ .min = c.min, .max = c.max, .step = c.step };
        const cont: Model = .{ .min = c.min, .max = c.max };
        var prev_at = c.min;
        var prev_frac: f32 = 0;
        var f: f32 = 0;
        while (f <= 1) : (f += 1.0 / 128.0) {
            const a = m.at(f).?;
            try expect(a >= prev_at and a >= c.min and a <= c.max);
            prev_at = a;
            const x = cont.at(f).?;
            const fr = m.fraction(x);
            try expect(fr >= prev_frac and fr >= 0 and fr <= 1);
            prev_frac = fr;
            // Back to the same value, within an f32 step of rounding the fraction.
            const back = cont.at(fr).?;
            const tol = 2 * std.math.floatEps(f32) * @max(@abs(c.min), @abs(c.max));
            try expect(@abs(back - x) <= tol);
        }
        try expectEqual(c.max, prev_at);
    }
}

test "randomized: garbage in never publishes a non-finite or out-of-range value" {
    var prng: std.Random.DefaultPrng = .init(0xbad_f1047);
    const rand = prng.random();
    const odd = [_]f32{ nan, inf, -inf, 0, -0.0, 1, -1, big, -big, std.math.floatTrueMin(f32), 1e-30, 1e30 };
    const pick = struct {
        fn f(r: std.Random, list: []const f32) f32 {
            return switch (r.intRangeLessThan(u8, 0, 3)) {
                0 => list[r.uintLessThan(usize, list.len)],
                1 => @bitCast(r.int(u32)),
                else => (r.float(f32) * 2 - 1) * 100,
            };
        }
    }.f;
    for (0..200_000) |_| {
        const m: Model = .{
            .min = pick(rand, &odd),
            .max = pick(rand, &odd),
            .step = if (rand.boolean()) pick(rand, &odd) else null,
            .enabled = rand.intRangeLessThan(u8, 0, 8) != 0,
        };
        const rail: Rail = .{ .start = pick(rand, &odd), .travel = pick(rand, &odd), .thumb = pick(rand, &odd) };
        var v = pick(rand, &odd);
        const v0 = v;
        const b = m.bounds();
        const check = struct {
            fn f(bb: ?[2]f32, old: f32, now: f32, changed: bool) !void {
                if (!changed) {
                    try expect(std.mem.eql(u8, std.mem.asBytes(&old), std.mem.asBytes(&now)));
                    return;
                }
                try expect(std.math.isFinite(now));
                try expect(!(old == now));
                const r = bb.?;
                try expect(now >= r[0] and now <= r[1]);
            }
        }.f;
        const fr = m.fraction(v);
        try expect(fr >= 0 and fr <= 1);
        switch (rand.intRangeLessThan(u8, 0, 2)) {
            0 => {
                const k: slider.Key = @fromBackingInt(@intCast(rand.intRangeLessThan(u8, 0, 4)));
                const old = v;
                const changed = slider.key(m, &v, k, .pressed);
                try check(b, old, v, changed);
            },
            else => {
                const old = v;
                if (Gesture.press(m, rail, &v, pick(rand, &odd))) |p| {
                    try check(b, old, v, p.changed);
                    var g = p.gesture;
                    for (0..4) |_| {
                        const o = v;
                        const changed = g.move(m, rail, &v, pick(rand, &odd));
                        try check(b, o, v, changed);
                    }
                    // Cancel puts back the app's value: exactly when it was finite, else in range.
                    const o = v;
                    const undone = g.cancel(&v);
                    if (!undone) try expect(std.mem.eql(u8, std.mem.asBytes(&o), std.mem.asBytes(&v)));
                    if (undone) try expect(std.math.isFinite(v));
                    if (undone and std.math.isFinite(v0)) try expectEqual(v0, v);
                    if (undone and !std.math.isFinite(v0)) try expect(v >= b.?[0] and v <= b.?[1]);
                } else {
                    try expect(std.mem.eql(u8, std.mem.asBytes(&old), std.mem.asBytes(&v)));
                }
            },
        }
    }
}

test "the gesture is small and nothing allocates" {
    try expect(@sizeOf(Gesture) == 16);
    // Every entry point runs with no allocator at all; this checks it stays that way at the type
    // level: none takes one.
    inline for (.{ slider.key, Gesture.press, Gesture.move, Gesture.release, Gesture.cancel, Model.fraction, Model.at }) |f| {
        const params = @typeInfo(@TypeOf(f)).@"fn".param_types;
        inline for (params) |P| try expect(P != std.mem.Allocator);
    }
}

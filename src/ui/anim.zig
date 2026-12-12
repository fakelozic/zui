//! `Anim`: one value easing towards a target on the frame clock (research 2026-12-09 §6).
//!
//! A new value starts at its target. Retargeting mid-flight starts from where the value is now,
//! so a hover that comes and goes quickly never jumps. Time is absolute (monotonic ns, one
//! reading per frame), so a late frame shows the value it should have, and the animation never
//! runs longer than its duration. At or past the end the value is exactly the target.
//!
//! This is what the button's hover and press fade with: 24 bytes, always cubic ease-out, no
//! velocity. For anything that is interrupted, thrown or composed, use `zui.motion`, which this
//! takes its curve from.

const std = @import("std");
const motion = @import("motion");

/// A scalar animated with an ease-out curve.
pub const Anim = struct {
    from: f32 = 0,
    to: f32 = 0,
    start: u64 = 0,
    duration: u64 = 0,

    /// A value resting at `v`.
    pub fn at(v: f32) Anim {
        return .{ .from = v, .to = v };
    }

    /// The value at `now`.
    pub fn value(a: Anim, now: u64) f32 {
        if (a.duration == 0 or now >= a.start +| a.duration) return a.to;
        if (now <= a.start) return a.from;
        const t: f32 = @as(f32, @floatFromInt(now - a.start)) / @as(f32, @floatFromInt(a.duration));
        return a.from + (a.to - a.from) * easeOut(t);
    }

    /// Heads for `target`, taking `duration` ns from the value at `now`. The same target again
    /// changes nothing; a duration of 0 jumps, also when it was already on its way there (reduced
    /// motion turned on half way).
    pub fn set(a: *Anim, target: f32, now: u64, duration: u64) void {
        if (duration == 0) {
            a.* = .at(target);
            return;
        }
        if (a.to == target) return;
        a.* = .{ .from = a.value(now), .to = target, .start = now, .duration = duration };
    }

    /// Jumps to `target` now.
    pub fn jump(a: *Anim, target: f32) void {
        a.* = .at(target);
    }

    /// Still moving at `now`: frames must keep coming.
    pub fn moving(a: Anim, now: u64) bool {
        return a.from != a.to and a.duration != 0 and now < a.start +| a.duration;
    }
};

/// Cubic ease-out: fast at first, settling gently. `motion.Curve.ease_out` is the same curve.
pub fn easeOut(t: f32) f32 {
    return motion.curve.easeOut(f32, t);
}

test "an animation starts at its target, eases, and ends exactly" {
    var a: Anim = .at(0);
    try std.testing.expect(!a.moving(0));
    a.set(1, 1000, 100);
    try std.testing.expectEqual(@as(f32, 0), a.value(1000));
    const mid = a.value(1050);
    try std.testing.expect(mid > 0.5 and mid < 1); // ease-out: past half at half time
    try std.testing.expect(a.moving(1099));
    try std.testing.expectEqual(@as(f32, 1), a.value(1100));
    try std.testing.expect(!a.moving(1100));
    try std.testing.expectEqual(@as(f32, 1), a.value(5000));
}

test "retargeting mid-flight starts from the current value" {
    var a: Anim = .at(0);
    a.set(1, 0, 100);
    const v = a.value(50);
    a.set(0, 50, 100);
    try std.testing.expectEqual(v, a.value(50));
    try std.testing.expectEqual(@as(f32, 0), a.value(150));
    // The same target again doesn't restart it.
    a.set(0, 60, 100);
    try std.testing.expectEqual(@as(u64, 50), a.start);
}

test "a duration of 0 jumps" {
    var a: Anim = .at(0);
    a.set(1, 10, 0);
    try std.testing.expectEqual(@as(f32, 1), a.value(10));
    try std.testing.expect(!a.moving(10));
}

test "the shared curve gives the bits the fades always had" {
    // The formula as it was before the curve moved to `zui.motion` (2f60fb0).
    const old = struct {
        fn easeOut(t: f32) f32 {
            const u = 1 - std.math.clamp(t, 0, 1);
            return 1 - u * u * u;
        }
        fn value(from: f32, to: f32, start: u64, duration: u64, now: u64) f32 {
            if (now >= start +| duration) return to;
            if (now <= start) return from;
            const t: f32 = @as(f32, @floatFromInt(now - start)) / @as(f32, @floatFromInt(duration));
            return from + (to - from) * @This().easeOut(t);
        }
    };
    const ns_per_ms = std.time.ns_per_ms;
    for ([_]u64{ 90, 140, 160 }) |duration| {
        var a: Anim = .at(0.25);
        a.set(1, 1000, duration * ns_per_ms);
        for (0..2000) |i| {
            const now = i * 100_003;
            try std.testing.expectEqual(old.value(0.25, 1, 1000, duration * ns_per_ms, now), a.value(now));
        }
    }
}

test "a duration of 0 ends a fade already on its way to the same place" {
    var a: Anim = .at(0);
    a.set(1, 0, 100);
    a.set(1, 50, 0);
    try std.testing.expect(a.value(50) == 1 and !a.moving(50));
}

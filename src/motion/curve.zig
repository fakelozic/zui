//! `Curve`: how a tween, a keyframe or a timeline part gets from 0 to 1.
//!
//! A curve takes the part of the time gone, `t`, and gives the part of the way gone. The ends are
//! exact: 0 at or before `t` = 0 and 1 at or after `t` = 1, also for a custom curve.
//!
//! **Slopes** are d(way)/d(t) to the right: at `t` = 0 a curve already has the slope it starts
//! with, and at `t` = 1 it is 0, because it has ended. Where two segments of a keyframe track meet,
//! the slope is the one of the segment that starts there.
//!
//! `easeOut` is the curve zui's button fades have always used (`ui.Anim`).

const std = @import("std");

/// How something gets from 0 to 1.
pub const Curve = union(enum) {
    /// The same speed all the way.
    linear,
    /// Starts still, ends fast (cubic): something leaving.
    ease_in,
    /// Starts fast, settles gently (cubic): the usual one for something arriving.
    ease_out,
    /// Still at both ends (cubic): something that moves on its own.
    ease_in_out,
    /// Stays at 0 until the end, then is 1 at once: a step. It needs no frames while it waits.
    hold,
    /// As CSS's `cubic-bezier(x1, y1, x2, y2)` and the drawing tools give it: `.{ .bezier = .{ 0.2, 0, 0, 1 } }`. The `y`s may be outside 0
    /// to 1, for a curve that goes too far and comes back.
    bezier: [4]f32,
    /// The app's own.
    custom: Custom,

    /// An app's own curve. Both functions get `t` between 0 and 1 (ends left out for `value`) and
    /// must not depend on anything else, or the same time would not give the same picture. A result
    /// that is not a finite number counts as the linear curve's.
    pub const Custom = struct {
        /// The part of the way gone at `t`. May pass 1 on the way (a back ease).
        value: *const fn (t: f64) f64,
        /// The slope of `value` at `t`.
        slope: *const fn (t: f64) f64,
    };

    /// The part of the way gone at `t`.
    pub fn at(c: Curve, t: f64) f64 {
        if (!(t > 0)) return 0;
        if (t >= 1) return 1;
        return switch (c) {
            .linear => t,
            .ease_in => t * t * t,
            .ease_out => easeOut(f64, t),
            .ease_in_out => if (t < 0.5) 4 * t * t * t else 1 - 4 * (1 - t) * (1 - t) * (1 - t),
            .hold => 0,
            .bezier => |b| finite(Bezier.of(b).at(t), t),
            .custom => |f| finite(f.value(t), t),
        };
    }

    /// The slope at `t`: 0 before the start and from the end on.
    pub fn slope(c: Curve, t: f64) f64 {
        if (!(t >= 0) or t >= 1) return 0;
        return switch (c) {
            .linear => 1,
            .ease_in => 3 * t * t,
            .ease_out => 3 * (1 - t) * (1 - t),
            .ease_in_out => if (t < 0.5) 12 * t * t else 12 * (1 - t) * (1 - t),
            .hold => 0,
            .bezier => |b| finite(Bezier.of(b).slope(t), 1),
            .custom => |f| finite(f.slope(t), 1),
        };
    }

    fn finite(v: f64, otherwise: f64) f64 {
        return if (std.math.isFinite(v)) v else otherwise;
    }
};

/// A Bézier curve from (0, 0) to (1, 1), for reading its height over a place.
const Bezier = struct {
    x: [2]f64,
    y: [2]f64,

    fn of(b: [4]f32) Bezier {
        // Between 0 and 1 the way across never turns back, so each place has one height.
        return .{ .x = .{ std.math.clamp(b[0], 0, 1), std.math.clamp(b[2], 0, 1) }, .y = .{ b[1], b[3] } };
    }

    fn point(c: [2]f64, s: f64) f64 {
        const u = 1 - s;
        return 3 * u * u * s * c[0] + 3 * u * s * s * c[1] + s * s * s;
    }

    fn speed(c: [2]f64, s: f64) f64 {
        const u = 1 - s;
        return 3 * u * u * c[0] + 6 * u * s * (c[1] - c[0]) + 3 * s * s * (1 - c[1]);
    }

    /// How far along the curve it is over `t`. Newton's steps, held between two ends that close in: it can't run away.
    fn along(b: Bezier, t: f64) f64 {
        var low: f64 = 0;
        var high: f64 = 1;
        var s = t;
        for (0..60) |_| {
            const off = point(b.x, s) - t;
            if (@abs(off) < 1e-12) break;
            if (off > 0) high = s else low = s;
            const next = s - off / speed(b.x, s);
            s = if (next > low and next < high) next else (low + high) / 2;
        }
        return s;
    }

    fn at(b: Bezier, t: f64) f64 {
        return point(b.y, b.along(t));
    }

    fn slope(b: Bezier, t: f64) f64 {
        const s = b.along(t);
        const across = speed(b.x, s);
        if (across > 0.02) return speed(b.y, s) / across;
        // It stands upright here, for an instant: the slope of the thousandth around it.
        const from = @max(t - 5e-4, 0);
        const to = @min(t + 5e-4, 1);
        return (b.at(to) - b.at(from)) / (to - from);
    }
};

/// Cubic ease-out in the float type `T`: fast at first, settling gently. `t` is cut to 0 to 1.
pub fn easeOut(comptime T: type, t: T) T {
    const u = 1 - std.math.clamp(t, 0, 1);
    return 1 - u * u * u;
}

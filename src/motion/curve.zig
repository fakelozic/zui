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
            .custom => |f| finite(f.slope(t), 1),
        };
    }

    fn finite(v: f64, otherwise: f64) f64 {
        return if (std.math.isFinite(v)) v else otherwise;
    }
};

/// Cubic ease-out in the float type `T`: fast at first, settling gently. `t` is cut to 0 to 1.
pub fn easeOut(comptime T: type, t: T) T {
    const u = 1 - std.math.clamp(t, 0, 1);
    return 1 - u * u * u;
}

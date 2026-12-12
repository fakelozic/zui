//! Time and answers: the units every part of `zui.motion` shares, what a sample says, and when the
//! next one is worth taking.
//!
//! **Units.** Every time and every length of time is a `u64` of nanoseconds. A time is absolute: one
//! reading of a monotonic clock (`zui.os.sys.monoNs()`, `Ui.time()`), or of a `Clock`'s own
//! timeline. Velocities are the one thing per second: value units per second.

const std = @import("std");

/// What a motion call can refuse. Nothing is changed when one is returned: the track, clock or
/// timeline is exactly as it was.
pub const Error = error{
    /// A value, target, velocity or tolerance is not a number, is infinite, or is further from 0
    /// than `max_magnitude` (a tolerance must also be above 0).
    BadValue,
    /// A spring's bounce is outside ±`Spring.max_bounce`, its duration is over
    /// `max_spring_duration`, or a physical spring's mass, stiffness or damping can't be used.
    BadSpring,
    /// A clock's rate is not a number above 0 and at most `Clock.max_rate`.
    BadRate,
    /// Keyframes are not in strictly rising order of time.
    BadOrder,
    /// A part ends past the last time a `u64` holds.
    TooLong,
    /// A timeline or keyframe track with nothing in it.
    Empty,
};

/// The largest value, target or velocity taken, either side of 0. Small enough that everything
/// worked out from it fits an `f32`.
pub const max_magnitude: f64 = 1e30;

/// `n` milliseconds in ns, for writing times: `ms(95)`. Saturates.
pub fn ms(n: u64) u64 {
    return n *| std.time.ns_per_ms;
}

/// The seconds from `from` to `to`; 0 when `to` is not after `from`.
pub fn seconds(from: u64, to: u64) f64 {
    return @as(f64, @floatFromInt(to -| from)) / std.time.ns_per_s;
}

/// Seconds as ns, rounded up, so a deadline made from it is never early. Saturates; 0 for a
/// negative number or one that is not a number.
pub fn nanoseconds(s: f64) u64 {
    const ns = @ceil(s * std.time.ns_per_s);
    if (!(ns > 0)) return 0;
    if (ns >= 0x1p64) return std.math.maxInt(u64);
    return @intFromFloat(ns);
}

/// Whether `v` can be used as a value or a velocity.
pub fn usable(v: f64) bool {
    return @abs(v) <= max_magnitude; // false for NaN
}

/// An `f64` as the nearest `f32`, at most the largest finite one.
pub fn narrow(v: f64) f32 {
    const most: f64 = std.math.floatMax(f32);
    return @floatCast(std.math.clamp(v, -most, most));
}

/// When the next sample is worth taking: what an app does with its loop after a frame.
pub const Next = union(enum) {
    /// Never, until something is edited: the value stays as it is. Sleep with no timeout.
    rest,
    /// Nothing changes before this time (in the clock the sample was asked in). Sleep until then.
    at: u64,
    /// It is moving: sample again at the next frame the display is ready for.
    frame,

    /// The sooner of two: how the needs of everything on a screen become one answer.
    pub fn sooner(a: Next, b: Next) Next {
        return switch (a) {
            .rest => b,
            .frame => .frame,
            .at => |x| switch (b) {
                .rest => a,
                .frame => .frame,
                .at => |y| .{ .at = @min(x, y) },
            },
        };
    }

    /// Whether a frame should be drawn at `now`: something moves, or its deadline has come.
    pub fn due(n: Next, now: u64) bool {
        return switch (n) {
            .rest => false,
            .at => |t| now >= t,
            .frame => true,
        };
    }

    /// The deadline, when that is all that is waited for.
    pub fn deadline(n: Next) ?u64 {
        return if (n == .at) n.at else null;
    }
};

/// What something animated is at one instant. Taking one changes nothing.
pub const Sample = struct {
    /// The value.
    value: f32,
    /// How fast it changes, per second. 0 while it waits and once it rests.
    velocity: f32 = 0,
    /// When another sample is worth taking.
    next: Next = .rest,

    /// Moving now (not waiting, not at rest).
    pub fn moving(s: Sample) bool {
        return s.next == .frame;
    }

    /// The same motion between other ends: a 0 to 1 sample becomes one from `from` to `to`, with
    /// its velocity in the new units. 0 and 1 give the ends exactly; a value past 1 goes past `to`.
    pub fn map(s: Sample, from: f32, to: f32) Sample {
        const v = if (s.value == 1) to else from + (to - from) * s.value;
        return .{ .value = v, .velocity = s.velocity * (to - from), .next = s.next };
    }
};

/// A value and its velocity at full precision: what a track hands from one segment to the next.
pub const State = struct {
    /// The value.
    value: f64,
    /// Per second.
    velocity: f64 = 0,
};

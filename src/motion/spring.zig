//! Springs, in closed form. A spring is described as SwiftUI does, by how long it takes and how much
//! it bounces, or by mass, stiffness and damping. Position and velocity come from the solution of
//! x'' + 2ζω·x' + ω²·x = 0 at the time asked for, never from stepping, so a late frame shows where
//! the spring really is.
//!
//! The maths is from Tempo's `motion.zig` (zroid-tools, c0e74d55e277, MIT, same author). What changed:
//!
//! - one form for all three dampings, x = x0·C + (v0 + ζω·x0)·S, with sin(y)/y and e^y − 1 worked
//!   out so they stay accurate when the spring is almost critically damped;
//! - when it rests is worked out once, from a bound on everything after it (`Wave.settle`). Tempo
//!   looked at one instant and latched a flag, so a fast crossing of the target or the order of the
//!   reads could matter.

const std = @import("std");
const time = @import("time.zig");

const Error = time.Error;
const State = time.State;

/// How close to its target, and how slow, a track must stay for good before it is put exactly on
/// its target at rest. Give it in the track's own units.
pub const Tolerance = struct {
    /// Distance from the target.
    value: f64,
    /// Speed, per second.
    speed: f64,

    /// For values that go from about 0 to 1 (progress, opacity): a thousandth of the way. Safe for
    /// pixels too, where it only moves a few frames longer than anyone can see.
    pub const unit: Tolerance = .{ .value = 0.001, .speed = 0.01 };
    /// For values in logical pixels: a twentieth of one.
    pub const pixels: Tolerance = .{ .value = 0.05, .speed = 1 };

    /// Refuses tolerances that are not above 0: motion would never end.
    pub fn check(t: Tolerance) Error!void {
        if (!(time.usable(t.value) and time.usable(t.speed) and t.value > 0 and t.speed > 0)) return error.BadValue;
    }
};

/// How a spring moves. Plain data: use a preset, or `.{ .duration = ms(350), .bounce = 0.15 }`.
/// Every edit that uses one checks it (`error.BadSpring`).
pub const Spring = struct {
    /// The period of the undamped oscillation, ns: about how long it seems to take. 0 jumps.
    duration: u64 = time.ms(500),
    /// 0 is critically damped: the quickest way there without passing the target (from rest). Above
    /// 0 it passes it and comes back, below 0 it creeps. From -`max_bounce` to `max_bounce`.
    bounce: f64 = 0,

    /// The most `bounce` can be, either way. At 1 it would never stop.
    pub const max_bounce: f64 = 0.99;

    /// No bounce, half a second.
    pub const smooth: Spring = .{ .duration = time.ms(500) };
    /// Quick, with a hint of bounce: a selection that follows a click.
    pub const snappy: Spring = .{ .duration = time.ms(350), .bounce = 0.15 };
    /// Plainly bounces.
    pub const bouncy: Spring = .{ .duration = time.ms(500), .bounce = 0.3 };

    /// Refuses a spring that can't be used.
    pub fn check(s: Spring) Error!void {
        if (!(@abs(s.bounce) <= max_bounce) or s.duration > max_spring_duration) return error.BadSpring;
    }

    /// The spring with this mass, stiffness and damping, as CSS and Android tools give them. All
    /// three must be above 0, and the result within `max_bounce` and `max_spring_duration`.
    pub fn physical(mass: f64, stiffness: f64, damping: f64) Error!Spring {
        if (!(time.usable(mass) and time.usable(stiffness) and time.usable(damping))) return error.BadSpring;
        if (!(mass > 0 and stiffness > 0 and damping > 0)) return error.BadSpring;
        const zeta = damping / (2 * @sqrt(stiffness) * @sqrt(mass));
        const period = 2 * std.math.pi * @sqrt(mass / stiffness) * std.time.ns_per_s;
        if (!(period >= 1 and period <= @as(f64, @floatFromInt(max_spring_duration)))) return error.BadSpring;
        const s: Spring = .{
            .duration = @intFromFloat(@round(period)),
            .bounce = if (zeta <= 1) 1 - zeta else 1 / zeta - 1,
        };
        try s.check();
        return s;
    }

    /// The numbers its curve is drawn from. The spring must pass `check` and last longer than 0.
    pub fn wave(s: Spring) Wave {
        const omega = 2 * std.math.pi * std.time.ns_per_s / @as(f64, @floatFromInt(s.duration));
        const zeta = if (s.bounce >= 0) 1 - s.bounce else 1 / (1 + s.bounce);
        return .{
            .omega = omega,
            .damp = zeta * omega,
            .beta = omega * @sqrt(@abs((zeta - 1) * (zeta + 1))),
            .over = zeta > 1,
        };
    }
};

/// The longest `Spring.duration`: an hour.
pub const max_spring_duration: u64 = std.time.ns_per_hour;

/// A spring ready to be sampled: its frequencies. A track keeps one, so a sample costs no more than
/// an exponential and a sine.
pub const Wave = struct {
    /// Undamped angular frequency, per second.
    omega: f64,
    /// ζω: how fast it dies down, per second.
    damp: f64,
    /// ω·√|ζ² − 1|: how fast it swings (or, when `over`, how far apart its two decays are).
    beta: f64,
    /// Overdamped.
    over: bool,

    /// The displacement from the target and its velocity, `t` seconds after being at
    /// `from.value` away from it with `from.velocity`.
    pub fn at(w: Wave, from: State, t: f64) State {
        // x = x0·C + (v0 + a·x0)·S and x' = v0·C − (a·v0 + ω²·x0)·S, where C and S are the decayed
        // cosine and sine over β (their hyperbolic twins when overdamped). Both hold their values
        // as β goes to 0, where S is t·e^(−at).
        var c: f64 = undefined;
        var s: f64 = undefined;
        if (w.over) {
            // −(a − β), written so the difference isn't lost when a and β are almost the same.
            const slow = -w.omega * w.omega / (w.damp + w.beta);
            const e = @exp(slow * t);
            const m = std.math.expm1(-2 * w.beta * t);
            c = e * (1 + m / 2);
            s = if (w.beta > 0) e * -m / (2 * w.beta) else e * t;
        } else {
            const e = @exp(-w.damp * t);
            const y = w.beta * t;
            c = e * @cos(y);
            s = if (y > 0) e * t * (@sin(y) / y) else e * t;
        }
        return .{
            .value = from.value * c + (from.velocity + w.damp * from.value) * s,
            .velocity = from.velocity * c - (w.damp * from.velocity + w.omega * w.omega * from.value) * s,
        };
    }

    /// How long until it is within `tol` of its target, in place and in speed, **and stays there**,
    /// in seconds. It bounds both by e^(−d·t)·(p + q·min(t, m)), which only falls from its one peak
    /// on, and finds where that gets small enough. So the answer is a little late, never early: a
    /// fast crossing or a turning point doesn't count.
    pub fn settle(w: Wave, from: State, tol: Tolerance) f64 {
        const d = if (w.over) w.omega * w.omega / (w.damp + w.beta) else w.damp;
        const m = if (w.beta > 0) (if (w.over) 1 / (2 * w.beta) else 1 / w.beta) else std.math.inf(f64);
        const place = quiet(@abs(from.value), @abs(from.velocity + w.damp * from.value), m, d, tol.value);
        const speed = quiet(@abs(from.velocity), @abs(w.damp * from.velocity + w.omega * w.omega * from.value), m, d, tol.speed);
        const end = @max(place, speed);
        if (!w.over or !(w.beta > 0)) return end;
        // Overdamped, it is two plain decays, c1·e^(−d·t) + c2·e^(−f·t). Well away from critical
        // damping the sum of their sizes is the closer bound: the first one counts a quick push
        // that dies down at once as if it crept.
        const f = w.damp + w.beta;
        const c1 = (from.velocity + f * from.value) / (2 * w.beta);
        const c2 = from.value - c1;
        return @min(end, @max(
            twoDecays(@abs(c1), d, @abs(c2), f, tol.value),
            twoDecays(@abs(c1) * d, d, @abs(c2) * f, f, tol.speed),
        ));
    }

    /// The first time from which a·e^(−d·t) + b·e^(−f·t) stays at or below `eps`; infinite if it
    /// wasn't found.
    fn twoDecays(a: f64, d: f64, b: f64, f: f64, eps: f64) f64 {
        var t: f64 = 0;
        for (0..40) |_| {
            const x = a * @exp(-d * t);
            const y = b * @exp(-f * t);
            if (x + y <= eps) return t;
            // Newton on the logarithm, which is convex here: it comes up to the answer from below,
            // so a hair is added to get there.
            t += @log((x + y) / eps) * (x + y) / (d * x + f * y) * (1 + 1e-9) + 1e-12;
        }
        return std.math.inf(f64);
    }

    /// The first time from which e^(−d·t)·(p + q·min(t, m)) stays at or below `eps`.
    fn quiet(p: f64, q: f64, m: f64, d: f64, eps: f64) f64 {
        const peak = if (q > 0) std.math.clamp(1 / d - p / q, 0, m) else 0;
        if (@exp(-d * peak) * (p + q * @min(peak, m)) <= eps) return 0;
        // Newton on the logarithm. It is concave and falls from the peak on, so its tangents lie
        // above it: every step lands at or past the answer, then comes down on it.
        var t = peak + 1 / d;
        for (0..12) |_| {
            const inside = p + q * @min(t, m);
            const high = @log(inside / eps) - d * t;
            const falls = d - (if (t < m) q / inside else 0);
            const step = high / falls;
            t += step;
            if (@abs(step) <= t * 1e-12) break;
        }
        return @max(t, 0);
    }
};

/// How a fling slows down: its speed falls by e (2.7×) every `tau`.
pub const Decay = struct {
    /// The time constant, ns. 450 ms is close to a phone's list. 0 stops at once.
    tau: u64 = time.ms(450),

    /// How far a fling at `velocity` goes before it stops: use it to pick where it should land.
    pub fn distance(d: Decay, velocity: f64) f64 {
        return velocity * time.seconds(0, d.tau);
    }
};

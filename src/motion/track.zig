//! `Track`: one animated number the app keeps. It knows where it is heading, how, and since when, and
//! gives its value, velocity and next need at any time.
//!
//! **Reading never changes it.** `sample` takes the track by value: read it twice, out of order, or
//! not at all, and nothing is different. Only the edits change it: `to`, `throwTo`, `fling`, `tween`,
//! `jump`, `stop`, `finish` and `keepWithin`. Each starts a new segment at the time it is given, from
//! the exact place (and, for `to` and `fling`, velocity) the track had then, not from the last frame.
//!
//! **A track holds its current segment only.** To see an earlier one, replay the edits from the start
//! (`zui.ui.testing.Replay` does it for a whole view).
//!
//! **Times in the past are fine.** Give an edit the time of the event that caused it, even though the
//! frame comes later: that is what makes the result the same at any frame rate. An edit timed before
//! the current segment's start counts from that start. An edit timed ahead makes the track wait at
//! the place it will start from, so only give one to a track at rest.

const std = @import("std");
const time = @import("time.zig");
const spring_mod = @import("spring.zig");
const curve_mod = @import("curve.zig");

const Error = time.Error;
const State = time.State;
const Sample = time.Sample;
const Spring = spring_mod.Spring;
const Tolerance = spring_mod.Tolerance;
const Decay = spring_mod.Decay;
const Curve = curve_mod.Curve;

/// One animated number. `.{}` rests at 0; `init` rests anywhere. It is plain data with no pointers
/// but a custom curve's functions: copy it, compare it, keep it in the app's state.
pub const Track = struct {
    /// What `to`, `throwTo` and `keepWithin` use from their next segment on. The one running keeps
    /// the spring it started with.
    spring: Spring = .smooth,
    /// When a spring or a fling counts as there. Match it to the units: `.pixels` or `.unit`.
    tolerance: Tolerance = .unit,
    /// How it is moving. Read it; change it through the edits.
    segment: Segment = .still,
    /// Where it is heading, or rests. For a fling, where it will stop.
    target: f64 = 0,
    /// Where the segment starts.
    from: f64 = 0,
    /// The velocity it starts with, per second.
    velocity: f64 = 0,
    /// When the segment starts.
    start: u64 = 0,
    /// How long until it rests, ns.
    length: u64 = 0,
    /// It was put where it is, or stopped there (`init`, `jump`, `stop`): a hand may hold it, so `keepWithin` leaves it there.
    held: bool = true,

    /// How a track moves in its current segment.
    pub const Segment = union(enum) {
        /// At rest.
        still,
        /// A spring to the target.
        spring: spring_mod.Wave,
        /// A curve to the target.
        tween: Curve,
        /// A fling slowing down; its time constant in seconds.
        decay: f64,
    };

    /// How a track starts.
    pub const Options = struct {
        /// See `Track.spring`.
        spring: Spring = .smooth,
        /// See `Track.tolerance`.
        tolerance: Tolerance = .unit,
    };

    /// A track at rest at `place`. Fails with `BadValue` or `BadSpring`.
    pub fn init(place: f64, options: Options) Error!Track {
        if (!time.usable(place)) return error.BadValue;
        try options.spring.check();
        try options.tolerance.check();
        return .{ .spring = options.spring, .tolerance = options.tolerance, .target = place, .from = place };
    }

    // ── reading ──────────────────────────────────────────────────────────────────────────────────
    // By its address: a copy of it that is read at once makes the processor wait, and doubled the time of a reading.

    /// Where it is at `now`, how fast it moves, and when to look again. Before the segment's start it
    /// waits at the start with no velocity. From the end on it is exactly on its target, with no
    /// velocity, at every later time until an edit.
    pub fn sample(t: *const Track, now: u64) Sample {
        if (t.segment == .still) return .{ .value = time.narrow(t.target) };
        if (now < t.start) return .{ .value = time.narrow(t.from), .next = .{ .at = t.start } };
        if (now - t.start >= t.length) return .{ .value = time.narrow(t.target) };
        if (t.segment == .tween and t.segment.tween == .hold)
            return .{ .value = time.narrow(t.from), .next = .{ .at = t.start +| t.length } };
        const s = t.state(now);
        return .{ .value = time.narrow(s.value), .velocity = time.narrow(s.velocity), .next = .frame };
    }

    /// Just the value at `now`.
    pub fn value(t: *const Track, now: u64) f32 {
        return t.sample(now).value;
    }

    /// The value and velocity at `now` in full precision: what an edit at `now` starts from.
    pub fn state(t: *const Track, now: u64) State {
        if (t.segment == .still) return .{ .value = t.target };
        if (now < t.start) return .{ .value = t.from };
        if (now - t.start >= t.length) return .{ .value = t.target };
        // Exactly what it started with, whatever the sums below round to.
        if (now == t.start and t.segment != .tween) return .{ .value = t.from, .velocity = t.velocity };
        const s = time.seconds(t.start, now);
        switch (t.segment) {
            .still => unreachable, // returned above
            .spring => |wave| {
                const x = wave.at(.{ .value = t.from - t.target, .velocity = t.velocity }, s);
                return .{ .value = t.target + x.value, .velocity = x.velocity };
            },
            .tween => |curve| {
                // Only the integer end check above may release a hold, even if s / whole rounds to 1.
                if (curve == .hold) return .{ .value = t.from };
                const whole = time.seconds(0, t.length);
                const way = t.target - t.from;
                return .{ .value = t.from + way * curve.at(s / whole), .velocity = way * curve.slope(s / whole) / whole };
            },
            .decay => |tau| {
                const gone = std.math.expm1(-s / tau);
                return .{ .value = t.from - t.velocity * tau * gone, .velocity = t.velocity * (1 + gone) };
            },
        }
    }

    /// When a fling passes `at`, or null if it stops before, is already past, or isn't a fling.
    /// Rounded up, so the fling has passed it by then; never after it rests.
    pub fn crossing(t: *const Track, at: f64) ?u64 {
        if (t.segment != .decay) return null;
        const part = (at - t.from) / (t.velocity * t.segment.decay);
        if (!(part > 0 and part < 1)) return null;
        const gone = time.nanoseconds(-t.segment.decay * std.math.log1p(-part));
        return t.start +| @min(gone, t.length);
    }

    // ── edits ────────────────────────────────────────────────────────────────────────────────────

    /// Springs to `target` from where it is at `at`, keeping its velocity. Call it every frame with
    /// the target the app wants: the target it already has changes nothing and costs a comparison.
    pub fn to(t: *Track, target: f64, at: u64) Error!void {
        if (target == t.target and t.segment != .decay) return;
        try t.aim(target, null, at);
    }

    /// Springs to `target` starting with `velocity`: a drag let go towards a place.
    pub fn throwTo(t: *Track, target: f64, velocity: f64, at: u64) Error!void {
        if (!time.usable(velocity)) return error.BadValue;
        try t.aim(target, velocity, at);
    }

    /// Lets it go with `velocity` (units per second): it slows down and stops at `target`, which says
    /// where that will be. See `keepWithin` for a fling between two ends.
    pub fn fling(t: *Track, velocity: f64, decay: Decay, at: u64) Error!void {
        if (!time.usable(velocity)) return error.BadValue;
        try t.tolerance.check();
        const start = t.notBefore(at);
        const here = t.state(start);
        const tau = time.seconds(0, decay.tau);
        const rest = here.value + velocity * tau;
        if (!time.usable(rest)) return error.BadValue;
        // It is there for good once what is left to go and the speed are both small enough: both
        // only fall, with e^(−t/τ).
        const over = @max(@abs(velocity) * tau / t.tolerance.value, @abs(velocity) / t.tolerance.speed);
        const length = if (tau > 0 and over > 1) time.nanoseconds(tau * @log(over)) else 0;
        // A fling also when it is there already: the hand stood still, or the smallest push. It may have let go past
        // an end, and only a fling is brought back from there (`keepWithin`).
        t.begin(.{ .decay = tau }, .{ .value = here.value, .velocity = velocity }, rest, start, length);
    }

    /// Eases to `target` in `duration` ns along `curve`, from where it is at `at`. A curve starts at
    /// its own speed, so the velocity changes at once: prefer `to` for something that can be
    /// interrupted. The target it already has changes nothing; 0 ns jumps.
    pub fn tween(t: *Track, target: f64, duration: u64, curve: Curve, at: u64) Error!void {
        if (target == t.target and t.segment != .decay) return;
        if (!time.usable(target)) return error.BadValue;
        const start = t.notBefore(at);
        const here = t.state(start);
        t.begin(if (duration == 0) .still else .{ .tween = curve }, .{ .value = here.value }, target, start, duration);
    }

    /// Puts it at `place` at once, at rest: a drag, a reset.
    pub fn jump(t: *Track, place: f64) Error!void {
        if (!time.usable(place)) return error.BadValue;
        t.begin(.still, .{ .value = place }, place, 0, 0);
        t.held = true;
    }

    /// Moves where it is and where it is heading by `distance`, and goes on as it was: what its values are counted from
    /// has moved.
    pub fn shift(t: *Track, distance: f64) Error!void {
        if (!time.usable(t.from + distance) or !time.usable(t.target + distance)) return error.BadValue;
        t.from += distance;
        t.target += distance;
    }

    /// Cancels the motion: it rests where it is at `at`.
    pub fn stop(t: *Track, at: u64) void {
        const start = t.notBefore(at);
        const here = t.state(start).value;
        t.begin(.still, .{ .value = here }, here, start, 0);
        t.held = true;
    }

    /// Puts it where it was heading, at once: reduced motion, or skipping to the end. What an edit timed ahead
    /// was waited for is over, as with `jump`.
    pub fn finish(t: *Track) void {
        t.begin(.still, .{ .value = t.target }, t.target, 0, 0);
    }

    /// Keeps a fling between `min` and `max`: once it passes an end, it springs back to that end from
    /// the exact moment and speed it passed it, however late the frame that asks. Call it every frame
    /// before `sample`. What rests outside, or is on its way there, comes back too: the ends moved. Only what was put out there
    /// stays (`init`, `jump`, `stop`): a hand may hold it. True when it turned one round.
    pub fn keepWithin(t: *Track, min: f64, max: f64, now: u64) Error!bool {
        if (!(time.usable(min) and time.usable(max) and min <= max)) return error.BadValue;
        if (t.segment != .decay) {
            const end = std.math.clamp(t.target, min, max);
            if (end == t.target or t.held) return false;
            try t.aim(end, null, now);
            return true;
        }
        if (t.length == 0) {
            const end = std.math.clamp(t.target, min, max);
            if (end == t.target or now < t.start) return false;
            try t.aim(end, null, t.start);
            return true;
        }
        const out = t.velocity > 0;
        const end: f64, const at: ?u64 = if (t.from > max or (t.from == max and out))
            .{ max, t.start }
        else if (t.from < min or (t.from == min and !out))
            .{ min, t.start }
        else if (out)
            .{ max, t.crossing(max) }
        else
            .{ min, t.crossing(min) };
        const left = at orelse return false;
        if (now < left) return false;
        try t.aim(end, null, left);
        return true;
    }

    /// A spring to `target`, with the velocity it has at `at` or the one given.
    fn aim(t: *Track, target: f64, velocity: ?f64, at: u64) Error!void {
        if (!time.usable(target)) return error.BadValue;
        try t.spring.check();
        try t.tolerance.check();
        const start = t.notBefore(at);
        var here = t.state(start);
        if (velocity) |v| here.velocity = v;
        // Only a chain of extreme edits gets this far out.
        if (!(std.math.isFinite(here.value) and std.math.isFinite(here.velocity))) return error.BadValue;
        if (t.spring.duration == 0) return t.begin(.still, here, target, start, 0);
        const wave = t.spring.wave();
        const length = time.nanoseconds(wave.settle(.{ .value = here.value - target, .velocity = here.velocity }, t.tolerance));
        t.begin(if (length == 0) .still else .{ .spring = wave }, here, target, start, length);
    }

    /// When an edit timed `at` takes hold: never before the segment it ends.
    fn notBefore(t: *const Track, at: u64) u64 {
        return @max(at, t.start);
    }

    fn begin(t: *Track, segment: Segment, from: State, target: f64, start: u64, length: u64) void {
        t.segment = segment;
        t.from = if (segment == .still) target else from.value;
        t.velocity = if (segment == .still) 0 else from.velocity;
        t.target = target;
        t.start = start;
        t.length = length;
        t.held = false;
    }
};

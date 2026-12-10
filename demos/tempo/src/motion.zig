//! Motion, in closed form: springs described as `Spring(duration, bounce)` (SwiftUI's terms),
//! decay flings, iOS-style rubber banding, and Android's impulse velocity tracker.
//!
//! Every animated value is a function of time, never stepped per frame: a frame that comes late
//! still shows exactly where the value is at that moment, retargeting mid-flight keeps the
//! velocity, and each value knows exactly when it has settled, so the app stops asking for frames.
//! Pure Zig with no allocation: tested on the PC (`zig build test`).

const std = @import("std");

pub const ns_per_s: f64 = 1e9;

/// How a spring moves: `duration` is the period (seconds) of the undamped oscillation, `bounce`
/// 0 is critically damped (no overshoot), up to 1 for endless bounce; below 0 is overdamped.
pub const Spring = struct {
    duration: f32 = 0.5,
    bounce: f32 = 0,

    pub const smooth: Spring = .{ .duration = 0.5, .bounce = 0 };
    pub const snappy: Spring = .{ .duration = 0.35, .bounce = 0.15 };
    pub const bouncy: Spring = .{ .duration = 0.5, .bounce = 0.3 };
    pub const quick: Spring = .{ .duration = 0.22, .bounce = 0 };

    fn omega(s: Spring) f64 {
        return 2.0 * std.math.pi / @max(@as(f64, s.duration), 0.01);
    }

    fn zeta(s: Spring) f64 {
        const b: f64 = s.bounce;
        return if (b >= 0) 1.0 - @min(b, 0.99) else 1.0 / (1.0 + @max(b, -0.99));
    }

    /// Displacement from the target and velocity, `t` seconds after starting at displacement
    /// `x0` with velocity `v0`.
    pub fn sample(s: Spring, x0: f64, v0: f64, t: f64) [2]f64 {
        const w = s.omega();
        const z = s.zeta();
        if (z < 1.0 - 1e-6) {
            const a = z * w;
            const wd = w * @sqrt(1.0 - z * z);
            const B = (v0 + a * x0) / wd;
            const e = @exp(-a * t);
            const cs = @cos(wd * t);
            const sn = @sin(wd * t);
            const x = e * (x0 * cs + B * sn);
            const v = e * (-a * (x0 * cs + B * sn) + (-x0 * wd * sn + B * wd * cs));
            return .{ x, v };
        } else if (z <= 1.0 + 1e-6) {
            const c = v0 + w * x0;
            const e = @exp(-w * t);
            return .{ (x0 + c * t) * e, e * (c - w * (x0 + c * t)) };
        } else {
            const r = @sqrt(z * z - 1.0);
            const r1 = -w * (z - r);
            const r2 = -w * (z + r);
            const c2 = (v0 - r1 * x0) / (r2 - r1);
            const c1 = x0 - c2;
            const e1 = @exp(r1 * t);
            const e2 = @exp(r2 * t);
            return .{ c1 * e1 + c2 * e2, c1 * r1 * e1 + c2 * r2 * e2 };
        }
    }
};

/// One animated number: where it is heading, and the spring's state since it last changed course.
pub const Anim = struct {
    target: f32 = 0,
    /// Displacement from `target` and velocity (units per second) at `t0`.
    x0: f64 = 0,
    v0: f64 = 0,
    t0: u64 = 0,
    spring: Spring = .smooth,
    /// Closer than this, and slower than 10× this per second, counts as there.
    eps: f32 = 0.001,
    settled: bool = true,

    pub fn init(value: f32, spring: Spring, eps: f32) Anim {
        return .{ .target = value, .spring = spring, .eps = eps };
    }

    fn state(a: *const Anim, now: u64) [2]f64 {
        if (a.settled) return .{ 0, 0 };
        const t = @as(f64, @floatFromInt(now -| a.t0)) / ns_per_s;
        return a.spring.sample(a.x0, a.v0, t);
    }

    pub fn get(a: *const Anim, now: u64) f32 {
        return a.target + @as(f32, @floatCast(a.state(now)[0]));
    }

    pub fn velocity(a: *const Anim, now: u64) f32 {
        return @floatCast(a.state(now)[1]);
    }

    /// Heads for `target` from wherever it is now, keeping its velocity.
    pub fn to(a: *Anim, target: f32, now: u64) void {
        if (target == a.target and a.settled) return;
        const s = a.state(now);
        const here = a.target + s[0];
        a.x0 = here - target;
        a.v0 = s[1];
        a.t0 = now;
        a.target = target;
        a.settled = false;
    }

    /// Heads for `target` with velocity `v` (units per second): a fling handed over.
    pub fn toWith(a: *Anim, from: f32, target: f32, v: f32, now: u64) void {
        a.x0 = from - target;
        a.v0 = v;
        a.t0 = now;
        a.target = target;
        a.settled = false;
    }

    /// Jumps there, no motion.
    pub fn set(a: *Anim, value: f32) void {
        a.target = value;
        a.x0 = 0;
        a.v0 = 0;
        a.settled = true;
    }

    /// Still moving at `now`; once it isn't, it settles for good (until changed).
    pub fn active(a: *Anim, now: u64) bool {
        if (a.settled) return false;
        const s = a.state(now);
        if (@abs(s[0]) < a.eps and @abs(s[1]) < a.eps * 10) {
            a.settled = true;
            return false;
        }
        return true;
    }
};

/// A fling slowing down: `x(t) = x0 + v0·τ·(1 − e^(−t/τ))`.
pub const Decay = struct {
    x0: f32 = 0,
    v0: f32 = 0,
    t0: u64 = 0,
    /// Seconds: iOS's normal deceleration (0.998 per ms) is about 0.5.
    tau: f32 = 0.45,

    pub fn get(d: Decay, now: u64) f32 {
        const t: f32 = @floatCast(@as(f64, @floatFromInt(now -| d.t0)) / ns_per_s);
        return d.x0 + d.v0 * d.tau * (1 - @exp(-t / d.tau));
    }

    pub fn velocity(d: Decay, now: u64) f32 {
        const t: f32 = @floatCast(@as(f64, @floatFromInt(now -| d.t0)) / ns_per_s);
        return d.v0 * @exp(-t / d.tau);
    }

    /// Where it ends up.
    pub fn rest(d: Decay) f32 {
        return d.x0 + d.v0 * d.tau;
    }
};

/// iOS's rubber band: how far content shows past its edge when pulled `over` past it, in a
/// viewport `dim` long. Pulling further gives less and less, never more than `dim`.
pub fn rubber(over: f32, dim: f32) f32 {
    const c = 0.55;
    const sign: f32 = if (over < 0) -1 else 1;
    const x = @abs(over);
    return sign * (1 - 1 / (x * c / dim + 1)) * dim;
}

/// Android's impulse velocity tracker (VelocityTracker IMPULSE): the velocity whose kinetic
/// energy matches the work the finger did over the last 100 ms. Less jittery at release than a
/// least-squares fit. Fixed size: no allocation.
pub const Velocity = struct {
    const n = 20;
    t: [n]u64 = undefined,
    x: [n]f32 = undefined,
    len: usize = 0,
    head: usize = 0,

    pub fn reset(v: *Velocity) void {
        v.len = 0;
        v.head = 0;
    }

    pub fn add(v: *Velocity, t: u64, x: f32) void {
        v.t[v.head] = t;
        v.x[v.head] = x;
        v.head = (v.head + 1) % n;
        v.len = @min(v.len + 1, n);
    }

    /// Units per second, at time `now` (0 if the finger stopped for 40 ms).
    pub fn get(v: *const Velocity, now: u64) f32 {
        if (v.len < 2) return 0;
        // Oldest first, only the last 100 ms.
        var ts: [n]f64 = undefined;
        var xs: [n]f64 = undefined;
        var count: usize = 0;
        const newest = (v.head + n - 1) % n;
        if (now -| v.t[newest] > 40 * std.time.ns_per_ms) return 0;
        var i: usize = 0;
        while (i < v.len) : (i += 1) {
            const k = (v.head + n - v.len + i) % n;
            if (v.t[newest] -| v.t[k] > 100 * std.time.ns_per_ms) continue;
            ts[count] = @as(f64, @floatFromInt(v.t[k])) / ns_per_s;
            xs[count] = v.x[k];
            count += 1;
        }
        if (count < 2) return 0;
        var work: f64 = 0;
        var j: usize = 1;
        while (j < count) : (j += 1) {
            const dt = ts[j] - ts[j - 1];
            if (dt <= 0) continue;
            const vprev = energyToVelocity(work);
            const vcurr = (xs[j] - xs[j - 1]) / dt;
            work += (vcurr - vprev) * @abs(vcurr);
            if (j == 1) work *= 0.5;
        }
        return @floatCast(energyToVelocity(work));
    }

    fn energyToVelocity(work: f64) f64 {
        return (if (work < 0) @as(f64, -1) else 1) * @sqrt(2 * @abs(work));
    }
};

/// A scrolled list's offset: dragged (rubber-banded past its ends), flung, then sprung back.
pub const Scroller = struct {
    /// The offset shown (0 at the top, `max` at the bottom), in pixels.
    pos: f32 = 0,
    max: f32 = 0,
    dim: f32 = 1,
    mode: enum { idle, drag, fling, spring } = .idle,
    /// While dragging: the offset as if there were no rubber band.
    raw: f32 = 0,
    decay: Decay = .{},
    back: Anim = .init(0, .{ .duration = 0.55, .bounce = 0 }, 0.25),

    pub fn grab(s: *Scroller, now: u64) void {
        _ = s.update(now);
        s.mode = .drag;
        // Catching it past an end keeps the band's stretch as it is.
        s.raw = if (s.pos < 0) -unrubber(-s.pos, s.dim) else if (s.pos > s.max) s.max + unrubber(s.pos - s.max, s.dim) else s.pos;
    }

    pub fn drag(s: *Scroller, delta: f32) void {
        s.raw += delta;
        s.pos = if (s.raw < 0) -rubber(-s.raw, s.dim) else if (s.raw > s.max) s.max + rubber(s.raw - s.max, s.dim) else s.raw;
    }

    /// Let go with velocity `v` (pixels per second, in the direction the offset grows).
    pub fn release(s: *Scroller, v: f32, now: u64) void {
        if (s.pos < 0 or s.pos > s.max) {
            s.springBack(v, now);
        } else if (@abs(v) > 60) {
            s.mode = .fling;
            s.decay = .{ .x0 = s.pos, .v0 = v, .t0 = now };
        } else s.mode = .idle;
    }

    fn springBack(s: *Scroller, v: f32, now: u64) void {
        s.mode = .spring;
        s.back.toWith(s.pos, std.math.clamp(s.pos, 0, s.max), v, now);
    }

    /// Moves it to `now`; true while it is still moving.
    pub fn update(s: *Scroller, now: u64) bool {
        switch (s.mode) {
            .idle, .drag => return s.mode == .drag,
            .fling => {
                s.pos = s.decay.get(now);
                const v = s.decay.velocity(now);
                if (s.pos < 0 or s.pos > s.max) {
                    s.springBack(v, now);
                    return true;
                }
                if (@abs(v) < 12) s.mode = .idle;
                return s.mode != .idle;
            },
            .spring => {
                s.pos = s.back.get(now);
                if (!s.back.active(now)) {
                    s.pos = s.back.target;
                    s.mode = .idle;
                }
                return s.mode != .idle;
            },
        }
    }

    pub fn setBounds(s: *Scroller, max: f32, dim: f32) void {
        s.max = @max(max, 0);
        s.dim = @max(dim, 1);
        if (s.mode == .idle and s.pos > s.max) s.pos = s.max;
    }
};

/// The pull past an edge that shows as `shown` (the inverse of `rubber`).
fn unrubber(shown: f32, dim: f32) f32 {
    const c = 0.55;
    const f = @min(shown / dim, 0.999);
    return (1 / (1 - f) - 1) * dim / c;
}

const testing = std.testing;

test "a spring starts where it is and ends at its target" {
    var a: Anim = .init(0, .smooth, 0.001);
    a.to(100, 0);
    try testing.expectApproxEqAbs(@as(f32, 0), a.get(0), 1e-3);
    try testing.expect(a.active(100 * std.time.ns_per_ms));
    try testing.expectApproxEqAbs(@as(f32, 100), a.get(3 * std.time.ns_per_s), 0.01);
    try testing.expect(!a.active(3 * std.time.ns_per_s));
}

test "critically damped never overshoots, bouncy does" {
    var a: Anim = .init(0, .{ .duration = 0.4, .bounce = 0 }, 0.001);
    a.to(1, 0);
    var b: Anim = .init(0, .{ .duration = 0.4, .bounce = 0.4 }, 0.001);
    b.to(1, 0);
    var most_a: f32 = 0;
    var most_b: f32 = 0;
    var t: u64 = 0;
    while (t < std.time.ns_per_s) : (t += std.time.ns_per_ms) {
        most_a = @max(most_a, a.get(t));
        most_b = @max(most_b, b.get(t));
    }
    try testing.expect(most_a <= 1.0001);
    try testing.expect(most_b > 1.05);
}

test "retargeting mid-flight keeps position and velocity" {
    var a: Anim = .init(0, .snappy, 0.001);
    a.to(100, 0);
    const t = 80 * std.time.ns_per_ms;
    const p = a.get(t);
    const v = a.velocity(t);
    a.to(-50, t);
    try testing.expectApproxEqAbs(p, a.get(t), 1e-3);
    try testing.expectApproxEqAbs(v, a.velocity(t), 1e-2);
}

test "spring velocity is the derivative of its position" {
    for ([_]Spring{ .{ .duration = 0.5, .bounce = 0.3 }, .{ .duration = 0.5, .bounce = 0 }, .{ .duration = 0.5, .bounce = -0.5 } }) |s| {
        const h = 1e-6;
        const a = s.sample(10, 3, 0.1);
        const b = s.sample(10, 3, 0.1 + h);
        try testing.expectApproxEqRel(a[1], (b[0] - a[0]) / h, 1e-3);
    }
}

test "rubber band gives less the further it is pulled, never past the viewport" {
    try testing.expect(rubber(100, 800) < 100);
    try testing.expect(rubber(200, 800) - rubber(100, 800) < rubber(100, 800));
    try testing.expect(rubber(1e6, 800) < 800);
    try testing.expectApproxEqAbs(@as(f32, 300), unrubber(rubber(300, 800), 800), 0.01);
}

test "impulse velocity of a steady swipe is its speed" {
    var v: Velocity = .{};
    var t: u64 = 0;
    var x: f32 = 0;
    for (0..12) |_| {
        v.add(t, x);
        t += 8 * std.time.ns_per_ms;
        x += 8; // 1000 px/s
    }
    try testing.expectApproxEqRel(@as(f32, 1000), v.get(t - 8 * std.time.ns_per_ms), 0.02);
    // A finger that stopped for 50 ms flings nothing.
    try testing.expectEqual(@as(f32, 0), v.get(t + 50 * std.time.ns_per_ms));
}

test "catching a fling stops it where it is" {
    var s: Scroller = .{};
    s.setBounds(1000, 800);
    s.release(3000, 0);
    s.grab(100 * std.time.ns_per_ms);
    try std.testing.expect(s.mode == .drag);
    try std.testing.expect(s.pos > 0 and s.pos < 1000);
}

test "a fling past the end springs back and comes to rest at the end" {
    var s: Scroller = .{};
    s.setBounds(1000, 800);
    s.pos = 900;
    s.release(4000, 0);
    var t: u64 = 0;
    var past = false;
    while (s.update(t)) : (t += 11 * std.time.ns_per_ms) {
        if (s.pos > 1000) past = true;
        try testing.expect(t < 5 * std.time.ns_per_s);
    }
    try testing.expect(past);
    try testing.expectApproxEqAbs(@as(f32, 1000), s.pos, 0.5);
}

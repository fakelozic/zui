//! The motion layer's tests: curves, springs, flings, tracks, the clock, timelines, mapping and
//! transforms, with checks that the tests themselves can fail (negative controls).

const std = @import("std");
const testing = std.testing;
const m = @import("root.zig");

const ms = m.ms;
const s_ns = std.time.ns_per_s;
const max_time = std.math.maxInt(u64);

const nan = std.math.nan(f64);
const inf = std.math.inf(f64);

// ── curves ───────────────────────────────────────────────────────────────────────────────────────

fn wobble(t: f64) f64 {
    return t + 0.2 * @sin(std.math.pi * 2 * t);
}
fn wobbleSlope(t: f64) f64 {
    return 1 + 0.4 * std.math.pi * @cos(std.math.pi * 2 * t);
}
const all_curves = [_]m.Curve{ .linear, .ease_in, .ease_out, .ease_in_out, .hold, .{ .bezier = .{ 0.25, 0.1, 0.25, 1 } }, .{ .bezier = .{ 0.34, 1.56, 0.64, 1 } }, .{ .custom = .{ .value = wobble, .slope = wobbleSlope } } };

test "every curve has exact ends, and stays there outside them" {
    for (all_curves) |c| {
        for ([_]f64{ 0, -0.1, -inf, nan }) |t| try testing.expectEqual(@as(f64, 0), c.at(t));
        for ([_]f64{ 1, 1.5, inf }) |t| try testing.expectEqual(@as(f64, 1), c.at(t));
        for ([_]f64{ -0.1, 1, 1.5, nan, inf }) |t| try testing.expectEqual(@as(f64, 0), c.slope(t));
    }
}

test "a curve's slope is its derivative, away from its ends" {
    const h = 1e-6;
    for (all_curves) |c| for (1..20) |i| {
        const t = @as(f64, @floatFromInt(i)) / 20;
        if (c == .hold) continue;
        try testing.expectApproxEqAbs((c.at(t + h) - c.at(t - h)) / (2 * h), c.slope(t), 1e-4);
    };
}

test "a custom curve that breaks gives the linear one, not a broken picture" {
    const Bad = struct {
        fn f(_: f64) f64 {
            return nan;
        }
    };
    const c: m.Curve = .{ .custom = .{ .value = Bad.f, .slope = Bad.f } };
    try testing.expectEqual(@as(f64, 0.25), c.at(0.25));
    try testing.expectEqual(@as(f64, 1), c.slope(0.25));
}

test "a Bézier curve is where CSS has it, also where it stands upright, and a broken one is linear" {
    // y for x = 0.1, 0.25, 0.5, 0.75 and 0.9, worked out by halving the way along the curve 200 times with 50 digits (Python's decimal).
    const Case = struct { [4]f32, [5]f64 };
    for ([_]Case{
        .{ .{ 0.25, 0.1, 0.25, 1 }, .{ 0.094796306, 0.408510592, 0.802403388, 0.960458978, 0.994316477 } },
        .{ .{ 0.42, 0, 0.58, 1 }, .{ 0.019722455, 0.129161939, 0.500000019, 0.870838078, 0.980277548 } },
        .{ .{ 0.2, 0, 0, 1 }, .{ 0.156249995, 0.607220360, 0.877833605, 0.975480068, 0.996459041 } },
        .{ .{ 0.34, 1.56, 0.64, 1 }, .{ 0.403933026, 0.816289176, 1.087400650, 1.059646851, 1.012615577 } },
        .{ .{ 0.05, 0.7, 0.1, 1 }, .{ 0.621384389, 0.831529742, 0.950247474, 0.990510957, 0.998666346 } },
        .{ .{ 0, 1, 1, 0 }, .{ 0.387400317, 0.479055467, 0.500000000, 0.520944533, 0.612599683 } },
        .{ .{ 1, 0, 0, 1 }, .{ 0.003761675, 0.029724606, 0.500000000, 0.970275394, 0.996238325 } },
    }) |case| {
        const c: m.Curve = .{ .bezier = case[0] };
        for ([_]f64{ 0.1, 0.25, 0.5, 0.75, 0.9 }, case[1]) |t, want| try testing.expectApproxEqAbs(want, c.at(t), 1e-6);
        for (0..1000) |i| {
            const t = @as(f64, @floatFromInt(i)) / 1000;
            // Steep at most: a motion that is caught in its first moment doesn't fly off.
            try testing.expect(@abs(c.slope(t)) < 200);
        }
    }
    const bad: m.Curve = .{ .bezier = .{ 0.2, std.math.nan(f32), 0, 1 } };
    try testing.expectEqual(0.25, bad.at(0.25));
    try testing.expectEqual(1, bad.slope(0.25));
    // Across it can't go back, whatever is asked: the same as at the nearest end.
    const wild: m.Curve = .{ .bezier = .{ -3, 0, 9, 1 } };
    const held: m.Curve = .{ .bezier = .{ 0, 0, 1, 1 } };
    try testing.expectEqual(held.at(0.3), wild.at(0.3));
}

// ── springs ──────────────────────────────────────────────────────────────────────────────────────

const bounces = [_]f64{ 0.99, 0.6, 0.15, 1e-3, 1e-6, 1e-9, 1e-12, 0, -1e-12, -1e-9, -1e-6, -1e-3, -0.4, -0.9, -0.99 };

/// The same equation stepped with fourth-order Runge-Kutta: shares nothing with the closed form.
fn stepped(omega: f64, zeta: f64, from: m.State, t: f64) m.State {
    const n = 20000;
    const h = t / n;
    var x = from.value;
    var v = from.velocity;
    const acc = struct {
        fn f(w: f64, z: f64, p: f64, q: f64) f64 {
            return -2 * z * w * q - w * w * p;
        }
    }.f;
    for (0..n) |_| {
        const k1x = v;
        const k1v = acc(omega, zeta, x, v);
        const k2x = v + h / 2 * k1v;
        const k2v = acc(omega, zeta, x + h / 2 * k1x, v + h / 2 * k1v);
        const k3x = v + h / 2 * k2v;
        const k3v = acc(omega, zeta, x + h / 2 * k2x, v + h / 2 * k2v);
        const k4x = v + h * k3v;
        const k4v = acc(omega, zeta, x + h * k3x, v + h * k3v);
        x += h / 6 * (k1x + 2 * k2x + 2 * k3x + k4x);
        v += h / 6 * (k1v + 2 * k2v + 2 * k3v + k4v);
    }
    return .{ .value = x, .velocity = v };
}

test "a spring agrees with stepping its equation, at every damping" {
    for (bounces) |b| {
        const w = (m.Spring{ .duration = ms(500), .bounce = b }).wave();
        for ([_]m.State{ .{ .value = -100 }, .{ .value = 30, .velocity = -900 }, .{ .value = 0, .velocity = 400 } }) |from| {
            for ([_]f64{ 0.01, 0.095, 0.4 }) |t| {
                const want = stepped(w.omega, w.damp / w.omega, from, t);
                const got = w.at(from, t);
                try testing.expectApproxEqAbs(want.value, got.value, 1e-5);
                try testing.expectApproxEqAbs(want.velocity, got.velocity, 1e-4);
            }
        }
    }
}

test "just either side of critical damping a spring is the critical one" {
    const critical = (m.Spring{ .bounce = 0 }).wave();
    for ([_]f64{ 1e-14, 1e-12, 1e-10, 1e-8 }) |b| for ([_]f64{ b, -b }) |near| {
        const w = (m.Spring{ .bounce = near }).wave();
        for (0..200) |i| {
            const t = @as(f64, @floatFromInt(i)) * 0.01;
            const want = critical.at(.{ .value = -500, .velocity = 3000 }, t);
            const got = w.at(.{ .value = -500, .velocity = 3000 }, t);
            try testing.expectApproxEqAbs(want.value, got.value, 2e-4);
            try testing.expectApproxEqAbs(want.velocity, got.velocity, 2e-2);
        }
    };
}

test "critical damping never passes the target from rest, a bounce does" {
    for ([_]struct { f64, bool }{ .{ 0, false }, .{ -0.5, false }, .{ 0.3, true } }) |case| {
        var up: m.Track = try .init(0, .{ .spring = .{ .duration = ms(400), .bounce = case[0] } });
        try up.to(1, 0);
        var most: f32 = 0;
        for (0..1000) |i| most = @max(most, up.value(ms(i)));
        try testing.expectEqual(case[1], most > 1.01);
        if (!case[1]) try testing.expect(most <= 1);
    }
}

/// Whether the raw spring (not the track, which is put on its target) is inside `tol` at every
/// moment after `from_s` seconds.
fn staysInside(w: m.spring.Wave, from: m.State, tol: m.Tolerance, from_s: f64) bool {
    const period = 2 * std.math.pi / w.omega;
    for (0..20000) |i| {
        const x = w.at(from, from_s + @as(f64, @floatFromInt(i)) * period / 2000);
        if (@abs(x.value) > tol.value * (1 + 1e-9) or @abs(x.velocity) > tol.speed * (1 + 1e-9)) return false;
    }
    return true;
}

test "a spring rests only once it stays inside its tolerance for good, and not much later" {
    for (bounces) |b| for ([_]m.Tolerance{ .unit, .pixels }) |tol| {
        const w = (m.Spring{ .duration = ms(350), .bounce = b }).wave();
        for ([_]m.State{ .{ .value = -240 }, .{ .value = -240, .velocity = 6000 }, .{ .value = 0, .velocity = -2500 }, .{ .value = 1e-4, .velocity = 900 } }) |from| {
            const end = w.settle(from, tol);
            try testing.expect(std.math.isFinite(end) and end > 0);
            try testing.expect(staysInside(w, from, tol, end));
            // Control: the same check fails when asked a fifth too early, so it can fail. That is also
            // how late the answer may be.
            try testing.expect(!staysInside(w, from, tol, end * 0.8));
        }
        try testing.expectEqual(@as(f64, 0), w.settle(.{ .value = 0 }, tol));
    };
}

test "passing the target at speed, or turning round, is not rest" {
    var t: m.Track = try .init(0, .{ .spring = .bouncy, .tolerance = .pixels });
    try t.to(300, 0);
    // Find the first crossing and the first turning point.
    var crossing: ?u64 = null;
    var turning: ?u64 = null;
    var at: u64 = 1;
    while (turning == null) : (at += std.time.ns_per_us * 50) {
        const s = t.sample(at);
        if (crossing == null and s.value >= 300) crossing = at;
        if (crossing != null and s.velocity <= 0) turning = at;
    }
    const through = t.sample(crossing.?);
    try testing.expect(through.moving() and through.velocity > 300);
    const round = t.sample(turning.?);
    try testing.expect(round.moving() and @abs(round.velocity) < 50 and round.value > 301);
}

test "rest is exact, stays, and can be read in any order" {
    for (bounces) |b| for ([_]f64{ 0.1, -777.7 }) |target| {
        var t: m.Track = try .init(12.5, .{ .spring = .{ .duration = ms(350), .bounce = b } });
        try t.to(target, ms(10));
        const end = t.start + t.length;
        try testing.expect(t.sample(end - 1).moving());
        for ([_]u64{ end, end + 1, end + s_ns * 1000, max_time }) |now| {
            const s = t.sample(now);
            try testing.expectEqual(@as(f32, @floatCast(target)), s.value);
            try testing.expectEqual(@as(f32, 0), s.velocity);
            try testing.expectEqual(m.Next.rest, s.next);
        }
        // Reading the end first changed nothing about the middle.
        var fresh: m.Track = try .init(12.5, .{ .spring = .{ .duration = ms(350), .bounce = b } });
        try fresh.to(target, ms(10));
        try testing.expectEqual(fresh.sample(ms(60)), t.sample(ms(60)));
        try testing.expectEqual(fresh, t);
    };
}

test "presets and physical springs settle in a sensible time" {
    for ([_]struct { m.Spring, u64, u64 }{
        .{ .snappy, ms(350), ms(900) },
        .{ .smooth, ms(500), ms(1300) },
        .{ .bouncy, ms(500), ms(1600) },
    }) |case| {
        var t: m.Track = try .init(0, .{ .spring = case[0], .tolerance = .pixels });
        try t.to(240, 0);
        try testing.expect(t.length > case[1] and t.length < case[2]);
    }
    const p: m.Spring = try .physical(1, 100, 20); // critically damped: 20 = 2·√(1·100)
    try testing.expectApproxEqAbs(@as(f64, 0), p.bounce, 1e-12);
    try testing.expectApproxEqRel(2 * std.math.pi / 10.0, m.time.seconds(0, p.duration), 1e-8);
    const soft: m.Spring = try .physical(1, 100, 10);
    try testing.expectApproxEqAbs(@as(f64, 0.5), soft.bounce, 1e-12);
}

// ── tracks ───────────────────────────────────────────────────────────────────────────────────────

test "a reversal at 95 ms keeps its place and speed, and goes on as one curve" {
    for (bounces) |b| {
        var t: m.Track = try .init(0, .{ .spring = .{ .duration = ms(350), .bounce = b }, .tolerance = .pixels });
        try t.to(240, ms(1000));
        const cut = ms(1095);
        const old = t;
        const before = t.state(cut);
        try testing.expect(before.velocity > 10);
        try t.to(0, cut);
        try testing.expectEqual(before, t.state(cut));
        try testing.expectEqual(old.sample(cut).value, t.sample(cut).value);
        // Continuous through the cut: from 1 µs before to 1 µs after it moves by its speed.
        const h = std.time.ns_per_us;
        const moved = t.state(cut + h).value - old.state(cut - h).value;
        try testing.expectApproxEqAbs(before.velocity * 2e-6, moved, 1e-6);
        // It still goes the old way first, then comes back.
        try testing.expect(t.value(cut + ms(1)) > old.value(cut));
        try testing.expectEqual(@as(f32, 0), t.value(cut + t.length));
    }
}

test "control: starting again from standstill fails the continuity check" {
    var t: m.Track = try .init(0, .{ .spring = .snappy, .tolerance = .pixels });
    try t.to(240, 0);
    const before = t.state(ms(95));
    try t.throwTo(0, 0, ms(95)); // what a spring without its velocity would do
    try testing.expectEqual(before.value, t.state(ms(95)).value);
    try testing.expect(@abs(before.velocity - t.state(ms(95)).velocity) > 100);
}

test "the same target again changes nothing; a new one at the same instant wins" {
    var t: m.Track = try .init(0, .{ .spring = .snappy });
    try t.to(10, ms(5));
    const once = t;
    for (0..50) |i| try t.to(10, ms(5 + i));
    try testing.expectEqual(once, t);
    // Two events at one time: the second starts where the first left it.
    try t.to(-10, ms(40));
    try t.to(20, ms(40));
    var direct = once;
    try direct.to(20, ms(40));
    try testing.expectEqual(direct, t);
}

test "an event from before the last one counts from the last one" {
    var t: m.Track = try .init(0, .{ .spring = .snappy });
    try t.to(10, ms(100));
    var late = t;
    try late.to(-10, ms(90));
    var same = t;
    try same.to(-10, ms(100));
    try testing.expectEqual(same, late);
}

test "before its start a track waits with a deadline, then goes from where it was" {
    var t: m.Track = try .init(3, .{});
    try t.to(9, ms(200)); // scheduled, from rest
    try testing.expectEqual(m.Sample{ .value = 3, .next = .{ .at = ms(200) } }, t.sample(0));
    try testing.expectEqual(m.Sample{ .value = 3, .next = .{ .at = ms(200) } }, t.sample(ms(200) - 1));
    try testing.expect(t.sample(ms(200)).moving());
    try testing.expect(t.value(ms(250)) > 3);
}

test "zero durations jump, huge gaps rest, and the end of time doesn't overflow" {
    var t: m.Track = try .init(0, .{ .spring = .{ .duration = 0 } });
    try t.to(5, ms(1));
    try testing.expectEqual(m.Sample{ .value = 5 }, t.sample(0));
    t = .{};
    try t.tween(5, 0, .linear, 0);
    try testing.expectEqual(m.Sample{ .value = 5 }, t.sample(0));
    t = .{};
    try t.fling(1000, .{ .tau = 0 }, 0);
    try testing.expectEqual(m.Sample{ .value = 0 }, t.sample(0));

    t = .{ .spring = .bouncy };
    try t.to(1, 7);
    try testing.expectEqual(m.Sample{ .value = 1 }, t.sample(max_time));
    // Started 10 ns before the end of time: it can't finish, and says so without a wrapped deadline.
    t = .{};
    try t.to(1, max_time - 10);
    try testing.expect(t.sample(max_time).moving());
    try t.to(50, max_time);
    try testing.expect(t.sample(max_time).moving());
    t = .{};
    try t.tween(1, max_time, .linear, max_time - 10);
    try testing.expect(t.sample(max_time).moving());
    const p: m.Part = .{ .start = max_time, .length = 5 };
    try testing.expectEqual(m.Next{ .at = max_time }, p.sample(max_time, 3).next);
}

test "what can't be used is refused, and nothing is half changed" {
    var t: m.Track = try .init(1, .{ .spring = .snappy });
    try t.to(2, ms(1));
    const before = t;
    for ([_]f64{ nan, inf, -inf, 1e31 }) |bad| {
        try testing.expectError(error.BadValue, t.to(bad, ms(5)));
        try testing.expectError(error.BadValue, t.throwTo(3, bad, ms(5)));
        try testing.expectError(error.BadValue, t.throwTo(bad, 0, ms(5)));
        try testing.expectError(error.BadValue, t.fling(bad, .{}, ms(5)));
        try testing.expectError(error.BadValue, t.tween(bad, 5, .linear, ms(5)));
        try testing.expectError(error.BadValue, t.jump(bad));
        try testing.expectError(error.BadValue, m.Track.init(bad, .{}));
        try testing.expectEqual(before, t);
    }
    t.spring.bounce = 1;
    const bouncing = t;
    try testing.expectError(error.BadSpring, t.to(5, ms(5)));
    try testing.expectEqual(bouncing, t);
    for ([_]m.Spring{ .{ .bounce = nan }, .{ .bounce = -1 }, .{ .duration = m.spring.max_spring_duration + 1 } }) |s| {
        try testing.expectError(error.BadSpring, s.check());
        try testing.expectError(error.BadSpring, m.Track.init(0, .{ .spring = s }));
    }
    for ([_]f64{ 0, -1, nan, inf }) |bad| {
        try testing.expectError(error.BadSpring, m.Spring.physical(bad, 1, 1));
        try testing.expectError(error.BadSpring, m.Spring.physical(1, bad, 1));
        try testing.expectError(error.BadSpring, m.Spring.physical(1, 1, bad));
        try testing.expectError(error.BadValue, m.Track.init(0, .{ .tolerance = .{ .value = bad, .speed = 1 } }));
        try testing.expectError(error.BadValue, m.Track.init(0, .{ .tolerance = .{ .value = 1, .speed = bad } }));
    }
    t = .{};
    const at_rest = t;
    try testing.expectError(error.BadValue, t.fling(1e29, .{ .tau = s_ns * 100 }, 0));
    try testing.expectEqual(at_rest, t);
    try t.fling(100, .{}, 0);
    const flung = t;
    try testing.expectError(error.BadValue, t.keepWithin(5, 1, 0));
    try testing.expectError(error.BadValue, t.keepWithin(nan, 1, 0));
    try testing.expectEqual(flung, t);
}

test "the largest values and the stiffest spring give finite samples" {
    var t: m.Track = try .init(-m.max_magnitude, .{ .spring = .{ .duration = 1, .bounce = 0.99 } });
    try t.to(m.max_magnitude, 0);
    for (0..50) |i| {
        const s = t.sample(i);
        try testing.expect(std.math.isFinite(s.value) and std.math.isFinite(s.velocity));
    }
    t = try .init(0, .{ .spring = .{ .duration = m.spring.max_spring_duration, .bounce = 0.99 } });
    try t.throwTo(0, m.max_magnitude, 0);
    try testing.expect(std.math.isFinite(t.value(s_ns * 900)) and t.length < max_time);
}

test "stop rests where it is, finish where it was going, jump where it is told" {
    var t: m.Track = try .init(0, .{ .spring = .snappy });
    try t.to(100, 0);
    const here = t.value(ms(95));
    var stopped = t;
    stopped.stop(ms(95));
    try testing.expectEqual(m.Sample{ .value = here }, stopped.sample(ms(95)));
    try testing.expectEqual(m.Sample{ .value = here }, stopped.sample(ms(500)));
    t.finish();
    try testing.expectEqual(m.Sample{ .value = 100 }, t.sample(ms(95)));
    try t.jump(7);
    try testing.expectEqual(m.Sample{ .value = 7 }, t.sample(0));
    // Going on from a stop starts from standstill.
    try stopped.to(0, ms(600));
    try testing.expectEqual(@as(f64, 0), stopped.state(ms(600)).velocity);
}

test "a tween's velocity is its derivative, and interrupting one starts from its place" {
    for (all_curves) |c| {
        if (c == .hold) continue;
        var t: m.Track = try .init(10, .{});
        try t.tween(60, ms(400), c, ms(100));
        for (1..10) |i| {
            const now = ms(100 + i * 40);
            const h = 1000;
            const rise = (t.state(now + h).value - t.state(now - h).value) / (2e-9 * h);
            try testing.expectApproxEqAbs(rise, t.state(now).velocity, 0.05);
        }
        const mid = t.value(ms(260));
        try t.tween(0, ms(400), c, ms(260));
        try testing.expectEqual(mid, t.value(ms(260)));
        try testing.expectEqual(@as(f32, 0), t.value(ms(660)));
    }
}

// ── flings ───────────────────────────────────────────────────────────────────────────────────────

test "a fling slows both ways, stops where it said, and its velocity is its derivative" {
    for ([_]f64{ 1800, -1800 }) |v| {
        const d: m.Decay = .{};
        var t: m.Track = try .init(50, .{ .tolerance = .pixels });
        try t.fling(v, d, ms(20));
        try testing.expectEqual(50 + d.distance(v), t.target);
        try testing.expectEqual(v, t.state(ms(20)).velocity);
        var last = v;
        for (1..20) |i| {
            const s = t.state(ms(20 + i * 50));
            try testing.expect(std.math.sign(s.velocity) == std.math.sign(v) and @abs(s.velocity) < @abs(last));
            const h = 1000;
            const rise = (t.state(ms(20 + i * 50) + h).value - t.state(ms(20 + i * 50) - h).value) / (2e-9 * h);
            try testing.expectApproxEqAbs(rise, s.velocity, 0.01);
            last = s.velocity;
        }
        const end = t.start + t.length;
        try testing.expectApproxEqAbs(t.target, t.state(end - 1).value, 0.0501);
        try testing.expectEqual(m.Sample{ .value = @floatCast(t.target) }, t.sample(end));
    }
}

test "a fling caught by a spring goes on at its speed" {
    var t: m.Track = try .init(0, .{ .spring = .smooth, .tolerance = .pixels });
    try t.fling(2000, .{}, 0);
    const before = t.state(ms(130));
    try t.to(t.target, ms(130)); // even to the very place the fling would have stopped
    try testing.expect(t.segment == .spring);
    try testing.expectEqual(before, t.state(ms(130)));
}

test "a fling past an end turns round at the exact crossing, however late the frame" {
    for ([_]f64{ 1, -1 }) |way| {
        const min: f64 = if (way > 0) -1000 else -300;
        const max: f64 = if (way > 0) 300 else 1000;
        var thrown: m.Track = try .init(0, .{ .spring = .smooth, .tolerance = .pixels });
        try thrown.fling(way * 2000, .{}, ms(10));
        const crossed = thrown.crossing(way * 300).?;
        try testing.expectApproxEqAbs(way * 300, thrown.state(crossed).value, 1e-4);
        var first: ?m.Track = null;
        for ([_]u64{ crossed, crossed + 1, crossed + ms(7), crossed + ms(800) }) |late| {
            var t = thrown;
            try testing.expect(!try t.keepWithin(min, max, crossed - 1));
            try testing.expectEqual(thrown, t);
            try testing.expect(try t.keepWithin(min, max, late));
            try testing.expect(!try t.keepWithin(min, max, late));
            if (first) |f| try testing.expectEqual(f, t);
            first = t;
        }
        // It goes on past the end at its speed, then comes back to it.
        try testing.expect(way * first.?.value(crossed + ms(20)) > 300);
        try testing.expectEqual(@as(f32, @floatCast(way * 300)), first.?.value(max_time));
    }
}

test "a fling from an end goes in, and one from outside comes back at once" {
    var t: m.Track = try .init(300, .{ .tolerance = .pixels });
    try t.fling(-500, .{}, 0);
    try testing.expect(!try t.keepWithin(0, 300, ms(50)));
    t = try .init(300, .{ .tolerance = .pixels });
    try t.fling(500, .{}, 0);
    try testing.expect(try t.keepWithin(0, 300, 0));
    t = try .init(-40, .{ .tolerance = .pixels });
    try t.fling(-500, .{}, ms(3));
    try testing.expect(try t.keepWithin(0, 300, ms(90)));
    try testing.expectEqual(ms(3), t.start);
    try testing.expectEqual(@as(f64, 0), t.target);
    // Too slow to reach an end: left alone. Sent outside on purpose: it turns round.
    t = try .init(100, .{ .tolerance = .pixels });
    try t.fling(50, .{}, 0);
    try testing.expectEqual(@as(?u64, null), t.crossing(300));
    try testing.expect(!try t.keepWithin(0, 300, max_time));
    try t.to(500, ms(1));
    try testing.expect(try t.keepWithin(0, 300, ms(20)));
    try testing.expectEqual(@as(f64, 300), t.target);
}

test "a fling that would stop just past an end still ends on it" {
    var t: m.Track = try .init(0, .{ .tolerance = .pixels });
    try t.fling(1000, .{}, 0);
    const end = t.target - 0.01;
    try testing.expect(try t.keepWithin(0, end, max_time));
    try testing.expectEqual(end, t.target);
}

test "the speed of a steady drag is its speed; held still, it flings nothing" {
    var g: m.Grip = .{};
    try testing.expectEqual(@as(f32, 0), g.velocity(0));
    for (0..40) |i| g.add(ms(i * 8), @floatFromInt(i * 8)); // 1000 units/s, past the ring's size
    const last = ms(39 * 8);
    try testing.expectApproxEqRel(@as(f32, 1000), g.velocity(last), 0.02);
    try testing.expectEqual(@as(f32, 0), g.velocity(last + m.Grip.still + 1));
    // A late or broken move changes nothing; one at the same time replaces the last.
    const before = g.velocity(last);
    g.add(ms(5), 99999);
    g.add(last + 1, std.math.nan(f32));
    try testing.expectEqual(before, g.velocity(last));
    g.add(last, 39 * 8);
    try testing.expectEqual(before, g.velocity(last));
    g.reset();
    for (0..10) |i| g.add(ms(i * 8), -@as(f32, @floatFromInt(i * 4)));
    try testing.expectApproxEqRel(@as(f32, -500), g.velocity(ms(72)), 0.02);
}

// ── any frame rate ───────────────────────────────────────────────────────────────────────────────

const Edit = union(enum) { to: f64, fling: f64, stop };
const script = [_]struct { u64, Edit }{
    .{ ms(0), .{ .to = 240 } },
    .{ ms(95), .{ .to = 0 } },
    .{ ms(168), .{ .to = 160 } },
    .{ ms(168), .{ .to = 80 } },
    .{ ms(420), .{ .fling = 3000 } },
    .{ ms(1290), .{ .to = 10 } },
};
const marks = [_]u64{ ms(73), ms(95), ms(168), ms(200), ms(431), ms(900), ms(1300), ms(2000), ms(9000) };

/// Plays `script` on frames at `times` (each event taken by the first frame after it, with its own
/// time) and samples at `marks`.
fn play(schedule: anytype, out: *[marks.len]m.Sample) !void {
    var t: m.Track = try .init(0, .{ .spring = .snappy, .tolerance = .pixels });
    var event: usize = 0;
    var mark: usize = 0;
    var now: u64 = 0;
    var n: usize = 0;
    while (mark < marks.len) : (n += 1) {
        now = schedule.at(n);
        // The marks before this frame are read from the track a frame there would have had.
        while (mark < marks.len and marks[mark] < now) : (mark += 1) {
            var then = t;
            var e = event;
            while (e < script.len and script[e][0] <= marks[mark]) : (e += 1) try apply(&then, script[e][1], script[e][0]);
            _ = try then.keepWithin(0, 600, marks[mark]);
            out[mark] = then.sample(marks[mark]);
        }
        while (event < script.len and script[event][0] <= now) : (event += 1) try apply(&t, script[event][1], script[event][0]);
        _ = try t.keepWithin(0, 600, now);
        _ = t.sample(now);
    }
}

fn apply(t: *m.Track, e: Edit, at: u64) !void {
    switch (e) {
        .to => |v| {
            _ = try t.keepWithin(0, 600, at);
            try t.to(v, at);
        },
        .fling => |v| try t.fling(v, .{}, at),
        .stop => t.stop(at),
    }
}

const Rate = struct {
    hz: u64,
    /// Every frame in the 90 ms after each third of a second is missed.
    missing: bool = false,

    fn at(r: Rate, n: usize) u64 {
        const t = n * s_ns / r.hz;
        return if (r.missing and t % (s_ns / 3) < ms(90)) t - t % (s_ns / 3) + ms(90) else t;
    }
};

test "60, 90, 120, 144 and 240 Hz, and one with missed frames, give the same samples" {
    var want: [marks.len]m.Sample = undefined;
    try play(Rate{ .hz = 1000 }, &want);
    for ([_]Rate{ .{ .hz = 60 }, .{ .hz = 90 }, .{ .hz = 120 }, .{ .hz = 144 }, .{ .hz = 240 }, .{ .hz = 60, .missing = true }, .{ .hz = 3 } }) |rate| {
        var got: [marks.len]m.Sample = undefined;
        try play(rate, &got);
        // Not just close: every edit and crossing has its own time, so the bits are the same.
        try testing.expectEqual(want, got);
    }
    // It did move between the marks, so this compared something.
    try testing.expect(want[0].value > 20 and want[4].value > 100 and want[5].value > 500);
}

test "control: retargeting at the frame instead of the event depends on the frame rate" {
    var at: [2]f32 = undefined;
    for ([_]u64{ 60, 144 }, &at) |hz, *out| {
        var t: m.Track = try .init(0, .{ .spring = .snappy, .tolerance = .pixels });
        try t.to(240, 0);
        const frame = (ms(95) * hz + s_ns - 1) / s_ns * s_ns / hz; // the first frame after 95 ms
        try t.to(0, frame);
        out.* = t.value(ms(200));
    }
    try testing.expect(@abs(at[0] - at[1]) > 1);
}

// ── the clock ────────────────────────────────────────────────────────────────────────────────────

test "a clock plays, pauses, seeks and changes speed without a jump" {
    var c: m.Clock = .{};
    try testing.expectEqual(@as(u64, 0), c.at(ms(500)));
    c.play(ms(500));
    try testing.expectEqual(ms(100), c.at(ms(600)));
    try testing.expectEqual(ms(100), c.at(ms(600))); // a repeated time is the same time
    c.play(ms(650)); // already playing
    try testing.expectEqual(ms(200), c.at(ms(700)));
    c.pause(ms(700));
    try testing.expectEqual(ms(200), c.at(ms(5000)));
    c.play(ms(5000));
    try testing.expectEqual(ms(200), c.at(ms(5000))); // no jump
    try c.setRate(0.5, ms(5100));
    try testing.expectEqual(ms(300), c.at(ms(5100)));
    try testing.expectEqual(ms(350), c.at(ms(5200)));
    c.seek(ms(40), ms(5200)); // backwards
    try testing.expectEqual(ms(40), c.at(ms(5200)));
    try testing.expectEqual(ms(90), c.at(ms(5300)));
    // A time from before the last change is that change's.
    try testing.expectEqual(ms(40), c.at(ms(10)));
    const before = c;
    for ([_]f64{ 0, -1, nan, inf, 1001 }) |bad| try testing.expectError(error.BadRate, c.setRate(bad, ms(6000)));
    try testing.expectEqual(before, c);
    c = .started(max_time - 5);
    c.seek(max_time - 2, max_time - 5);
    try testing.expectEqual(max_time, c.at(max_time));
}

test "a clock turns a timeline's deadline into real time, and asks for nothing while paused" {
    for ([_]f64{ 1, 0.1, 1.0 / 3.0, 0.7, 2, 7, 144.0 / 60.0, 1000, 1e-6 }) |rate| {
        var c: m.Clock = .started(ms(100));
        try c.setRate(rate, ms(100));
        c.seek(12345, ms(100));
        for ([_]u64{ 12346, ms(1), ms(250) + 7 }) |due| {
            const wake = c.wake(.{ .at = due }).at;
            try testing.expect(c.at(wake) >= due);
            try testing.expect(c.at(wake - 1 - (wake - ms(100)) / (1 << 48)) < due);
        }
        try testing.expectEqual(m.Next.frame, c.wake(.frame));
        try testing.expectEqual(m.Next{ .at = ms(100) }, c.wake(.{ .at = 5 })); // long past: now
        c.pause(ms(200));
        try testing.expectEqual(m.Next.rest, c.wake(.frame));
        try testing.expectEqual(m.Next.rest, c.wake(.{ .at = max_time }));
    }
}

// ── timelines ────────────────────────────────────────────────────────────────────────────────────

test "parts follow, join, overlap and stagger" {
    const a: m.Part = .{ .start = ms(10), .length = ms(100) };
    try testing.expectEqual(ms(130), a.after(ms(20), ms(50)).start);
    try testing.expectEqual(ms(180), a.after(ms(20), ms(50)).end());
    try testing.expectEqual(ms(10), a.with(ms(50)).start);
    try testing.expectEqual(ms(80), a.overlap(ms(30), ms(50)).start);
    try testing.expectEqual(ms(10), a.overlap(ms(5000), ms(50)).start); // not before it starts
    try testing.expectEqual(ms(100), a.stagger(3, ms(30)).start);
    try testing.expectEqual(ms(200), a.stagger(3, ms(30)).end());
}

test "a part is exact at its boundaries and waits for its start" {
    for (all_curves) |c| {
        const p: m.Part = .{ .start = ms(50), .length = ms(100), .curve = c };
        const origin = ms(1000);
        try testing.expectEqual(m.Sample{ .value = 0, .next = .{ .at = ms(1050) } }, p.sample(origin, ms(900)));
        try testing.expectEqual(m.Sample{ .value = 0, .next = .{ .at = ms(1050) } }, p.sample(origin, ms(1050) - 1));
        const first = p.sample(origin, ms(1050));
        try testing.expectEqual(@as(f32, 0), first.value);
        // A step waits for its end; anything else needs frames.
        try testing.expectEqual(if (c == .hold) m.Next{ .at = ms(1150) } else m.Next.frame, first.next);
        try testing.expect(p.sample(origin, ms(1150) - 1).next != .rest);
        try testing.expectEqual(m.Sample{ .value = 1 }, p.sample(origin, ms(1150)));
        try testing.expectEqual(m.Sample{ .value = 1 }, p.sample(origin, max_time));
    }
    const step: m.Part = .{ .start = 5, .length = 0 };
    try testing.expectEqual(@as(f32, 0), step.sample(0, 4).value);
    try testing.expectEqual(m.Sample{ .value = 1 }, step.sample(0, 5));
}

test "a timeline asks for frames while a part moves, and for a deadline in a gap" {
    const parts = [_]m.Part{ .{ .length = ms(100) }, .{ .start = ms(400), .length = ms(100) }, .{ .start = ms(50), .length = ms(100) } };
    const t: m.Timeline = try .init(&parts);
    try testing.expectEqual(ms(500), t.length);
    try testing.expectEqual(m.Next.frame, t.next(0, 0));
    try testing.expectEqual(m.Next.frame, t.next(0, ms(149)));
    try testing.expectEqual(m.Next{ .at = ms(400) }, t.next(0, ms(150)));
    try testing.expectEqual(m.Next.frame, t.next(0, ms(400)));
    try testing.expect(!t.done(0, ms(499)));
    try testing.expect(t.done(0, ms(500)));
    try testing.expectEqual(m.Next.rest, t.next(0, ms(500)));
    try testing.expectError(error.Empty, m.Timeline.init(&.{}));
    try testing.expectError(error.TooLong, m.Timeline.init(&.{ parts[0], .{ .start = max_time, .length = 1 } }));
}

test "a timeline starts a spring at the part's own time, however late the frame" {
    const pop: m.Part = .{ .start = ms(80), .length = 0 };
    var want: ?m.Track = null;
    for ([_]u64{ ms(80), ms(83), ms(400) }) |first_frame| {
        var badge: m.Track = .{ .spring = .bouncy };
        for ([_]u64{ first_frame, first_frame + ms(16) }) |now| if (now >= pop.start) try badge.to(1, pop.start);
        if (want) |w| try testing.expectEqual(w, badge);
        want = badge;
    }
}

test "keyframes hit every key, join without a jump, and rest at the end" {
    const keys = [_]m.Key{
        .{ .at = ms(100), .value = 5 },
        .{ .at = ms(200), .value = 20, .curve = .linear },
        .{ .at = ms(500), .value = 20 },
        .{ .at = ms(600), .value = -10, .curve = .ease_in_out },
        .{ .at = ms(700), .value = 3, .curve = .hold },
    };
    const k: m.Keyframes = try .init(&keys);
    const origin = ms(1000);
    try testing.expectEqual(ms(700), k.length());
    for (keys) |key| try testing.expectEqual(key.value, k.sample(origin, origin + key.at).value);
    try testing.expectEqual(m.Sample{ .value = 5, .next = .{ .at = ms(1100) } }, k.sample(origin, 0));
    try testing.expectEqual(m.Sample{ .value = 5, .next = .{ .at = ms(1100) } }, k.sample(origin, ms(1050)));
    // The slope on a key is the one of what starts there: linear, 15 in 100 ms.
    try testing.expectApproxEqAbs(@as(f32, 150), k.sample(origin, ms(1100)).velocity, 1e-3);
    // From 200 to 500 ms nothing changes, so a deadline is enough.
    try testing.expectEqual(m.Sample{ .value = 20, .next = .{ .at = ms(1500) } }, k.sample(origin, ms(1200)));
    try testing.expectApproxEqAbs(@as(f32, 5), k.sample(origin, ms(1550)).value, 1e-4);
    // Held until its key, then there.
    try testing.expectEqual(m.Sample{ .value = -10, .next = .{ .at = ms(1700) } }, k.sample(origin, ms(1600)));
    try testing.expectEqual(m.Sample{ .value = 3 }, k.sample(origin, ms(1700)));
    try testing.expectEqual(m.Sample{ .value = 3 }, k.sample(origin, max_time));
    // Around each key the value moves by no more than its speed allows.
    for (keys[0..4]) |key| {
        const at = origin + key.at;
        try testing.expectApproxEqAbs(k.sample(origin, at - 1000).value, k.sample(origin, at + 1000).value, 1e-2);
    }
}

test "keyframes out of order, empty or broken are refused; one key just rests" {
    try testing.expectError(error.Empty, m.Keyframes.init(&.{}));
    try testing.expectError(error.BadOrder, m.Keyframes.init(&.{ .{ .at = 5, .value = 0 }, .{ .at = 5, .value = 1 } }));
    try testing.expectError(error.BadOrder, m.Keyframes.init(&.{ .{ .at = 5, .value = 0 }, .{ .at = 4, .value = 1 } }));
    try testing.expectError(error.BadValue, m.Keyframes.init(&.{.{ .at = 5, .value = std.math.nan(f32) }}));
    const one: m.Keyframes = try .init(&.{.{ .at = 5, .value = 7 }});
    for ([_]u64{ 0, 5, 6 }) |now| try testing.expectEqual(m.Sample{ .value = 7 }, one.sample(0, now));
}

// ── mapping and transforms ───────────────────────────────────────────────────────────────────────

test "mix goes between any values made of floats, with exact ends" {
    const Box = struct { at: [2]f32, size: @Vector(2, f32), fade: f64 };
    const a: Box = .{ .at = .{ 0.1, 2 }, .size = .{ 10, 20 }, .fade = 0 };
    const b: Box = .{ .at = .{ 0.3, 4 }, .size = .{ 20, 10 }, .fade = 1 };
    try testing.expectEqual(a, m.mix(a, b, 0));
    try testing.expectEqual(b, m.mix(a, b, 1));
    try testing.expectEqual(@as(f32, 3), m.mix(a, b, 0.5).at[1]);
    try testing.expectEqual(@Vector(2, f32){ 25, 5 }, m.mix(a, b, 1.5).size); // past the end
    try testing.expectEqual(@as(f32, 0.25), m.unmix(10, 50, 20));
    try testing.expectEqual(@as(f32, 1), m.unmix(10, 10, 20));
    for ([_][2]f32{ .{ -1, 0 }, .{ 0.5, 0.5 }, .{ 2, 1 }, .{ std.math.nan(f32), 0 } }) |c| try testing.expectEqual(c[1], m.unit(c[0]));
    const s = (m.Sample{ .value = 0.25, .velocity = 2, .next = .frame }).map(100, 300);
    try testing.expectEqual(m.Sample{ .value = 150, .velocity = 400, .next = .frame }, s);
}

test "rubber follows inside the ends, and past one gives less and less, never past reach" {
    try testing.expectEqual(@as(f64, 30), m.rubber(30, 0, 100, 50));
    try testing.expectEqual(@as(f64, 100), m.rubber(100, 0, 100, 50));
    // At first 0.55 of the drag, then less: each step past the end moves it less than the last.
    try testing.expectApproxEqAbs(@as(f64, 0.55 * 0.01), m.rubber(100.01, 0, 100, 50) - 100, 1e-5);
    var last: f64 = 0;
    var gain = std.math.inf(f64);
    for (1..200) |i| {
        const over = m.rubber(-@as(f64, @floatFromInt(i)) * 10, 0, 100, 50);
        try testing.expect(over < last and over > -50);
        try testing.expect(last - over < gain);
        gain = last - over;
        last = over;
    }
    // The same both ways; no reach is a plain cut; ends that meet still pull.
    try testing.expectApproxEqAbs(m.rubber(130, 0, 100, 50) - 100, -m.rubber(-30, 0, 100, 50), 1e-12);
    try testing.expectEqual(@as(f64, 100), m.rubber(150, 0, 100, 0));
    try testing.expect(m.rubber(20, 0, 0, 50) > 0);
    // unrubber gives back the drag.
    for ([_]f64{ -400, -30, 0, 55, 100, 101, 180 }) |v| try testing.expectApproxEqRel(v, m.unrubber(m.rubber(v, 0, 100, 50), 0, 100, 50), 1e-9);
}

fn expectPoint(want: [2]f32, got: [2]f32) !void {
    for (want, got) |w, g| try testing.expectApproxEqAbs(w, g, 1e-4);
}

test "transforms move known points, in the order they are written" {
    const quarter = std.math.pi / 2.0;
    try expectPoint(.{ -2, 1 }, m.Transform.rotation(quarter).apply(.{ 1, 2 })); // clockwise: y is down
    try expectPoint(.{ 12, 4 }, m.Transform.scaling(2, 2).then(.translation(10, 0)).apply(.{ 1, 2 }));
    try expectPoint(.{ 22, 4 }, m.Transform.translation(10, 0).then(.scaling(2, 2)).apply(.{ 1, 2 }));
    try expectPoint(.{ 3, 2 }, m.Transform.skewing(std.math.pi / 4.0, 0).apply(.{ 1, 2 }));
    try expectPoint(.{ 5, 5 }, m.Transform.rotation(1.1).around(5, 5).apply(.{ 5, 5 }));
    try testing.expectEqual([2]f32{ 3, 4 }, m.Transform.identity.apply(.{ 3, 4 }));
}

test "a pose scales, slants, turns around its pivot, then moves" {
    const p: m.Pose = .{ .x = 100, .y = 10, .angle = std.math.pi / 2.0, .scale_x = 3, .scale_y = 2, .skew_x = std.math.pi / 4.0, .pivot_x = 1, .pivot_y = 1 };
    // (2, 2) is (1, 1) from the pivot: scaled (3, 2), slanted (5, 2), turned (-2, 5), back by
    // the pivot (-1, 6), moved (99, 16).
    try expectPoint(.{ 99, 16 }, p.transform().apply(.{ 2, 2 }));
    try expectPoint(.{ 101, 11 }, p.transform().apply(.{ 1, 1 })); // the pivot only moves
    // Control: another order gives another point.
    const other = m.Transform.rotation(p.angle).then(.skewing(p.skew_x, 0)).then(.scaling(3, 2)).around(1, 1).then(.translation(100, 10));
    try testing.expect(@abs(other.apply(.{ 2, 2 })[0] - 99) > 1);
    try testing.expectEqual(m.Transform.identity, (m.Pose{}).transform());
}

test "an inverse undoes its transform; a squashed one has none" {
    const t = (m.Pose{ .x = 7, .y = -3, .angle = 0.7, .scale_x = 2, .scale_y = -0.5, .skew_x = 0.3, .pivot_x = 4 }).transform();
    const back = t.inverse().?;
    try expectPoint(.{ 13, -21 }, back.apply(t.apply(.{ 13, -21 })));
    try testing.expectApproxEqAbs(@as(f32, -1), t.determinant(), 1e-5);
    try testing.expectEqual(@as(?m.Transform, null), m.Transform.scaling(0, 1).inverse());
    try testing.expectEqual(@as(?m.Transform, null), m.Transform.scaling(std.math.nan(f32), 1).inverse());
    const c = m.Transform.rotation(std.math.pi / 2.0).corners(0, 0, 4, 2);
    const box = m.bounds(&c);
    for ([4]f32{ -2, 0, 2, 4 }, box) |want, got| try testing.expectApproxEqAbs(want, got, 1e-5);
    try testing.expectEqual([4]f32{ 0, 0, 0, 0 }, m.bounds(&.{}));
}

test "what several things need becomes one answer" {
    const N = m.Next;
    try testing.expectEqual(N.frame, (N{ .at = 5 }).sooner(.frame));
    try testing.expectEqual(N{ .at = 3 }, (N{ .at = 5 }).sooner(.{ .at = 3 }));
    try testing.expectEqual(N{ .at = 5 }, N.sooner(.rest, .{ .at = 5 }));
    try testing.expectEqual(N.rest, N.sooner(.rest, .rest));
    try testing.expect(!(N{ .at = 5 }).due(4) and (N{ .at = 5 }).due(5) and N.due(.frame, 0) and !N.due(.rest, max_time));
}

// ── fuzz ─────────────────────────────────────────────────────────────────────────────────────────

test "random edits never jump, never overflow, and always end" {
    var prng: std.Random.DefaultPrng = .init(0x7a75_6d6f);
    const r = prng.random();
    for (0..300) |_| {
        var t: m.Track = try .init(r.float(f64) * 400 - 200, .{
            .spring = .{ .duration = ms(50 + r.uintLessThan(u64, 900)), .bounce = r.float(f64) * 1.6 - 0.8 },
            .tolerance = .pixels,
        });
        var now: u64 = r.uintLessThan(u64, s_ns);
        for (0..20) |_| {
            now += r.uintLessThan(u64, ms(200));
            const before = t.state(now);
            switch (r.uintLessThan(u8, 4)) {
                0, 1 => try t.to(r.float(f64) * 1000 - 500, now),
                2 => try t.fling(r.float(f64) * 8000 - 4000, .{}, now),
                else => {
                    // It may have left earlier than now: the track is another one since then.
                    _ = try t.keepWithin(-300, 300, now);
                    continue;
                },
            }
            try testing.expectApproxEqAbs(before.value, t.state(now).value, t.tolerance.value + 1e-9);
            if (t.segment == .spring) try testing.expectApproxEqAbs(before.velocity, t.state(now).velocity, t.tolerance.speed + 1e-6);
            const s = t.sample(now);
            try testing.expect(std.math.isFinite(s.value) and std.math.isFinite(s.velocity));
        }
        try testing.expectEqual(m.Next.rest, t.sample(now + s_ns * 60).next);
    }
}

test "a held tween waits for its deadline and can be interrupted" {
    var t = try m.Track.init(12, .{});
    try t.tween(50, ms(300), .hold, ms(10));
    try testing.expectEqual(m.Next{ .at = ms(10) }, t.sample(0).next);
    for ([_]u64{ ms(10), ms(309), ms(310) - 1 }) |now| {
        try testing.expectEqual(m.Sample{ .value = 12, .next = .{ .at = ms(310) } }, t.sample(now));
    }
    try testing.expectEqual(m.Sample{ .value = 50 }, t.sample(ms(310)));
    try t.tween(20, ms(100), .linear, ms(110));
    try testing.expectEqual(@as(f32, 16), t.sample(ms(160)).value);
    try testing.expect(t.sample(ms(160)).moving());

    // A floating-point fraction can round up to 1 before a very long wait ends.
    t = .{};
    try t.tween(1, max_time, .hold, 0);
    try testing.expectEqual(@as(f64, 0), t.state(max_time - 1).value);
    try testing.expectEqual(m.Sample{ .value = 1 }, t.sample(max_time));
    try t.tween(2, ms(10), .hold, max_time);
    try testing.expectEqual(m.Next{ .at = max_time }, t.sample(max_time).next);
}

test "let go at rest past an end, it springs back; within them it stays" {
    for ([_]f64{ -40, 0, 40, 300, 340 }) |place| for ([_]u64{ 0, ms(450) }) |tau| for ([_]f64{ 0, 0.1, -0.1 }) |speed| {
        var t = try m.Track.init(place, .{ .tolerance = .pixels });
        // Still in the hand: it may be anywhere.
        try testing.expect(!try t.keepWithin(0, 300, 0));
        try t.fling(speed, .{ .tau = tau }, ms(30));
        const out = place < 0 or place > 300;
        try testing.expect(!try t.keepWithin(0, 300, ms(29)));
        // However late the frame that asks, it left from where and when it was let go.
        const asked = try t.keepWithin(0, 300, ms(540));
        if (out) {
            try testing.expect(asked and t.segment == .spring and t.start == ms(30));
            try testing.expectApproxEqAbs(place, t.state(ms(30)).value, 0.1);
        }
        try testing.expect(!try t.keepWithin(0, 300, ms(541)));
        try testing.expectApproxEqAbs(std.math.clamp(place, 0, 300), t.value(ms(5000)), 0.1);
        try testing.expect(t.target >= 0 and t.target <= 300);
        try testing.expectEqual(m.Next.rest, t.sample(ms(5000)).next);
    };
}

test "a track that is shifted goes on exactly as it was, only elsewhere" {
    var tracks: [4]m.Track = undefined;
    for (&tracks) |*t| t.* = try .init(10, .{ .tolerance = .pixels });
    try tracks[1].to(200, ms(5));
    try tracks[2].tween(200, ms(300), .ease_out, ms(5));
    try tracks[3].fling(900, .{ .tau = ms(325) }, ms(5));
    for (tracks) |before| {
        var t = before;
        try t.shift(-4096);
        for ([_]u64{ 0, 5, 40, 150, 299, 305, 900, 5000 }) |at| {
            const was = before.sample(ms(at));
            const is = t.sample(ms(at));
            try testing.expectApproxEqAbs(was.value - 4096, is.value, 1e-3);
            try testing.expectEqual(was.velocity, is.velocity);
            try testing.expectEqual(was.next, is.next);
        }
        try testing.expectEqual(error.BadValue, t.shift(std.math.nan(f64)));
    }
}

// ── several numbers, and rounds ──────────────────────────────────────────────────────────────────

test "a value of several numbers goes as each of them alone would, and turns round with its speed" {
    const Place = struct { at: [2]f32, size: f32 };
    var all: m.Tracks(Place) = try .init(.{ .at = .{ 0, 10 }, .size = 1 }, .{ .spring = .bouncy });
    var one: m.Track = try .init(10, .{ .spring = .bouncy });
    try testing.expectEqual(3, @TypeOf(all).len);
    try all.to(.{ .at = .{ 100, 200 }, .size = 1 }, ms(1000));
    try one.to(200, ms(1000));
    try testing.expectEqual(m.Next.frame, all.next(ms(1050)));
    // Changes its mind half way: the same moment, the same speed.
    try all.to(.{ .at = .{ 100, -40 }, .size = 3 }, ms(1095));
    try one.to(-40, ms(1095));
    for (0..60) |i| {
        const now = ms(1095 + i * 20);
        try testing.expectEqual(one.value(now), all.value(now).at[1]);
    }
    try testing.expectEqual(Place{ .at = .{ 100, -40 }, .size = 3 }, all.value(ms(9000)));
    try testing.expectEqual(all.value(ms(9000)), all.end());
    try testing.expectEqual(m.Next.rest, all.next(ms(9000)));
}

test "a value of several numbers of which one is broken doesn't change at all" {
    var all: m.Tracks([3]f32) = try .init(.{ 1, 2, 3 }, .{});
    const before = all;
    try testing.expectError(error.BadValue, all.to(.{ 5, 6, nan }, ms(10)));
    try testing.expectError(error.BadValue, all.jump(.{ 5, nan, 6 }));
    try testing.expectEqual(before, all);
    try testing.expectError(error.BadValue, m.Tracks([3]f32).init(.{ inf, 0, 0 }, .{}));
}

test "what comes round again is at the same place in every round, and there is one answer before the first" {
    const beat: m.Part = .{ .start = ms(100), .length = ms(400), .curve = .linear };
    const began = ms(5000);
    for ([_]u64{ 0, 1, 7, 1_000_000_007 }) |n| {
        const now = began + n * ms(600) + ms(300);
        try testing.expectEqual(began + n * ms(600), m.round(began, ms(600), now));
        try testing.expectApproxEqAbs(0.5, beat.sample(m.round(began, ms(600), now), now).value, 1e-6);
    }
    try testing.expectEqual(began, m.round(began, ms(600), ms(10)));
    try testing.expectEqual(began, m.round(began, 0, ms(90_000)));
    try testing.expectEqual(0, m.round(0, std.math.maxInt(u64), std.math.maxInt(u64) - 1));
}

test "a whole sequence goes back the way it came, from wherever it is, when a track is its clock" {
    const parts = [_]m.Part{ .{ .length = ms(200), .curve = .linear }, .{ .start = ms(150), .length = ms(250), .curve = .linear } };
    const whole: m.Timeline = try .init(&parts);
    // In ms: a second of the sequence is a second of the clock.
    var at: m.Track = .{};
    try at.tween(400, whole.length, .linear, ms(1000));
    const there = @as(f64, at.value(ms(1240)));
    // Closed again before it was open: as long back as it had come.
    try at.tween(0, ms(240), .linear, ms(1240));
    for ([_]u64{ 0, 60, 120, 200 }) |back| {
        const s: u64 = @trunc(@as(f64, at.value(ms(1240 + back))) * std.time.ns_per_ms);
        const same: u64 = @trunc((there - @as(f64, @floatFromInt(back))) * std.time.ns_per_ms);
        for (0..2) |i| try testing.expectApproxEqAbs(whole.sample(i, 0, same).value, whole.sample(i, 0, s).value, 1e-4);
    }
}

test "what rests or springs outside comes back when the ends move in, and a hand may hold it out there" {
    const shorter = 200;
    for ([_]enum { rests, springs, eased, finished }{ .rests, .springs, .eased, .finished }) |how| {
        var t = try m.Track.init(0, .{ .tolerance = .pixels });
        if (how == .eased) try t.tween(300, ms(200), .ease_out, 0) else try t.to(300, 0);
        if (how == .finished) t.finish();
        const now = if (how == .springs) ms(60) else ms(5000);
        const before = t.state(now);
        try testing.expect(!try t.keepWithin(0, 300, now));
        try testing.expect(try t.keepWithin(0, shorter, now));
        // From where it was, as fast as it was.
        try testing.expectEqual(before, t.state(now));
        try testing.expect(!try t.keepWithin(0, shorter, now + ms(10)));
        try testing.expectEqual(shorter, t.value(now + ms(5000)));
    }
    var held: m.Track = .{};
    try held.jump(300);
    try testing.expect(!try held.keepWithin(0, shorter, ms(10)));
    try held.fling(-900, .{}, ms(10));
    held.stop(ms(11));
    try testing.expect(held.target > shorter);
    try testing.expect(!try held.keepWithin(0, shorter, ms(20)));
}

test "a jump and a finish wait for nothing that was to start later" {
    for ([_]bool{ false, true }) |ends| {
        var t: m.Track = .{};
        try t.to(50, ms(1000));
        if (ends) t.finish() else try t.jump(50);
        try t.to(100, ms(10));
        var plain = try m.Track.init(50, .{});
        try plain.to(100, ms(10));
        for ([_]u64{ 10, 60, 200, 900 }) |at| try testing.expectEqual(plain.value(ms(at)), t.value(ms(at)));
    }
}

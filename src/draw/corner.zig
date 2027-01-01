//! How a rounded box sits in the corner of a bigger one: for an app that fits something round into
//! the corner of its window. Two corners look right together when the band between them is even
//! (concentric), and content must not come nearer the window's cut corner than its sides do.
//! `band` measures the first and `clearance` the second, both on `canvas.Shape`, the shape boxes
//! are drawn with. For tests and design, not for drawing: they search, in f64.
//!
//! `inside` and `around` say which radius makes the band even in the first place. They are quick.
//!
//! From the window frames of ryos's folio (`band`) and tally (`clearance`).

const std = @import("std");
const canvas = @import("canvas.zig");
const Shape = canvas.Shape;

/// The radius of a box that lies `gap` inside one with corners of `radius`, so that the gap is as wide round the corner as
/// along the sides. Both have the corner exponent `exponent`; for circles (2) it is `radius - gap`. 0 where the outer corner
/// isn't round enough for a round one in it: make the outer one rounder, or the gap smaller.
pub fn inside(radius: f32, gap: f32, exponent: f32) f32 {
    return @max(radius - gap * perGap(exponent), 0);
}

/// The radius of a box that lies `gap` around one with corners of `radius`, with the same width all the way round: `inside`
/// the other way. A sharp corner stays sharp.
pub fn around(radius: f32, gap: f32, exponent: f32) f32 {
    return if (radius > 0) @max(radius + gap * perGap(exponent), 0) else 0;
}

/// How much smaller the radius gets for each pixel of gap. A superellipse goes nearer its corner than a circle does, by
/// `1 - 2^(-1/e)` of its radius along each side, so less of the radius is seen and more of it has to go.
fn perGap(exponent: f32) f32 {
    // The common ones, without `pow`: a picture asks for several.
    if (exponent == canvas.circle_exponent) return 1;
    if (exponent == canvas.g2_exponent) return 2.2626071;
    const e = canvas.clampExponent(exponent);
    return (1 - std.math.sqrt1_2) / (1 - std.math.pow(f32, 0.5, 1 / e));
}

/// The nearest distance from a point to `window`'s edge round one corner, in device pixels, and
/// negative when the corner cuts the point off. The point is (`u`, `v`) in the corner's own frame:
/// how far in it is from the corner's left or right side, and from its top or bottom. Up to f64
/// rounding: the curve's nearest point is found among samples, then narrowed down between its
/// neighbours.
pub fn clearance(window: Shape, u: f64, v: f64) f64 {
    const R: f64 = window.r;
    const E: f64 = window.e;
    const cut_off = u < R and v < R and std.math.pow(f64, (R - u) / R, E) + std.math.pow(f64, (R - v) / R, E) > 1;
    return if (cut_off) -nearest(R, E, u, v) else nearest(R, E, u, v);
}

fn nearest(R: f64, E: f64, u: f64, v: f64) f64 {
    // The two sides, where they run straight: from R along each.
    const sides = @min(std.math.hypot(u, @max(R - v, 0)), std.math.hypot(@max(R - u, 0), v));
    if (!(R > 0)) return sides;
    const on = struct {
        /// How far the curve's point at angle `t` is from (`pu`, `pv`).
        fn far(r: f64, e: f64, pu: f64, pv: f64, t: f64) f64 {
            const x = r - r * std.math.pow(f64, @max(@cos(t), 0), 2 / e);
            const y = r - r * std.math.pow(f64, @max(@sin(t), 0), 2 / e);
            return std.math.hypot(pu - x, pv - y);
        }
    }.far;
    const steps = 256;
    const step = std.math.pi / 2.0 / @as(f64, steps);
    var near: usize = 0;
    var least = std.math.inf(f64);
    for (0..steps + 1) |i| {
        const d = on(R, E, u, v, step * @as(f64, @floatFromInt(i)));
        if (d < least) {
            least = d;
            near = i;
        }
    }
    // Golden-section search between the nearest sample's neighbours.
    var a = step * @as(f64, @floatFromInt(near -| 1));
    var b = step * @as(f64, @floatFromInt(@min(near + 1, steps)));
    const g: f64 = (@sqrt(5.0) - 1) / 2.0;
    for (0..80) |_| {
        const m1 = b - g * (b - a);
        const m2 = a + g * (b - a);
        if (on(R, E, u, v, m1) < on(R, E, u, v, m2)) b = m2 else a = m1;
    }
    return @min(sides, least, on(R, E, u, v, (a + b) / 2));
}

/// A window corner, for `band`.
pub const Corner = enum { top_left, top_right, bottom_left, bottom_right };

/// The band between the window's edge and a box drawn just inside one of its corners, in device
/// pixels. Concentric corners keep it the same width all the way round: `diagonal` between the
/// two sides, and nowhere narrower or wider than they are.
pub const Band = struct {
    /// From the window's left (or right) edge to the box's.
    side_x: f32,
    /// From the window's top (or bottom) edge to the box's.
    side_y: f32,
    /// From the box's corner curve where it faces the window's corner at 45°, out along that
    /// normal to the window's edge.
    diagonal: f32,
    /// The narrowest and the widest the band is along the box's corner curve, each measured out
    /// along the curve's normal.
    least: f32,
    most: f32,

    /// How far the band strays from even: the diagonal from the mean of the sides, or the band
    /// past either side, whichever is more.
    pub fn uneven(b: Band) f32 {
        const mean = (b.side_x + b.side_y) / 2;
        return @max(@abs(b.diagonal - mean), @min(b.side_x, b.side_y) - b.least, b.most - @max(b.side_x, b.side_y));
    }
};

/// Measures the band between `window`'s edge and `inner`'s at corner `at`: both are device
/// shapes (`Canvas.shapeOf`), whose edge is where `distance` is 0, the curve drawn half covered.
pub fn band(window: Shape, inner: Shape, at: Corner) Band {
    const left = at == .top_left or at == .bottom_left;
    const top = at == .top_left or at == .top_right;
    // Work in the corner's own frame: u and v count inward from the window's two edges.
    const side_x: f64 = if (left) (inner.cx - inner.hw) - (window.cx - window.hw) else (window.cx + window.hw) - (inner.cx + inner.hw);
    const side_y: f64 = if (top) (inner.cy - inner.hh) - (window.cy - window.hh) else (window.cy + window.hh) - (inner.cy + inner.hh);
    // A square corner is a very small round one: at 0 its curve has no direction.
    const r: f64 = @max(inner.r, 1e-6);
    const e: f64 = inner.e;
    const steps = 90;
    var least: f64 = std.math.inf(f64);
    var most: f64 = 0;
    var diagonal: f64 = 0;
    for (0..steps + 1) |i| {
        const t = std.math.pi / 2.0 * @as(f64, @floatFromInt(i)) / steps;
        // A point on the box's corner curve, measured from the curve's centre (qx, qy >= 0)...
        const qx = r * std.math.pow(f64, @max(@cos(t), 0), 2 / e);
        const qy = r * std.math.pow(f64, @max(@sin(t), 0), 2 / e);
        // ...and its outward normal, the gradient of (qx/r)^e + (qy/r)^e, towards the corner.
        var nx = std.math.pow(f64, qx / r, e - 1);
        var ny = std.math.pow(f64, qy / r, e - 1);
        if (i == steps / 2) {
            nx = 1;
            ny = 1;
        }
        const len = @sqrt(nx * nx + ny * ny);
        const gap = outTo(window, side_x + r - qx, side_y + r - qy, -nx / len, -ny / len);
        least = @min(least, gap);
        most = @max(most, gap);
        if (i == steps / 2) diagonal = gap;
    }
    return .{
        .side_x = @floatCast(side_x),
        .side_y = @floatCast(side_y),
        .diagonal = @floatCast(diagonal),
        .least = @floatCast(least),
        .most = @floatCast(most),
    };
}

/// How far from (`u`, `v`), inside `window`'s corner frame, the ray along (`dx`, `dy`) (a unit
/// vector pointing out) meets the window's edge.
fn outTo(window: Shape, u: f64, v: f64, dx: f64, dy: f64) f64 {
    const R: f64 = window.r;
    const E: f64 = window.e;
    const shape = struct {
        fn holds(rr: f64, ee: f64, x: f64, y: f64) bool {
            if (x < 0 or y < 0) return false;
            if (x >= rr or y >= rr) return true;
            return std.math.pow(f64, (rr - x) / rr, ee) + std.math.pow(f64, (rr - y) / rr, ee) <= 1;
        }
    }.holds;
    var lo: f64 = 0;
    var hi: f64 = u + v + 1;
    for (0..80) |_| {
        const mid = (lo + hi) / 2;
        if (shape(R, E, u + mid * dx, v + mid * dy)) lo = mid else hi = mid;
    }
    return (lo + hi) / 2;
}

const testing = std.testing;
const geom = @import("geom.zig");

fn shapeOf(r: geom.Rect, scale: geom.Scale, radius: f32, exponent: f32) Shape {
    return .init(r.snap(scale), scale.px(radius), exponent);
}

test "clearance finds the nearest point of the window's edge" {
    for ([_]geom.Scale{ .one, .{ .per120 = 150 }, .whole(2) }) |scale| {
        const window = shapeOf(.{ .w = 300, .h = 200 }, scale, 10, 2.3784142);
        const R: f64 = window.r;
        const E: f64 = window.e;
        for ([_][2]f64{ .{ 3, 3 }, .{ 12, 11 }, .{ 2, 30 }, .{ 25, 1.5 }, .{ 6, 9 }, .{ 40, 40 }, .{ 0.5, 0.5 }, .{ 1, 2 } }) |p| {
            // Against a dense walk along the curve and the sides.
            var best = @min(std.math.hypot(p[0], @max(R - p[1], 0)), std.math.hypot(@max(R - p[0], 0), p[1]));
            for (0..20_001) |i| {
                const t = std.math.pi / 2.0 * @as(f64, @floatFromInt(i)) / 20_000;
                const x = R - R * std.math.pow(f64, @max(@cos(t), 0), 2 / E);
                const y = R - R * std.math.pow(f64, @max(@sin(t), 0), 2 / E);
                best = @min(best, std.math.hypot(p[0] - x, p[1] - y));
            }
            // Negative where the corner cuts the point off (none of these lies near the curve).
            const off = window.distance(@floatCast(window.cx - window.hw + p[0]), @floatCast(window.cy - window.hh + p[1])) > 0;
            try testing.expectApproxEqAbs(if (off) -best else best, clearance(window, p[0], p[1]), 1e-4);
        }
    }
}

test "a corner inside or around another leaves the same gap all the way round" {
    for ([_]f32{ 2, 2.3784142, 3.3, 4, 5, 8 }) |e| for ([_]f32{ 2, 3, 5, 8 }) |gap| {
        errdefer std.debug.print("exponent {d}, gap {d}\n", .{ e, gap });
        const factor = perGap(e);
        for ([_]f32{ 2, 6, 12 }) |small| {
            const big = around(small, gap, e);
            try testing.expectApproxEqAbs(small, inside(big, gap, e), 1e-3);
            try testing.expectApproxEqAbs(small + gap * factor, big, 1e-3);
            // Twice as large, as on a fine screen: nothing is lost to whole pixels.
            const window = shapeOf(.{ .w = 200, .h = 160 }, .whole(2), big, e);
            const box: geom.Rect = .{ .x = gap, .y = gap, .w = 200 - 2 * gap, .h = 160 - 2 * gap };
            const even = band(window, shapeOf(box, .whole(2), small, e), .top_left);
            try testing.expectApproxEqAbs(2 * gap, even.diagonal, 0.05);
            // The radius less the gap is right for circles only.
            const before = band(window, shapeOf(box, .whole(2), big - gap, e), .top_left);
            try testing.expect(even.uneven() <= before.uneven() + 1e-3);
            if (e >= 3.3) try testing.expect(before.uneven() > 0.4);
        }
    };
    // Sharp stays sharp, and no radius is below 0 or not a number.
    try testing.expectEqual(0, around(0, 4, 5));
    try testing.expectEqual(0, inside(3, 5, 5));
    for ([_]f32{ 0, 0.5, std.math.inf(f32), std.math.nan(f32) }) |e| try testing.expect(inside(20, 3, e) >= 0 and around(3, 3, e) > 3);
}

test "the band between concentric circles is even, and pinched when the inner corner is square" {
    const window = shapeOf(.{ .w = 300, .h = 200 }, .one, 20, 2);
    // 6 px in on each side, with a radius 6 px smaller: concentric.
    for ([_]struct { geom.Rect, Corner }{
        .{ .{ .x = 6, .y = 6, .w = 50, .h = 40 }, .top_left },
        .{ .{ .x = 244, .y = 6, .w = 50, .h = 40 }, .top_right },
        .{ .{ .x = 6, .y = 154, .w = 50, .h = 40 }, .bottom_left },
        .{ .{ .x = 244, .y = 154, .w = 50, .h = 40 }, .bottom_right },
    }) |c| {
        const even = band(window, shapeOf(c[0], .one, 14, 2), c[1]);
        for ([_]f32{ even.side_x, even.side_y, even.diagonal, even.least, even.most }) |v| try testing.expectApproxEqAbs(6, v, 1e-3);
        try testing.expect(even.uneven() < 1e-3);
        const pinched = band(window, shapeOf(c[0], .one, 1, 2), c[1]);
        try testing.expect(pinched.least < 3 and pinched.uneven() > 3);
        // Quite square: its corner is 14 px both ways from the middle of the window's arc of 20.
        const square = band(window, shapeOf(c[0], .one, 0, 2), c[1]);
        try testing.expectApproxEqAbs(20 - 14 * @sqrt(2.0), square.least, 1e-3);
    }
}

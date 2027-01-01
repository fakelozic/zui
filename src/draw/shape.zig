//! The shape of a box with round corners: how much of a pixel lies in it, and which stretches of a row are whole.

const std = @import("std");
const color_mod = @import("color.zig");
const geom = @import("geom.zig");
const many_mod = @import("many.zig");

const Premul = color_mod.Premul;
const Rect = geom.Rect;
const DeviceRect = geom.DeviceRect;
const Scale = geom.Scale;

const lanes = many_mod.lanes;
const Floats = many_mod.Floats;
const PerPixel = many_mod.PerPixel;
const bytesOf = many_mod.bytesOf;
const every = many_mod.every;
const pick = many_mod.pick;
const powE = many_mod.powE;
const rootE = many_mod.rootE;

/// The default corner exponent: a superellipse `|x|^5 + |y|^5 = r^5` in each corner. Any exponent
/// above 2 meets the straight sides with zero curvature ("G2"); 5 is the curve tape, ryos and their
/// Hyprland config use. The GPU painter gets each shape's own.
pub const g2_exponent: f32 = 5;

/// A plain circular arc ("G1").
pub const circle_exponent: f32 = 2;

/// Exponents are kept in this range: 1 is a straight chamfer, 20 is nearly square.
pub const exponent_range: [2]f32 = .{ 1, 20 };

/// What of a pixel at a box's edge the box covers, and how much of that lies within its border, both of 255.
pub const Share = packed struct(u16) {
    cover: u8,
    inner: u8,

    /// All of the pixel, and all of it fill.
    pub const whole: Share = .{ .cover = 255, .inner = 255 };

    /// `border` device pixels wide; without one, all of it is within.
    pub fn of(at: Near, border: f32) Share {
        const cover = at.cover(0);
        if (cover <= 0) return .{ .cover = 0, .inner = 0 };
        return .{ .cover = color_mod.byte(cover), .inner = if (border > 0) color_mod.byte(at.cover(border) / cover) else 255 };
    }

    /// `of` for `lanes` pixels.
    fn several(at: NearOf(Floats), border: f32) [lanes]Share {
        const cover = at.cover(0);
        const some = cover > @as(Floats, @splat(0));
        const inner: PerPixel = if (border > 0) bytesOf(at.cover(border) / cover) else @splat(255);
        const covers: @Vector(lanes, u16) = bytesOf(cover);
        const inners: @Vector(lanes, u16) = @select(u8, some, inner, @as(PerPixel, @splat(0)));
        return @bitCast(covers | inners << @splat(8));
    }

    /// What the box's part of the pixel is, not yet scaled by `cover`.
    ///
    /// The fill and the border cover parts of the pixel that don't overlap, so their shares add
    /// up. Blended one after the other, the second would also cover the first's share and let the
    /// background through (25% at an even split; zui review 2026-12-09).
    pub fn color(p: Share, fill: Premul, edge: Premul) Premul {
        if (p.inner == 255) return fill;
        if (p.inner == 0) return edge;
        return fill.scale(p.inner).plus(edge.scale(255 - p.inner));
    }
};

/// How far a slanted edge reaches over a pixel from its middle: half its diagonal, and a little for rounding.
pub const diagonal = 0.7072;

/// Where a pixel is against an edge: all it takes to know how much of it is inside.
///
/// Most toolkits have only the distance, and take half a pixel less it for the coverage. That is right for level and
/// upright edges. A slanted edge crosses more of a pixel, up to its diagonal, so it came out too hard, a staircase one
/// could see when zoomed in, and a corner's coverage up to 13 levels in 255 off, a hairline's 22. With the edge's
/// slant and bend it is within 1 to 3 (zui-stress/rendering-2026-12-24, 2026-12-24).
pub const Near = NearOf(f32);

/// `Near` for `T`, an f32 or a vector of them.
fn NearOf(comptime T: type) type {
    return struct {
        /// How far the pixel's middle is from the edge, negative inside.
        d: T,
        /// The edge's direction, as the longer and the shorter side of a slope of length 1.
        long: T = every(T, 1),
        short: T = every(T, 0),
        /// How much the edge turns in a pixel, away from what is outside: 1 / its radius there.
        bend: T = every(T, 0),

        /// How much of the pixel is inside, `inset` further in than the edge.
        pub fn cover(n: @This(), inset: f32) T {
            const d = n.d + every(T, inset);
            const straight = @max(every(T, 0), @min(every(T, 1), every(T, 0.5) - d));
            if (T == f32) {
                if (d >= diagonal) return 0;
                if (d <= -diagonal) return 1;
                if (n.short == 0 and n.bend == 0) return straight;
            }
            // Further in, a corner is rounder: its radius is shorter by as much.
            const bend = if (inset > 0) n.bend / @max(every(T, 1) - n.bend * every(T, inset), every(T, 0.2)) else n.bend;
            const area = areaWithin(T, d, n.long, n.short, @min(bend, every(T, 1)));
            if (T == f32) return area;
            const none = every(T, 0);
            const level = (n.short == none) & (n.bend == none);
            const near = pick(T, level, straight, area);
            return pick(T, d >= every(T, diagonal), none, pick(T, d <= every(T, -diagonal), every(T, 1), near));
        }
    };
}

/// The part of a pixel on the inner side of an edge `d` from its middle: exact for a straight one. A bent one falls
/// away from the straight on both sides of where it is nearest, by `bend` / 2 times the square of the way along, and
/// so leaves out `bend` / 24 times the cube of its length within the pixel. `T` is f32 or a vector of them.
pub inline fn areaWithin(comptime T: type, d: T, long: T, short: T, bend: T) T {
    const one = every(T, 1);
    const half = every(T, 0.5);
    const zero = every(T, 0);
    const s = @abs(d);
    // Up to `whole_`, the edge runs from one side of the pixel to the other; past it, it cuts off a corner.
    const whole_ = (long - short) * half;
    const left = @max((long + short) * half - s, zero);
    const per_long = one / long;
    const per_both = one / @max(long * short, every(T, 1e-6));
    const across = pick(T, s <= whole_, per_long, left * per_both);
    const beyond = pick(T, s <= whole_, half - s * per_long, left * left * per_both * half);
    const straight = pick(T, d > zero, beyond, one - beyond);
    return @max(zero, @min(one, straight - bend * across * across * across * every(T, 1.0 / 24.0)));
}

/// `e` as shapes use it: within `exponent_range`.
pub fn clampExponent(e: f32) f32 {
    if (!(e == e)) return g2_exponent;
    return std.math.clamp(e, exponent_range[0], exponent_range[1]);
}

/// A box in device space: centre, half sizes, corner radius and exponent.
pub const Shape = struct {
    cx: f32,
    cy: f32,
    hw: f32,
    hh: f32,
    r: f32,
    e: f32,

    /// The shape of a device rectangle with corners `radius` device pixels (capped at half the
    /// shorter side) and exponent `exponent` (kept within `exponent_range`). The radius is kept in 64ths of a
    /// pixel: then where a pixel lies in a corner is exact, and the same corner of every box is the same.
    pub fn init(d: DeviceRect, radius: f32, exponent: f32) Shape {
        const hw = @as(f32, @floatFromInt(d.width())) / 2;
        const hh = @as(f32, @floatFromInt(d.height())) / 2;
        return .{
            .cx = @as(f32, @floatFromInt(d.x0)) + hw,
            .cy = @as(f32, @floatFromInt(d.y0)) + hh,
            .hw = hw,
            .hh = hh,
            .r = if (radius > 0) @round(@min(radius, @min(hw, hh)) * 64) / 64 else 0,
            .e = clampExponent(exponent),
        };
    }

    /// The shape of a box where it is, between pixels too (`Canvas.boxBetween`), with corners `radius` logical pixels.
    /// Kept in 256ths of a pixel, which nobody sees: then it looks the same to the bit whole pixels further on.
    pub fn between(rect: Rect, scale: Scale, radius: f32, exponent: f32) Shape {
        const s = scale.factor();
        const hw = fine(rect.w * s / 2);
        const hh = fine(rect.h * s / 2);
        const r = fine(scale.px(radius));
        return .{ .cx = fine((rect.x + rect.w / 2) * s), .cy = fine((rect.y + rect.h / 2) * s), .hw = hw, .hh = hh, .r = if (r > 0) @min(r, @min(hw, hh)) else 0, .e = clampExponent(exponent) };
    }

    fn fine(v: f32) f32 {
        return @round(v * 256) / 256;
    }

    /// Signed distance from (`px`, `py`) to the edge, negative inside. Exact on straight edges and
    /// for circular corners; for other exponents it is the corner's implicit function divided by its
    /// gradient, which is exact on the curve and a close estimate near it: what anti-aliasing needs.
    pub fn distance(s: *const Shape, px: f32, py: f32) f32 {
        return s.near(px, py, 0).d;
    }

    /// `distance`, with the slant and the bend of the edge there, for `Near.cover` up to `inset` further in.
    pub inline fn near(s: *const Shape, px: f32, py: f32, inset: f32) Near {
        const qx = @abs(px - s.cx) - (s.hw - s.r);
        const qy = @abs(py - s.cy) - (s.hh - s.r);
        if (qx <= 0 or qy <= 0 or s.r <= 0) return .{ .d = @max(qx, qy) - s.r };
        const at = s.around(f32, qx, qy);
        // Far from a corner with a high exponent, gx * gx passes f32's range and the slope came out
        // infinite: a distance of 0, half covered, many pixels away (a shadow's box at exponent
        // 20 showed through; found by a test, zui 2026-12-11). Only then, the long way round.
        const d = if (std.math.isInf(at.steep)) blk: {
            const g = std.math.hypot(at.gx, at.gy) * (at.n / at.sum);
            break :blk if (g > 1e-6) s.r * (at.n - 1) / g else s.r * (at.n - 1);
        } else at.d;
        if (d >= diagonal or d <= -diagonal - inset) return .{ .d = d };
        const turn = s.turned(f32, qx, qy, at);
        // Too far out or in for these sums, where they don't matter: all of the pixel is out, or in.
        if (!(turn.long > 0 and turn.short >= 0 and turn.bend >= 0)) return .{ .d = d };
        return .{ .d = d, .long = turn.long, .short = turn.short, .bend = turn.bend };
    }

    /// A corner's formula at a pixel.
    fn Around(comptime T: type) type {
        return struct {
            /// How far from the edge, as `near` says it.
            d: T,
            /// What the formula comes to (1 on the edge), and its root.
            sum: T,
            n: T,
            /// Its slope, a side at a time and in all.
            gx: T,
            gy: T,
            steep: T,
        };
    }

    /// The sums of `near` in a corner, `qx` and `qy` out from its centre. `T` is an f32 or a vector of them.
    inline fn around(s: *const Shape, comptime T: type, qx: T, qy: T) Around(T) {
        if (s.e == 2) {
            const from = @sqrt(qx * qx + qy * qy);
            return .{ .d = from - every(T, s.r), .sum = undefined, .n = undefined, .gx = qx, .gy = qy, .steep = from };
        }
        const mx = qx / every(T, s.r);
        const my = qy / every(T, s.r);
        const ax = powE(T, mx, s.e);
        const ay = powE(T, my, s.e);
        const sum = ax + ay;
        const n = rootE(T, sum, s.e);
        // |grad| of the e-norm: |(mx^(e-1), my^(e-1))| / n^(e-1), and n^(e-1) = sum / n.
        const gx = ax / mx;
        const gy = ay / my;
        const steep = @sqrt(gx * gx + gy * gy);
        const g = steep * n / sum;
        const out = every(T, s.r) * (n - every(T, 1));
        return .{ .d = pick(T, g > every(T, 1e-6), out / g, out), .sum = sum, .n = n, .gx = gx, .gy = gy, .steep = steep };
    }

    /// Which way the edge goes by a pixel, and how it bends: `Near`'s.
    inline fn turned(s: *const Shape, comptime T: type, qx: T, qy: T, at: Around(T)) struct { long: T, short: T, bend: T } {
        const per = every(T, 1) / at.steep;
        const r = every(T, s.r);
        return .{
            .long = @max(at.gx, at.gy) * per,
            .short = @min(at.gx, at.gy) * per,
            // How a curve that is where a formula is 1 bends, from the formula's first and second slopes.
            .bend = if (s.e == 2)
                every(T, 1) / r
            else
                every(T, (s.e - 1) / s.r) * (at.gx / (qx / r) * at.gy * at.gy + at.gy / (qy / r) * at.gx * at.gx) * (per * per * per),
        };
    }

    fn sharesStep(s: *const Shape, x: i32, py: f32, border: f32) [lanes]Share {
        return Share.several(nearRow(s, middles(x), py, border), border);
    }

    /// `nearRow`, a pixel at a time.
    fn nearEach(s: *const Shape, px: Floats, py: f32, inset: f32) NearOf(Floats) {
        var d: [lanes]f32 = undefined;
        var long: [lanes]f32 = undefined;
        var short: [lanes]f32 = undefined;
        var bend: [lanes]f32 = undefined;
        for (@as([lanes]f32, px), 0..) |one, i| {
            const at = s.near(one, py, inset);
            d[i] = at.d;
            long[i] = at.long;
            short[i] = at.short;
            bend[i] = at.bend;
        }
        return .{ .d = d, .long = long, .short = short, .bend = bend };
    }

    /// The pixels of the row whose centre is at `py` that lie whole inside the edge drawn `inset` device
    /// pixels further in, as [start, end) within [`x0`, `x_end`); empty (both `x_end`) on rows that
    /// touch it at the top or bottom. Every pixel in it has a `Near.cover(inset)` of 1, so callers
    /// can skip working it out there (tested pixel by pixel).
    pub fn solidSpan(s: *const Shape, py: f32, inset: f32, x0: usize, x_end: usize) [2]usize {
        const none: [2]usize = .{ x_end, x_end };
        // Half a pixel in from a straight side is whole.
        const depth = inset + 0.5;
        const first: f32 = @floatFromInt(x0);
        const last: f32 = @floatFromInt(x_end);
        // Rows clear of the top and bottom edges and of the corners: the straight middle.
        if (@abs(py - s.cy) - s.hh <= -@max(s.r, depth)) {
            const reach = s.hw - depth;
            if (!(reach > 0)) return none;
            const lo = std.math.clamp(@ceil(s.cx - reach - 0.5), first, last);
            const hi = std.math.clamp(@floor(s.cx + reach - 0.5) + 1, lo, last);
            return .{ @trunc(lo), @trunc(hi) };
        }
        // Rows through the corners. A circle is nothing but corners: before 2026-12-14 every
        // pixel of one worked out its own distance (a calculator's 35 round keys took 6 of its
        // 7.5 ms). The run inside the corner curve drawn `depth` further in is solid. Its ends
        // are estimated from that curve, then checked with `distance` itself, a little deeper
        // than needed (`cornerDepth`); a failed end gives up pixels rather than take one that fails.
        //
        // Why two checked ends hold for every pixel between them: along a row, `distance` is
        // flat between the corners and, in each corner, has no bump above -r/2. It may dip
        // below the flat value first (high exponents), then grows to the edge. So above -r/2,
        // "at least `depth` in" is one run, as long as `depth` is at most r/2 and the flat
        // middle passes too. Below -r/2 the corner estimate does have bumps: up to 0.09 r for
        // exponents under 2, and its f32 underflow deep inside corners of exponent 20. All
        // checked against the f64 formula and this f32 code (zui-stress/tally-2026-12-14-a/
        // probes, 2026-12-14): bumps above -r/2 and f32 errors stayed under 4e-7 r, which
        // `cornerDepth` covers many times over.
        const deep = inset + cornerDepth(s);
        const qy = @abs(py - s.cy) - (s.hh - s.r);
        const left_in = s.r - deep;
        if (!(deep <= s.r / 2 and qy > 0 and qy < left_in)) return none;
        const v = qy / left_in;
        const u = if (s.e == 2) @sqrt(@max(1 - v * v, 0)) else rootE(f32, @max(1 - powE(f32, v, s.e), 0), s.e);
        const reach = s.hw - s.r + left_in * u;
        var lo: usize = @trunc(std.math.clamp(@ceil(s.cx - reach - 0.5), first, last));
        var hi: usize = @trunc(std.math.clamp(@floor(s.cx + reach - 0.5) + 1, @as(f32, @floatFromInt(lo)), last));
        // The curve there is exact for circles and within a pixel or two otherwise: step in
        // from a failed end in growing strides, then out again while the next pixel passes.
        var stride: usize = 1;
        while (lo < hi and !s.inside(lo, py, deep)) : (stride *= 2) lo = @min(lo + stride, hi);
        stride = 1;
        while (hi > lo and !s.inside(hi - 1, py, deep)) : (stride *= 2) hi = hi - @min(stride, hi - lo);
        if (!(hi > lo)) return none;
        for (0..2) |_| {
            if (lo > x0 and s.inside(lo - 1, py, deep)) lo -= 1;
            if (hi < x_end and s.inside(hi, py, deep)) hi += 1;
        }
        return .{ lo, hi };
    }

    /// Whether pixel column `x` on the row at `py` is at least `depth` inside, as `distance` says.
    fn inside(s: *const Shape, x: usize, py: f32, depth: f32) bool {
        return s.distance(@as(f32, @floatFromInt(x)) + 0.5, py) <= -depth;
    }

    /// The pixels of the row whose centre is at `py` that the shape may cover, as [start, end)
    /// within [`x0`, `x_end`): every pixel outside it has a `Near.cover` of 0 (tested pixel by
    /// pixel). Only a circle's corner rows are cut down; on other rows it is all of [`x0`, `x_end`).
    pub fn coverSpan(s: *const Shape, py: f32, x0: usize, x_end: usize) [2]usize {
        const qy = @abs(py - s.cy) - (s.hh - s.r);
        if (s.e != 2 or !(qy > 0) or x_end <= x0) return .{ x0, x_end };
        // Before 2026-12-14 a round key also worked out the distance of every pixel in the fifth
        // of its square outside the circle: most of the distances a calculator's 35 round keys
        // worked out. On these rows `distance` is sqrt(qx² + qy²) - r, or qy - r between the
        // corners, which is never more. Each step rounds monotonically, so it never falls as a
        // pixel moves away from the centre: past one uncovered pixel, every pixel further out on
        // that side is uncovered too.
        const outer = s.r + diagonal;
        const reach = s.hw - s.r + @sqrt(@max(outer * outer - qy * qy, 0));
        const first: f32 = @floatFromInt(x0);
        const last: f32 = @floatFromInt(x_end);
        // The estimates sit left and right of the centre, so the uncovered pixel found next to
        // each end lies on its own side.
        var lo: usize = @trunc(std.math.clamp(@ceil(s.cx - reach - 0.5), first, last));
        var hi: usize = @trunc(std.math.clamp(@floor(s.cx + reach - 0.5) + 1, first, last));
        while (lo > x0 and s.covers(lo - 1, py)) lo -= 1;
        while (hi < x_end and s.covers(hi, py)) hi += 1;
        // Then in past any uncovered pixels, each checked.
        while (lo < hi and !s.covers(lo, py)) lo += 1;
        while (hi > lo and !s.covers(hi - 1, py)) hi -= 1;
        return .{ lo, hi };
    }

    /// Whether pixel column `x` on the row at `py` may have any coverage, as `distance` says.
    fn covers(s: *const Shape, x: usize, py: f32) bool {
        return s.distance(@as(f32, @floatFromInt(x)) + 0.5, py) < diagonal;
    }

    /// On a row past the straight sides (into the top or bottom corner band, or beyond the box),
    /// the pixels between the corners, as [start, end) within [`x0`, `x_end`): for each of them
    /// `distance` takes its straight branch and returns the same `qy - r`. Empty (both `x_end`)
    /// elsewhere. The ends are checked with the very test `distance` makes; that test holds on
    /// one run of pixels around the centre (float rounding is monotonic), so the run between two
    /// checked ends is all in (tested pixel by pixel against `distance`).
    pub fn flatSpan(s: *const Shape, py: f32, x0: usize, x_end: usize) [2]usize {
        const none: [2]usize = .{ x_end, x_end };
        const qy = @abs(py - s.cy) - (s.hh - s.r);
        if (!(qy > 0) or x_end <= x0) return none;
        const reach = s.hw - s.r;
        if (!(reach >= 0)) return none;
        const first: f32 = @floatFromInt(x0);
        const last: f32 = @floatFromInt(x_end);
        var lo: usize = @trunc(std.math.clamp(@ceil(s.cx - reach - 0.5), first, last));
        var hi: usize = @trunc(std.math.clamp(@floor(s.cx + reach - 0.5) + 1, first, last));
        // The estimate is within a pixel of the true ends; a few checked steps settle it.
        for (0..3) |_| {
            if (lo > x0 and straightAt(s, lo - 1)) lo -= 1;
            if (lo < hi and !straightAt(s, lo)) lo += 1;
            if (hi < x_end and straightAt(s, hi)) hi += 1;
            if (hi > lo and !straightAt(s, hi - 1)) hi -= 1;
        }
        if (!(hi > lo and straightAt(s, lo) and straightAt(s, hi - 1))) return none;
        return .{ lo, hi };
    }
};

/// The columns of a row: outside `from` and `to` it is clear, and `whole` of them are whole.
pub const Runs = struct { from: i32, to: i32, whole: [2]i32 };

/// `distance`'s test for "between the corners" at pixel column `x`.
pub fn straightAt(s: *const Shape, x: usize) bool {
    const px = @as(f32, @floatFromInt(x)) + 0.5;
    return @abs(px - s.cx) - (s.hw - s.r) <= 0;
}

/// Whether the pixels `deep` inside, on a row that is `qy` into the corners, are one run (`solidSpan`).
pub fn solidRow(s: *const Shape, qy: f32, deep: f32) bool {
    return deep <= s.r / 2 and qy < s.r - deep;
}

/// What of each of the pixels from column `x` on the box covers, on the row whose centre is at `py`:
/// `Share.of(near(…))`, to the bit.
pub fn shares(s: *const Shape, x: i32, py: f32, border: f32, out: []Share) void {
    var i: usize = 0;
    while (i < out.len) : (i += lanes) {
        const step = s.sharesStep(x + @as(i32, @intCast(i)), py, border);
        const n = @min(lanes, out.len - i);
        if (n == lanes) out[i..][0..lanes].* = step else @memcpy(out[i..], step[0..n]);
    }
}

/// `near` for `lanes` pixels of a row.
pub fn nearRow(s: *const Shape, px: Floats, py: f32, inset: f32) NearOf(Floats) {
    const row_qy = @abs(py - s.cy) - (s.hh - s.r);
    const rounded = s.r > 0 and row_qy > 0;
    const qx = @abs(px - every(Floats, s.cx)) - every(Floats, s.hw - s.r);
    const qy = every(Floats, row_qy);
    const straight = @max(qx, qy) - every(Floats, s.r);
    const zero = every(Floats, 0);
    const in_corner = qx > zero;
    if (!rounded or !@reduce(.Or, in_corner)) return .{ .d = straight };
    // Outside the corner any place in it does: it isn't looked at.
    const cx = pick(Floats, in_corner, qx, every(Floats, s.r));
    const at = s.around(Floats, cx, qy);
    // So far out that the formula leaves f32's range.
    if (!@reduce(.And, at.steep < every(Floats, 1e18))) return s.nearEach(px, py, inset);
    const turn = s.turned(Floats, cx, qy, at);
    const good = in_corner & (turn.long > zero) & (turn.short >= zero) & (turn.bend >= zero);
    return .{
        .d = pick(Floats, in_corner, at.d, straight),
        .long = pick(Floats, good, turn.long, every(Floats, 1)),
        .short = pick(Floats, good, turn.short, zero),
        .bend = pick(Floats, good, turn.bend, zero),
    };
}

/// The middles of the pixels from column `x` on.
pub inline fn middles(x: i32) Floats {
    return @as(Floats, @floatFromInt(@as(@Vector(lanes, i32), @splat(x)) + std.simd.iota(i32, lanes))) + every(Floats, 0.5);
}

/// Half the box's width at height `y` from its centre: where the edge is on that row. 0 outside.
pub fn halfWidthAt(s: *const Shape, y: f32) f32 {
    const ay = @abs(y);
    if (ay >= s.hh) return 0;
    const into = ay - (s.hh - s.r);
    if (into <= 0 or s.r <= 0) return s.hw;
    const v = into / s.r;
    const u = if (s.e == 2) @sqrt(@max(1 - v * v, 0)) else rootE(f32, @max(1 - powE(f32, v, s.e), 0), s.e);
    return s.hw - s.r + s.r * u;
}

/// How much of each of the pixels from column `x` on is inside, on the row whose centre is at `py`.
pub fn coverStep(s: *const Shape, x: usize, py: f32) [lanes]f32 {
    return nearRow(s, middles(@intCast(x)), py, 0).cover(0);
}

/// How far in from a corner's curve a pixel is surely whole: half its diagonal, and the margin `solidSpan` needs.
pub fn cornerDepth(s: *const Shape) f32 {
    return diagonal + (1 + s.r) / 65536;
}

/// The columns at least `depth` in from both sides, within `area`; none are [`area.x1`, `area.x1`).
pub fn columnsBetween(s: *const Shape, depth: f32, area: DeviceRect) [2]i32 {
    const reach = s.hw - depth;
    const first: f32 = @floatFromInt(area.x0);
    const last: f32 = @floatFromInt(area.x1);
    if (!(reach > 0)) return .{ area.x1, area.x1 };
    const from = std.math.clamp(@ceil(s.cx - reach - 0.5), first, last);
    const to = std.math.clamp(@floor(s.cx + reach - 0.5) + 1, from, last);
    return if (from < to) .{ @trunc(from), @trunc(to) } else .{ area.x1, area.x1 };
}

/// The rows of a box shape as whole-pixel rectangles, for a Wayland region (blur behind, input,
/// opaque): a row's pixels are in when their centres are inside the shape. Rows with the same
/// extent share one rectangle. `rect` is in logical pixels and so are the answers, since regions are
/// in surface coordinates.
pub const ShapeRows = struct {
    shape: Shape,
    clip: DeviceRect,
    y: i32,
    last: ?DeviceRect = null,

    /// The rows of the shape that lie in `clip`, cut to it.
    pub fn init(rect: Rect, radius: f32, exponent: f32, clip: DeviceRect) ShapeRows {
        const d = rect.snap(.one);
        const seen = d.meet(clip);
        return .{ .shape = .init(d, radius, exponent), .clip = seen, .y = if (seen.isEmpty()) seen.y1 else seen.y0 };
    }

    /// The next rectangle, from the top down, or null after the last.
    pub fn next(r: *ShapeRows) ?DeviceRect {
        while (r.y < r.clip.y1) {
            const y = r.y;
            const half = halfWidthAt(&r.shape, @as(f32, @floatFromInt(y)) + 0.5 - r.shape.cy);
            // Pixel centres inside: |x + 0.5 - cx| <= half.
            const x0 = @max(geom.toInt(@ceil(r.shape.cx - half - 0.5)), r.clip.x0);
            const x1 = @min(geom.toInt(@floor(r.shape.cx + half - 0.5)) + 1, r.clip.x1);
            r.y += 1;
            const before = r.last;
            if (before) |b| if (b.x0 == x0 and b.x1 == x1 and b.y1 == y) {
                r.last.?.y1 = y + 1;
                continue;
            };
            r.last = if (x1 > x0) .{ .x0 = x0, .y0 = y, .x1 = x1, .y1 = y + 1 } else null;
            if (before) |b| return b;
        }
        defer r.last = null;
        return r.last;
    }
};

/// `ShapeRows` into `out`. Returns the part of `out` used; a shape that needs more rectangles than
/// `out` holds gets its last one stretched to the bottom (a little more blur, never less).
pub fn shapeRegion(rect: Rect, radius: f32, exponent: f32, out: []DeviceRect) []DeviceRect {
    if (out.len == 0) return out[0..0];
    var rows: ShapeRows = .init(rect, radius, exponent, .everything);
    var n: usize = 0;
    while (rows.next()) |r| {
        if (n == out.len) {
            out[n - 1] = out[n - 1].join(r);
            continue;
        }
        out[n] = r;
        n += 1;
    }
    return out[0..n];
}

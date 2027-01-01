//! Colours that go over into each other along a line.

const std = @import("std");
const color_mod = @import("color.zig");
const geom = @import("geom.zig");
const blend_mod = @import("blend.zig");
const shape_mod = @import("shape.zig");

const Color = color_mod.Color;
const Premul = color_mod.Premul;
const Rect = geom.Rect;
const DeviceRect = geom.DeviceRect;

const Format = blend_mod.Format;
const overAny = blend_mod.overAny;
const g2_exponent = shape_mod.g2_exponent;

/// One colour stop of a gradient: `at` runs from 0 (start) to 1 (end).
pub const Stop = struct { at: f32, color: Color };

/// The most stops a gradient has.
pub const max_stops = 4;

/// A linear gradient inside a box shape (the frost sheen of ryos's glass is one).
pub const Gradient = struct {
    rect: Rect,
    radius: f32 = 0,
    exponent: f32 = g2_exponent,
    /// CSS angle in degrees: 0 points up, 90 points right, 180 points down.
    angle: f32 = 180,
    stops: [max_stops]Stop = @splat(.{ .at = 0, .color = .transparent }),
    stop_count: u8 = 0,
};

/// A gradient's colours along its line, and the pattern each pixel is rounded with. Every pixel's
/// colour follows from its place alone, so a partial redraw gives what a whole one gives.
pub const Ramp = struct {
    /// Pixels per step, on every processor: the pattern's width.
    pub const step = 8;
    const F = @Vector(step, f32);
    const W = @Vector(step, u32);

    /// Between two stops a channel (0 to 255) is `from + slope * k`.
    const Part = struct { end: f32, from: [4]f32, slope: [4]f32 };

    cx: f32,
    cy: f32,
    dx: f32,
    dy: f32,
    len: f32,
    /// Before the first stop, between each two, and after the last.
    parts: [max_stops + 1]Part,
    n: usize,

    /// What is added before rounding down, by a pixel's place: the 8 × 8 Bayer order, 1/128 to
    /// 127/128, so a colour that is a whole number stays as it is.
    const pattern: [8][step]f32 = blk: {
        var out: [8][step]f32 = undefined;
        for (0..8) |y| for (0..step) |x| {
            var r: usize = 0;
            for (0..3) |i| {
                r |= (((x ^ y) >> i) & 1) << (5 - 2 * i);
                r |= ((y >> i) & 1) << (4 - 2 * i);
            }
            out[y][x] = (@as(f32, @floatFromInt(r)) + 0.5) / 64.0;
        };
        break :blk out;
    };

    /// Gets `g` in the box `outer` ready to be painted.
    pub fn init(outer: DeviceRect, g: Gradient) Ramp {
        const angle = g.angle * std.math.pi / 180.0;
        const w: f32 = @floatFromInt(outer.width());
        const h: f32 = @floatFromInt(outer.height());
        const stops = g.stops[0..@min(g.stop_count, max_stops)];
        var r: Ramp = .{
            .cx = @as(f32, @floatFromInt(outer.x0)) + w / 2,
            .cy = @as(f32, @floatFromInt(outer.y0)) + h / 2,
            .dx = @sin(angle),
            .dy = -@cos(angle),
            .len = undefined,
            .parts = undefined,
            .n = stops.len + 1,
        };
        // A sine that is only rounding noise would make each row of a straight gradient slant.
        if (@abs(r.dx) < 1e-6) r.dx = 0;
        r.len = @max(@abs(w * r.dx) + @abs(h * r.dy), 1e-3);
        r.parts[0] = .{ .end = stops[0].at, .from = premulF(stops[0].color), .slope = @splat(0) };
        for (stops[0 .. stops.len - 1], stops[1..], r.parts[1..stops.len]) |a, b, *p| {
            const from = premulF(a.color);
            const to = premulF(b.color);
            const span = b.at - a.at;
            p.end = b.at;
            for (&p.from, &p.slope, from, to) |*f, *slope, u, v| {
                slope.* = if (span > 0) (v - u) / span else 0;
                f.* = if (span > 0) u - a.at * slope.* else v;
            }
        }
        r.parts[stops.len] = .{ .end = std.math.inf(f32), .from = premulF(stops[stops.len - 1].color), .slope = @splat(0) };
        for (r.parts[0..r.n]) |*p| for (&p.from, &p.slope) |*f, *slope| {
            f.* *= 255;
            slope.* *= 255;
        };
        return r;
    }

    /// Along a row the place on the line is `start + per * (x + 0.5)`.
    const Row = struct {
        start: f32,
        per: f32,
        bias: *const [step]f32,

        /// How far along the gradient the pixel `x` is, 0 to 1.
        pub fn at(row_: Row, x: usize) f32 {
            return row_.start + row_.per * (@as(f32, @floatFromInt(x)) + 0.5);
        }
    };

    /// What all pixels of a row have in common.
    pub fn row(r: *const Ramp, y: usize) Row {
        const py = @as(f32, @floatFromInt(y)) + 0.5;
        return .{
            .start = ((py - r.cy) * r.dy - r.cx * r.dx) / r.len + 0.5,
            .per = r.dx / r.len,
            .bias = &pattern[y % 8],
        };
    }

    /// Which part `k` falls in; NaN in the last.
    pub fn partOf(r: *const Ramp, k: f32) usize {
        return for (r.parts[0 .. r.n - 1], 0..) |*p, i| {
            if (k <= p.end) break i;
        } else r.n - 1;
    }

    /// One pixel, worked out as `steps` works out each of its own.
    pub fn colour(r: *const Ramp, row_: Row, x: usize) Premul {
        const p = &r.parts[r.partOf(row_.at(x))];
        const px = @as(f32, @floatFromInt(x)) + 0.5;
        var ch: [4]u8 = undefined;
        for (&ch, p.from, p.slope) |*out, from, slope| {
            const v = (from + slope * row_.start + row_.bias[x % step]) + (slope * row_.per) * px;
            out.* = @trunc(@max(0, @min(255, v)));
        }
        return .{ .r = ch[0], .g = ch[1], .b = ch[2], .a = ch[3] };
    }

    /// How many whole steps from `x` surely stay in `part`: up to a pixel short of its end, for
    /// rounding. Never past `end`.
    pub fn stepsLeft(r: *const Ramp, row_: Row, x: usize, part: usize, end: usize) usize {
        const room: f32 = @floatFromInt(end - x);
        const far = if (row_.per > 0)
            (r.parts[part].end - row_.at(x)) / row_.per - 1
        else if (row_.per < 0) blk: {
            // Stops may be out of order: the first of the earlier parts it falls back into.
            var bound = -std.math.inf(f32);
            for (r.parts[0..part]) |*p| bound = @max(bound, p.end);
            break :blk (bound - row_.at(x)) / row_.per - 1;
        } else room;
        return @as(usize, @trunc(std.math.clamp(@floor(far), 0, room))) / step;
    }

    /// Whole steps inside one part, over what `dst` holds.
    pub fn steps(r: *const Ramp, format: Format, dst: []u32, row_: Row, x0: usize, part: usize) void {
        // Every value is kept between 0 and 255 before it becomes a byte.
        @setRuntimeSafety(false);
        const p = &r.parts[part];
        var base: [4]F = undefined;
        var slope: [4]F = undefined;
        for (&base, &slope, p.from, p.slope) |*b, *s, from, along| {
            b.* = @as(F, @splat(from + along * row_.start)) + @as(F, row_.bias.*);
            s.* = @splat(along * row_.per);
        }
        const solid = p.from[3] >= 255 and p.slope[3] == 0;
        // Along a row of one colour (a straight gradient, or before and after its stops) every
        // step is the same.
        const same = row_.per == 0 or std.mem.eql(f32, &p.slope, &.{ 0, 0, 0, 0 });
        if (same) {
            const word = words(&base, &slope, x0);
            if (@reduce(.And, word >> @splat(24) == @as(W, @splat(0)))) return;
            if (solid) return repeat(dst, word);
            var x: usize = 0;
            while (x < dst.len) : (x += step) overStep(format, dst[x..][0..step], word);
            return;
        }
        var x: usize = 0;
        while (x < dst.len) : (x += step) {
            const word = words(&base, &slope, x0 + x);
            if (solid) dst[x..][0..step].* = word else overStep(format, dst[x..][0..step], word);
        }
    }

    inline fn words(base: *const [4]F, slope: *const [4]F, x: usize) W {
        @setRuntimeSafety(false);
        const zero: F = @splat(0);
        const most: F = @splat(255);
        const px = @as(F, @splat(@floatFromInt(x))) + comptime @as(F, std.simd.iota(f32, step)) + @as(F, @splat(0.5));
        var word: W = @splat(0);
        inline for (.{ 16, 8, 0, 24 }, base, slope) |shift, b, s| {
            const v: @Vector(step, i32) = @trunc(@max(zero, @min(most, b + s * px)));
            word |= @as(W, @bitCast(v)) << @splat(shift);
        }
        return word;
    }

    /// One step over what is there; a pixel whose colour came out clear stays as it is.
    inline fn overStep(format: Format, dst: *[step]u32, s: W) void {
        const d: W = dst.*;
        const out = overAny(step, format, d, @bitCast(s));
        dst.* = @select(u32, s >> @splat(24) == @as(W, @splat(0)), d, out);
    }

    fn repeat(dst: []u32, word: W) void {
        var x: usize = 0;
        while (x + 4 * step <= dst.len) : (x += 4 * step) {
            const chunk = dst[x..][0 .. 4 * step];
            inline for (0..4) |j| chunk[j * step ..][0..step].* = word;
        }
        while (x < dst.len) : (x += step) dst[x..][0..step].* = word;
    }
};

fn premulF(c: Color) [4]f32 {
    // As `Color.premultiplied`: NaN gives 0, so a gradient stop can't turn opaque or exceed alpha.
    const a = color_mod.unit(c.a);
    return .{ color_mod.unit(c.r) * a, color_mod.unit(c.g) * a, color_mod.unit(c.b) * a, a };
}

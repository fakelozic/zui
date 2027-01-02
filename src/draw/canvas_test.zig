//! The canvas and what it is made of, tested together: the fast ways against the plain ones, pixel for pixel.

const std = @import("std");
const color_mod = @import("color.zig");
const geom = @import("geom.zig");
const blend_mod = @import("blend.zig");
const border_mod = @import("border.zig");
const canvas_mod = @import("canvas.zig");
const corners_mod = @import("corners.zig");
const gradient_mod = @import("gradient.zig");
const many_mod = @import("many.zig");
const mapping_mod = @import("mapping.zig");
const picture_mod = @import("picture.zig");
const shadow_mod = @import("shadow.zig");
const shape_mod = @import("shape.zig");
const stroke_mod = @import("stroke.zig");

const Color = color_mod.Color;
const Premul = color_mod.Premul;
const Rect = geom.Rect;
const DeviceRect = geom.DeviceRect;
const Scale = geom.Scale;

const Format = blend_mod.Format;
const Ink = blend_mod.Ink;
const over = blend_mod.over;
const overSpan = blend_mod.overSpan;
const overRow = blend_mod.overRow;
const inkRow = blend_mod.inkRow;
const maskRow = blend_mod.maskRow;
const Border = border_mod.Border;
const inksOf = border_mod.inksOf;
const shows = border_mod.shows;
const BoxStyle = canvas_mod.BoxStyle;
const PathStyle = canvas_mod.PathStyle;
const PaintCache = canvas_mod.PaintCache;
const giveBack = canvas_mod.giveBack;
const Canvas = canvas_mod.Canvas;
const Corners = corners_mod.Corners;
const max_stops = gradient_mod.max_stops;
const Gradient = gradient_mod.Gradient;
const Ramp = gradient_mod.Ramp;
const lanes = many_mod.lanes;
const Floats = many_mod.Floats;
const every = many_mod.every;
const pick = many_mod.pick;
const powE = many_mod.powE;
const power = many_mod.power;
const fifthRoot = many_mod.fifthRoot;
const wholeWidth = mapping_mod.wholeWidth;
const mapping = mapping_mod.mapping;
const Meeting = stroke_mod.Meeting;
const StrokeWalk = stroke_mod.StrokeWalk;
const Image = picture_mod.Image;
const inkOf = picture_mod.inkOf;
const bilinear = picture_mod.bilinear;
const Shadow = shadow_mod.Shadow;
const Soft = shadow_mod.Soft;
const ShadowTiles = shadow_mod.ShadowTiles;
const erf = shadow_mod.erf;
const g2_exponent = shape_mod.g2_exponent;
const circle_exponent = shape_mod.circle_exponent;
const exponent_range = shape_mod.exponent_range;
const Share = shape_mod.Share;
const Near = shape_mod.Near;
const Shape = shape_mod.Shape;
const straightAt = shape_mod.straightAt;
const shares = shape_mod.shares;
const nearRow = shape_mod.nearRow;
const halfWidthAt = shape_mod.halfWidthAt;
const shapeRegion = shape_mod.shapeRegion;

const testing = std.testing;

/// `color` on the part `cover` / 255 of one pixel.
fn blendPart(c: *Canvas, x: usize, y: usize, color: Premul, cover: u8) void {
    if (cover == 255) return c.blendAt(x, y, color);
    if (cover > 0) inkRow(c.format, c.pixels[y * c.stride + x ..][0..1], &.{cover}, &.init(color, c.tone));
}

fn testCanvas(px: []u32, w: usize, h: usize, format: Format, scale: Scale) Canvas {
    var c: Canvas = .init(px, w, h, format, scale);
    c.clear(c.whole(), if (format == .xrgb8888) Color.black else Color.transparent);
    return c;
}

test "a box fills its middle and leaves its corner" {
    var px: [20 * 20]u32 = undefined;
    var c = testCanvas(&px, 20, 20, .xrgb8888, .one);
    // lull's test, with lull's circular corners: the very corner pixel stays clear.
    c.box(.{ .x = 2, .y = 2, .w = 16, .h = 16 }, .{ .radius = 6, .exponent = circle_exponent, .fill = .white });
    try testing.expectEqual(@as(u32, 0xffffffff), px[10 * 20 + 10]);
    try testing.expectEqual(@as(u32, 0xff000000), px[2 * 20 + 2]);
    try testing.expectEqual(@as(u32, 0xffffffff), px[2 * 20 + 10]);
}

test "the clip keeps drawing inside it" {
    var px: [20 * 20]u32 = undefined;
    var c = testCanvas(&px, 20, 20, .argb8888, .one);
    c.clip = .{ .x0 = 0, .y0 = 0, .x1 = 10, .y1 = 20 };
    c.box(.{ .x = 0, .y = 0, .w = 20, .h = 20 }, .{ .fill = .white });
    try testing.expectEqual(@as(u32, 0xffffffff), px[5 * 20 + 5]);
    try testing.expectEqual(@as(u32, 0), px[5 * 20 + 15]);
}

test "a G2 corner is fuller than a circle's and both are cut at the very corner" {
    const d: DeviceRect = .{ .x0 = 0, .y0 = 0, .x1 = 100, .y1 = 100 };
    const g2 = Shape.init(d, 40, g2_exponent);
    const g1 = Shape.init(d, 40, circle_exponent);
    // 30% into the radius on the diagonal: inside G2, outside a circle (ryos's test).
    try testing.expect(g2.distance(10, 10) < 0);
    try testing.expect(g1.distance(10, 10) > 0);
    try testing.expect(g2.distance(0.5, 0.5) > 0);
    // The circle's distance is exact.
    try testing.expectApproxEqAbs(@as(f32, 40 * std.math.sqrt2 - 40), g1.distance(0, 0), 1e-3);
    // Mid-edge is in, just outside is out.
    try testing.expect(g2.distance(50, 0.1) < 0 and g2.distance(50, -0.1) > 0);
}

test "the distance estimate is within a tenth of a pixel near a G2 corner" {
    // Walk along the corner curve and step out along the normal by 0.5 px: the estimate should say 0.5.
    const s = Shape.init(.{ .x0 = 0, .y0 = 0, .x1 = 200, .y1 = 200 }, 60, g2_exponent);
    var i: usize = 1;
    while (i < 20) : (i += 1) {
        const t = @as(f32, @floatFromInt(i)) / 20 * std.math.pi / 2;
        // A point on |u|^5 + |v|^5 = 1 in the top-left corner's frame.
        const u = std.math.pow(f32, @cos(t), 2.0 / 5.0);
        const v = std.math.pow(f32, @sin(t), 2.0 / 5.0);
        const x = s.cx - (s.hw - s.r) - s.r * u;
        const y = s.cy - (s.hh - s.r) - s.r * v;
        const gx = std.math.pow(f32, u, 4);
        const gy = std.math.pow(f32, v, 4);
        const len = @sqrt(gx * gx + gy * gy);
        const d = s.distance(x - 0.5 * gx / len, y - 0.5 * gy / len);
        try testing.expectApproxEqAbs(@as(f32, 0.5), d, 0.1);
    }
}

/// How far a picture of white on black is from the true shape, in levels of 255: at most, and on average over the
/// pixels on an edge. `inside(context, x, y)` is asked at 16 × 16 places in each pixel.
fn offFrom(c: *const Canvas, context: anytype, comptime inside: fn (@TypeOf(context), f32, f32) bool) [2]f32 {
    var most: f32 = 0;
    var sum: f32 = 0;
    var edges: f32 = 0;
    for (0..c.height) |y| for (0..c.width) |x| {
        var n: f32 = 0;
        for (0..16) |j| for (0..16) |i| {
            const px = @as(f32, @floatFromInt(x)) + (@as(f32, @floatFromInt(i)) + 0.5) / 16;
            const py = @as(f32, @floatFromInt(y)) + (@as(f32, @floatFromInt(j)) + 0.5) / 16;
            n += @floatFromInt(@intFromBool(inside(context, px, py)));
        };
        const off = @abs(@as(f32, @floatFromInt(c.pixels[y * c.stride + x] & 0xff)) - n * 255 / 256);
        most = @max(most, off);
        if (n > 0 and n < 256) {
            edges += 1;
            sum += off;
        }
    };
    return .{ most, sum / @max(edges, 1) };
}

test "round corners cover the area they really cover" {
    var px: [64 * 64]u32 = undefined;
    var c: Canvas = .init(&px, 64, 64, .xrgb8888, .one);
    c.tone = .plain;
    const Truth = struct {
        side: f32,
        r: f32,
        e: f32,
        fn inside(s: @This(), x: f32, y: f32) bool {
            const h = s.side / 2;
            const u = @max(@abs(x - 2 - h) - (h - s.r), 0) / s.r;
            const v = @max(@abs(y - 2 - h) - (h - s.r), 0) / s.r;
            return @abs(x - 2 - h) < h and @abs(y - 2 - h) < h and std.math.pow(f64, u, s.e) + std.math.pow(f64, v, s.e) < 1;
        }
    };
    // Half a pixel less the distance, which this did until 2026-12-24, was up to 19 levels off, and 3 to 9 on average.
    for ([_]f32{ circle_exponent, 2.3784, 3, 4, g2_exponent }) |e| for ([_]f32{ 4, 6, 8, 10, 12.5, 16, 24 }) |r| {
        const shape: Truth = .{ .side = 56, .r = r, .e = e };
        c.clear(c.whole(), .black);
        c.box(.{ .x = 2, .y = 2, .w = 56, .h = 56 }, .{ .radius = r, .exponent = e, .fill = .white });
        const most, const mean = offFrom(&c, shape, Truth.inside);
        errdefer std.debug.print("radius {d}, exponent {d}: {d} at most, {d} on average\n", .{ r, e, most, mean });
        try testing.expect(most <= 6 and mean <= @as(f32, if (r < 5) 4.5 else 1.6));
    };
    // Whole circles, as small as a dot.
    for (3..30) |side| {
        const w: f32 = @floatFromInt(side);
        const shape: Truth = .{ .side = w, .r = w / 2, .e = circle_exponent };
        c.clear(c.whole(), .black);
        c.box(.{ .x = 2, .y = 2, .w = w, .h = w }, .{ .radius = w / 2, .exponent = circle_exponent, .fill = .white });
        const most, const mean = offFrom(&c, shape, Truth.inside);
        errdefer std.debug.print("circle of {d}: {d} at most, {d} on average\n", .{ side, most, mean });
        try testing.expect(most <= 7 and mean <= @as(f32, if (side < 6) 6.5 else 1.2));
    }
}

test "a dot is drawn where it is, and one around the same point sits in its middle" {
    var px: [40 * 40]u32 = undefined;
    var c: Canvas = .init(&px, 40, 40, .xrgb8888, .one);
    c.tone = .plain;
    const Truth = struct {
        x: f32,
        y: f32,
        r: f32,
        hole: f32,
        fn inside(s: @This(), x: f32, y: f32) bool {
            const from = std.math.hypot(x - s.x, y - s.y);
            return from < s.r and from >= s.hole;
        }
    };
    var prng: std.Random.DefaultPrng = .init(2027_01_01);
    const r = prng.random();
    for (0..60) |_| {
        const dot: Truth = .{ .x = 18 + r.float(f32) * 3, .y = 18 + r.float(f32) * 3, .r = 4 + r.float(f32) * 12, .hole = 0 };
        c.clear(c.whole(), .black);
        c.circle(dot.x, dot.y, dot.r, .white);
        const most, const mean = offFrom(&c, dot, Truth.inside);
        errdefer std.debug.print("{any}: {d} at most, {d} on average\n", .{ dot, most, mean });
        // On whole pixels it was up to 190 off.
        try testing.expect(most <= 8 and mean <= 2);
    }
    // Watchtower's mark on a graph.
    const ring: Truth = .{ .x = 20.5, .y = 20.4, .r = 5, .hole = 3.2 };
    c.clear(c.whole(), .black);
    c.circle(ring.x, ring.y, ring.r, .white);
    c.circle(ring.x, ring.y, ring.hole, .black);
    const most, _ = offFrom(&c, ring, Truth.inside);
    try testing.expect(most <= 12);
}

test "a box between pixels, small or big, paints what painting each pixel alone paints" {
    var prng: std.Random.DefaultPrng = .init(2027_01_01_2);
    const r = prng.random();
    const w = 220;
    const h = 170;
    const a = try testing.allocator.alloc(u32, w * h);
    defer testing.allocator.free(a);
    const b = try testing.allocator.alloc(u32, w * h);
    defer testing.allocator.free(b);
    for (0..400) |_| {
        const scale: Scale = .{ .per120 = ([_]u32{ 120, 150, 180, 240 })[r.uintLessThan(usize, 4)] };
        const side = 1 + r.float(f32) * 80;
        const long = if (r.boolean()) side else side * (1 + r.float(f32) * 0.6);
        const rect: Rect = .{ .x = r.float(f32) * 6 - 2, .y = r.float(f32) * 6 - 2, .w = long, .h = side };
        const style: BoxStyle = .{
            .radius = if (r.uintLessThan(u8, 4) == 0) side * r.float(f32) / 2 else side / 2,
            .exponent = ([_]f32{ circle_exponent, 1.3, 3.3, 4, g2_exponent, 20 })[r.uintLessThan(usize, 6)],
            .fill = Color.hex(0x3060ff).withAlpha(if (r.boolean()) 1 else 0.7),
            .border = .{ .width = if (r.boolean()) 0 else r.float(f32) * 3, .color = .white },
        };
        for (a, b) |*x, *y| {
            x.* = r.int(u32) | 0xff000000;
            y.* = x.*;
        }
        var ca: Canvas = .init(a, w, h, .argb8888, scale);
        var cb: Canvas = .init(b, w, h, .argb8888, scale);
        const shape: Shape = .between(rect, scale, style.radius, style.exponent);
        const bw = @min(scale.line(style.border.width), @min(shape.hw, shape.hh));
        const fill = style.fill.premultiplied();
        const edge = if (bw > 0) inksOf(style.border, fill, 0, 1).at(0) else Premul.zero;
        for (0..h) |y| for (0..w) |x| {
            const at = shape.near(@as(f32, @floatFromInt(x)) + 0.5, @as(f32, @floatFromInt(y)) + 0.5, bw);
            const cover = at.cover(0);
            if (cover > 0) blendPart(&ca, x, y, colorPlain(fill, edge, bw, at, cover), color_mod.byte(cover));
        };
        cb.boxBetween(rect, style, null);
        try testing.expectEqualSlices(u32, a, b);
    }
}

test "lines, dots and rings cover the area they really cover" {
    var px: [40 * 40]u32 = undefined;
    var c: Canvas = .init(&px, 40, 40, .xrgb8888, .one);
    c.tone = .plain;
    const Line = struct {
        a: [2]f32,
        b: [2]f32,
        half: f32,
        fn inside(l: @This(), x: f32, y: f32) bool {
            const dx = l.b[0] - l.a[0];
            const dy = l.b[1] - l.a[1];
            const len2 = dx * dx + dy * dy;
            const t = if (len2 > 0) std.math.clamp(((x - l.a[0]) * dx + (y - l.a[1]) * dy) / len2, 0, 1) else 0;
            return std.math.hypot(l.a[0] + dx * t - x, l.a[1] + dy * t - y) < l.half;
        }
    };
    const Ring = struct {
        r: f32,
        half: f32,
        fn inside(o: @This(), x: f32, y: f32) bool {
            return @abs(std.math.hypot(x - 20.3, y - 19.8) - o.r) < o.half;
        }
    };
    const all: Rect = .{ .x = 0, .y = 0, .w = 40, .h = 40 };
    var rng: std.Random.DefaultPrng = .init(2026_12_24);
    const r = rng.random();
    for ([_]f32{ 1, 1.5, 2, 3, 5 }) |width| {
        // How far its round ends may be off: they are hard to tell when smaller than a pixel.
        const ends_off: f32 = if (width < 1.5) 45 else if (width < 2) 20 else 13;
        for (0..40) |_| {
            const turn = r.float(f32) * std.math.tau;
            const far = 4 + r.float(f32) * 12;
            const a: [2]f32 = .{ 20 + r.float(f32), 20 + r.float(f32) };
            const line: Line = .{ .a = a, .b = .{ a[0] + far * @cos(turn), a[1] + far * @sin(turn) }, .half = width / 2 };
            c.clear(c.whole(), .black);
            c.stroke(all, .{ 40, 40 }, &.{ line.a, line.b }, &.{2}, false, width, .white);
            const most, const mean = offFrom(&c, line, Line.inside);
            errdefer std.debug.print("a line of {d}: {d} at most, {d} on average\n", .{ width, most, mean });
            try testing.expect(most <= ends_off and mean <= @as(f32, if (width < 1.5) 7 else 3.5));
        }
        const dot: Line = .{ .a = .{ 20.3, 19.6 }, .b = .{ 20.3, 19.6 }, .half = width / 2 };
        c.clear(c.whole(), .black);
        c.stroke(all, .{ 40, 40 }, &.{dot.a}, &.{1}, false, width, .white);
        const most, const mean = offFrom(&c, dot, Line.inside);
        errdefer std.debug.print("a dot of {d}: {d} at most, {d} on average\n", .{ width, most, mean });
        try testing.expect(most <= ends_off and mean <= @as(f32, if (width < 1.5) 16 else 3));
        // A ring of many short lines, whose outer edge runs round the ends of them all.
        for ([_]f32{ 5, 9, 16 }) |radius| for ([_]usize{ 24, 48, 96, 200 }) |n| {
            var points: [200][2]f32 = undefined;
            for (points[0..n], 0..) |*p, i| {
                const at = @as(f32, @floatFromInt(i)) / @as(f32, @floatFromInt(n)) * std.math.tau;
                p.* = .{ 20.3 + radius * @cos(at), 19.8 + radius * @sin(at) };
            }
            c.clear(c.whole(), .black);
            c.stroke(all, .{ 40, 40 }, points[0..n], &.{@intCast(n)}, true, width, .white);
            const ring_most, const ring_mean = offFrom(&c, Ring{ .r = radius, .half = width / 2 }, Ring.inside);
            // How far a line between two points is inside the ring.
            const flat = radius * (1 - @cos(std.math.pi / @as(f32, @floatFromInt(n)))) * 255;
            errdefer std.debug.print("a ring of {d}, {d} thick, of {d} lines: {d} at most, {d} on average, {d} for the lines\n", .{ radius, width, n, ring_most, ring_mean, flat });
            try testing.expect(ring_most <= 12 + flat and ring_mean <= 2 + flat);
        };
    }
}

test "a 1 px border is one solid device pixel at 1.25×" {
    var px: [30 * 30]u32 = undefined;
    var c = testCanvas(&px, 30, 30, .xrgb8888, .{ .per120 = 150 });
    c.box(.{ .x = 2.3, .y = 2.3, .w = 16, .h = 16 }, .{ .fill = .black, .border = .{ .width = 1, .color = .white } });
    // x0 = round(2.875) = 3: column 3 is the border, column 4 is fill.
    try testing.expectEqual(@as(u32, 0xffffffff), px[12 * 30 + 3]);
    try testing.expectEqual(@as(u32, 0xff000000), px[12 * 30 + 4]);
    try testing.expectEqual(@as(u32, 0xff000000), px[12 * 30 + 2]);
}

test "where a rounded box's fill meets its border, nothing of the background shows through" {
    var px: [40 * 40]u32 = undefined;
    var c: Canvas = .init(&px, 40, 40, .xrgb8888, .one);
    c.clear(c.whole(), .hex(0x0000ff));
    const rect: Rect = .{ .x = 2, .y = 2, .w = 36, .h = 36 };
    const bw = 3;
    c.box(rect, .{ .radius = 14, .fill = .hex(0xff0000), .border = .{ .width = bw, .color = .hex(0x00ff00) } });
    // The fill and the border cover parts of these pixels that don't overlap; together the whole
    // pixel. Two blends one after the other let 25% of the blue through at an even split (zui
    // review 2026-12-09); one blend of the sum lets none.
    const shape = c.shapeOf(rect, 14, g2_exponent);
    var seam: usize = 0;
    for (0..40) |y| for (0..40) |x| {
        const at = shape.near(@as(f32, @floatFromInt(x)) + 0.5, @as(f32, @floatFromInt(y)) + 0.5, bw);
        const inner = at.cover(bw);
        if (at.cover(0) < 1 or inner <= 0.05 or inner >= 0.95) continue;
        seam += 1;
        try testing.expect(px[y * 40 + x] & 0xff <= 1);
    };
    try testing.expect(seam > 4);
}

test "blending is premultiplied source-over in both formats" {
    // ryos's test: half white over opaque black, then half red over nothing.
    try testing.expectEqual(@as(u32, 0xff808080), over(.argb8888, 0xff000000, Color.white.withAlpha(0.5).premultiplied()));
    try testing.expectEqual(@as(u32, 0x80800000), over(.argb8888, 0, Color.hex(0xff0000).withAlpha(0.5).premultiplied()));
    // XRGB keeps its alpha byte at 0xff.
    try testing.expectEqual(@as(u32, 0xff800000), over(.xrgb8888, 0, Color.hex(0xff0000).withAlpha(0.5).premultiplied()));
}

test "solid fills stay inside unaligned clips, including short lines and row padding" {
    const width = 7 * lanes;
    const stride = width + 3;
    var pixels: [stride * 4]u32 = undefined;
    var want: [pixels.len]u32 = undefined;
    const bg = Color.hexAlpha(0x3478bc, 0.5);
    const ink = Color.hex(0xaccafe);
    for ([_]Format{ .argb8888, .xrgb8888 }) |format| {
        var c = Canvas.init(&pixels, width, 4, format, .one);
        c.stride = stride;
        const cleared: u32 = if (format == .xrgb8888) 0xff3478bc else bg.pixel();
        for (0..lanes) |start| for (0..6 * lanes + 1) |len| {
            @memset(&want, 0x12345678);
            pixels = want;
            c.clip = .sized(@intCast(start), 1, @intCast(len), 2);
            c.clear(c.whole(), bg);
            for (1..3) |y| @memset(want[y * stride + start ..][0..len], cleared);
            try testing.expectEqualSlices(u32, &want, &pixels);
            c.fillRect(c.whole(), ink);
            for (1..3) |y| @memset(want[y * stride + start ..][0..len], ink.premultiplied().pixel());
            try testing.expectEqualSlices(u32, &want, &pixels);
        };
    }
}

test "the vector blends give what over gives, pixel for pixel" {
    // Lines of two vector steps and a tail, so the scalar tail is checked too.
    const n = 2 * lanes + 3;
    for ([_]Format{ .argb8888, .xrgb8888 }) |format| {
        // One colour on a span: every alpha with every channel value up to it, over destination
        // bytes that differ in every pixel and channel.
        for (0..256) |a| for (0..a + 1) |ch| {
            const src: Premul = .{ .r = @intCast(ch), .g = @intCast(ch / 2), .b = @intCast(a - ch), .a = @intCast(a) };
            var want: [n]u32 = undefined;
            var got: [n]u32 = undefined;
            for (&want, &got, 0..) |*w, *g, k| {
                w.* = @truncate((a * 131 + ch * 7 + k * 2654435761) | 0);
                g.* = w.*;
            }
            for (&want) |*w| w.* = over(format, w.*, src);
            overSpan(format, &got, src);
            try testing.expectEqualSlices(u32, &want, &got);
        };
        // A row of pixels: each lane its own alpha, so each must take its own pixel's alpha.
        // Channels above alpha (not validly premultiplied) are in here too: both saturate.
        var seed: u32 = 1;
        for (0..4096) |round| {
            var src: [n]u32 = undefined;
            var want: [n]u32 = undefined;
            var got: [n]u32 = undefined;
            for (&src, &want, &got) |*s, *w, *g| {
                seed = seed *% 1664525 +% 1013904223;
                s.* = seed;
                seed = seed *% 1664525 +% 1013904223;
                w.* = seed;
                g.* = seed;
            }
            // Some opaque and some clear pixels among them.
            src[1] |= 0xff000000;
            src[lanes] &= 0x00ffffff;
            // And a whole step of one kind, which is copied or left out: solid, clear, and clear but for the last pixel.
            switch (round % 4) {
                0 => for (src[0..lanes]) |*s| {
                    s.* |= 0xff000000;
                },
                1 => @memset(src[0..lanes], 0),
                2 => @memset(src[0 .. lanes - 1], 0),
                else => {},
            }
            for (&want, src) |*w, s| w.* = over(format, w.*, .fromPixel(s));
            overRow(format, &got, &src);
            try testing.expectEqualSlices(u32, &want, &got);
        }
        // A glyph's row: one colour times each coverage byte. Every coverage in every lane, with
        // runs of 0 (whole vector steps skipped, and lone lanes kept exactly, alpha byte and all).
        for (0..256) |a| for ([_]u8{ 0, 1, 77, 128, 254, 255 }) |cov_a| {
            const color: Premul = .{ .r = @intCast(a / 3), .g = @intCast(a), .b = @intCast(a / 2), .a = @intCast(a) };
            var cov: [n]u8 = undefined;
            var want: [n]u32 = undefined;
            var got: [n]u32 = undefined;
            for (&cov, &want, &got, 0..) |*v, *w, *g, k| {
                v.* = if (k % 5 == 0) 0 else if (k < lanes) cov_a else @truncate(a + k * 29);
                // Alpha bytes that aren't 0xff, so an XRGB pixel the glyph misses must stay so.
                w.* = @truncate((a * 2654435761) ^ (k * 0x9e3779b9));
                g.* = w.*;
            }
            for (&want, cov) |*w, v| {
                if (v != 0) w.* = over(format, w.*, if (v == 255) color else color.scale(v));
            }
            maskRow(format, &got, &cov, color);
            try testing.expectEqualSlices(u32, &want, &got);
        };
        for (0..256) |a| {
            var src: [n]u32 = undefined;
            var want: [n]u32 = undefined;
            var got: [n]u32 = undefined;
            for (&src, &want, &got, 0..) |*s, *w, *g, k| {
                const al: u32 = @intCast((a + 37 * k) % 256);
                s.* = al << 24 | (al * @as(u32, @intCast(k)) / n) << 16 | (al / 2) << 8 | al;
                w.* = @truncate(a *% 0x01010101 +% k *% 0x00102030);
                g.* = w.*;
            }
            for (&want, src) |*w, s| w.* = over(format, w.*, .fromPixel(s));
            overRow(format, &got, &src);
            try testing.expectEqualSlices(u32, &want, &got);
        }
    }
}

test "every ARGB pixel stays premultiplied after layered drawing" {
    var px: [40 * 30]u32 = undefined;
    var c = testCanvas(&px, 40, 30, .argb8888, .{ .per120 = 180 });
    c.shadow(.{ .x = 4, .y = 4, .w = 16, .h = 10 }, 4, g2_exponent, .{ .dy = 2, .blur = 6, .color = Color.black.withAlpha(0.5) });
    c.box(.{ .x = 4, .y = 4, .w = 16, .h = 10 }, .{ .radius = 4, .fill = Color.hex(0x203040).withAlpha(0.6), .border = .{ .width = 1, .color = Color.white.withAlpha(0.1) } });
    var g: Gradient = .{ .rect = .{ .x = 4, .y = 4, .w = 16, .h = 10 }, .radius = 4, .angle = 160, .stop_count = 3 };
    g.stops[0] = .{ .at = 0, .color = Color.white.withAlpha(0.06) };
    g.stops[1] = .{ .at = 0.4, .color = Color.white.withAlpha(0.015) };
    g.stops[2] = .{ .at = 0.65, .color = Color.white.withAlpha(0) };
    c.gradient(g);
    for (px) |v| {
        const p = Premul.fromPixel(v);
        try testing.expect(p.r <= p.a and p.g <= p.a and p.b <= p.a);
    }
}

test "a shadow is darkest near the box, fades out, and leaves the box alone" {
    var px: [60 * 60]u32 = undefined;
    var c = testCanvas(&px, 60, 60, .argb8888, .one);
    const rect: Rect = .{ .x = 15, .y = 15, .w = 30, .h = 30 };
    c.shadow(rect, 6, g2_exponent, .{ .blur = 12, .color = .black });
    const alpha = struct {
        fn at(p: []const u32, x: usize, y: usize) u32 {
            return p[y * 60 + x] >> 24;
        }
    }.at;
    try testing.expectEqual(@as(u32, 0), alpha(&px, 30, 30)); // under the box: left out
    try testing.expect(alpha(&px, 13, 30) > alpha(&px, 8, 30));
    try testing.expect(alpha(&px, 8, 30) > alpha(&px, 4, 30));
    // Half the box's edge strength right at its edge, as a Gaussian of a straight edge gives.
    try testing.expectApproxEqAbs(@as(f32, 127), @as(f32, @floatFromInt(alpha(&px, 14, 30))), 20);
    try testing.expectEqual(@as(u32, 0), alpha(&px, 0, 0));
}

/// Takes a shadow's pixels as `Soft.paint` gives them.
const Steps = struct {
    px: []u8,
    w: usize,

    fn of(px: []u8, w: usize, soft: Soft, owner: Shape, area: DeviceRect) void {
        var room: shadow_mod.Room = undefined;
        @memset(px, 0);
        soft.paint(&owner, area, &room, Steps{ .px = px, .w = w });
    }
    pub fn even(s: Steps, rows: [2]usize, x0: usize, x1: usize, v: u8) void {
        for (rows[0]..rows[1]) |y| @memset(s.px[y * s.w ..][x0..x1], v);
    }
    pub fn row(s: Steps, rows: [2]usize, x0: usize, v: []const u8) void {
        for (rows[0]..rows[1]) |y| @memcpy(s.px[y * s.w ..][x0..][0..v.len], v);
    }
};

/// A box far away, for a shadow seen all by itself.
const nowhere: Shape = .{ .cx = -1000, .cy = -1000, .hw = 1, .hh = 1, .r = 0, .e = 2 };

test "the blurred box sums to its area" {
    // A Gaussian keeps the total: that of the shadow of a 10 × 10 box with sigma 3.
    const shape: Shape = .{ .cx = 20.3, .cy = 19.8, .hw = 5, .hh = 5, .r = 3, .e = g2_exponent };
    var px: [40 * 40]u8 = undefined;
    Steps.of(&px, 40, .{ .shape = shape, .sigma = 3 }, nowhere, .whole(40, 40));
    var total: f32 = 0;
    for (px) |v| total += @as(f32, @floatFromInt(v)) / 255;
    var area: f32 = 0;
    var y: f32 = -5;
    while (y < 5) : (y += 0.01) area += 2 * halfWidthAt(&shape, y + 0.005) * 0.01;
    try testing.expectApproxEqRel(area, total, 0.02);
}

/// A round box blurred exactly, or near enough: 240 strips of it, each with the error function in f64.
const Exact = struct {
    s: Shape,
    sigma: f64,
    from: [n + 1]f64,
    half: [n]f64,

    const n = 240;

    fn of(s: Shape, sigma: f64) Exact {
        var x: Exact = .{ .s = s, .sigma = sigma, .from = undefined, .half = undefined };
        for (&x.from, 0..) |*v, i| v.* = s.r * std.math.pow(f64, @as(f64, @floatFromInt(i)) / n, 2);
        for (&x.half, x.from[0..n], x.from[1..]) |*half, a, b| {
            const v = if (s.r > 0) 1 - (a + b) / 2 / s.r else 0;
            half.* = s.hw - s.r + s.r * std.math.pow(f64, 1 - std.math.pow(f64, v, s.e), 1 / @as(f64, s.e));
        }
        return x;
    }
    fn erf64(x: f64) f64 {
        var p: f64 = 0.0000430638;
        for ([_]f64{ 0.0002765672, 0.0001520143, 0.0092705272, 0.0422820123, 0.0705230784, 1 }) |k| p = p * @abs(x) + k;
        return std.math.copysign(1 - std.math.pow(f64, p, -16), x);
    }
    fn within(x: *const Exact, at: f64, a: f64, b: f64) f64 {
        const k = std.math.sqrt1_2 / x.sigma;
        return 0.5 * (erf64((at - a) * k) - erf64((at - b) * k));
    }
    fn value(x: *const Exact, px: f64, py: f64) f64 {
        const at = px - x.s.cx;
        const down = py - x.s.cy;
        const middle = x.s.hh - x.s.r;
        var out = x.within(at, -x.s.hw, x.s.hw) * x.within(down, -middle, middle);
        if (x.s.r > 0) for (x.half, x.from[0..n], x.from[1..]) |half, a, b| {
            const share = x.within(down, a - x.s.hh, b - x.s.hh) + x.within(down, x.s.hh - b, x.s.hh - a);
            if (share > 1e-6) out += share * x.within(at, -half, half);
        };
        return out;
    }
};

test "a soft shadow is the exact blur to 2.5 steps of 255, whatever the box, its corners and its place" {
    const w = 120;
    var px: [w * w]u8 = undefined;
    for ([_][5]f32{
        // Half width, half height, radius, exponent, sigma.
        .{ 30, 20, 12, 5, 5 }, .{ 30, 20, 12, 2, 5 },   .{ 30, 34, 18, 3.3, 11 }, .{ 30, 9, 9, 5, 11 },  .{ 30, 30, 30, 2, 5 },
        .{ 30, 30, 30, 2, 2 }, .{ 30, 30, 12, 5, 1.1 }, .{ 30, 30, 12, 2, 2 },    .{ 4, 4, 4, 2, 15 },   .{ 30, 20, 0, 5, 6 },
        .{ 34, 30, 2, 4, 3 },  .{ 30, 30, 20, 1, 4 },   .{ 30, 30, 20, 20, 4 },   .{ 30, 3, 3, 2, 0.6 }, .{ 40, 40, 40, 2, 0.6 },
    }) |t| for ([_][2]f32{ .{ 0, 0 }, .{ 0.37, 0.61 }, .{ 0.5, 0.25 } }) |off| {
        const shape: Shape = .{ .cx = 60 + off[0], .cy = 60 + off[1], .hw = t[0], .hh = t[1], .r = t[2], .e = t[3] };
        Steps.of(&px, w, .{ .shape = shape, .sigma = t[4] }, nowhere, .whole(w, w));
        const exact: Exact = .of(shape, t[4]);
        // Every third pixel, or it takes long.
        for (0..w / 3) |j| for (0..w / 3) |i| {
            const x = i * 3 + j % 3;
            const y = j * 3 + 1;
            const want = 255 * exact.value(@as(f64, @floatFromInt(x)) + 0.5, @as(f64, @floatFromInt(y)) + 0.5);
            const got: f64 = @floatFromInt(px[y * w + x]);
            if (@abs(want - got) > 2.5) {
                std.debug.print("{any} at {d}, {d}: {d} instead of {d:.2}\n", .{ t, x, y, got, want });
                return error.TestUnexpectedResult;
            }
        };
    };
}

test "a shadow is the same to the bit painted in parts, whole pixels further on, and with a longer middle" {
    var prng: std.Random.DefaultPrng = .init(0x50f7);
    const r = prng.random();
    const w = 200;
    var all: [w * w]u8 = undefined;
    var some: [w * w]u8 = undefined;
    for (0..300) |i| {
        const hw = 4 + @round(r.float(f32) * 40 * 256) / 256;
        const hh = 4 + @round(r.float(f32) * 40 * 256) / 256;
        const radius = ([_]f32{ 0, 1, 9, 24, 100 })[i % 5];
        const owner: Shape = .{ .cx = 70 + @round(r.float(f32) * 256) / 256, .cy = 70 + @round(r.float(f32) * 256) / 256, .hw = hw, .hh = hh, .r = @min(radius, @min(hw, hh)), .e = ([_]f32{ 2, 5, 3.3 })[i % 3] };
        const sh: Shadow = .{ .dx = if (i % 4 == 0) 30 else 0, .dy = 3, .blur = ([_]f32{ 0, 1, 3, 10, 22, 40, 64 })[i % 7], .spread = ([_]f32{ 0, 3, -3 })[i / 7 % 3], .color = .black };
        const soft: Soft = .of(.of(sh, .one), owner, @intCast(i % 4));
        if (soft.shape.hw <= 0 or soft.shape.hh <= 0) continue;
        Steps.of(&all, w, soft, owner, .whole(w, w));
        // A part of it.
        const part: DeviceRect = .sized(r.intRangeLessThan(i32, 0, 90), r.intRangeLessThan(i32, 0, 90), r.intRangeLessThan(i32, 1, 100), r.intRangeLessThan(i32, 1, 100));
        Steps.of(&some, w, soft, owner, part);
        for (@intCast(part.y0)..@intCast(part.y1)) |y| for (@intCast(part.x0)..@intCast(part.x1)) |x| try testing.expectEqual(all[y * w + x], some[y * w + x]);
        // 17 pixels right and 9 down.
        var moved = .{ owner, soft };
        inline for (.{ &moved[0], &moved[1].shape }) |one| {
            one.cx += 17;
            one.cy += 9;
        }
        Steps.of(&some, w, moved[1], moved[0], .whole(w, w));
        for (0..w - 9) |y| try testing.expectEqualSlices(u8, all[y * w ..][0 .. w - 17], some[(y + 9) * w + 17 ..][0 .. w - 17]);
        // 20 pixels wider: both sides are as they were, where there is a middle.
        const reach = @max(owner.r, soft.shape.r) + 3.3 * soft.sigma + 4;
        if (owner.hw < reach or soft.shape.hw < reach or @abs(soft.shape.cx - owner.cx) > 1) continue;
        moved = .{ owner, soft };
        inline for (.{ &moved[0], &moved[1].shape }) |one| {
            one.cx += 10;
            one.hw += 10;
        }
        Steps.of(&some, w, moved[1], moved[0], .whole(w, w));
        for (0..w) |y| {
            try testing.expectEqualSlices(u8, all[y * w ..][0..70], some[y * w ..][0..70]);
            try testing.expectEqualSlices(u8, all[y * w + 72 ..][0..100], some[y * w + 92 ..][0..100]);
        }
    }
}

test "erf is close to the real one, the same many at a time, and 1 from 4 on" {
    const known = [_][2]f32{ .{ 0.1, 0.1124629160 }, .{ 0.5, 0.5204998778 }, .{ 1, 0.8427007929 }, .{ 1.5, 0.9661051465 }, .{ 2, 0.9953222650 }, .{ 3, 0.9999779095 } };
    for (known) |k| {
        try testing.expectApproxEqAbs(k[1], erf(f32, k[0]), 2e-6);
        try testing.expectApproxEqAbs(-k[1], erf(f32, -k[0]), 2e-6);
    }
    // Against its own slope, 2/sqrt(pi) exp(-x²), summed in f64.
    var sum: f64 = 0;
    var before: f32 = 0;
    const step = 1.0 / 4096.0;
    for (0..4 * 4096) |i| {
        const middle = (@as(f64, @floatFromInt(i)) + 0.5) * step;
        sum += std.math.two_sqrtpi * @exp(-middle * middle) * step;
        const x: f32 = @floatCast(middle + step / 2.0);
        const v = erf(f32, x);
        try testing.expectApproxEqAbs(sum, v, 2e-6);
        try testing.expect(v >= before - 2e-6);
        before = v;
        try testing.expectEqual(@as([lanes]f32, @splat(-v)), @as([lanes]f32, erf(Floats, @splat(-x))));
    }
    try testing.expectEqual(0, erf(f32, 0));
    for ([_]f32{ 4, 4.1, 77, 1e30, std.math.inf(f32) }) |x| {
        try testing.expectEqual(1, erf(f32, x));
        try testing.expectEqual(-1, erf(f32, -x));
    }
}

test "a row's pixels lie from the edge as each does alone, at any exponent and far away too" {
    // 2, 4 and 5 are multiplied out; a window's 2^1.25, RyOS's 3.3 and the others go through `power`.
    for ([_]f32{ 2, 2.378, 2.6, 3.3, 4, 5, 20 }) |exponent| {
        for ([_]f32{ 0, 3.25, 10, 24 }) |radius| {
            const shape: Shape = .init(.{ .x0 = 5, .y0 = 7, .x1 = 66, .y1 = 58 }, radius, exponent);
            for ([_]f32{ 0, 1.5, 6 }) |inset| {
                // From a shadow's reach outside the box to its middle.
                var y: f32 = -40.5;
                while (y < 34) : (y += 1) {
                    var x: i32 = -48;
                    while (x < 120) : (x += lanes) {
                        const columns = @as(@Vector(lanes, i32), @splat(x)) + std.simd.iota(i32, lanes);
                        const px = @as(Floats, @floatFromInt(columns)) + every(Floats, 0.5);
                        const row = nearRow(&shape, px, y, inset);
                        const covers: [lanes]f32 = row.cover(inset);
                        for (@as([lanes]f32, px), @as([lanes]f32, row.d), covers) |one, d, cover| {
                            const alone = shape.near(one, y, inset);
                            try testing.expectApproxEqAbs(alone.d, d, 1e-4);
                            try testing.expectApproxEqAbs(alone.cover(inset), cover, 1e-4);
                        }
                    }
                }
            }
        }
    }
}

test "boxes off the canvas draw nothing and don't trip" {
    var px: [8 * 8]u32 = undefined;
    var c = testCanvas(&px, 8, 8, .argb8888, .one);
    c.box(.{ .x = 2, .y = 20, .w = 4, .h = 4 }, .{ .radius = 1, .fill = .white });
    c.circle(-30, 2, 2, .white);
    c.box(.{ .x = 12, .y = 12, .w = 4, .h = 4 }, .{ .radius = 1, .fill = .white, .border = .{ .width = 1, .color = .white } });
    c.box(.{ .x = -1e30, .y = 0, .w = 1e30, .h = 4 }, .{ .fill = .white });
    c.box(.{ .x = 0, .y = 0, .w = std.math.nan(f32), .h = 4 }, .{ .fill = .white });
    c.shadow(.{ .x = 100, .y = 100, .w = 4, .h = 4 }, 2, 5, .{ .blur = 4, .color = .black });
    for (px) |v| try testing.expectEqual(@as(u32, 0), v);
}

test "a path fills its triangle and a clipped redraw matches a full one" {
    var full: [24 * 24]u32 = undefined;
    var part: [24 * 24]u32 = undefined;
    const tri = [_][2]f32{ .{ 2, 2 }, .{ 22, 6 }, .{ 6, 22 } };
    const ends = [_]u32{3};
    var a = testCanvas(&full, 24, 24, .argb8888, .one);
    a.path(.{ .x = 0, .y = 0, .w = 24, .h = 24 }, .{ 24, 24 }, &tri, &ends, .white);
    try testing.expectEqual(@as(u32, 0xffffffff), full[8 * 24 + 8]);
    try testing.expectEqual(@as(u32, 0), full[20 * 24 + 20]);
    var b = testCanvas(&part, 24, 24, .argb8888, .one);
    b.path(.{ .x = 0, .y = 0, .w = 24, .h = 24 }, .{ 24, 24 }, &tri, &ends, .white);
    b.clip = .{ .x0 = 7, .y0 = 3, .x1 = 15, .y1 = 18 };
    b.clear(b.clip, .transparent);
    b.path(.{ .x = 0, .y = 0, .w = 24, .h = 24 }, .{ 24, 24 }, &tri, &ends, .white);
    try testing.expectEqualSlices(u32, &full, &part);
}

test "a stroke is solid on its line and empty away from it" {
    var px: [20 * 20]u32 = undefined;
    var c = testCanvas(&px, 20, 20, .xrgb8888, .one);
    const pts = [_][2]f32{ .{ 2, 10 }, .{ 18, 10 } };
    const ends = [_]u32{2};
    c.stroke(.{ .x = 0, .y = 0, .w = 20, .h = 20 }, .{ 20, 20 }, &pts, &ends, false, 2, .white);
    try testing.expectEqual(@as(u32, 0xffffffff), px[10 * 20 + 10]);
    try testing.expectEqual(@as(u32, 0xff000000), px[5 * 20 + 10]);
}

test "lines that cross or meet cover what they cover together" {
    var px: [16 * 16]u32 = undefined;
    const Lines = struct { points: []const [2]f32, ends: []const u32, at: [2]usize, want: f32 };
    for ([_]Lines{
        // Two lines a pixel wide, each half on the four pixels of the middle: three quarters together.
        .{ .points = &.{ .{ 3, 8 }, .{ 13, 8 }, .{ 8, 3 }, .{ 8, 13 } }, .ends = &.{ 2, 4 }, .at = .{ 7, 7 }, .want = 0.75 },
        // A corner, from the inside.
        .{ .points = &.{ .{ 8, 3 }, .{ 8, 8 }, .{ 13, 8 } }, .ends = &.{3}, .at = .{ 8, 7 }, .want = 0.75 },
        // The same line twice is one line.
        .{ .points = &.{ .{ 3, 8 }, .{ 13, 8 }, .{ 12, 8 }, .{ 4, 8 } }, .ends = &.{ 2, 4 }, .at = .{ 7, 7 }, .want = 0.5 },
        .{ .points = &.{ .{ 3, 8 }, .{ 13, 8 }, .{ 3, 8 } }, .ends = &.{3}, .at = .{ 7, 8 }, .want = 0.5 },
        // Two side by side, with nothing between them.
        .{ .points = &.{ .{ 3, 7.5 }, .{ 13, 7.5 }, .{ 3, 8.5 }, .{ 13, 8.5 } }, .ends = &.{ 2, 4 }, .at = .{ 7, 7 }, .want = 1 },
        // Half a pixel to either side of the middle of one: it is full between them.
        .{ .points = &.{ .{ 3, 7 }, .{ 13, 7 }, .{ 3, 8 }, .{ 13, 8 } }, .ends = &.{ 2, 4 }, .at = .{ 7, 7 }, .want = 1 },
    }) |case| {
        var c = testCanvas(&px, 16, 16, .xrgb8888, .one);
        c.tone = .plain;
        c.stroke(.{ .x = 0, .y = 0, .w = 16, .h = 16 }, .{ 16, 16 }, case.points, case.ends, false, 1, .white);
        try testing.expectApproxEqAbs(case.want * 255, @as(f32, @floatFromInt(px[case.at[1] * 16 + case.at[0]] & 0xff)), 1);
    }
}

test "contours that lie over each other are filled once" {
    var px: [16 * 16]u32 = undefined;
    var c = testCanvas(&px, 16, 16, .xrgb8888, .one);
    c.tone = .plain;
    c.path(.{ .x = 0, .y = 0, .w = 16, .h = 16 }, .{ 16, 16 }, &.{
        .{ 3, 7.5 }, .{ 13, 7.5 }, .{ 13, 8.5 }, .{ 3, 8.5 },
        .{ 7.5, 3 }, .{ 8.5, 3 },  .{ 8.5, 13 }, .{ 7.5, 13 },
    }, &.{ 4, 8 }, .white);
    for ([_]usize{ 7 * 16 + 7, 7 * 16 + 8, 8 * 16 + 7, 8 * 16 + 8 }) |i| try testing.expectApproxEqAbs(191, @as(f32, @floatFromInt(px[i] & 0xff)), 1);
}

test "a stroke with points that are no numbers stays in the canvas, however far left its shape begins" {
    // Past 2^24 an f32 rounded the canvas's own columns, and the first came out left of the canvas.
    var a: [40 * 6]u32 = undefined;
    var b: [40 * 6]u32 = undefined;
    const nan = std.math.nan(f32);
    // At the far end: with a point near the canvas it is drawn another way (`farOff`).
    const pts = [_][2]f32{ .{ nan, 2 }, .{ nan, 3 }, .{ 0, nan } };
    const ends = [_]u32{3};
    for (0..64) |i| {
        const far = @as(f32, 1 << 24) * @as(f32, @floatFromInt(1 + i % 5)) + @as(f32, @floatFromInt(i * 2));
        const rect: Rect = .{ .x = -far, .y = 0, .w = 2 * far, .h = 6 };
        var ca = testCanvas(&a, 40, 6, .xrgb8888, .one);
        var cb = testCanvas(&b, 40, 6, .xrgb8888, .one);
        ca.clip = .{ .x0 = @intCast(i % 3), .y0 = 0, .x1 = @intCast(35 + i % 6), .y1 = 6 };
        cb.clip = ca.clip;
        ca.stroke(rect, .{ 40, 6 }, &pts, &ends, i % 2 == 0, 3, .white);
        plainStroke(&cb, rect, .{ 40, 6 }, &pts, &ends, i % 2 == 0, 3, .white);
        try testing.expectEqualSlices(u32, &b, &a);
    }
}

fn plainStroke(c: *Canvas, rect: Rect, view: [2]f32, points: []const [2]f32, ends: []const u32, closed: bool, width: f32, color: Color) void {
    if (!(view[0] > 0 and view[1] > 0) or !(width > 0)) return;
    const half = width * c.scale.factor() / 2;
    const full = rect.cover(c.scale, geom.toInt(@ceil(half)) + 1);
    const ink: Ink = .init(color.premultiplied(), c.tone);
    const m = mapping(c.scale, rect, view, full);
    const area = c.bounds(full);
    if (color.premultiplied().a == 0 or area.isEmpty()) return;
    for (@intCast(area.y0)..@intCast(area.y1)) |y| for (@intCast(area.x0)..@intCast(area.x1)) |x| {
        const px = @as(f32, @floatFromInt(@as(i32, @intCast(x)) - full.x0)) + 0.5;
        const py = @as(f32, @floatFromInt(@as(i32, @intCast(y)) - full.y0)) + 0.5;
        var nearest: Meeting(f32) = .{};
        var walk: StrokeWalk = .{ .m = m, .points = points, .ends = ends, .closed = closed, .half = half };
        while (walk.next()) |segment| nearest.take(&segment, px, py);
        inkRow(c.format, c.pixels[y * c.stride + x ..][0..1], &.{color_mod.byte(nearest.cover(half))}, &ink);
    };
}

test "a stroke gives the plain stroke's pixels: random icons, scales, clips and NaN points" {
    var rng: std.Random.DefaultPrng = .init(41);
    const r = rng.random();
    const w = 97;
    const h = 83;
    var a: [w * h]u32 = undefined;
    var b: [w * h]u32 = undefined;
    var pts: [300][2]f32 = undefined;
    var ends: [6]u32 = undefined;
    for (0..3000) |round| {
        // A few with more segments than fit beside each other.
        const n_pts = if (round % 200 == 0) 300 else 1 + r.uintLessThan(usize, if (round % 10 == 0) 80 else 16);
        for (pts[0..n_pts]) |*pt| pt.* = .{ r.float(f32) * 30 - 3, r.float(f32) * 30 - 3 };
        if (round % 97 == 0) pts[r.uintLessThan(usize, n_pts)][r.uintLessThan(usize, 2)] = std.math.nan(f32);
        if (round % 89 == 0) pts[r.uintLessThan(usize, n_pts)] = pts[0];
        const n_ends = 1 + r.uintLessThan(usize, ends.len);
        for (ends[0..n_ends]) |*e| e.* = r.uintLessThan(u32, @intCast(n_pts + 2));
        std.mem.sort(u32, ends[0..n_ends], {}, std.sort.asc(u32));
        const scale: Scale = .{ .per120 = 90 + r.uintLessThan(u32, 300) };
        const rect: Rect = .{ .x = r.float(f32) * 20 - 5, .y = r.float(f32) * 20 - 5, .w = 5 + r.float(f32) * 40, .h = 5 + r.float(f32) * 40 };
        const view = [2]f32{ 24, 24 };
        const width = 0.3 + r.float(f32) * 4;
        const closed = r.boolean();
        const color = Color.hexAlpha(r.int(u24), 0.2 + 0.8 * r.float(f32));
        const format: Format = if (r.boolean()) .argb8888 else .xrgb8888;
        for (&a, &b) |*x, *y| {
            x.* = r.int(u32) | 0xff000000;
            y.* = x.*;
        }
        var ca = testCanvas(&a, w, h, format, scale);
        var cb = testCanvas(&b, w, h, format, scale);
        if (r.boolean()) {
            const clip = DeviceRect.sized(r.intRangeLessThan(i32, 0, 50), r.intRangeLessThan(i32, 0, 40), r.intRangeLessThan(i32, 0, 60), r.intRangeLessThan(i32, 0, 50));
            ca.clip = clip;
            cb.clip = clip;
        }
        ca.stroke(rect, view, pts[0..n_pts], ends[0..n_ends], closed, width, color);
        plainStroke(&cb, rect, view, pts[0..n_pts], ends[0..n_ends], closed, width, color);
        try testing.expectEqualSlices(u32, &b, &a);
    }
    // An end far off the canvas: culled, 1e8 came out 6 px short (a review, 2026-12-14).
    for ([_][2][2]f32{ .{ .{ 40.5, 1e8 }, .{ 40.5, 20 } }, .{ .{ 1e8, 40.5 }, .{ 20, 40.5 } }, .{ .{ 2e7, 2e7 }, .{ 30.7, 33.2 } } }) |seg| {
        for (&a, &b) |*x, *y| {
            x.* = r.int(u32) | 0xff000000;
            y.* = x.*;
        }
        var ca = testCanvas(&a, w, h, .argb8888, .one);
        var cb = testCanvas(&b, w, h, .argb8888, .one);
        const rect: Rect = .{ .x = 0, .y = 0, .w = 64, .h = 64 };
        ca.stroke(rect, .{ 64, 64 }, &seg, &.{2}, false, 2, .white);
        plainStroke(&cb, rect, .{ 64, 64 }, &seg, &.{2}, false, 2, .white);
        try testing.expectEqualSlices(u32, &b, &a);
    }
}

test "an image copies at its own size and scales smoothly otherwise" {
    var src: [4 * 4]u32 = @splat(0xff00ff00);
    src[0] = 0xffff0000;
    var px: [8 * 8]u32 = undefined;
    var c = testCanvas(&px, 8, 8, .xrgb8888, .one);
    c.image(.{ .x = 1, .y = 1, .w = 4, .h = 4 }, 0, g2_exponent, .{ .pixels = &src, .width = 4, .height = 4 }, 1);
    try testing.expectEqual(@as(u32, 0xffff0000), px[1 * 8 + 1]);
    try testing.expectEqual(@as(u32, 0xff00ff00), px[4 * 8 + 4]);
    var c2 = testCanvas(&px, 8, 8, .xrgb8888, Scale.whole(2));
    c2.image(.{ .x = 0, .y = 0, .w = 4, .h = 4 }, 0, g2_exponent, .{ .pixels = &src, .width = 4, .height = 4 }, 1);
    try testing.expectEqual(@as(u32, 0xff00ff00), px[7 * 8 + 7]);
}

test "an image's straight copy gives the same pixels as the shaped path, clipped or not" {
    // The copy fast path (radius 0, same size, full strength) against the general path, which a
    // tiny radius forces: opaque, translucent and clear premultiplied pixels, both formats.
    var rng: std.Random.DefaultPrng = .init(7);
    const r = rng.random();
    var src: [16 * 12]u32 = undefined;
    for (&src) |*px| {
        const a: u32 = switch (r.uintLessThan(u8, 3)) {
            0 => 255,
            1 => 0,
            else => r.int(u8),
        };
        const ch = struct {
            fn ch(rand: std.Random, alpha: u32) u32 {
                return rand.uintAtMost(u32, alpha);
            }
        }.ch;
        px.* = a << 24 | ch(r, a) << 16 | ch(r, a) << 8 | ch(r, a);
    }
    inline for (.{ Format.xrgb8888, Format.argb8888 }) |format| {
        for ([_]?DeviceRect{ null, .{ .x0 = 5, .y0 = 4, .x1 = 13, .y1 = 9 } }) |clip| {
            var fast: [20 * 16]u32 = undefined;
            var slow: [20 * 16]u32 = undefined;
            for (&fast, &slow, 0..) |*f, *sl, i| {
                f.* = @as(u32, @truncate(i *% 2654435761)) | 0xff000000;
                sl.* = f.*;
            }
            var a = testCanvas(&fast, 20, 16, format, .one);
            var b = testCanvas(&slow, 20, 16, format, .one);
            if (clip) |cl| {
                a.clip = cl;
                b.clip = cl;
            }
            const img: Image = .{ .pixels = &src, .width = 16, .height = 12 };
            a.image(.{ .x = 2, .y = 3, .w = 16, .h = 12 }, 0, g2_exponent, img, 1);
            b.image(.{ .x = 2, .y = 3, .w = 16, .h = 12 }, 0.0001, g2_exponent, img, 1);
            try testing.expectEqualSlices(u32, &slow, &fast);
        }
    }
}

test "a shape's region follows its corners and keeps the middle whole" {
    var out: [64]DeviceRect = undefined;
    const rows = shapeRegion(.{ .x = 0, .y = 0, .w = 108, .h = 42 }, 9, circle_exponent, &out);
    // Top and bottom mirror each other; the middle is one full-width rectangle.
    try testing.expect(rows.len > 3 and rows.len < 42);
    try testing.expect(rows[0].x0 >= 2);
    var middle = false;
    for (rows) |r| if (r.x0 == 0 and r.x1 == 108) {
        middle = true;
    };
    try testing.expect(middle);
    try testing.expectEqual(rows[0].x0, rows[rows.len - 1].x0);
    // Too few slots: still covers everything.
    const few = shapeRegion(.{ .x = 0, .y = 0, .w = 108, .h = 42 }, 9, circle_exponent, out[0..2]);
    try testing.expectEqual(@as(i32, 42), few[few.len - 1].y1);
}

// ---- the vector paths against the plain ones ----

/// `gradient` with every pixel on its own.
fn gradientPlain(c: *Canvas, g: Gradient) void {
    if (g.stop_count == 0) return;
    const outer = g.rect.snap(c.scale);
    const area = c.bounds(outer);
    if (area.isEmpty()) return;
    const shape = Shape.init(outer, c.scale.px(g.radius), g.exponent);
    const ramp: Ramp = .init(outer, g);
    for (@intCast(area.y0)..@intCast(area.y1)) |y| for (@intCast(area.x0)..@intCast(area.x1)) |x| {
        const cover = shape.near(@as(f32, @floatFromInt(x)) + 0.5, @as(f32, @floatFromInt(y)) + 0.5, 0).cover(0);
        if (cover <= 0) continue;
        const p = ramp.colour(ramp.row(y), x);
        if (p.a != 0) blendPart(c, x, y, p, color_mod.byte(cover));
    };
}

/// `gradient` as it was before the pattern: every colour rounded to the nearest.
fn gradientRounded(c: *Canvas, g: Gradient) void {
    const outer = g.rect.snap(c.scale);
    const area = c.bounds(outer);
    const ramp: Ramp = .init(outer, g);
    for (@intCast(area.y0)..@intCast(area.y1)) |y| for (@intCast(area.x0)..@intCast(area.x1)) |x| {
        var row_ = ramp.row(y);
        row_.bias = &@splat(0.5);
        const p = ramp.colour(row_, x);
        if (p.a != 0) c.blendAt(x, y, p);
    };
}

/// `Canvas.shadow` with nothing kept and pixel by pixel what `Soft.paint` says.
fn shadowPlain(c: *Canvas, rect: Rect, radius: f32, exponent: f32, sh: Shadow) void {
    const p = sh.color.premultiplied();
    const area = c.bounds(c.shadowBounds(rect, sh));
    if (p.a == 0 or area.isEmpty()) return;
    const owner = Shape.init(rect.snap(c.scale), c.scale.px(radius), exponent);
    const soft: Soft = .of(.of(sh, c.scale), owner, 0);
    if (soft.shape.hw <= 0 or soft.shape.hh <= 0) return;
    var px: [320 * 160]u8 = undefined;
    Steps.of(px[0 .. c.width * c.height], c.width, soft, owner, area);
    for (0..c.height) |y| for (0..c.width) |x| {
        const v = px[y * c.width + x];
        if (v > 0) c.blendAt(x, y, p.scale(v));
    };
}

/// A random case for the comparisons: a scale, a box somewhere in (and partly off) a 72 x 56
/// canvas, its corners, and a clip that is sometimes the whole canvas.
const Case = struct {
    scale: Scale,
    rect: Rect,
    radius: f32,
    exponent: f32,
    clip: ?DeviceRect,
    format: Format,

    fn pick(r: std.Random) Case {
        const scales = [_]u32{ 60, 120, 150, 180, 240, 300 };
        const exponents = [_]f32{ circle_exponent, g2_exponent, 4, 1, 7.5, 20 };
        const radii = [_]f32{ 0, 0.3, 3, 9.5, 1000 };
        return .{
            .scale = .{ .per120 = scales[r.uintLessThan(usize, scales.len)] },
            .rect = .{ .x = r.float(f32) * 30 - 6, .y = r.float(f32) * 24 - 6, .w = r.float(f32) * 50 + 0.5, .h = r.float(f32) * 40 + 0.5 },
            .radius = radii[r.uintLessThan(usize, radii.len)],
            .exponent = exponents[r.uintLessThan(usize, exponents.len)],
            .clip = if (r.boolean()) null else .{ .x0 = r.intRangeLessThan(i32, 0, 30), .y0 = r.intRangeLessThan(i32, 0, 20), .x1 = r.intRangeLessThan(i32, 31, 72), .y1 = r.intRangeLessThan(i32, 21, 56) },
            .format = if (r.boolean()) .argb8888 else .xrgb8888,
        };
    }

    /// Two canvases with the same noisy pixels (alpha bytes too), clipped the same.
    fn canvases(case: Case, r: std.Random, a: []u32, b: []u32) [2]Canvas {
        for (a, b) |*x, *y| {
            x.* = r.int(u32);
            y.* = x.*;
        }
        var ca: Canvas = .init(a, 72, 56, case.format, case.scale);
        var cb: Canvas = .init(b, 72, 56, case.format, case.scale);
        if (case.clip) |clip| {
            ca.clip = clip;
            cb.clip = clip;
        }
        return .{ ca, cb };
    }
};

/// A box's colour at a pixel, of which it covers `cover` (> 0), said another way than `Share` does.
fn colorPlain(fill: Premul, edge: Premul, bw: f32, at: Near, cover: f32) Premul {
    if (!(bw > 0)) return fill;
    const inner = at.cover(bw);
    if (inner <= 0) return edge;
    const share = color_mod.byte(inner / cover);
    return fill.scale(share).plus(edge.scale(255 - share));
}

/// `box` one pixel at a time: every pixel's own distance, every pixel blended alone.
fn boxPlain(c: *Canvas, rect: Rect, style: BoxStyle) void {
    const outer = rect.snap(c.scale);
    const area = c.bounds(outer);
    if (area.isEmpty()) return;
    const shape = Shape.init(outer, c.scale.px(style.radius), style.exponent);
    const bw = @min(c.scale.line(style.border.width), @min(shape.hw, shape.hh));
    const fill = style.fill.premultiplied();
    const inks = inksOf(style.border, fill, outer.y0, outer.y1);
    if (fill.a == 0 and !(bw > 0 and shows(style.border))) return;
    for (@intCast(area.y0)..@intCast(area.y1)) |y| {
        const edge = if (bw > 0) inks.at(y) else Premul.zero;
        const py = @as(f32, @floatFromInt(y)) + 0.5;
        for (@intCast(area.x0)..@intCast(area.x1)) |x| {
            const px = @as(f32, @floatFromInt(x)) + 0.5;
            const at = shape.near(px, py, bw);
            const cover = at.cover(0);
            if (cover <= 0) continue;
            blendPart(c, x, y, colorPlain(fill, edge, bw, at, cover), color_mod.byte(cover));
        }
    }
}

test "a box's spans paint what painting each pixel alone paints" {
    var prng: std.Random.DefaultPrng = .init(2026_12_11_17);
    const r = prng.random();
    var a: [72 * 56]u32 = undefined;
    var b: [72 * 56]u32 = undefined;
    const colors = [_]Color{ .white, Color.white.withAlpha(0.06), Color.hex(0x3060ff).withAlpha(0.7), .transparent, Color.hex(0xff8000), Color.black.withAlpha(0.004) };
    for (0..2000) |_| {
        const case: Case = .pick(r);
        const style: BoxStyle = .{
            .radius = case.radius,
            .exponent = case.exponent,
            .fill = colors[r.uintLessThan(usize, colors.len)],
            .border = .{ .width = if (r.boolean()) 0 else r.float(f32) * 4, .color = colors[r.uintLessThan(usize, colors.len)], .bottom = if (r.boolean()) null else colors[r.uintLessThan(usize, colors.len)], .over = r.boolean() },
        };
        var c = case.canvases(r, &a, &b);
        boxPlain(&c[0], case.rect, style);
        c[1].box(case.rect, style);
        // The solid middle skips a clear fill (`blendSpan`) where blending it alone set an XRGB
        // pixel's alpha byte, which XRGB doesn't show. Every other byte must match.
        if (case.format == .xrgb8888) for (&a, &b) |*x, *y| {
            x.* &= 0x00ffffff;
            y.* &= 0x00ffffff;
        };
        try testing.expectEqualSlices(u32, &a, &b);
    }
}

test "big circles and round-ended boxes paint what painting each pixel alone paints" {
    // Their rows are all corner: the solid runs inside the curves (2026-12-14) carry most pixels.
    var prng: std.Random.DefaultPrng = .init(2026_12_14);
    const r = prng.random();
    const w = 220;
    const h = 170;
    const a = try testing.allocator.alloc(u32, w * h);
    defer testing.allocator.free(a);
    const b = try testing.allocator.alloc(u32, w * h);
    defer testing.allocator.free(b);
    const exponents = [_]f32{ circle_exponent, 3, 4, g2_exponent, 7.5, 20, 1, 1.3 };
    const scales = [_]u32{ 120, 150, 180, 240 };
    for (0..400) |_| {
        const scale: Scale = .{ .per120 = scales[r.uintLessThan(usize, scales.len)] };
        const side = 4 + r.float(f32) * 80;
        const long = if (r.boolean()) side else side * (1 + r.float(f32) * 0.6);
        const rect: Rect = .{ .x = r.float(f32) * 6 - 2, .y = r.float(f32) * 6 - 2, .w = long, .h = side };
        const style: BoxStyle = .{
            .radius = if (r.uintLessThan(u8, 4) == 0) side * r.float(f32) / 2 else side / 2,
            .exponent = exponents[r.uintLessThan(usize, exponents.len)],
            .fill = Color.hex(0x3060ff).withAlpha(if (r.boolean()) 1 else 0.7),
            .border = .{ .width = if (r.boolean()) 0 else r.float(f32) * 3, .color = .white, .bottom = if (r.boolean()) null else .hexAlpha(0xff8000, 0.3), .over = r.boolean() },
        };
        for (a, b) |*x, *y| {
            x.* = r.int(u32) | 0xff000000;
            y.* = x.*;
        }
        var ca: Canvas = .init(a, w, h, .argb8888, scale);
        var cb: Canvas = .init(b, w, h, .argb8888, scale);
        boxPlain(&ca, rect, style);
        cb.box(rect, style);
        try testing.expectEqualSlices(u32, a, b);
    }
}

test "every pixel of a flat span is between the corners, as distance sees it" {
    var prng: std.Random.DefaultPrng = .init(171211);
    const r = prng.random();
    for (0..4000) |_| {
        const case: Case = .pick(r);
        const outer = case.rect.snap(case.scale);
        const shape = Shape.init(outer, case.scale.px(case.radius), case.exponent);
        const x0: usize = r.uintLessThan(usize, 40);
        const x_end = x0 + r.uintLessThan(usize, 60);
        for (0..60) |y| {
            const py = @as(f32, @floatFromInt(y)) + 0.5;
            const f0, const f1 = shape.flatSpan(py, x0, x_end);
            try testing.expect(f0 <= f1 and f1 <= x_end and (f0 == f1 or f0 >= x0));
            if (f1 <= f0) continue;
            const want = shape.distance(@as(f32, @floatFromInt(f0)) + 0.5, py);
            for (f0..f1) |x| {
                const px = @as(f32, @floatFromInt(x)) + 0.5;
                try testing.expect(straightAt(&shape, x));
                try testing.expectEqual(@as(u32, @bitCast(want)), @as(u32, @bitCast(shape.distance(px, py))));
            }
        }
    }
}

test "a gradient is at most one step from the nearest colour, hides its stripes, and keeps whole colours" {
    const w = 64;
    const h = 256;
    var a: [w * h]u32 = undefined;
    var b: [w * h]u32 = undefined;
    // 3 to 5 steps over 256 rows: rounded, a colour is a stripe of dozens of rows.
    for ([_]f32{ 180, 0, 160, 90 }) |angle| {
        var g: Gradient = .{ .rect = .{ .w = w, .h = h }, .angle = angle, .stop_count = 2 };
        g.stops[0] = .{ .at = 0, .color = .hex(0x14161c) };
        g.stops[1] = .{ .at = 1, .color = .hex(0x171a21) };
        var c: Canvas = .init(&a, w, h, .xrgb8888, .one);
        var plain: Canvas = .init(&b, w, h, .xrgb8888, .one);
        c.gradient(g);
        gradientRounded(&plain, g);
        for (a, b) |p, q| inline for (.{ 0, 8, 16 }) |i| {
            try testing.expect(@abs(@as(i32, @intCast(p >> i & 255)) - @as(i32, @intCast(q >> i & 255))) <= 1);
        };
        // What the eye makes of 8 × 8 pixels is the colour between the two that a screen has.
        const ramp: Ramp = .init(.{ .x1 = w, .y1 = h }, g);
        var off: [2]f32 = .{ 0, 0 };
        for (0..h / 8) |by| for (0..w / 8) |bx| {
            const at = (ramp.row(by * 8 + 3).at(bx * 8 + 3) + ramp.row(by * 8 + 4).at(bx * 8 + 4)) / 2;
            const want = ramp.parts[1].from[1] + ramp.parts[1].slope[1] * at;
            for (&off, [_][]const u32{ &a, &b }) |*worst, px| {
                var sum: u32 = 0;
                for (0..64) |i| sum += px[(by * 8 + i / 8) * w + bx * 8 + i % 8] >> 8 & 255;
                worst.* = @max(worst.*, @abs(@as(f32, @floatFromInt(sum)) / 64 - want));
            }
        };
        try testing.expect(off[0] < 0.05 and (angle == 90 or off[1] > 0.4));
    }
    // One colour at both ends is that colour everywhere, see-through too.
    for ([_]Color{ .hex(0x14161c), .hex(0xffffff), .hex(0x010203), Color.hex(0x3060ff).withAlpha(0.5) }) |color| {
        var g: Gradient = .{ .rect = .{ .w = w, .h = h }, .angle = 33, .stop_count = 2 };
        g.stops[0] = .{ .at = 0, .color = color };
        g.stops[1] = .{ .at = 1, .color = color };
        @memset(&a, 0);
        var c: Canvas = .init(&a, w, h, .argb8888, .one);
        c.gradient(g);
        for (a) |px| for ([_]u5{ 0, 8, 16, 24 }) |s| {
            const want = color.premultiplied().pixel();
            try testing.expect(@abs(@as(i32, @intCast(px >> s & 255)) - @as(i32, @intCast(want >> s & 255))) <= @intFromBool(color.a < 1));
        };
    }
}

test "a gradient's vector path paints what painting each pixel alone paints" {
    var prng: std.Random.DefaultPrng = .init(2026_12_11);
    const r = prng.random();
    var a: [72 * 56]u32 = undefined;
    var b: [72 * 56]u32 = undefined;
    const colors = [_]Color{ .white, Color.white.withAlpha(0.06), Color.hex(0x3060ff).withAlpha(0.7), .transparent, Color.hex(0xff8000), .{ .r = 1, .g = 0.5, .b = 0, .a = std.math.nan(f32) } };
    for (0..600) |_| {
        const case: Case = .pick(r);
        var g: Gradient = .{ .rect = case.rect, .radius = case.radius, .exponent = case.exponent, .angle = r.float(f32) * 720 - 360 };
        g.stop_count = r.intRangeAtMost(u8, 1, max_stops);
        // Stops in order, out of order, and on top of each other (a zero-length segment).
        var at: f32 = r.float(f32) * 0.3 - 0.1;
        for (g.stops[0..g.stop_count]) |*stop| {
            stop.* = .{ .at = at, .color = colors[r.uintLessThan(usize, colors.len)] };
            at += switch (r.uintLessThan(u8, 4)) {
                0 => 0,
                1 => -0.2,
                else => r.float(f32) * 0.6,
            };
        }
        var c = case.canvases(r, &a, &b);
        gradientPlain(&c[0], g);
        c[1].gradient(g);
        try testing.expectEqualSlices(u32, &a, &b);
    }
}

test "a shadow on any ground, kept or not, is what blending each pixel alone gives" {
    var prng: std.Random.DefaultPrng = .init(1211);
    const r = prng.random();
    var a: [72 * 56]u32 = undefined;
    var b: [72 * 56]u32 = undefined;
    for (0..600) |_| {
        const case: Case = .pick(r);
        const blurs = [_]f32{ 0, 0.1, 2, 8, 24 };
        const sh: Shadow = .{
            .dx = r.float(f32) * 8 - 4,
            .dy = r.float(f32) * 10 - 2,
            .blur = blurs[r.uintLessThan(usize, blurs.len)],
            .spread = r.float(f32) * 6 - 3,
            .color = Color.black.withAlpha(r.float(f32)),
        };
        var c = case.canvases(r, &a, &b);
        shadowPlain(&c[0], case.rect, case.radius, case.exponent, sh);
        c[1].shadow(case.rect, case.radius, case.exponent, sh);
        // The plain version blended a zero colour where the share rounds to 0, setting an XRGB
        // pixel's alpha byte, which XRGB doesn't show. Every other byte must match.
        if (case.format == .xrgb8888) for (&a, &b) |*x, *y| {
            x.* &= 0x00ffffff;
            y.* &= 0x00ffffff;
        };
        try testing.expectEqualSlices(u32, &a, &b);
    }
}

test "every pixel of a solid span is fully inside its shape" {
    var prng: std.Random.DefaultPrng = .init(99);
    const r = prng.random();
    for (0..3000) |_| {
        const d: DeviceRect = .{ .x0 = r.intRangeLessThan(i32, -5, 20), .y0 = r.intRangeLessThan(i32, -5, 20), .x1 = r.intRangeLessThan(i32, 21, 90), .y1 = r.intRangeLessThan(i32, 21, 70) };
        const shape: Shape = .init(d, r.float(f32) * 30, 1 + r.float(f32) * 10);
        const inset = r.float(f32) * 4;
        var y: i32 = -6;
        while (y < 72) : (y += 1) {
            const py = @as(f32, @floatFromInt(y)) + 0.5;
            const x0 = r.uintLessThan(usize, 10);
            const lo, const hi = shape.solidSpan(py, inset, x0, 80);
            try testing.expect(lo >= x0 and lo <= hi and hi <= 80);
            for (lo..hi) |x| {
                const px = @as(f32, @floatFromInt(x)) + 0.5;
                // Full coverage, and with an `inset` past the box's border too.
                try testing.expectEqual(@as(u8, 255), color_mod.byte(shape.near(px, py, inset).cover(inset)));
            }
        }
    }
}

test "a corner row's solid run passes pixel by pixel at every exponent and depth" {
    // The cases the run's reasoning is weakest at: exponents under 2 and at 20 (whose estimate
    // has bumps deep inside), depths up to the radius, big radii and clips cutting a run.
    var prng: std.Random.DefaultPrng = .init(2026_12_14_2);
    const r = prng.random();
    const exponents = [_]f32{ 1, 1.15, 1.4, 1.9, circle_exponent, 3, g2_exponent, 11, 20 };
    var taken: usize = 0;
    for (0..1500) |_| {
        const side = r.intRangeLessThan(i32, 4, 300);
        const long = side + r.intRangeLessThan(i32, 0, 40);
        const left = r.intRangeLessThan(i32, -20, 20);
        const shape: Shape = .init(.{ .x0 = left, .y0 = 0, .x1 = left + long, .y1 = side }, @as(f32, @floatFromInt(side)) * (0.25 + r.float(f32) / 4), exponents[r.uintLessThan(usize, exponents.len)]);
        const deepest = [_]f32{ 0.1, 0.55, 1 };
        const inset = r.float(f32) * shape.r * deepest[r.uintLessThan(usize, deepest.len)];
        const x0 = r.uintLessThan(usize, 30);
        const x_end: usize = @intCast(@max(left + long + 2 - r.intRangeLessThan(i32, 0, 30), 1));
        var y: i32 = 0;
        while (y < side) : (y += 1) {
            const py = @as(f32, @floatFromInt(y)) + 0.5;
            const lo, const hi = shape.solidSpan(py, inset, x0, @max(x_end, x0));
            try testing.expect(lo >= x0 and lo <= hi);
            taken += hi - lo;
            for (lo..hi) |x| try testing.expect(shape.distance(@as(f32, @floatFromInt(x)) + 0.5, py) <= -(inset + 0.5));
        }
    }
    try testing.expect(taken > 0);
}

test "a circle row's covered run holds every pixel with any coverage" {
    // Whole and half pixel edges, radii up to half the side and past it, clips cutting the run
    // or missing the box: outside the run, every pixel's own coverage must be 0.
    var prng: std.Random.DefaultPrng = .init(2026_12_14_3);
    const r = prng.random();
    var cut: usize = 0;
    for (0..3000) |_| {
        const side = r.intRangeLessThan(i32, 1, 400);
        const long = side + if (r.boolean()) 0 else r.intRangeLessThan(i32, 0, 60);
        const left = r.intRangeLessThan(i32, -30, 30);
        const radius = if (r.uintLessThan(u8, 3) == 0) r.float(f32) * @as(f32, @floatFromInt(side)) else @as(f32, @floatFromInt(side)) / 2;
        const shape: Shape = .init(.{ .x0 = left, .y0 = 0, .x1 = left + long, .y1 = side }, radius, circle_exponent);
        const x0 = r.uintLessThan(usize, 40);
        const x_end = x0 + r.uintLessThan(usize, @intCast(long + 40));
        var y: i32 = 0;
        while (y < side) : (y += 1) {
            const py = @as(f32, @floatFromInt(y)) + 0.5;
            const lo, const hi = shape.coverSpan(py, x0, x_end);
            try testing.expect(x0 <= lo and lo <= hi and hi <= x_end);
            cut += (lo - x0) + (x_end - hi);
            for (x0..lo) |x| try testing.expectEqual(0, shape.near(@as(f32, @floatFromInt(x)) + 0.5, py, 0).cover(0));
            for (hi..x_end) |x| try testing.expectEqual(0, shape.near(@as(f32, @floatFromInt(x)) + 0.5, py, 0).cover(0));
        }
    }
    try testing.expect(cut > 0);
    // Not a circle: nothing is cut.
    const g2: Shape = .init(.{ .x0 = 0, .y0 = 0, .x1 = 40, .y1 = 40 }, 20, g2_exponent);
    try testing.expectEqual([2]usize{ 0, 40 }, g2.coverSpan(0.5, 0, 40));
}

test "a pixel a whole pixel clear of a box's rectangle has none of the box, whatever its corners" {
    // The case that found the overflow: exponent 20, 47 pixels from a 4.5 pixel corner.
    const found: Shape = .init(.{ .x0 = 29, .y0 = 7, .x1 = 38, .y1 = 77 }, 4.5, 20);
    try testing.expect(found.distance(80.5, 0.5) > 40);
    var prng: std.Random.DefaultPrng = .init(5);
    const r = prng.random();
    for (0..800) |_| {
        const d: DeviceRect = .{ .x0 = r.intRangeLessThan(i32, 0, 30), .y0 = r.intRangeLessThan(i32, 0, 30), .x1 = r.intRangeLessThan(i32, 31, 80), .y1 = r.intRangeLessThan(i32, 31, 80) };
        // Every exponent zui allows, 1 (where the distance is shortest) included.
        // The ends of the range a third of the time each: 1, and 20 (whose powers overflow f32).
        const e = switch (r.uintLessThan(u8, 3)) {
            0 => exponent_range[0],
            1 => exponent_range[1],
            else => exponent_range[0] + r.float(f32) * (exponent_range[1] - exponent_range[0]),
        };
        const shape: Shape = .init(d, r.float(f32) * 40, e);
        for (0..110) |y| for (0..110) |x| {
            const px = @as(f32, @floatFromInt(x)) + 0.5;
            const py = @as(f32, @floatFromInt(y)) + 0.5;
            if (@abs(px - shape.cx) < shape.hw + 1 and @abs(py - shape.cy) < shape.hh + 1) continue;
            try testing.expectEqual(@as(f32, 0), shape.near(px, py, 0).cover(0));
        };
    }
}

test "a gradient's one-colour rows paint what painting each pixel alone paints" {
    // Nearly vertical gradients over wide rows, as a list's fade at its edge: each row is one
    // colour, or two where a rounding step falls inside it.
    var prng: std.Random.DefaultPrng = .init(2026_12_14);
    const r = prng.random();
    const w = 400;
    const h = 90;
    var a: [w * h]u32 = undefined;
    var b: [w * h]u32 = undefined;
    for (0..400) |round| {
        const base: f32 = if (r.boolean()) 180 else 0;
        const angle = base + switch (r.uintLessThan(u8, 4)) {
            0 => 0,
            1 => (r.float(f32) - 0.5) * 0.02,
            2 => (r.float(f32) - 0.5) * 2,
            else => (r.float(f32) - 0.5) * 1e-4,
        };
        var g: Gradient = .{ .rect = .{ .x = r.float(f32) * 6, .y = r.float(f32) * 6 - 3, .w = 300 + r.float(f32) * 90, .h = 20 + r.float(f32) * 70 }, .angle = angle, .radius = if (round % 3 == 0) r.float(f32) * 12 else 0 };
        g.stop_count = r.intRangeAtMost(u8, 2, max_stops);
        var at: f32 = r.float(f32) * 0.2 - 0.05;
        for (g.stops[0..g.stop_count]) |*stop| {
            stop.* = .{ .at = at, .color = Color.hexAlpha(r.int(u24), if (r.boolean()) 1 else r.float(f32)) };
            at += if (r.uintLessThan(u8, 6) == 0) 0 else r.float(f32) * 0.6;
        }
        const scale: Scale = .{ .per120 = 120 + r.uintLessThan(u32, 3) * 60 };
        for ([_]Format{ .argb8888, .xrgb8888 }) |format| {
            var c = Canvas.init(&a, w, h, format, scale);
            if (r.boolean()) c.clip = DeviceRect.sized(r.intRangeLessThan(i32, 0, 40), r.intRangeLessThan(i32, 0, 20), r.intRangeLessThan(i32, 100, 360), r.intRangeLessThan(i32, 10, 70));
            var fast = c;
            fast.pixels = &b;
            for (&a) |*px| px.* = r.int(u32) | if (format == .xrgb8888) @as(u32, 0xff000000) else 0;
            // Premultiplied on ARGB: no channel above alpha.
            if (format == .argb8888) for (&a) |*px| {
                const al = px.* >> 24;
                const rr = @min((px.* >> 16) & 0xff, al);
                const gg = @min((px.* >> 8) & 0xff, al);
                const bb = @min(px.* & 0xff, al);
                px.* = al << 24 | rr << 16 | gg << 8 | bb;
            };
            b = a;
            gradientPlain(&c, g);
            fast.gradient(g);
            try testing.expectEqualSlices(u32, &a, &b);
        }
    }
}

test "gradient runs match the scalar painter in both directions and through clips" {
    const w = 320;
    const h = 68;
    var a: [w * h]u32 = undefined;
    var b: [w * h]u32 = undefined;
    const angles = [_]f32{ 0, 90, -90, 180, 134, -134, 160, 270, 0.00001, 359.99997 };
    for (angles) |angle| {
        for ([_]Format{ .argb8888, .xrgb8888 }) |format| {
            var c = Canvas.init(&a, w, h, format, .one);
            c.clip = .{ .x0 = 11, .y0 = 1, .x1 = 305, .y1 = 65 };
            var fast = c;
            fast.pixels = &b;
            var g: Gradient = .{ .rect = .{ .x = 4, .y = 0, .w = 305, .h = 68 }, .angle = angle, .radius = 11, .stop_count = 3 };
            g.stops[0] = .{ .at = 0, .color = Color.white.withAlpha(0.06) };
            g.stops[1] = .{ .at = 0.4, .color = Color.white.withAlpha(0.015) };
            g.stops[2] = .{ .at = 0.65, .color = .transparent };
            for (0..3) |variant| {
                if (variant == 1) {
                    g.radius = 0;
                    g.stop_count = 2;
                    g.stops[0] = .{ .at = 0, .color = .hex(0x19243b) };
                    g.stops[1] = .{ .at = 1, .color = .hex(0x161831) };
                }
                if (variant == 2) {
                    g.stop_count = 4;
                    g.stops[0].at = 0.05;
                    g.stops[1].at = 0.5;
                    g.stops[2] = .{ .at = 0.50000006, .color = .hex(0x172336) };
                    g.stops[3] = .{ .at = 0.76, .color = .hex(0x1b2336) };
                }
                @memset(&a, 0xaf4a4943);
                b = a;
                gradientPlain(&c, g);
                fast.gradient(g);
                try testing.expectEqualSlices(u32, &a, &b);
            }
        }
    }
}

test "shadow tiles repeat flat rows and columns and keep the fractional offset" {
    const w = 288;
    const h = 148;
    const cache = try testing.allocator.create(PaintCache);
    defer testing.allocator.destroy(cache);
    cache.* = .{};
    var a: [w * h]u32 = undefined;
    var b: [w * h]u32 = undefined;
    for ([_]Format{ .argb8888, .xrgb8888 }) |format| {
        var plain = Canvas.init(&a, w, h, format, .{ .per120 = 180 });
        var fast = plain;
        fast.pixels = &b;
        fast.cache = cache;
        for ([_]f32{ 0, 2, 2.5, -8, 2.5, 0 }, 0..) |x, i| {
            const rect: Rect = .{ .x = x, .y = 11, .w = 160, .h = 69 };
            const sh: Shadow = .{ .blur = 8, .dx = -0.5, .dy = 1.5, .spread = 0.5, .color = if (i % 2 == 0) .hexAlpha(0x79514b, 0.65) else .black };
            @memset(&a, 0xff7d5286);
            b = a;
            fast.clip = if (i == 4) .{ .x0 = 30, .y0 = 0, .x1 = 277, .y1 = 123 } else fast.whole();
            plain.clip = fast.clip;
            shadowPlain(&plain, rect, 8, 5, sh);
            fast.shadow(rect, 8, 5, sh);
            try testing.expectEqualSlices(u32, &a, &b);
            if (i == 0 and format == .argb8888) {
                try testing.expect(cache.shadows.tiles[0].key != null);
                try testing.expect(cache.shadows.tiles[0].x.stride < cache.shadows.tiles[0].key.?.w);
                try testing.expect(cache.shadows.tiles[0].y.stride < cache.shadows.tiles[0].key.?.h);
            }
            if (i == 1 and format == .argb8888) {
                // Two pixels further along is the same mask.
                var kept: usize = 0;
                for (&cache.shadows.tiles) |*tile| kept += @intFromBool(tile.key != null);
                try testing.expectEqual(1, kept);
            }
        }
    }
}

test "a row of a box's edge is what each of its pixels is on its own" {
    var prng: std.Random.DefaultPrng = .init(0x5a17);
    const r = prng.random();
    var row: [70]Share = undefined;
    var partly: usize = 0;
    for (0..4000) |i| {
        const between = r.boolean();
        const w = if (between) 4 + r.float(f32) * 90 else @as(f32, @floatFromInt(r.intRangeAtMost(u32, 4, 90)));
        const h = if (between) 4 + r.float(f32) * 60 else @as(f32, @floatFromInt(r.intRangeAtMost(u32, 4, 60)));
        const x0 = if (between) r.float(f32) * 20 else @as(f32, @floatFromInt(r.uintLessThan(u32, 20)));
        const radius = switch (r.uintLessThan(u32, 5)) {
            0 => 0,
            1 => @min(w, h) / 2,
            2 => 1.0 / 64.0,
            else => r.float(f32) * @min(w, h) / 2,
        };
        const s: Shape = .{
            .cx = x0 + w / 2,
            .cy = h / 2,
            .hw = w / 2,
            .hh = h / 2,
            .r = radius,
            .e = ([_]f32{ 1, 2, 2.3784142, 4, 5, 20 })[i % 6],
        };
        const border = ([_]f32{ 0, 1, 1.25, 2, 7 })[r.uintLessThan(u32, 5)];
        const n = 1 + r.uintLessThan(usize, row.len);
        // Now and then far off, where the powers leave f32's range.
        const from: i32 = if (i % 40 == 0) -(1 << 21) else @as(i32, r.uintLessThan(u8, 40)) - 10;
        const py = r.float(f32) * (h + 4) - 2;
        shares(&s, from, py, border, row[0..n]);
        for (row[0..n], 0..) |got, k| {
            const want: Share = .of(s.near(@as(f32, @floatFromInt(from + @as(i32, @intCast(k)))) + 0.5, py, border), border);
            try testing.expectEqual(want, got);
            if (want.cover > 0 and want.cover < 255) partly += 1;
        }
    }
    try testing.expect(partly > 5000);
}

test "any power is right to a few millionths, one at a time and many at once" {
    var worst: f64 = 0;
    for ([_]f32{ 1, 1.3, 2.3784, 3.3, 7.5, 20, 1.0 / 1.3, 1.0 / 2.3784, 1.0 / 3.3, 1.0 / 20.0 }) |e| {
        var x: f32 = 1e-3;
        while (x < 60) : (x *= 1.0031) {
            const want = std.math.pow(f64, x, e);
            const got = power(f32, x, e);
            const many: [lanes]f32 = power(Floats, @splat(x), e);
            try testing.expectEqual(got, many[lanes - 1]);
            // Of what a corner sums up, what is far below 1 doesn't count.
            worst = @max(worst, @abs(got - want) / @max(want, 1e-3));
        }
        try testing.expectApproxEqAbs(1, power(f32, 1, e), 1e-7);
        for ([_]f32{ 0, -0.0, std.math.floatTrueMin(f32), std.math.inf(f32) }) |far| {
            const v = powE(f32, far, e);
            try testing.expect(v >= 0 and !std.math.isInf(v));
        }
    }
    errdefer std.debug.print("off by {d}\n", .{worst});
    try testing.expect(worst < 2e-5);
}

test "the fifth root is right to f32's last places" {
    var worst: f64 = 0;
    var x: f32 = 1e-30;
    while (x < 1e36) : (x *= 1.0173) {
        const want = std.math.pow(f64, x, 0.2);
        worst = @max(worst, @abs(fifthRoot(f32, x) - want) / want);
        const many: [lanes]f32 = fifthRoot(Floats, @splat(x));
        try testing.expectEqual(fifthRoot(f32, x), many[0]);
    }
    try testing.expect(worst < 1.3e-7);
    try testing.expectEqual(1, fifthRoot(f32, 1));
    try testing.expect(fifthRoot(f32, 0) < 1e-7);
    try testing.expect(fifthRoot(f32, std.math.inf(f32)) > 1e7);
}

test "kept corners are what working out each pixel gives, for any radius, curve, border and clip" {
    const w = 91;
    const h = 83;
    var a: [w * h]u32 = undefined;
    var b: [w * h]u32 = undefined;
    const cache = try testing.allocator.create(PaintCache);
    defer testing.allocator.destroy(cache);
    cache.* = .{};
    var seen: usize = 0;
    for ([_]u32{ 120, 132, 150, 160, 210 }) |per| {
        var plain = Canvas.init(&a, w, h, .argb8888, .{ .per120 = per });
        var fast = Canvas.init(&b, w, h, .argb8888, plain.scale);
        fast.cache = cache;
        const s = plain.scale.factor();
        for ([_]f32{ 5, 2, 2.3784, 4, 1.3 }) |e| for (0..68) |step| for ([_]f32{ 0, 1, 2 }) |line| {
            const radius = @as(f32, @floatFromInt(step)) / 2 / s + 0.07;
            const rect: Rect = .{ .x = 1.1 / s, .y = 2.2 / s, .w = (w - 5) / s, .h = (h - 6 - @as(f32, @floatFromInt(step % 2))) / s };
            const style: BoxStyle = .{ .radius = radius, .exponent = e, .fill = .hexAlpha(0xff8844, 0.75), .border = .{ .width = line, .color = .white, .bottom = if (step % 5 == 0) .hexAlpha(0x2040ff, 0.5) else null } };
            for ([_]?DeviceRect{ null, .{ .x0 = 3, .y0 = 3, .x1 = 24, .y1 = 19 } }) |clip| {
                plain.clip = clip orelse plain.whole();
                fast.clip = plain.clip;
                @memset(&a, 0x40102030);
                b = a;
                boxPlain(&plain, rect, style);
                fast.box(rect, style);
                try testing.expectEqualSlices(u32, &a, &b);
            }
            const outer = rect.snap(plain.scale);
            const key = Corners.keyOf(.init(outer, plain.scale.px(radius), e), outer, plain.scale.line(line)) orelse continue;
            // Kept, and one of as many as there is room for.
            try testing.expect(cache.corners.find(key) != null);
            seen += 1;
        };
    }
    try testing.expect(seen > 4000 and std.mem.count(u64, &cache.corners.keys, &.{0}) == 0);
}

test "a busy or disabled paint cache falls back without changing pixels" {
    const cache = try testing.allocator.create(PaintCache);
    defer testing.allocator.destroy(cache);
    cache.* = .{};
    var want: [96 * 64]u32 = undefined;
    var pixels: [96 * 64]u32 = undefined;
    const rect: Rect = .{ .x = 10, .y = 12, .w = 76, .h = 40 };
    var c = Canvas.init(&pixels, 96, 64, .argb8888, .one);
    for (0..3) |i| {
        c.cache = if (i == 1) null else cache;
        if (i == 2) try testing.expect(cache.busy.tryLock());
        defer if (i == 2) cache.busy.unlock();
        c.clear(c.whole(), .transparent);
        c.shadow(rect, 8, 5, .{ .blur = 6, .dy = 2, .color = .hexAlpha(0x546708, 0.4) });
        c.box(rect, .{ .radius = 8, .fill = .hexAlpha(0x9988ff, 0.87) });
        if (i == 0) want = pixels else try testing.expectEqualSlices(u32, &want, &pixels);
    }
}

/// `image` as it was before it painted many pixels at a time (zui ef54c85).
fn imagePlain(c: *Canvas, rect: Rect, radius: f32, exponent: f32, img: Image, opacity: f32) void {
    const stride: usize = if (img.stride == 0) img.width else img.stride;
    const dest = img.place(rect, c.scale);
    const area = c.bounds(dest);
    if (area.isEmpty()) return;
    const shape = Shape.init(dest, c.scale.px(radius), exponent);
    const fade = color_mod.byte(opacity);
    const same = dest.width() == img.width and dest.height() == img.height;
    const rx = @as(f32, @floatFromInt(img.width)) / @as(f32, @floatFromInt(dest.width()));
    const ry = @as(f32, @floatFromInt(img.height)) / @as(f32, @floatFromInt(dest.height()));
    const shrunk = dest.width() < img.width or dest.height() < img.height;
    const ink = inkOf(&img);
    for (@intCast(area.y0)..@intCast(area.y1)) |y| for (@intCast(area.x0)..@intCast(area.x1)) |x| {
        const cover = shape.near(@as(f32, @floatFromInt(x)) + 0.5, @as(f32, @floatFromInt(y)) + 0.5, 0).cover(0);
        if (cover <= 0) continue;
        if (shrunk) {
            const own = Premul.fromPixel(meanPlain(img, stride, dest, x, y));
            const mean = (if (ink) |v| v.scale(own.a) else own).scale(fade);
            if (mean.pixel() != 0) blendPart(c, x, y, mean, color_mod.byte(cover));
            continue;
        }
        const lx: usize = @intCast(@as(i32, @intCast(x)) - dest.x0);
        const ly: usize = @intCast(@as(i32, @intCast(y)) - dest.y0);
        var src: Premul = if (same) .fromPixel(img.pixels[ly * stride + lx]) else blk: {
            const fx = std.math.clamp((@as(f32, @floatFromInt(lx)) + 0.5) * rx - 0.5, 0, @as(f32, @floatFromInt(img.width - 1)));
            const fy = std.math.clamp((@as(f32, @floatFromInt(ly)) + 0.5) * ry - 0.5, 0, @as(f32, @floatFromInt(img.height - 1)));
            break :blk bilinear(img.pixels, stride, img.width, img.height, fx, fy);
        };
        if (ink) |v| src = v.scale(src.a);
        if (fade < 255) src = src.scale(fade);
        if (src.pixel() != 0) blendPart(c, x, y, src, color_mod.byte(cover));
    };
}

test "a picture paints what painting each pixel alone paints: scaled, faded, see-through, in one colour, round and cut" {
    const w = 330;
    const h = 90;
    var prng: std.Random.DefaultPrng = .init(2026_12_22);
    const rng = prng.random();
    var a: [w * h]u32 = undefined;
    var b: [w * h]u32 = undefined;
    var px: [70 * 40]u32 = undefined;
    for (0..400) |i| {
        for (&px) |*p| {
            // Clear, solid and valid see-through pixels; now and then one that isn't premultiplied.
            const al = rng.int(u8);
            const v = rng.int(u8);
            p.* = switch (rng.int(u3)) {
                0 => 0,
                1, 2 => 0xff000000 | rng.int(u32),
                3 => rng.int(u32),
                else => (Premul{ .a = al, .r = color_mod.mul255(v, al), .g = color_mod.mul255(v / 2, al), .b = al }).pixel(),
            };
        }
        const ink: ?Color = if (i % 11 < 4) .hexAlpha(rng.int(u24), rng.float(f32)) else null;
        const img: Image = .{ .pixels = &px, .width = rng.intRangeAtMost(u32, 1, 70), .height = rng.intRangeAtMost(u32, 1, 40), .stride = 70, .ink = ink };
        var plain = Canvas.init(&a, w, h, if (i % 2 == 0) .argb8888 else .xrgb8888, .{ .per120 = if (i % 5 == 0) 150 else 120 });
        for (&a) |*p| p.* = rng.int(u32);
        b = a;
        if (i % 3 == 0) plain.clip = .sized(rng.intRangeAtMost(i32, 0, 60), rng.intRangeAtMost(i32, 0, 30), rng.intRangeAtMost(i32, 1, 280), rng.intRangeAtMost(i32, 1, 60));
        var fast = plain;
        fast.pixels = &b;
        const s = plain.scale.factor();
        const rect: Rect = .{
            .x = rng.float(f32) * 60 - 20,
            .y = rng.float(f32) * 40 - 15,
            // A third at the picture's own size.
            .w = if (i % 3 == 1) @as(f32, @floatFromInt(img.width)) / s else 1 + rng.float(f32) * 320,
            .h = if (i % 3 == 1) @as(f32, @floatFromInt(img.height)) / s else 1 + rng.float(f32) * 90,
        };
        const radius: f32 = if (i % 4 == 0) 0 else rng.float(f32) * 20;
        const opacity: f32 = if (i % 7 < 4) 1 else 0.02 + rng.float(f32) * 0.97;
        const exponent = 2 + rng.float(f32) * 4;
        imagePlain(&plain, rect, radius, exponent, img, opacity);
        fast.image(rect, radius, exponent, img, opacity);
        // A mean is added up in another order here, so it may round the other way.
        for (std.mem.asBytes(&a), std.mem.asBytes(&b)) |want, got| try testing.expect(@max(want, got) - @min(want, got) <= 1);
        const dest = rect.snap(plain.scale);
        if (dest.width() >= img.width and dest.height() >= img.height) try testing.expect(std.mem.eql(u32, &a, &b));
    }
}

/// What a pixel of a picture made smaller is: the mean of what it covers, one pixel of the picture after the other.
fn meanPlain(img: Image, stride: usize, dest: DeviceRect, x: usize, y: usize) u32 {
    const share = struct {
        /// How much of pixel `at`'s length pixel `i` of `n` takes, of `of`.
        fn f(i: usize, n: u32, of: u32, at: usize) f64 {
            const ratio = @as(f64, @floatFromInt(of)) / @as(f64, @floatFromInt(n));
            const p: f64 = @floatFromInt(at);
            const from = @as(f64, @floatFromInt(i)) * ratio;
            if (of >= n) return @max(0, @min(from + ratio, p + 1) - @max(from, p)) / ratio;
            const middle = std.math.clamp(from + ratio / 2 - 0.5, 0, @as(f64, @floatFromInt(of - 1)));
            return @max(0, 1 - @abs(middle - p));
        }
    }.f;
    const lx: usize = @intCast(@as(i32, @intCast(x)) - dest.x0);
    const ly: usize = @intCast(@as(i32, @intCast(y)) - dest.y0);
    var sums: [4]f64 = @splat(0);
    for (0..img.height) |py| {
        const down = share(ly, dest.height(), img.height, py);
        if (down == 0) continue;
        for (0..img.width) |px| {
            const part = down * share(lx, dest.width(), img.width, px);
            const bytes: [4]u8 = @bitCast(img.pixels[py * stride + px]);
            for (&sums, bytes) |*s, v| s.* += part * @as(f64, @floatFromInt(v));
        }
    }
    var out: [4]u8 = undefined;
    for (&out, sums) |*o, s| o.* = @trunc(@min(255, @round(s)));
    return @bitCast(out);
}

/// The light that the number `v` gives off, 0 to 1.
fn lightOf(v: f64) f64 {
    const x = v / 255;
    return if (x <= 0.04045) x / 12.92 else std.math.pow(f64, (x + 0.055) / 1.055, 2.4);
}

/// What `inkStep` should come to: the light of ink and ground mixed, worked out exactly.
fn lightMix(ground: u8, ink: u8, a: f64) f64 {
    const y = lightOf(@floatFromInt(ground)) + (lightOf(@floatFromInt(ink)) - lightOf(@floatFromInt(ground))) * a;
    return 255 * (if (y <= 0.0031308) y * 12.92 else 1.055 * std.math.pow(f64, y, 1.0 / 2.4) - 0.055);
}

test "ink at full tone mixes light, plain ink mixes numbers, and both ends are exact" {
    const Pair = struct { ground: u24, ink: u24 };
    for ([_]Pair{
        .{ .ground = 0x101116, .ink = 0xf4f5fb }, .{ .ground = 0x1a1b22, .ink = 0x9a9cab }, .{ .ground = 0xffffff, .ink = 0x101116 },
        .{ .ground = 0xf6f6f9, .ink = 0x5d606e }, .{ .ground = 0x3b6cff, .ink = 0xffffff }, .{ .ground = 0x000000, .ink = 0xffffff },
        .{ .ground = 0xffffff, .ink = 0x000000 }, .{ .ground = 0x808080, .ink = 0x808080 },
    }) |pair| {
        const under = Color.hex(pair.ground).premultiplied();
        const color = Color.hex(pair.ink).premultiplied();
        var before: [3]f64 = @splat(-1);
        var weight: f64 = 0;
        var exact: f64 = 0;
        for (0..256) |a| {
            const cov = [1]u8{@intCast(a)};
            var full = [1]u32{under.pixel()};
            inkRow(.xrgb8888, &full, &cov, &.init(color, .{ .light = 1, .dark = 1 }));
            var plain = [1]u32{under.pixel()};
            inkRow(.xrgb8888, &plain, &cov, &.init(color, .plain));
            const got = Premul.fromPixel(full[0]);
            const flat = Premul.fromPixel(plain[0]);
            const part = @as(f64, @floatFromInt(a)) / 255;
            for ([_]u8{ got.r, got.g, got.b }, [_]u8{ flat.r, flat.g, flat.b }, [_]u8{ under.r, under.g, under.b }, [_]u8{ color.r, color.g, color.b }, &before) |g, f, d, s, *b| {
                // A pixel may be off by a fifth of the way between the two colours; all of them together, which
                // is how heavy a stroke looks, by a thirtieth.
                const way = @abs(@as(f64, @floatFromInt(s)) - @as(f64, @floatFromInt(d)));
                try testing.expectApproxEqAbs(lightMix(d, s, part), @as(f64, @floatFromInt(g)), 1 + 0.2 * way);
                weight += lightOf(@floatFromInt(g)) - lightOf(@floatFromInt(d));
                exact += (lightOf(@floatFromInt(s)) - lightOf(@floatFromInt(d))) * part;
                try testing.expectApproxEqAbs(@as(f64, @floatFromInt(d)) * (1 - part) + @as(f64, @floatFromInt(s)) * part, @as(f64, @floatFromInt(f)), 1);
                // More coverage never goes back.
                const to = @abs(@as(f64, @floatFromInt(g)) - @as(f64, @floatFromInt(d)));
                try testing.expect(to >= b.*);
                b.* = to;
                if (a == 0) try testing.expectEqual(d, g);
                if (a == 255) try testing.expectEqual(s, g);
            }
        }
        try testing.expectApproxEqRel(exact, weight, 1.0 / 30.0);
    }
}

test "ink many pixels at a time is ink one at a time, stays premultiplied, and leaves what it doesn't cover" {
    var prng: std.Random.DefaultPrng = .init(24);
    const r = prng.random();
    for (0..4000) |round| {
        const format: Format = if (round % 2 == 0) .argb8888 else .xrgb8888;
        var px: [37]u32 = undefined;
        for (&px) |*p| {
            const a = if (r.boolean()) 255 else r.int(u8);
            p.* = (Premul{ .r = r.uintAtMost(u8, a), .g = r.uintAtMost(u8, a), .b = r.uintAtMost(u8, a), .a = a }).pixel();
        }
        var cov: [37]u8 = undefined;
        for (&cov) |*v| v.* = switch (r.uintLessThan(u8, 4)) {
            0 => 0,
            1 => 255,
            else => r.int(u8),
        };
        const alpha = if (r.boolean()) 255 else r.int(u8);
        const color: Premul = .{ .r = r.uintAtMost(u8, alpha), .g = r.uintAtMost(u8, alpha), .b = r.uintAtMost(u8, alpha), .a = alpha };
        const ink: Ink = .init(color, if (r.boolean()) .{} else .{ .light = r.float(f32), .dark = r.float(f32) });
        var one = px;
        for (&one, cov) |*p, v| inkRow(format, p[0..1], &.{v}, &ink);
        var got = px;
        inkRow(format, &got, &cov, &ink);
        try testing.expectEqualSlices(u32, &one, &got);
        // And as a letter, with its own steps.
        var whole = px;
        var c: Canvas = .init(&whole, 37, 1, format, .one);
        const w = r.intRangeAtMost(u32, 1, 30);
        c.letter(3, 0, w, 1, cov[3..][0..w], w, &ink);
        try testing.expectEqualSlices(u32, px[0..3], whole[0..3]);
        try testing.expectEqualSlices(u32, one[3..][0..w], whole[3..][0..w]);
        try testing.expectEqualSlices(u32, px[3 + w ..], whole[3 + w ..]);
        for (got, px, cov) |v, was, k| {
            const p = Premul.fromPixel(v);
            if (k == 0) try testing.expectEqual(was, v);
            if (format == .argb8888) try testing.expect(p.r <= p.a and p.g <= p.a and p.b <= p.a) else if (k != 0 and alpha != 0) try testing.expectEqual(@as(u8, 255), p.a);
            // Covered whole, it is what `over` gives, give or take the rounding.
            if (k == 255 and alpha != 0) {
                const want = Premul.fromPixel(over(format, was, color));
                for ([_]u8{ p.r, p.g, p.b, p.a }, [_]u8{ want.r, want.g, want.b, want.a }) |x, y| try testing.expect(@max(x, y) - @min(x, y) <= 1);
            }
        }
    }
}

test "a letter paints what blending each of its pixels paints, at every width and at the canvas's edges" {
    const w = 97;
    const h = 24;
    var prng: std.Random.DefaultPrng = .init(22);
    const rng = prng.random();
    var a: [w * h]u32 = undefined;
    var b: [w * h]u32 = undefined;
    var cov: [80 * 20]u8 = undefined;
    for (0..6000) |i| {
        const gw: u32 = @intCast(1 + i % 75);
        const gh = rng.intRangeAtMost(u32, 1, 20);
        const stride = gw + rng.uintLessThan(u32, 5);
        for (&cov) |*v| v.* = switch (rng.int(u2)) {
            0 => 0,
            1 => 255,
            else => rng.int(u8),
        };
        // Exactly as long as it must be.
        const mask = cov[0 .. stride * (gh - 1) + gw];
        for (&a) |*p| p.* = rng.int(u32);
        b = a;
        var c = Canvas.init(&b, w, h, if (i % 2 == 0) .argb8888 else .xrgb8888, .one);
        if (i % 3 == 0) c.clip = .sized(5, 3, 80, 15);
        const al: u8 = if (i % 4 < 2) 255 else rng.int(u8);
        const ink: Premul = .{ .a = al, .r = rng.uintAtMost(u8, al), .g = al, .b = rng.uintAtMost(u8, al) };
        const x = rng.intRangeAtMost(i32, -10, w);
        const y = rng.intRangeAtMost(i32, -10, h);
        c.mask(x, y, gw, gh, mask, stride, ink);
        for (0..gh) |row| for (0..gw) |col| {
            const px = x + @as(i32, @intCast(col));
            const py = y + @as(i32, @intCast(row));
            const v = mask[row * stride + col];
            if (v == 0 or al == 0 or px < c.clip.x0 or py < c.clip.y0 or px >= c.clip.x1 or py >= c.clip.y1) continue;
            const d = &a[@as(usize, @intCast(py)) * w + @as(usize, @intCast(px))];
            d.* = over(c.format, d.*, if (v == 255) ink else ink.scale(v));
        };
        try testing.expect(std.mem.eql(u32, &a, &b));
    }
}

test "a screen of cards keeps all its shadows, and the one drawn longest ago makes room" {
    const cache = try testing.allocator.create(PaintCache);
    defer testing.allocator.destroy(cache);
    cache.* = .{};
    var pixels: [120 * 90]u32 = undefined;
    var c = Canvas.init(&pixels, 120, 90, .argb8888, .one);
    c.cache = cache;
    const draw = struct {
        fn f(canvas: *Canvas, i: usize) void {
            canvas.shadowOf(.{ .x = 20, .y = 20, .w = 40, .h = 30 }, .{ .radius = 6, .exponent = 5, .fill = .white }, .{ .dx = @floatFromInt(i), .blur = 8, .color = .black });
        }
    }.f;
    const has = struct {
        fn f(canvas: *const Canvas, i: usize) bool {
            return canvas.shadowCached(.{ .x = 20, .y = 20, .w = 40, .h = 30 }, .{ .radius = 6, .exponent = 5, .fill = .white }, .{ .dx = @floatFromInt(i), .blur = 8, .color = .black });
        }
    }.f;
    const n = ShadowTiles.few;
    for (0..n) |i| draw(&c, i);
    for (0..n) |i| try testing.expect(has(&c, i));
    draw(&c, 0);
    draw(&c, n);
    try testing.expect(has(&c, 0) and !has(&c, 1) and has(&c, 2) and has(&c, n));
}

test "what drawing keeps is given back, and the same shadow and path are painted again" {
    var pixels: [2][300 * 200]u32 = undefined;
    const box: Rect = .{ .x = 20, .y = 20, .w = 260, .h = 150 };
    const shadow: Shadow = .{ .dy = 4, .blur = 12, .color = .black };
    for (&pixels, 0..) |*p, i| {
        @memset(p, 0xffffffff);
        var c = Canvas.init(p, 300, 200, .xrgb8888, .one);
        c.shadowOf(box, .{ .radius = 9, .exponent = 5, .fill = .white }, shadow);
        try testing.expect(c.shadowCached(box, .{ .radius = 9, .exponent = 5, .fill = .white }, shadow));
        try testing.expect(std.mem.findNone(u8, std.mem.asBytes(&canvas_mod.shared_cache.shadows.masks), &.{0}) != null);
        if (i == 0) {
            giveBack();
            try testing.expect(!c.shadowCached(box, .{ .radius = 9, .exponent = 5, .fill = .white }, shadow));
            // Whole pages of it are as at the start of the program: one byte everywhere, which one is up to the compiler.
            const masks = std.mem.asBytes(&canvas_mod.shared_cache.shadows.masks);
            const page = std.heap.pageSize();
            const from = std.mem.alignForward(usize, @intFromPtr(masks.ptr), page) - @intFromPtr(masks.ptr);
            try testing.expect(std.mem.allEqual(u8, masks[from..][0 .. masks.len - page * 2], masks[from]));
        }
    }
    try testing.expectEqualSlices(u32, &pixels[0], &pixels[1]);
}

test "a panel's big shadow at 200% is kept, and takes no card's place" {
    const cache = try testing.allocator.create(PaintCache);
    defer testing.allocator.destroy(cache);
    cache.* = .{};
    const pixels = try testing.allocator.alloc(u32, 900 * 700);
    defer testing.allocator.free(pixels);
    var c = Canvas.init(pixels, 900, 700, .xrgb8888, .{ .per120 = 240 });
    c.cache = cache;
    const style: BoxStyle = .{ .radius = 14, .fill = .white };
    const card: Rect = .{ .x = 20, .y = 20, .w = 40, .h = 30 };
    c.shadowOf(card, style, .{ .blur = 8, .color = .black });
    // Three panels' shadows, each further to the side: the last two are kept.
    const panel: Rect = .{ .x = 50, .y = 40, .w = 330, .h = 240 };
    const cast = struct {
        fn f(i: usize) Shadow {
            return .{ .dx = @floatFromInt(i), .dy = 8, .blur = 32, .color = .black };
        }
    }.f;
    for (0..3) |i| {
        c.shadowOf(panel, style, cast(i));
        try testing.expect(c.shadowCached(panel, style, cast(i)));
    }
    try testing.expect(c.shadowCached(card, style, .{ .blur = 8, .color = .black }));
    try testing.expect(!c.shadowCached(panel, style, cast(0)));
    // One of another size is the same but for its middle.
    try testing.expect(c.shadowCached(.{ .x = 9, .y = 30, .w = 371, .h = 215 }, style, cast(2)));
}

test "a menu that grows open has one shadow, at 100, 150 and 200%, not one for every size" {
    const cache = try testing.allocator.create(PaintCache);
    defer testing.allocator.destroy(cache);
    const pixels = try testing.allocator.alloc(u32, 480 * 700);
    defer testing.allocator.free(pixels);
    for ([_]u32{ 120, 180, 240 }) |per| {
        var c = Canvas.init(pixels, 480, 700, .xrgb8888, .{ .per120 = per });
        cache.* = .{};
        c.cache = cache;
        const style: BoxStyle = .{ .radius = 18, .fill = .white };
        const sh: Shadow = .{ .dy = 7, .blur = 22, .color = .black };
        c.shadowOf(.{ .x = 28, .y = 21, .w = 130, .h = 120 }, style, sh);
        for (0..8) |i| {
            const more: f32 = @floatFromInt(i * 7);
            try testing.expect(c.shadowCached(.{ .x = 28, .y = 21, .w = 130 + more, .h = 120 + 2 * more }, style, sh));
        }
    }
}

test "a picture's thin line stays when it is drawn small" {
    // One white row in 64, drawn 8 high: it was there or gone by where it lay.
    for (0..64) |line| {
        var from: [64 * 64]u32 = @splat(0xff000000);
        @memset(from[line * 64 ..][0..64], 0xffffffff);
        var px: [8 * 8]u32 = undefined;
        var c = testCanvas(&px, 8, 8, .xrgb8888, .one);
        c.image(.{ .w = 8, .h = 8 }, 0, 2, .{ .pixels = &from, .width = 64, .height = 64 }, 1);
        try testing.expectEqual(32, px[line / 8 * 8] & 0xff);
    }
}

test "a border goes from faint to sharp on any fill, and lets the fill through" {
    var px: [40 * 40]u32 = undefined;
    for ([_]u24{ 0x101116, 0x20222c, 0x000000, 0x3355cc, 0x888888, 0xffffff, 0xf1f3f8, 0xffcc00, 0x767676 }) |hex| {
        const fill = Color.hex(hex);
        try testing.expectEqual(Border{}, Border.on(fill, 0));
        try testing.expectEqual(Border{}, Border.lit(fill, std.math.nan(f32)));
        var before: f32 = 1;
        for ([_]f32{ 0.1, 0.2, 0.5, 1, 7 }) |strength| {
            // What is behind the box makes no difference.
            for ([_]Color{ .black, .white }) |behind| {
                var c = testCanvas(&px, 40, 40, .xrgb8888, .{ .per120 = 180 });
                c.clear(c.clip, behind);
                c.box(.{ .w = 26, .h = 26 }, .{ .radius = 6, .fill = fill, .border = .on(fill, strength) });
                const edge = Premul.fromPixel(px[20 * 40]).straight();
                const inside = Premul.fromPixel(px[20 * 40 + 1]).straight();
                try testing.expect(inside.eql(fill));
                const got = color_mod.contrast(edge, fill);
                try testing.expectApproxEqAbs(std.math.pow(f32, 3, @min(strength, 1)), got, 0.12);
                try testing.expect(got >= before - 0.001);
                if (behind.r == 1) before = got;
            }
        }
    }
}

test "an edge has the contrast it is asked for in the pixels, and no more than it takes" {
    var prng: std.Random.DefaultPrng = .init(24);
    const r = prng.random();
    var px: [6 * 6]u32 = undefined;
    for (0..3000) |n| {
        const fill: Color = if (n < 256) .hex(@intCast(n * 0x010101)) else .hex(r.int(u24));
        const strength = if (n < 256 or n % 7 == 0) 1 else 0.05 + r.float(f32);
        const wanted = std.math.pow(f32, 3, @min(strength, 1));
        const edge: Border = .on(fill, strength);
        var c = testCanvas(&px, 6, 6, .xrgb8888, .one);
        c.clear(c.clip, .black);
        c.box(.{ .w = 6, .h = 6 }, .{ .fill = fill, .border = edge });
        const inside = Premul.fromPixel(px[3 * 6 + 3]).straight();
        try testing.expectEqual(fill.pixel(), px[3 * 6 + 3]);
        try testing.expect(color_mod.contrast(Premul.fromPixel(px[3 * 6]).straight(), inside) >= wanted - 1e-4);
        // One step fainter falls short.
        var fainter = edge;
        fainter.color.a -= 1.0 / 255.0;
        c.box(.{ .w = 6, .h = 6 }, .{ .fill = fill, .border = fainter });
        try testing.expect(color_mod.contrast(Premul.fromPixel(px[3 * 6]).straight(), inside) < wanted);
    }
    // A see-through fill over what is known: the edge is worked out from what is seen of both.
    for (0..2000) |n| {
        const fill = Color.hex(r.int(u24)).withAlpha(if (n % 2 == 0) 0.88 else r.float(f32));
        const behind: Color = switch (n % 5) {
            0 => .black,
            1 => .white,
            else => .hex(r.int(u24)),
        };
        var c = testCanvas(&px, 6, 6, .argb8888, .one);
        c.clear(c.clip, behind);
        c.box(.{ .w = 6, .h = 6 }, .{ .fill = fill, .border = .on(fill.on(behind), 1) });
        const inside = Premul.fromPixel(px[3 * 6 + 3]).straight();
        try testing.expect(inside.eql(fill.on(behind)));
        // Rounded twice, so a hundredth may be lost at most in the light ones, and four in near black.
        try testing.expect(color_mod.contrast(Premul.fromPixel(px[3 * 6]).straight(), inside) >= 2.95);
    }
    // Not a colour, or not on the scale: something is drawn, and nothing stops.
    for ([_]f32{ std.math.nan(f32), std.math.inf(f32), -3, 9 }) |odd| {
        const a = Border.lit(.{ .r = odd, .g = 0.2, .b = 0.2, .a = 1 }, 0.5).color.a;
        try testing.expect(a >= 0 and a <= 1);
    }
}

test "a big symbol is drawn, sharp or not, whatever its size" {
    const w = 640;
    const pixels = try testing.allocator.alloc(u32, w * w);
    defer testing.allocator.free(pixels);
    const other = try testing.allocator.alloc(u32, w * w);
    defer testing.allocator.free(other);
    const box = [_][2]f32{ .{ 2, 2 }, .{ 22, 2 }, .{ 22, 22 }, .{ 2, 22 } };
    // At 505 the room for a line that moves is already more than 512; at 680 so is the box itself.
    for ([_]f32{ 480, 505, 511, 600, 680 }) |size| for ([_]f32{ 0, 0.5, 1 }) |sharp| {
        var c = testCanvas(pixels, w, w, .argb8888, .one);
        @memset(pixels, 0);
        const rect: Rect = .{ .x = 9.3, .y = 12.6, .w = size, .h = size };
        c.symbol(rect, .{ 24, 24 }, &box, &.{4}, .{ .fill = .white, .sharp = sharp });
        var sum: u64 = 0;
        for (pixels) |p| sum += p >> 24;
        const side = size * 20 / 24;
        try testing.expectApproxEqAbs(side * side, @as(f32, @floatFromInt(sum)) / 255, side * 4);
        // In the right place: the first and last rows and columns.
        const first: usize = @trunc(@round(9.3 + size * 2 / 24));
        const last: usize = @trunc(@round(9.3 + size * 22 / 24));
        try testing.expect(pixels[300 * w + first + 1] == 0xffffffff and pixels[300 * w + last - 2] == 0xffffffff);
        try testing.expect(pixels[300 * w + first - 2] == 0 and pixels[300 * w + last + 1] == 0);
        // A part of it is the same.
        var part = c;
        part.pixels = other;
        part.clip = .sized(30, 31, 400, 77);
        @memset(other, 0);
        part.symbol(rect, .{ 24, 24 }, &box, &.{4}, .{ .fill = .white, .sharp = sharp });
        for (31..108) |y| try testing.expectEqualSlices(u32, pixels[y * w + 30 ..][0..400], other[y * w + 30 ..][0..400]);
    };
}

test "a lit border shines most at the top of a dark box, and is darkest at the bottom of a light one" {
    var px: [30 * 30]u32 = undefined;
    for ([_]u24{ 0x20222c, 0xffffff }) |hex| {
        const fill = Color.hex(hex);
        const style: BoxStyle = .{ .radius = 7, .exponent = 2.378, .fill = fill, .border = .lit(fill, 0.6) };
        var c = testCanvas(&px, 30, 30, .argb8888, .one);
        c.box(.{ .w = 30, .h = 30 }, style);
        var last: f32 = if (hex == 0xffffff) 1 else 100;
        for ([_]usize{ 0, 10, 20, 29 }) |y| {
            const at = if (y == 0 or y == 29) y * 30 + 15 else y * 30;
            const now = color_mod.contrast(Premul.fromPixel(px[at]).straight(), fill);
            try testing.expect(if (hex == 0xffffff) now > last else now < last);
            last = now;
        }
        // Where it moves, it is drawn another way: the same at whole pixels.
        var other: [30 * 30]u32 = undefined;
        var b = testCanvas(&other, 30, 30, .argb8888, .one);
        b.boxBetween(.{ .w = 30, .h = 30 }, style, null);
        try testing.expectEqualSlices(u32, &px, &other);
        // Cut to a part, the part is the same.
        @memset(&other, 0);
        b.clip = .sized(3, 0, 11, 29);
        b.box(.{ .w = 30, .h = 30 }, style);
        for (0..29) |y| try testing.expectEqualSlices(u32, px[y * 30 + 3 ..][0..11], other[y * 30 + 3 ..][0..11]);
    }
}

/// A window with a bar in it, and a line under it, as a symbol on a field of 24.
const test_symbol = [_][2]f32{ .{ 3, 4 }, .{ 21, 4 }, .{ 21, 17 }, .{ 3, 17 }, .{ 3, 4 }, .{ 9, 4 }, .{ 9, 17 }, .{ 6, 21 }, .{ 18, 21 } };

const test_symbol_ends = [_]u32{ 5, 7, 9 };

test "a sharp symbol has nothing between full and clear on its straight lines, at every scale and place" {
    var px: [80 * 80]u32 = undefined;
    var first: [80 * 80]u32 = undefined;
    for ([_]u32{ 120, 135, 150, 165, 180, 210, 240, 300 }) |per| for ([_]f32{ 14, 16, 20, 24 }) |size| {
        var places: usize = 0;
        for ([_][2]f32{ .{ 4, 4 }, .{ 4.1, 3.93 }, .{ 4.3, 4.2 } }) |at| {
            var c = testCanvas(&px, 80, 80, .argb8888, .{ .per120 = per });
            @memset(&px, 0);
            c.symbol(.{ .x = at[0], .y = at[1], .w = size, .h = size }, .{ 24, 24 }, &test_symbol, &test_symbol_ends, .{ .stroke = .white, .stroke_width = size / 24 * 1.75, .sharp = 1 });
            // Along the middle of the left side, and up through the bar and the line below.
            var lines: [2]usize = @splat(0);
            const k = c.scale.factor() * size / 24;
            const row: usize = @trunc((at[1] * c.scale.factor()) + 10.5 * k);
            const column: usize = @trunc((at[0] * c.scale.factor()) + 15 * k);
            for (0..80) |i| for ([_]u32{ px[row * 80 + i], px[i * 80 + column] }, &lines) |p, *n| {
                try testing.expect(p == 0 or p == 0xffffffff);
                n.* += @intFromBool(p != 0);
            };
            // Three upright lines and three level ones, equally thick.
            const thick: usize = @trunc(wholeWidth(size / 24 * 1.75 * c.scale.factor()));
            try testing.expectEqual([2]usize{ 3 * thick, 3 * thick }, lines);
            // A place that rounds to the same pixel gives the same picture.
            const near = @round(at[0] * c.scale.factor()) == @round(4 * c.scale.factor()) and @round(at[1] * c.scale.factor()) == @round(4 * c.scale.factor());
            if (places == 0) first = px else if (near) try testing.expectEqualSlices(u32, &first, &px);
            places += 1;
        }
    };
}

test "a sharp path stays within its reach, is the same cut or whole, and as before when it isn't sharp" {
    var prng: std.Random.DefaultPrng = .init(77);
    const r = prng.random();
    const w = 90;
    var a: [w * w]u32 = undefined;
    var b: [w * w]u32 = undefined;
    var points: [24][2]f32 = undefined;
    for (0..1500) |round| {
        // Steps along one axis or the other: many lines close together, and more than a grid has room for.
        const n = 2 + r.uintLessThan(usize, points.len - 1);
        points[0] = .{ r.float(f32) * 24, r.float(f32) * 24 };
        for (points[1..n], 0..) |*p, i| {
            p.* = points[i];
            p[r.uintLessThan(usize, 2)] = r.float(f32) * 24;
            if (r.uintLessThan(u8, 5) == 0) p.* = .{ r.float(f32) * 24, r.float(f32) * 24 };
        }
        if (round % 50 == 0) points[r.uintLessThan(usize, n)][0] = std.math.nan(f32);
        const ends = [_]u32{ @intCast(n / 2), @intCast(n) };
        const rect: Rect = .{ .x = 8 + r.float(f32) * 9, .y = 8 + r.float(f32) * 9, .w = 6 + r.float(f32) * 24, .h = 6 + r.float(f32) * 24 };
        var style: PathStyle = .{ .stroke = .white, .stroke_width = r.float(f32) * 3, .closed = r.boolean(), .sharp = r.float(f32) };
        if (r.boolean()) style.fill = .hexAlpha(0xff8800, 0.7);
        if (r.uintLessThan(u8, 4) == 0) style.stroke = .transparent;
        var c = testCanvas(&a, w, w, .argb8888, .{ .per120 = 120 + r.uintLessThan(u32, 121) });
        @memset(&a, 0);
        c.symbol(rect, .{ 24, 24 }, points[0..n], &ends, style);
        const reach = rect.cover(c.scale, style.reach(c.scale));
        for (a, 0..) |p, i| if (p != 0) {
            const x: i32 = @intCast(i % w);
            const y: i32 = @intCast(i / w);
            try testing.expect(x >= reach.x0 and x < reach.x1 and y >= reach.y0 and y < reach.y1);
        };
        // The canvas cuts there, so that says little. No point goes further than there is room for.
        const from = mapping(c.scale, rect, .{ 24, 24 }, reach);
        const to = from.sharpened(points[0..n], &ends, style.closed, style.stroke_width * c.scale.factor(), 1);
        for (points[0..n]) |p| for (from.apply(p), to.apply(p)) |was, now| {
            if (was == was) try testing.expect(@abs(now - was) <= 1.51);
        };
        // A part of it.
        var part = c;
        part.pixels = &b;
        part.clip = .sized(r.intRangeLessThan(i32, 0, 40), r.intRangeLessThan(i32, 0, 40), 20, 20);
        @memset(&b, 0);
        part.symbol(rect, .{ 24, 24 }, points[0..n], &ends, style);
        for (0..w * w) |i| {
            const x: i32 = @intCast(i % w);
            const y: i32 = @intCast(i / w);
            const in = x >= part.clip.x0 and x < part.clip.x1 and y >= part.clip.y0 and y < part.clip.y1;
            try testing.expectEqual(if (in) a[i] else 0, b[i]);
        }
        style.sharp = 0;
        @memset(&a, 0);
        c.symbol(rect, .{ 24, 24 }, points[0..n], &ends, style);
        @memset(&b, 0);
        var plain = c;
        plain.pixels = &b;
        if (!style.fill.isClear()) plain.path(rect, .{ 24, 24 }, points[0..n], &ends, style.fill);
        if (!style.stroke.isClear()) plain.stroke(rect, .{ 24, 24 }, points[0..n], &ends, style.closed, style.stroke_width, style.stroke);
        try testing.expectEqualSlices(u32, &b, &a);
    }
}

test "a circle of few pieces has clear edges on all four sides, wherever it begins" {
    const w = 40;
    var first: [w * w]u32 = undefined;
    var px: [w * w]u32 = undefined;
    // An open line that comes back. At 17 pixels its left and right sides go opposite ways.
    for ([_]usize{ 24, 40 }) |pieces| for ([_]f32{ 16, 17 }) |size| for ([_]u32{ 120, 150, 180, 240 }) |scale| for (0..4) |side| {
        var room: [41][2]f32 = undefined;
        const points = room[0 .. pieces + 1];
        for (points, 0..) |*p, i| {
            const at = @as(f32, @floatFromInt((i + side * pieces / 4) % pieces)) / @as(f32, @floatFromInt(pieces)) * std.math.tau;
            p.* = .{ 12 + 9 * @cos(at), 12 + 9 * @sin(at) };
        }
        const into = if (side == 0) &first else &px;
        var c = testCanvas(into, w, w, .argb8888, .{ .per120 = scale });
        @memset(into, 0);
        c.symbol(.{ .x = 1, .y = 1, .w = size, .h = size }, .{ 24, 24 }, points, &.{@intCast(points.len)}, .{ .stroke = .white, .stroke_width = 1.75 * size / 24, .sharp = 0.5 });
        // Where its two ends meet they smooth each other's edge a little.
        for (first, into) |a, b| try testing.expect(@abs(@as(i32, @intCast(a >> 24)) - @as(i32, @intCast(b >> 24))) <= 16);
        // From the middle out, each way, some pixel is the line's alone.
        const middle: usize = @trunc((1 + size / 2) * c.scale.factor());
        for ([_][2]i32{ .{ 1, 0 }, .{ -1, 0 }, .{ 0, 1 }, .{ 0, -1 } }) |way| {
            var most: u32 = 0;
            for (0..middle) |far| {
                const x: usize = @intCast(@as(i32, @intCast(middle)) + way[0] * @as(i32, @intCast(far)));
                const y: usize = @intCast(@as(i32, @intCast(middle)) + way[1] * @as(i32, @intCast(far)));
                most = @max(most, into[y * w + x] >> 24);
            }
            try testing.expect(most >= 180);
        }
    };
}

test "a path in several squares is the path in one, and any part of it the same" {
    const w = 1300;
    const px = try testing.allocator.alloc(u32, w * w);
    defer testing.allocator.free(px);
    const other = try testing.allocator.alloc(u32, w * w);
    defer testing.allocator.free(other);
    // A ring: its hole has to stay one across the squares.
    var ring: [400][2]f32 = undefined;
    for (&ring, 0..) |*p, i| {
        const a = @as(f32, @floatFromInt(i % 200)) / 200 * 2 * std.math.pi;
        p.* = if (i < 200) .{ 12 + 11 * @cos(a), 12 + 11 * @sin(a) } else .{ 12 + 5 * @cos(-a), 12 + 5 * @sin(-a) };
    }
    @memset(px, 0xff000000);
    var c: Canvas = .init(px, w, w, .xrgb8888, .one);
    c.tone = .plain;
    const rect: Rect = .{ .x = 3.4, .y = 5.7, .w = 1240, .h = 1240 };
    c.path(rect, .{ 24, 24 }, &ring, &.{ 200, 400 }, .white);
    var sum: f64 = 0;
    for (px) |p| sum += @floatFromInt(p & 0xff);
    const k = 1240.0 / 24.0;
    try testing.expectApproxEqRel(std.math.pi * (121.0 - 25.0) * k * k, sum / 255, 0.001);
    // No seam where two squares meet: along the ring's middle all is white.
    for (0..720) |i| {
        const a = @as(f32, @floatFromInt(i)) / 720 * 2 * std.math.pi;
        const x: usize = @trunc(3.4 + (12 + 8 * @cos(a)) * k);
        const y: usize = @trunc(5.7 + (12 + 8 * @sin(a)) * k);
        try testing.expectEqual(@as(u32, 0xffffffff), px[y * w + x]);
    }
    try testing.expectEqual(@as(u32, 0xff000000), px[625 * w + 625]);
    @memset(other, 0xff000000);
    c.pixels = other;
    c.clip = .sized(480, 500, 300, 90);
    c.path(rect, .{ 24, 24 }, &ring, &.{ 200, 400 }, .white);
    for (500..590) |y| try testing.expectEqualSlices(u32, px[y * w + 480 ..][0..300], other[y * w + 480 ..][0..300]);
}

test "a line is as heavy as it is thick, down to a hairline" {
    var px: [40 * 40]u32 = undefined;
    for ([_]f32{ 0.2, 0.5, 0.8, 1, 1.4, 2, 5 }) |width| for ([_]f32{ 0, 0.3, 0.5 }) |at| {
        var c = testCanvas(&px, 40, 40, .xrgb8888, .one);
        c.tone = .plain;
        c.stroke(.{ .w = 40, .h = 40 }, .{ 40, 40 }, &.{ .{ -9, 20 + at }, .{ 49, 20 + at } }, &.{2}, false, width, .white);
        var sum: f32 = 0;
        for (0..40) |y| sum += @floatFromInt(px[y * 40 + 20] & 0xff);
        try testing.expectApproxEqAbs(width, sum / 255, 0.012);
    };
}

test "a sharp circle's four sides are as clear as a square's, however finely it is cut" {
    var px: [40 * 40]u32 = undefined;
    for ([_]usize{ 48, 90, 300 }) |n| for ([_]f32{ 14, 16, 20, 24 }) |size| {
        var points: [300][2]f32 = undefined;
        for (points[0..n], 0..) |*p, i| {
            const a = @as(f32, @floatFromInt(i)) / @as(f32, @floatFromInt(n)) * 2 * std.math.pi;
            p.* = .{ 12 + 9 * @cos(a), 12 + 9 * @sin(a) };
        }
        var c = testCanvas(&px, 40, 40, .xrgb8888, .one);
        c.tone = .plain;
        c.symbol(.{ .x = 6, .y = 6, .w = size, .h = size }, .{ 24, 24 }, points[0..n], &.{@intCast(n)}, .{ .stroke = .white, .stroke_width = 1, .closed = true, .sharp = 1 });
        // Through the middle both ways: two clear pixels each, and next to nothing beside them.
        const middle: usize = @trunc(6 + size / 2);
        for (0..2) |way| {
            var clear: usize = 0;
            for (0..40) |i| {
                const v = (if (way == 0) px[middle * 40 + i] else px[i * 40 + middle]) & 0xff;
                clear += @intFromBool(v > 225);
                try testing.expect(v > 225 or v < 40);
            }
            try testing.expectEqual(@as(usize, 2), clear);
        }
    };
}

test "a shadow of any size, from the mask of another, is the one worked out in full" {
    const width = 720;
    const height = 560;
    const cache = try testing.allocator.create(PaintCache);
    defer testing.allocator.destroy(cache);
    cache.* = .{};
    const with = try testing.allocator.alloc(u32, width * height);
    defer testing.allocator.free(with);
    const without = try testing.allocator.alloc(u32, width * height);
    defer testing.allocator.free(without);
    var reused: usize = 0;
    for ([_]u32{ 120, 150, 240 }) |per| for ([_]f32{ 2, 3.3 }) |e| for ([_]f32{ 0, 1 }) |fill| for ([_]f32{ 0, 8, 20 }) |blur| {
        var c = Canvas.init(with, width, height, .argb8888, .{ .per120 = per });
        c.cache = cache;
        cache.shadows.tiles = @splat(.{});
        const style: BoxStyle = .{ .fill = .hexAlpha(0xffffff, fill), .radius = 14, .exponent = e };
        const sh: Shadow = .{ .dx = -0.5, .dy = 8, .blur = blur, .spread = if (e == 2) 0 else 0.5, .color = .black };
        for ([_][2]f32{ .{ 270, 170 }, .{ 271, 171 }, .{ 255, 190 }, .{ 236, 163 }, .{ 200, 140 }, .{ 60, 61 }, .{ 30, 200 } }, 0..) |size, i| {
            const rect: Rect = .{ .x = 30, .y = 30, .w = size[0], .h = size[1] };
            @memset(with, 0);
            @memset(without, 0);
            // Some only in part, across the middle.
            c.clip = if (i % 3 == 2) .{ .x0 = 40, .y0 = 20, .x1 = 330, .y1 = 420 } else c.whole();
            var plain = c;
            plain.cache = null;
            plain.pixels = without;
            if (c.shadowCached(rect, style, sh)) reused += 1;
            c.shadowOf(rect, style, sh);
            plain.shadowOf(rect, style, sh);
            try testing.expectEqualSlices(u32, without, with);
        }
    };
    try testing.expect(reused > 60);
}

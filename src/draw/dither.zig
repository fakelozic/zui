//! Ordered dither: light drawn as dots in the order of a 4×4 Bayer matrix, the look of tally's
//! keys. Where the light is strong most dots are on; where it is faint only a few, in a fixed,
//! even pattern, never noise. Three uses, each a function of the time `t` (0 to 1) so an app can
//! animate it:
//!
//! - `burst`: a press. Light runs out from where the finger touched, inside a box's shape, and
//!   fades (tally's press, from its 300 ms burst).
//! - `glow`: a press with no box to fill. Dots gather round a label's own strokes and dissolve.
//!   `near` comes from the label's coverage, blurred (`blurAlpha`).
//! - `wipe`: clearing. A band sweeps down a rectangle; above it, `under` covers what was drawn
//!   there, dot by dot, with a line of `edge` dots at the front. With `round` the dots are discs
//!   that shrink away (a dot-matrix look).
//!
//! **Pixels.** Dots sit on a grid of `dot` logical pixels anchored at the buffer's top-left
//! corner, in whole device pixels, so they stay crisp at any scale. A dot is on or off as a whole
//! (decided at its centre), so, as for the rest of the canvas, every pixel depends only on the call
//! and the pixel, never on the clip: a redraw clipped to a dirty rectangle gives the pixels of a
//! full one (tested).

const std = @import("std");
const canvas_mod = @import("canvas.zig");
const color_mod = @import("color.zig");
const geom = @import("geom.zig");

const Canvas = canvas_mod.Canvas;
const Color = color_mod.Color;
const Premul = color_mod.Premul;
const Rect = geom.Rect;
const DeviceRect = geom.DeviceRect;
const Scale = geom.Scale;

/// The 4×4 Bayer matrix: the order in which dots turn on as the light grows.
pub const bayer = [4][4]u8{ .{ 0, 8, 2, 10 }, .{ 12, 4, 14, 6 }, .{ 3, 11, 1, 9 }, .{ 15, 7, 13, 5 } };

/// The light a dot at grid cell (`ix`, `iy`) needs to be on: (rank + 0.5) / 16.
pub fn threshold(ix: i32, iy: i32) f32 {
    return (@as(f32, @floatFromInt(bayer[@intCast(iy & 3)][@intCast(ix & 3)])) + 0.5) / 16;
}

/// The dot size in whole device pixels for `logical` pixels at `scale`: 1 to 16,384.
pub fn cellPx(scale: Scale, logical: f32) i32 {
    return @intFromFloat(@round(std.math.clamp(scale.px(logical), 1, 1 << 14)));
}

/// Light running out from a touch, inside a box.
pub const Burst = struct {
    /// Where the finger touched, logical pixels.
    from: [2]f32,
    /// 0 at the touch, 1 when it is gone.
    t: f32,
    /// The light's colour (its alpha is multiplied by `alpha`).
    color: Color,
    /// The dot size, logical pixels.
    dot: f32 = 2,
    /// How strong a lit dot is.
    alpha: f32 = 0.55,
};

/// Draws a press's light inside the box `rect` (corners `radius`, `exponent`, as `Canvas.box`).
/// The light reaches out with an ease-out over the box's longer side and fades with `t`; past
/// `t = 1` nothing is drawn.
pub fn burst(c: *Canvas, rect: Rect, radius: f32, exponent: f32, b: Burst) void {
    if (!(b.t < 1) or !(b.t >= 0)) return;
    const shape = c.shapeOf(rect, radius, exponent);
    const area = c.bounds(rect.snap(c.scale));
    if (area.isEmpty()) return;
    const w = area.width();
    if (w > max_row) return burstPlain(c, rect, radius, exponent, b);
    const k = c.scale.factor();
    const span = 2 * @max(shape.hw, shape.hh);
    const ease = 1 - std.math.pow(f32, 1 - b.t, 3);
    const reach = span * (0.22 + 0.72 * ease);
    const ox = b.from[0] * k;
    const oy = b.from[1] * k;
    const fade = (1 - b.t) * 0.9;
    // `fillRect` worked this out again for every dot.
    const ink = b.color.withAlpha(b.color.a * b.alpha).premultiplied();
    if (ink.a == 0) return;
    // A row of cells at a time: which dots are lit (each decided as before, at its centre),
    // as a row of coverage, 255 under a lit dot and 0 elsewhere; then each pixel row of the
    // cells takes it in one `maskRow`, which blends a 255 exactly as `fillRect` does and
    // leaves a 0 alone.
    var lit: [max_row]u8 = undefined;
    const size = cellPx(c.scale, b.dot);
    const half = @as(f32, @floatFromInt(size)) / 2;
    const ix0 = @divFloor(area.x0, size);
    const ix1 = @divFloor(area.x1 - 1, size) + 1;
    var iy = @divFloor(area.y0, size);
    const iy1 = @divFloor(area.y1 - 1, size) + 1;
    while (iy < iy1) : (iy += 1) {
        const y0 = iy * size;
        const cy = @as(f32, @floatFromInt(y0)) + half;
        var any = false;
        var ix = ix0;
        while (ix < ix1) : (ix += 1) {
            const x0 = ix * size;
            const cx = @as(f32, @floatFromInt(x0)) + half;
            // Written as `burstPlain` skips, so a NaN decides the same way.
            const on = !(shape.distance(cx, cy) > 0) and
                !((1 - std.math.hypot(cx - ox, cy - oy) / reach) * fade <= threshold(ix, iy));
            const from: usize = @intCast(@max(x0, area.x0) - area.x0);
            const to: usize = @intCast(@min(x0 + size, area.x1) - area.x0);
            @memset(lit[from..to], if (on) 255 else 0);
            any = any or on;
        }
        if (!any) continue;
        var y = @max(y0, area.y0);
        while (y < @min(y0 + size, area.y1)) : (y += 1) {
            const line = c.pixels[@as(usize, @intCast(y)) * c.stride ..][@intCast(area.x0)..@intCast(area.x1)];
            canvas_mod.maskRow(c.format, line, lit[0..w], ink);
        }
    }
}

/// The widest `burst` row that takes the row-at-a-time path, in device pixels.
const max_row = 4096;

/// `burst` a dot at a time, as it was: for rows wider than `max_row`, and for the tests.
fn burstPlain(c: *Canvas, rect: Rect, radius: f32, exponent: f32, b: Burst) void {
    if (!(b.t < 1) or !(b.t >= 0)) return;
    const shape = c.shapeOf(rect, radius, exponent);
    const area = c.bounds(rect.snap(c.scale));
    if (area.isEmpty()) return;
    const k = c.scale.factor();
    const span = 2 * @max(shape.hw, shape.hh);
    const ease = 1 - std.math.pow(f32, 1 - b.t, 3);
    const reach = span * (0.22 + 0.72 * ease);
    const ox = b.from[0] * k;
    const oy = b.from[1] * k;
    const fade = (1 - b.t) * 0.9;
    const ink = b.color.withAlpha(b.color.a * b.alpha);
    var it = Cells.init(area, cellPx(c.scale, b.dot));
    while (it.next()) |cell| {
        if (shape.distance(cell.cx, cell.cy) > 0) continue;
        const far = std.math.hypot(cell.cx - ox, cell.cy - oy) / reach;
        const light = (1 - far) * fade;
        if (light <= threshold(cell.ix, cell.iy)) continue;
        c.fillRect(cell.rect.meet(area), ink);
    }
}

/// Dots round a label's strokes.
pub const Glow = struct {
    /// 0 at the touch, 1 when it is gone.
    t: f32,
    /// The dots' colour (its alpha is multiplied by `alpha`).
    color: Color,
    /// The dot size, logical pixels.
    dot: f32 = 2,
    /// How strong a lit dot is.
    alpha: f32 = 0.42,
    /// How much `near` is boosted before it is compared with the matrix: a blurred thin stroke is
    /// faint, and the light should still be full beside it.
    gain: f32 = 2.4,
};

/// Draws dots over `area` (device pixels) where `near` (one byte per device pixel of `area`, row
/// by row: 255 on a stroke, 0 far from one) says a label is close. They dissolve as `t` goes to 1.
pub fn glow(c: *Canvas, area: DeviceRect, near: []const u8, g: Glow) void {
    if (!(g.t < 1) or !(g.t >= 0)) return;
    const w = area.width();
    const h = area.height();
    if (w == 0 or h == 0 or near.len < @as(usize, w) * h) return;
    const where = c.bounds(area);
    if (where.isEmpty()) return;
    const fade = std.math.pow(f32, 1 - g.t, 1.2);
    const ink = g.color.withAlpha(g.color.a * g.alpha);
    var it = Cells.init(where, cellPx(c.scale, g.dot));
    while (it.next()) |cell| {
        // The cell's centre pixel, kept inside the area.
        const px = std.math.clamp(@as(i32, @intFromFloat(@floor(cell.cx))) - area.x0, 0, @as(i32, @intCast(w)) - 1);
        const py = std.math.clamp(@as(i32, @intFromFloat(@floor(cell.cy))) - area.y0, 0, @as(i32, @intCast(h)) - 1);
        const n = @as(f32, @floatFromInt(near[@as(usize, @intCast(py)) * w + @as(usize, @intCast(px))])) / 255;
        if (n <= 0) continue;
        const light = @min(1, n * g.gain) * fade;
        if (light <= threshold(cell.ix, cell.iy)) continue;
        c.fillRect(cell.rect.meet(where), ink);
    }
}

/// A clearing sweep.
pub const Wipe = struct {
    /// 0: nothing covered yet; 1: all of it.
    t: f32,
    /// What covers: the colour under what is being cleared, usually the background.
    under: Color,
    /// The line of dots at the front.
    edge: Color,
    /// The dot size, logical pixels.
    dot: f32 = 2,
    /// Discs that shrink away instead of squares that go at once.
    round: bool = false,
    /// The sweep's depth, as a share of the height: how far behind the front the last dots go.
    band: f32 = 0.45,
};

/// Covers `rect` with `under` as the sweep passes, top to bottom (`t` from 0 to 1), with a line
/// of `edge` dots along its front.
pub fn wipe(c: *Canvas, rect: Rect, w: Wipe) void {
    if (!(w.t > 0)) return;
    // No depth: every row goes at once, as the front passes it.
    const band = if (w.band > 0) w.band else 1e-6;
    const box = rect.snap(c.scale);
    const area = c.bounds(box);
    if (area.isEmpty()) return;
    const cell = cellPx(c.scale, w.dot);
    const top: f32 = @floatFromInt(box.y0);
    const height: f32 = @floatFromInt(@max(box.height(), 1));
    const under = w.under.premultiplied();
    const t = @min(w.t, 1);
    var it = Cells.init(area, cell);
    var row_y: i32 = std.math.minInt(i32);
    var row_d: f32 = 0;
    while (it.next()) |cl| {
        if (cl.rect.y0 != row_y) {
            row_y = cl.rect.y0;
            row_d = (t * (1 + band) - (cl.cy - top) / height) / band;
            // A whole row behind the band: one span.
            if (row_d >= 1) {
                c.fillRect(area.meet(.{ .x0 = area.x0, .y0 = cl.rect.y0, .x1 = area.x1, .y1 = cl.rect.y1 }), w.under);
                it.skipRow();
                continue;
            }
        }
        const d = row_d;
        if (d <= 0) continue;
        const b = threshold(cl.ix, cl.iy);
        const r = cl.rect.meet(area);
        if (d > b) {
            c.fillRect(r, w.under);
            continue;
        }
        const left = b - d;
        if (w.round and left < 0.25) {
            // A disc of the content left, shrinking to nothing at the threshold.
            disc(c, r, cl.cx, cl.cy, @as(f32, @floatFromInt(cell)) / 2 * left / 0.25, under, true);
        }
        // The front: every other dot just before it goes lights in the edge colour.
        if (left <= 0.09 and ((cl.ix + cl.iy) & 1) == 0) {
            const ink = w.edge.withAlpha(w.edge.a * std.math.clamp(0.85 - left * 5, 0, 1));
            if (w.round) disc(c, r, cl.cx, cl.cy, @as(f32, @floatFromInt(cell)) * 0.42, ink.premultiplied(), false) else c.fillRect(r, ink);
        }
    }
}

/// Paints the pixels of `r` (already cut to the clip) inside a disc of `radius` at (`cx`, `cy`),
/// or with `outside`, the ones outside it. Hard-edged, decided at each pixel's centre, as the
/// square dots are.
fn disc(c: *Canvas, r: DeviceRect, cx: f32, cy: f32, radius: f32, p: Premul, outside: bool) void {
    if (p.a == 0) return;
    const r2 = radius * radius;
    var y = r.y0;
    while (y < r.y1) : (y += 1) {
        const dy = @as(f32, @floatFromInt(y)) + 0.5 - cy;
        var x = r.x0;
        while (x < r.x1) : (x += 1) {
            const dx = @as(f32, @floatFromInt(x)) + 0.5 - cx;
            const in = dx * dx + dy * dy <= r2;
            if (in != outside) c.blendAt(@intCast(x), @intCast(y), p);
        }
    }
}

/// The grid cells that meet `area`, row by row.
const Cells = struct {
    area: DeviceRect,
    size: i32,
    ix0: i32,
    ix: i32,
    iy: i32,
    ix1: i32,
    iy1: i32,

    const Cell = struct { ix: i32, iy: i32, rect: DeviceRect, cx: f32, cy: f32 };

    fn init(area: DeviceRect, size: i32) Cells {
        const ix0 = @divFloor(area.x0, size);
        const iy0 = @divFloor(area.y0, size);
        return .{ .area = area, .size = size, .ix0 = ix0, .ix = ix0, .iy = iy0, .ix1 = @divFloor(area.x1 - 1, size) + 1, .iy1 = @divFloor(area.y1 - 1, size) + 1 };
    }

    fn next(it: *Cells) ?Cell {
        if (it.ix >= it.ix1) {
            it.ix = it.ix0;
            it.iy += 1;
        }
        if (it.iy >= it.iy1) return null;
        const ix = it.ix;
        it.ix += 1;
        const x0 = ix * it.size;
        const y0 = it.iy * it.size;
        const half = @as(f32, @floatFromInt(it.size)) / 2;
        return .{
            .ix = ix,
            .iy = it.iy,
            .rect = .{ .x0 = x0, .y0 = y0, .x1 = x0 + it.size, .y1 = y0 + it.size },
            .cx = @as(f32, @floatFromInt(x0)) + half,
            .cy = @as(f32, @floatFromInt(y0)) + half,
        };
    }

    /// Goes on with the next row.
    fn skipRow(it: *Cells) void {
        it.ix = it.ix1;
    }
};

/// Blurs the alpha of `src` (premultiplied `u32` pixels, `w` × `h`, tightly packed) into `out`
/// (`w * h` bytes), close to a Gaussian of `sigma` device pixels: three box blurs, each across then
/// down (the central limit theorem). `scratch` holds `w * h` bytes. Pixels past the edges count as
/// clear. This is how a label's strokes become `glow`'s `near`.
pub fn blurAlpha(src: []const u32, w: usize, h: usize, sigma: f32, out: []u8, scratch: []u8) void {
    const n = w * h;
    std.debug.assert(src.len >= n and out.len >= n and scratch.len >= n);
    for (src[0..n], out[0..n]) |p, *o| o.* = @truncate(p >> 24);
    if (!(sigma > 0) or n == 0) return;
    const box: Box = .of(sigma);
    for (0..3) |_| {
        boxPass(out[0..n], scratch[0..n], w, h, box, true);
        boxPass(scratch[0..n], out[0..n], w, h, box, false);
    }
}

/// One of the three boxes that together blur like a Gaussian: the pixels up to `radius` away count
/// whole and the one past them, on each side, for `part` of a pixel, so its width follows sigma
/// without steps (Gwosdek, Grewenig, Bruhn and Weickert: "Theoretical Foundations of Gaussian
/// Convolution by Extended Box Filtering", 2011).
const Box = struct {
    radius: usize,
    part: f32,

    fn of(sigma: f32) Box {
        // Past this nothing is left to see of any mask, and the sums below stay exact.
        const s: f64 = @min(sigma, 1 << 14);
        const v = s * s / 3;
        const r = @floor((@sqrt(12 * v + 1) - 1) / 2);
        // The box's variance, (r (r + 1) (2 r + 1) / 3 + 2 part (r + 1)²) / (2 r + 1 + 2 part), is v.
        const part = (2 * r + 1) * (3 * v - r * (r + 1)) / (6 * ((r + 1) * (r + 1) - v));
        return .{ .radius = @intFromFloat(r), .part = @floatCast(std.math.clamp(part, 0, 1)) };
    }
};

/// One blur of `box` along rows (`across`) or columns, `from` into `to`. A running sum, so each
/// pixel costs the same whatever the radius.
fn boxPass(from: []const u8, to: []u8, w: usize, h: usize, box: Box, across: bool) void {
    const len = if (across) w else h;
    const lines = if (across) h else w;
    const step: usize = if (across) 1 else w;
    const radius = box.radius;
    const each = 1 / (@as(f32, @floatFromInt(2 * radius + 1)) + 2 * box.part);
    const ends = each * box.part;
    for (0..lines) |line| {
        const base = if (across) line * w else line;
        // The pixels up to `radius` away, and the one past them on the far side.
        var sum: u32 = 0;
        for (0..@min(radius, len)) |i| sum += from[base + i * step];
        var after: u32 = if (radius < len) from[base + radius * step] else 0;
        for (0..len) |i| {
            const before: u32 = if (i > radius) from[base + (i - radius - 1) * step] else 0;
            sum = sum + after - before;
            after = if (i + radius + 1 < len) from[base + (i + radius + 1) * step] else 0;
            to[base + i * step] = @intFromFloat(@as(f32, @floatFromInt(sum)) * each + @as(f32, @floatFromInt(before + after)) * ends + 0.5);
        }
    }
}

// ── Tests ──

const testing = std.testing;

fn testCanvas(pixels: []u32, w: usize, h: usize, scale: Scale) Canvas {
    @memset(pixels, 0xff000000);
    return Canvas.init(pixels, w, h, .xrgb8888, scale);
}

const background: u32 = 0xff000000;

fn countChanged(pixels: []const u32) usize {
    var n: usize = 0;
    for (pixels) |p| n += @intFromBool(p != background);
    return n;
}

test "a burst lights dots near the touch first and is gone at the end" {
    var px: [64 * 48]u32 = undefined;
    var c = testCanvas(&px, 64, 48, .one);
    const rect: Rect = .{ .x = 4, .y = 4, .w = 56, .h = 40 };
    burst(&c, rect, 10, 4, .{ .from = .{ 10, 10 }, .t = 0.1, .color = .hex(0xff8000) });
    const early = countChanged(&px);
    try testing.expect(early > 0);
    // Nearer the touch than the far corner: more dots there.
    var near: usize = 0;
    var far: usize = 0;
    for (0..48) |y| for (0..64) |x| {
        if (px[y * 64 + x] == background) continue;
        if (x < 32 and y < 24) near += 1 else if (x >= 32 and y >= 24) far += 1;
    };
    try testing.expect(near > far);

    c = testCanvas(&px, 64, 48, .one);
    burst(&c, rect, 10, 4, .{ .from = .{ 10, 10 }, .t = 1, .color = .hex(0xff8000) });
    try testing.expectEqual(@as(usize, 0), countChanged(&px));
}

test "a burst a row at a time paints what it paints a dot at a time" {
    var rng: std.Random.DefaultPrng = .init(1214);
    const r = rng.random();
    const w = 131;
    const h = 97;
    var a: [w * h]u32 = undefined;
    var b: [w * h]u32 = undefined;
    for (0..2000) |_| {
        const scale: Scale = .{ .per120 = 90 + r.uintLessThan(u32, 400) };
        const format: canvas_mod.Format = if (r.boolean()) .argb8888 else .xrgb8888;
        var ca = Canvas.init(&a, w, h, format, scale);
        var cb = Canvas.init(&b, w, h, format, scale);
        if (r.boolean()) {
            const clip = DeviceRect.sized(r.intRangeLessThan(i32, 0, 90), r.intRangeLessThan(i32, 0, 70), r.intRangeLessThan(i32, 1, 120), r.intRangeLessThan(i32, 1, 90));
            ca.clip = clip;
            cb.clip = clip;
        }
        for (&a) |*px| {
            px.* = r.int(u32);
            if (format == .argb8888) {
                const al = px.* >> 24;
                px.* = al << 24 | @min((px.* >> 16) & 0xff, al) << 16 | @min((px.* >> 8) & 0xff, al) << 8 | @min(px.* & 0xff, al);
            }
        }
        b = a;
        const rect: Rect = .{ .x = r.float(f32) * 40 - 10, .y = r.float(f32) * 30 - 10, .w = r.float(f32) * 90, .h = r.float(f32) * 70 };
        const light: Burst = .{
            .from = .{ rect.x + r.float(f32) * rect.w, rect.y + r.float(f32) * rect.h },
            .t = r.float(f32) * 1.1 - 0.05,
            .color = Color.hexAlpha(r.int(u24), if (r.boolean()) 1 else r.float(f32)),
            .dot = 0.5 + r.float(f32) * 4,
            .alpha = if (r.uintLessThan(u8, 5) == 0) 1 else r.float(f32),
        };
        const radius = r.float(f32) * 30;
        const exponent: f32 = if (r.boolean()) canvas_mod.circle_exponent else 5;
        burst(&ca, rect, radius, exponent, light);
        burstPlain(&cb, rect, radius, exponent, light);
        try std.testing.expectEqualSlices(u32, &b, &a);
    }
}

test "a burst stays inside its box's shape" {
    var px: [64 * 64]u32 = undefined;
    var c = testCanvas(&px, 64, 64, .one);
    const rect: Rect = .{ .x = 8, .y = 8, .w = 48, .h = 48 };
    burst(&c, rect, 24, 2, .{ .from = .{ 32, 32 }, .t = 0, .color = .hex(0xffffff), .dot = 1 });
    const shape = c.shapeOf(rect, 24, 2);
    for (0..64) |y| for (0..64) |x| {
        if (px[y * 64 + x] == background) continue;
        try testing.expect(shape.distance(@as(f32, @floatFromInt(x)) + 0.5, @as(f32, @floatFromInt(y)) + 0.5) <= 0);
    };
}

fn drawAll(c: *Canvas, near: []const u8) void {
    burst(c, .{ .x = 3, .y = 5, .w = 50, .h = 38 }, 9, 4, .{ .from = .{ 20, 30 }, .t = 0.3, .color = .hex(0xff8000) });
    glow(c, .{ .x0 = 10, .y0 = 4, .x1 = 42, .y1 = 36 }, near, .{ .t = 0.2, .color = .hex(0x22aaff) });
    wipe(c, .{ .x = 0, .y = 0, .w = 60, .h = 46 }, .{ .t = 0.55, .under = .hex(0x101010), .edge = .hex(0xd71921), .dot = 4, .round = true });
    wipe(c, .{ .x = 30, .y = 2, .w = 28, .h = 40 }, .{ .t = 0.4, .under = .hex(0x202020), .edge = .hex(0xff8000) });
}

test "every dither draws the same pixels clipped to pieces as whole" {
    const w = 60;
    const h = 46;
    var near: [32 * 32]u8 = undefined;
    for (&near, 0..) |*n, i| n.* = @truncate((i * 37) ^ (i >> 3));
    const scales = [_]u32{ 120, 180, 315 };
    for (scales) |per120| {
        const scale: Scale = .{ .per120 = per120 };
        var whole: [w * h]u32 = undefined;
        var c = testCanvas(&whole, w, h, scale);
        drawAll(&c, &near);
        var pieces: [w * h]u32 = undefined;
        var p = testCanvas(&pieces, w, h, scale);
        // Odd, overlapping-free tiles that cut through dots.
        const xs = [_]i32{ 0, 7, 23, 41, w };
        const ys = [_]i32{ 0, 11, 13, 30, h };
        for (0..4) |i| for (0..4) |j| {
            p.clip = .{ .x0 = xs[i], .y0 = ys[j], .x1 = xs[i + 1], .y1 = ys[j + 1] };
            drawAll(&p, &near);
        };
        try testing.expectEqualSlices(u32, &whole, &pieces);
    }
}

test "a wipe covers nothing at the start, all at the end, and the top first" {
    const w = 40;
    const h = 40;
    var px: [w * h]u32 = undefined;
    var c = testCanvas(&px, w, h, .one);
    const rect: Rect = .{ .x = 0, .y = 0, .w = w, .h = h };
    const under: Color = .hex(0x333333);
    wipe(&c, rect, .{ .t = 0, .under = under, .edge = .hex(0xff8000) });
    try testing.expectEqual(@as(usize, 0), countChanged(&px));
    wipe(&c, rect, .{ .t = 1, .under = under, .edge = .hex(0xff8000) });
    for (px) |p| try testing.expectEqual(under.pixel(), p);

    c = testCanvas(&px, w, h, .one);
    wipe(&c, rect, .{ .t = 0.4, .under = under, .edge = .hex(0xff8000) });
    // The front is at 0.4 × (1 + band) = 0.58 of the height and the band 0.45 deep: all covered
    // above 0.13 (rows 0 to 4), some down to the front, nothing below it.
    var top: usize = 0;
    var middle: usize = 0;
    var below: usize = 0;
    for (0..h) |y| for (0..w) |x| {
        if (px[y * w + x] != under.pixel()) continue;
        if (y < 5) top += 1 else if (y < 24) middle += 1 else below += 1;
    };
    try testing.expectEqual(@as(usize, w * 5), top);
    try testing.expect(middle > 0 and middle < w * (24 - 5));
    try testing.expectEqual(@as(usize, 0), below);

    // Without a depth, a straight edge: a row is all covered or not at all.
    for ([_]f32{ 0, -1, std.math.nan(f32) }) |band| {
        c = testCanvas(&px, w, h, .one);
        wipe(&c, rect, .{ .t = 0.5, .under = under, .edge = .hex(0xff8000), .band = band });
        for (0..h) |y| for (0..w) |x| {
            try testing.expectEqual(y < h / 2, px[y * w + x] == under.pixel());
        };
    }
}

test "a wipe stays inside its rectangle, where that cuts through the dots" {
    const w = 40;
    const h = 40;
    var px: [w * h]u32 = undefined;
    var c = testCanvas(&px, w, h, .one);
    const under: Color = .hex(0x333333);
    wipe(&c, .{ .x = 5, .y = 5, .w = 21, .h = 21 }, .{ .t = 1, .under = under, .edge = .hex(0xff8000), .dot = 4 });
    try testing.expectEqual(@as(usize, 21 * 21), countChanged(&px));
    // A dot as big as a float can say.
    wipe(&c, .{ .x = 5, .y = 5, .w = 21, .h = 21 }, .{ .t = 0.5, .under = under, .edge = .hex(0xff8000), .dot = std.math.floatMax(f32) });
    try testing.expectEqual(@as(usize, 21 * 21), countChanged(&px));
}

test "a glow lights only where a label is near, and is gone at the end" {
    const w = 16;
    const h = 16;
    var near: [w * h]u8 = @splat(0);
    // A bright stroke down the middle column.
    for (0..h) |y| near[y * w + 8] = 255;
    var px: [w * h]u32 = undefined;
    var c = testCanvas(&px, w, h, .one);
    const area: DeviceRect = .{ .x1 = w, .y1 = h };
    glow(&c, area, &near, .{ .t = 0, .color = .hex(0xffffff), .dot = 1 });
    for (0..h) |y| for (0..w) |x| {
        if (px[y * w + x] != background) try testing.expectEqual(@as(usize, 8), x);
    };
    try testing.expect(countChanged(&px) > 0);
    c = testCanvas(&px, w, h, .one);
    glow(&c, area, &near, .{ .t = 1, .color = .hex(0xffffff), .dot = 1 });
    try testing.expectEqual(@as(usize, 0), countChanged(&px));
}

test "blurAlpha follows sigma without steps, close to a Gaussian" {
    const w = 41;
    const h = 41;
    // A stem two pixels wide with a dot beside it.
    var src: [w * h]u32 = @splat(0);
    for (10..31) |y| for (19..21) |x| {
        src[y * w + x] = 0xff000000;
    };
    src[20 * w + 26] = 0xff000000;
    var out: [w * h]u8 = undefined;
    var scratch: [w * h]u8 = undefined;
    var last: u8 = 255;
    var sigma: f32 = 0.25;
    while (sigma <= 6) : (sigma += 0.25) {
        blurAlpha(&src, w, h, sigma, &out, &scratch);
        // The middle of the stem gets fainter with every quarter pixel, by no more than a fifth.
        const mid = out[20 * w + 19];
        try testing.expect(mid <= last and @as(u32, last - mid) <= 51);
        if (sigma >= 0.75) try testing.expect(mid < last);
        last = mid;
        // Below half a pixel a Gaussian's few samples are no measure.
        if (sigma < 0.5) continue;
        var k: [w]f64 = undefined;
        var all: f64 = 0;
        for (&k, 0..) |*v, i| {
            v.* = @exp(-@as(f64, @floatFromInt(i * i)) / (2 * @as(f64, sigma) * sigma));
            all += if (i == 0) v.* else 2 * v.*;
        }
        for (0..h) |y| for (0..w) |x| {
            var want: f64 = 0;
            for (10..31) |v| for (19..21) |u| {
                want += k[if (u > x) u - x else x - u] * k[if (v > y) v - y else y - v];
            };
            want += k[if (x > 26) x - 26 else 26 - x] * k[if (y > 20) y - 20 else 20 - y];
            try testing.expectApproxEqAbs(want / (all * all) * 255, @as(f64, @floatFromInt(out[y * w + x])), 14);
        };
    }
}

test "blurAlpha takes any sigma" {
    const w = 9;
    const h = 5;
    const src: [w * h]u32 = @splat(0xff000000);
    var out: [w * h]u8 = undefined;
    var scratch: [w * h]u8 = undefined;
    for ([_]f32{ 0, -0.0, -3, std.math.nan(f32), -std.math.inf(f32) }) |sigma| {
        blurAlpha(&src, w, h, sigma, &out, &scratch);
        for (out) |v| try testing.expectEqual(@as(u8, 255), v);
    }
    blurAlpha(&src, w, h, std.math.floatTrueMin(f32), &out, &scratch);
    try testing.expectEqual(@as(u8, 255), out[2 * w + 4]);
    // So soft that nothing of it is left.
    for ([_]f32{ 1e4, 1e9, std.math.floatMax(f32), std.math.inf(f32) }) |sigma| {
        blurAlpha(&src, w, h, sigma, &out, &scratch);
        for (out) |v| try testing.expectEqual(@as(u8, 0), v);
    }
}

test "blurAlpha spreads a point evenly and keeps its weight" {
    const w = 31;
    const h = 31;
    var src: [w * h]u32 = @splat(0);
    src[15 * w + 15] = 0xff000000;
    var out: [w * h]u8 = undefined;
    var scratch: [w * h]u8 = undefined;
    // A block, so rounding at each pass keeps something.
    for (13..18) |y| for (13..18) |x| {
        src[y * w + x] = 0xff000000;
    };
    blurAlpha(&src, w, h, 2, &out, &scratch);
    var sum: u32 = 0;
    for (out) |v| sum += v;
    // 25 pixels of 255, spread out: within rounding of the same total.
    try testing.expect(@abs(@as(i64, sum) - 25 * 255) < 25 * 255 / 10);
    // Symmetric about the centre.
    try testing.expectEqual(out[15 * w + 10], out[15 * w + 20]);
    try testing.expectEqual(out[10 * w + 15], out[20 * w + 15]);
    // Highest in the middle, falling off.
    try testing.expect(out[15 * w + 15] > out[15 * w + 12]);
    try testing.expect(out[15 * w + 12] > out[15 * w + 8]);
}

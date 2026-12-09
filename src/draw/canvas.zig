//! The CPU canvas: draws boxes, shadows, gradients, paths, strokes, images and coverage masks
//! into a `wl_shm`-style buffer of `u32` pixels.
//!
//! Merged from lull's `window/canvas.zig` (clip rect, paths, strokes, images, masks for cached glyphs)
//! and ryos's `draw.zig` (superellipse corners with a runtime exponent, circles, premultiplied ARGB),
//! with the frost gradient from ryos's `ui.zig`. New here: soft box shadows from a formula (no blur
//! pass), and both pixel formats in one canvas.
//!
//! **Coordinates.** Drawing calls take logical pixels (`Rect`) and the canvas's `scale` turns them
//! into device pixels. Box edges snap to whole device pixels and borders to whole device-pixel
//! widths (geom.zig). `clip` is in device pixels; nothing outside it is touched.
//!
//! **Pixels.** One `u32` per pixel, `0xAARRGGBB`, as Wayland's XRGB8888 and ARGB8888 lay them out
//! in little-endian memory. ARGB is premultiplied. Blending is premultiplied source-over in both
//! formats; on XRGB the alpha byte is always written as 0xff.
//!
//! Every pixel's value depends only on the drawing call and the pixel, never on the clip, so a
//! redraw clipped to a dirty rectangle gives exactly the pixels of a full redraw.

const std = @import("std");
const color_mod = @import("color.zig");
const geom = @import("geom.zig");
const raster = @import("raster.zig");

const Color = color_mod.Color;
const Premul = color_mod.Premul;
const Rect = geom.Rect;
const DeviceRect = geom.DeviceRect;
const Scale = geom.Scale;

/// The pixel formats the canvas writes.
pub const Format = enum {
    /// Opaque: the alpha byte is ignored by the compositor and always written as 0xff.
    xrgb8888,
    /// Premultiplied alpha: see-through glass.
    argb8888,
};

/// The default corner exponent: a superellipse `|x|^5 + |y|^5 = r^5` in each corner. Any exponent
/// above 2 meets the straight sides with zero curvature ("G2"); 5 is the curve tape, ryos and their
/// Hyprland config use. Phase 7 ties this to the GPU shader's copy with a comptime check.
pub const g2_exponent: f32 = 5;
/// A plain circular arc ("G1").
pub const circle_exponent: f32 = 2;
/// Exponents are kept in this range: 1 is a straight chamfer, 20 is nearly square.
pub const exponent_range: [2]f32 = .{ 1, 20 };

/// A border drawn inside a box's edge.
pub const Border = struct {
    /// In logical pixels. Snapped to whole device pixels, at least one when above 0.
    width: f32 = 0,
    color: Color = .transparent,
};

/// How a box is filled and edged.
pub const BoxStyle = struct {
    /// Corner radius in logical pixels; capped at half the shorter side.
    radius: f32 = 0,
    /// The corners' superellipse exponent: 5 (G2) by default, 2 for circular arcs.
    exponent: f32 = g2_exponent,
    fill: Color = .transparent,
    border: Border = .{},
};

/// A soft shadow, as CSS `box-shadow` describes one (outer shadows only).
pub const Shadow = struct {
    /// How far it is moved, in logical pixels.
    dx: f32 = 0,
    dy: f32 = 0,
    /// The blur radius in logical pixels, as CSS means it: twice the Gaussian's standard deviation.
    blur: f32 = 0,
    /// How much bigger than the box it is, before blurring.
    spread: f32 = 0,
    color: Color = .transparent,
};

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

/// A picture: premultiplied `0xAARRGGBB` pixels, top row first.
pub const Image = struct {
    pixels: []const u32,
    width: u32,
    height: u32,
    /// Pixels per row; 0 means `width`.
    stride: u32 = 0,
    /// Changes whenever the pixels change (a generation counter). The damage tracker compares it,
    /// not the pixels.
    id: u64 = 0,
};

/// Scratch for one path: a coverage mask and the rasteriser's accumulator. Statics cost nothing
/// until touched, so `shared_scratch` (2 MB, enough for a 512 × 512 device-pixel path) can sit
/// in every program. One canvas per thread may use it; give other threads their own.
pub const Scratch = struct {
    /// The biggest path, in device pixels per side.
    pub const side = 512;
    mask: [side * side]f32 = undefined,
    acc: [(side + 2) * side]f32 = undefined,
};

/// The default scratch, for the UI thread.
pub var shared_scratch: Scratch = .{};

/// A buffer to draw into.
pub const Canvas = struct {
    pixels: []u32,
    width: usize,
    height: usize,
    /// Pixels per row (at least `width`).
    stride: usize,
    format: Format,
    scale: Scale = .one,
    /// Drawing never touches pixels outside this. In device pixels.
    clip: DeviceRect,
    scratch: *Scratch = &shared_scratch,

    /// A canvas over `pixels` (`width * height`, tightly packed), clipped to the whole buffer.
    pub fn init(pixels: []u32, width: usize, height: usize, format: Format, scale: Scale) Canvas {
        std.debug.assert(pixels.len >= width * height);
        return .{
            .pixels = pixels,
            .width = width,
            .height = height,
            .stride = width,
            .format = format,
            .scale = scale,
            .clip = .whole(width, height),
        };
    }

    /// The whole buffer.
    pub fn whole(c: *const Canvas) DeviceRect {
        return .whole(c.width, c.height);
    }

    /// `r` cut to the clip and the buffer.
    pub fn bounds(c: *const Canvas, r: DeviceRect) DeviceRect {
        return r.meet(c.clip).meet(c.whole());
    }

    fn row(c: *Canvas, y: usize) []u32 {
        return c.pixels[y * c.stride ..][0..c.width];
    }

    /// Writes `background` over `r` (cut to the clip) without blending: the window colour on XRGB
    /// (made opaque), and usually transparent on ARGB. This is how a dirty rectangle starts.
    pub fn clear(c: *Canvas, r: DeviceRect, background: Color) void {
        const area = c.bounds(r);
        if (area.isEmpty()) return;
        var p = background.premultiplied();
        if (c.format == .xrgb8888) p = opaqueOf(background);
        const value = p.pixel();
        for (@intCast(area.y0)..@intCast(area.y1)) |y| @memset(c.row(y)[@intCast(area.x0)..@intCast(area.x1)], value);
    }

    /// Blends one premultiplied colour over pixel (`x`, `y`). No clip check.
    pub fn blendAt(c: *Canvas, x: usize, y: usize, src: Premul) void {
        const at = y * c.stride + x;
        c.pixels[at] = over(c.format, c.pixels[at], src);
    }

    fn blendSpan(c: *Canvas, y: usize, x0: usize, x1: usize, src: Premul) void {
        if (x1 <= x0 or src.a == 0) return;
        const line = c.row(y)[x0..x1];
        if (src.a == 255) {
            @memset(line, src.pixel());
            return;
        }
        for (line) |*px| px.* = over(c.format, px.*, src);
    }

    /// Blends `color` over a device rectangle (cut to the clip).
    pub fn fillRect(c: *Canvas, r: DeviceRect, color: Color) void {
        const area = c.bounds(r);
        if (area.isEmpty()) return;
        const p = color.premultiplied();
        for (@intCast(area.y0)..@intCast(area.y1)) |y| c.blendSpan(y, @intCast(area.x0), @intCast(area.x1), p);
    }

    /// The device-space shape of a box: its snapped edges, radius and exponent.
    pub fn shapeOf(c: *const Canvas, rect: Rect, radius: f32, exponent: f32) Shape {
        const d = rect.snap(c.scale);
        return Shape.init(d, c.scale.px(radius), exponent);
    }

    /// A box: filled, with an optional border inside its edge. Corners are superellipses.
    pub fn box(c: *Canvas, rect: Rect, style: BoxStyle) void {
        const outer = rect.snap(c.scale);
        const area = c.bounds(outer);
        if (area.isEmpty()) return;
        const shape = Shape.init(outer, c.scale.px(style.radius), style.exponent);
        const bw = @min(c.scale.line(style.border.width), @min(shape.hw, shape.hh));
        const fill = style.fill.premultiplied();
        const edge = if (bw > 0) style.border.color.premultiplied() else Premul.zero;
        if (fill.a == 0 and edge.a == 0) return;
        // Pixels at least this far inside are solid fill: no edge, no border.
        const solid = 0.5 + bw;
        for (@intCast(area.y0)..@intCast(area.y1)) |y| {
            const py = @as(f32, @floatFromInt(y)) + 0.5;
            var x0: usize = @intCast(area.x0);
            const x_end: usize = @intCast(area.x1);
            // Rows clear of the top and bottom edges (and the corners): the solid middle is one span.
            var span0: usize = x_end;
            var span1: usize = x_end;
            const qy = @abs(py - shape.cy) - shape.hh;
            if (qy <= -@max(shape.r, solid)) {
                const reach = shape.hw - solid;
                if (reach > 0) {
                    const lo = std.math.clamp(@ceil(shape.cx - reach - 0.5), @as(f32, @floatFromInt(x0)), @as(f32, @floatFromInt(x_end)));
                    const hi = std.math.clamp(@floor(shape.cx + reach - 0.5) + 1, lo, @as(f32, @floatFromInt(x_end)));
                    span0 = @intFromFloat(lo);
                    span1 = @intFromFloat(hi);
                }
            }
            while (x0 < x_end) : (x0 += 1) {
                if (x0 == span0 and span1 > span0) {
                    c.blendSpan(y, span0, span1, fill);
                    x0 = span1 - 1;
                    continue;
                }
                const px = @as(f32, @floatFromInt(x0)) + 0.5;
                const d = shape.distance(px, py);
                const cover = coverage(d);
                if (cover <= 0) continue;
                if (bw > 0) {
                    // The fill and the border cover parts of the pixel that don't overlap, so their
                    // shares add up. Blended one after the other, the second would also cover the
                    // first's share and let the background through (25% at an even split; zui
                    // review 2026-12-09).
                    const inner = coverage(d + bw);
                    c.blendAt(x0, y, fill.scale(color_mod.byte(inner)).plus(edge.scale(color_mod.byte(cover - inner))));
                } else c.blendAt(x0, y, fill.scale(color_mod.byte(cover)));
            }
        }
    }

    /// A circle of `radius` logical pixels around (`cx`, `cy`).
    pub fn circle(c: *Canvas, cx: f32, cy: f32, radius: f32, fill: Color) void {
        c.box(.{ .x = cx - radius, .y = cy - radius, .w = 2 * radius, .h = 2 * radius }, .{
            .radius = radius,
            .exponent = circle_exponent,
            .fill = fill,
        });
    }

    /// The device pixels a shadow can touch.
    pub fn shadowBounds(c: *const Canvas, rect: Rect, sh: Shadow) DeviceRect {
        const reach = sh.spread + 1.5 * @max(sh.blur, 0);
        const moved: Rect = .{ .x = rect.x + sh.dx - reach, .y = rect.y + sh.dy - reach, .w = rect.w + 2 * reach, .h = rect.h + 2 * reach };
        return moved.cover(c.scale, 1);
    }

    /// A soft shadow outside the box `rect` (with corners `radius`, `exponent`), as CSS `box-shadow`
    /// draws one: a Gaussian blur of the box, worked out per pixel from the error function (no blur
    /// pass), and left out under the box itself so see-through glass doesn't show it.
    pub fn shadow(c: *Canvas, rect: Rect, radius: f32, exponent: f32, sh: Shadow) void {
        const p = sh.color.premultiplied();
        if (p.a == 0 or rect.isEmpty()) return;
        const area = c.bounds(c.shadowBounds(rect, sh));
        if (area.isEmpty()) return;
        const s = c.scale.factor();
        const owner = Shape.init(rect.snap(c.scale), c.scale.px(radius), exponent);
        const spread = sh.spread * s;
        const sx0 = rect.x * s + sh.dx * s - spread;
        const sy0 = rect.y * s + sh.dy * s - spread;
        const blurred: Blurred = .{
            .cx = sx0 + (rect.w * s + 2 * spread) / 2,
            .cy = sy0 + (rect.h * s + 2 * spread) / 2,
            .hw = @max(rect.w * s / 2 + spread, 0),
            .hh = @max(rect.h * s / 2 + spread, 0),
            .r = std.math.clamp((radius + sh.spread) * s, 0, @max(@min(rect.w * s / 2 + spread, rect.h * s / 2 + spread), 0)),
            .e = clampExponent(exponent),
            .sigma = @max(sh.blur, 0) * s / 2,
        };
        if (blurred.hw <= 0 or blurred.hh <= 0) return;
        // What depends only on the column (the full-width share across) is worked out once here,
        // and what depends only on the row once per row (`Blurred.row`): per pixel that leaves a
        // multiply on straight rows. Same arithmetic in the same order, so the same pixels; about
        // 10× faster than working it all out per pixel (zui, 2026-12-09).
        var columns: [4096]f32 = undefined;
        const x0: usize = @intCast(area.x0);
        const width: usize = @intCast(area.x1 - area.x0);
        const have_columns = blurred.sigma >= 0.25 and width <= columns.len;
        if (have_columns) {
            const k = std.math.sqrt1_2 / blurred.sigma;
            for (columns[0..width], x0..) |*col, x| {
                const px = @as(f32, @floatFromInt(x)) + 0.5;
                col.* = Blurred.across(px - blurred.cx, blurred.hw, k);
            }
        }
        for (@intCast(area.y0)..@intCast(area.y1)) |y| {
            const py = @as(f32, @floatFromInt(y)) + 0.5;
            const shade = blurred.row(py);
            if (shade.kind == .none) continue;
            for (x0..x0 + width) |x| {
                const px = @as(f32, @floatFromInt(x)) + 0.5;
                const under = coverage(owner.distance(px, py));
                if (under >= 1) continue;
                const full: ?f32 = if (have_columns) columns[x - x0] else null;
                const v = blurred.valueIn(&shade, px, py, full) * (1 - under);
                if (v <= 0) continue;
                c.blendAt(x, y, p.scale(color_mod.byte(v)));
            }
        }
    }

    /// A linear gradient inside a box shape.
    pub fn gradient(c: *Canvas, g: Gradient) void {
        if (g.stop_count == 0) return;
        const outer = g.rect.snap(c.scale);
        const area = c.bounds(outer);
        if (area.isEmpty()) return;
        const shape = Shape.init(outer, c.scale.px(g.radius), g.exponent);
        const angle = g.angle * std.math.pi / 180.0;
        const dx: f32 = @sin(angle);
        const dy: f32 = -@cos(angle);
        const w: f32 = @floatFromInt(outer.width());
        const h: f32 = @floatFromInt(outer.height());
        const len = @max(@abs(w * dx) + @abs(h * dy), 1e-3);
        const stops = g.stops[0..@min(g.stop_count, max_stops)];
        for (@intCast(area.y0)..@intCast(area.y1)) |y| {
            const py = @as(f32, @floatFromInt(y)) + 0.5;
            for (@intCast(area.x0)..@intCast(area.x1)) |x| {
                const px = @as(f32, @floatFromInt(x)) + 0.5;
                const cover = coverage(shape.distance(px, py));
                if (cover <= 0) continue;
                const k = ((px - shape.cx) * dx + (py - shape.cy) * dy) / len + 0.5;
                const p = colorAt(stops, k);
                if (p.a == 0) continue;
                c.blendAt(x, y, p.scale(color_mod.byte(cover)));
            }
        }
    }

    /// A filled path. `points` are in a `view[0]` × `view[1]` box drawn into the logical `rect`;
    /// `ends[i]` is where contour `i` ends in `points` (each contour closes itself). Overlaps join
    /// (non-zero). Paths bigger than the scratch (512 device pixels a side) are skipped.
    pub fn path(c: *Canvas, rect: Rect, view: [2]f32, points: []const [2]f32, ends: []const u32, fill: Color) void {
        const p = fill.premultiplied();
        if (p.a == 0 or !(view[0] > 0 and view[1] > 0)) return;
        // Rasterise the whole path, not only the clipped part, so a clipped redraw gives the
        // same coverage as a full one.
        const full = rect.cover(c.scale, 1);
        const area = c.bounds(full);
        if (area.isEmpty()) return;
        const w: usize = full.width();
        const h: usize = full.height();
        if (w > Scratch.side or h > Scratch.side) return;
        const cov = c.scratch.mask[0 .. w * h];
        @memset(cov, 0);
        var r: raster.Raster = .init(&c.scratch.acc, w, h);
        const m = mapping(c, rect, view, full);
        var start: usize = 0;
        for (ends) |end_raw| {
            const end = @min(end_raw, points.len);
            if (end <= start) continue;
            const contour = points[start..end];
            for (contour, 0..) |a, i| {
                const b = contour[(i + 1) % contour.len];
                r.line(m.apply(a), m.apply(b));
            }
            start = end;
        }
        r.finish(cov);
        c.blendMask(full, area, cov, p);
    }

    /// Strokes the contours of a path `width` logical pixels wide, with round ends and joins
    /// (distance to the nearest segment, as lull and tape draw their icons). `closed` joins each
    /// contour's last point to its first.
    pub fn stroke(c: *Canvas, rect: Rect, view: [2]f32, points: []const [2]f32, ends: []const u32, closed: bool, width: f32, color: Color) void {
        const p = color.premultiplied();
        if (p.a == 0 or !(view[0] > 0 and view[1] > 0) or !(width > 0)) return;
        const half = width * c.scale.factor() / 2;
        const full = rect.cover(c.scale, geom.toInt(@ceil(half)) + 1);
        const area = c.bounds(full);
        if (area.isEmpty()) return;
        const m = mapping(c, rect, view, .{});
        for (@intCast(area.y0)..@intCast(area.y1)) |y| for (@intCast(area.x0)..@intCast(area.x1)) |x| {
            const q = [2]f32{ @as(f32, @floatFromInt(x)) + 0.5, @as(f32, @floatFromInt(y)) + 0.5 };
            var nearest: f32 = std.math.inf(f32);
            var start: usize = 0;
            for (ends) |end_raw| {
                const end = @min(end_raw, points.len);
                if (end <= start) continue;
                const contour = points[start..end];
                if (contour.len == 1) nearest = @min(nearest, segmentDistance(q, m.apply(contour[0]), m.apply(contour[0])));
                for (contour[0 .. contour.len - 1], contour[1..]) |a, b| nearest = @min(nearest, segmentDistance(q, m.apply(a), m.apply(b)));
                if (closed and contour.len > 2) nearest = @min(nearest, segmentDistance(q, m.apply(contour[contour.len - 1]), m.apply(contour[0])));
                start = end;
            }
            const cover = std.math.clamp(half + 0.5 - nearest, 0, 1);
            if (cover > 0) c.blendAt(x, y, p.scale(color_mod.byte(cover)));
        };
    }

    /// Blends a coverage mask over the canvas in one colour: glyphs and icons. The mask is `w` × `h`
    /// bytes, `stride` bytes per row, its top-left at device pixel (`x`, `y`).
    pub fn mask(c: *Canvas, x: i32, y: i32, w: u32, h: u32, cov: []const u8, stride: usize, color: Premul) void {
        if (color.a == 0) return;
        const dest = DeviceRect.sized(x, y, @intCast(w), @intCast(h));
        const area = c.bounds(dest);
        if (area.isEmpty()) return;
        for (@intCast(area.y0)..@intCast(area.y1)) |py| {
            const src = cov[@as(usize, @intCast(@as(i32, @intCast(py)) - y)) * stride ..];
            for (@intCast(area.x0)..@intCast(area.x1)) |px| {
                const a = src[@as(usize, @intCast(@as(i32, @intCast(px)) - x))];
                if (a == 0) continue;
                c.blendAt(px, py, if (a == 255) color else color.scale(a));
            }
        }
    }

    fn blendMask(c: *Canvas, full: DeviceRect, area: DeviceRect, m: []const f32, p: Premul) void {
        const w = full.width();
        for (@intCast(area.y0)..@intCast(area.y1)) |y| {
            const my: usize = @intCast(@as(i32, @intCast(y)) - full.y0);
            for (@intCast(area.x0)..@intCast(area.x1)) |x| {
                const mx: usize = @intCast(@as(i32, @intCast(x)) - full.x0);
                const v = color_mod.byte(m[my * w + mx]);
                if (v > 0) c.blendAt(x, y, p.scale(v));
            }
        }
    }

    /// Draws `img` into the logical `rect`, its corners cut by a box shape, at `opacity`. Scaled
    /// smoothly (bilinear, in premultiplied space) when the sizes differ; copied when they match.
    pub fn image(c: *Canvas, rect: Rect, radius: f32, exponent: f32, img: Image, opacity: f32) void {
        if (img.width == 0 or img.height == 0) return;
        const stride: usize = if (img.stride == 0) img.width else img.stride;
        if (img.pixels.len < stride * (img.height - 1) + img.width) return;
        const dest = rect.snap(c.scale);
        const area = c.bounds(dest);
        if (area.isEmpty()) return;
        const shape = Shape.init(dest, c.scale.px(radius), exponent);
        const fade = color_mod.byte(opacity);
        if (fade == 0) return;
        const same = dest.width() == img.width and dest.height() == img.height;
        const rx = @as(f32, @floatFromInt(img.width)) / @as(f32, @floatFromInt(dest.width()));
        const ry = @as(f32, @floatFromInt(img.height)) / @as(f32, @floatFromInt(dest.height()));
        const last_x: f32 = @floatFromInt(img.width - 1);
        const last_y: f32 = @floatFromInt(img.height - 1);
        for (@intCast(area.y0)..@intCast(area.y1)) |y| {
            const py = @as(f32, @floatFromInt(y)) + 0.5;
            const ly: usize = @intCast(@as(i32, @intCast(y)) - dest.y0);
            for (@intCast(area.x0)..@intCast(area.x1)) |x| {
                const px = @as(f32, @floatFromInt(x)) + 0.5;
                const cover = coverage(shape.distance(px, py));
                if (cover <= 0) continue;
                const lx: usize = @intCast(@as(i32, @intCast(x)) - dest.x0);
                var src: Premul = undefined;
                if (same) {
                    src = .fromPixel(img.pixels[ly * stride + lx]);
                } else {
                    const fx = std.math.clamp((@as(f32, @floatFromInt(lx)) + 0.5) * rx - 0.5, 0, last_x);
                    const fy = std.math.clamp((@as(f32, @floatFromInt(ly)) + 0.5) * ry - 0.5, 0, last_y);
                    src = bilinear(img.pixels, stride, img.width, img.height, fx, fy);
                }
                const k = color_mod.mul255(fade, color_mod.byte(cover));
                if (k < 255) src = src.scale(k);
                if (src.a == 0 and src.r == 0 and src.g == 0 and src.b == 0) continue;
                c.blendAt(x, y, src);
            }
        }
    }
};

/// Premultiplied source-over, in either format. Saturating, so a pixel that isn't validly
/// premultiplied can't wrap.
pub fn over(format: Format, dst: u32, src: Premul) u32 {
    if (src.a == 255) return src.pixel() | if (format == .xrgb8888) @as(u32, 0xff000000) else 0;
    const keep: u8 = 255 - src.a;
    const d = Premul.fromPixel(dst);
    const out: Premul = .{
        .r = src.r +| color_mod.mul255(d.r, keep),
        .g = src.g +| color_mod.mul255(d.g, keep),
        .b = src.b +| color_mod.mul255(d.b, keep),
        .a = if (format == .xrgb8888) 255 else src.a +| color_mod.mul255(d.a, keep),
    };
    return out.pixel();
}

/// The colour drawn over black at full strength: what an XRGB clear writes for a see-through colour.
fn opaqueOf(c: Color) Premul {
    var p = c.premultiplied();
    p.a = 255;
    return p;
}

/// Coverage of a pixel from the signed distance of its centre to an edge (negative inside).
pub fn coverage(d: f32) f32 {
    return std.math.clamp(0.5 - d, 0, 1);
}

fn clampExponent(e: f32) f32 {
    if (!(e == e)) return g2_exponent;
    return std.math.clamp(e, exponent_range[0], exponent_range[1]);
}

/// `x^e` for `x >= 0`, by multiplying for the common exponents.
fn powE(x: f32, e: f32) f32 {
    if (e == 2) return x * x;
    if (e == 4) return (x * x) * (x * x);
    if (e == 5) return (x * x) * (x * x) * x;
    if (x <= 0) return 0;
    return std.math.pow(f32, x, e);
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
    /// shorter side) and exponent `exponent` (kept within `exponent_range`).
    pub fn init(d: DeviceRect, radius: f32, exponent: f32) Shape {
        const hw = @as(f32, @floatFromInt(d.width())) / 2;
        const hh = @as(f32, @floatFromInt(d.height())) / 2;
        return .{
            .cx = @as(f32, @floatFromInt(d.x0)) + hw,
            .cy = @as(f32, @floatFromInt(d.y0)) + hh,
            .hw = hw,
            .hh = hh,
            .r = if (radius > 0) @min(radius, @min(hw, hh)) else 0,
            .e = clampExponent(exponent),
        };
    }

    /// Signed distance from (`px`, `py`) to the edge, negative inside. Exact on straight edges and
    /// for circular corners; for other exponents it is the corner's implicit function divided by its
    /// gradient, which is exact on the curve and a close estimate near it: what anti-aliasing needs.
    pub fn distance(s: *const Shape, px: f32, py: f32) f32 {
        const qx = @abs(px - s.cx) - (s.hw - s.r);
        const qy = @abs(py - s.cy) - (s.hh - s.r);
        if (qx <= 0 or qy <= 0 or s.r <= 0) return @max(qx, qy) - s.r;
        if (s.e == 2) return @sqrt(qx * qx + qy * qy) - s.r;
        const mx = qx / s.r;
        const my = qy / s.r;
        const ax = powE(mx, s.e);
        const ay = powE(my, s.e);
        const sum = ax + ay;
        const n = if (s.e == 4) @sqrt(@sqrt(sum)) else std.math.pow(f32, sum, 1 / s.e);
        // |grad| of the e-norm: |(mx^(e-1), my^(e-1))| / n^(e-1), and n^(e-1) = sum / n.
        const gx = ax / mx;
        const gy = ay / my;
        const g = @sqrt(gx * gx + gy * gy) * n / sum;
        if (!(g > 1e-6)) return s.r * (n - 1);
        return s.r * (n - 1) / g;
    }

    /// Half the box's width at height `y` from its centre: where the edge is on that row. 0 outside.
    fn halfWidthAt(s: *const Shape, y: f32) f32 {
        const ay = @abs(y);
        if (ay >= s.hh) return 0;
        const into = ay - (s.hh - s.r);
        if (into <= 0 or s.r <= 0) return s.hw;
        const v = into / s.r;
        const u = if (s.e == 2) @sqrt(@max(1 - v * v, 0)) else std.math.pow(f32, @max(1 - powE(v, s.e), 0), 1 / s.e);
        return s.hw - s.r + s.r * u;
    }
};

/// A box blurred by a Gaussian: the value at a point is the Gaussian-weighted share of the box
/// around it. Across each row the box is an interval, so that part is exact (the error function);
/// down the rows it is summed in a few steps. The idea is Evan Wallace's ("Fast rounded rectangle
/// shadows", 2020), here with superellipse corners.
const Blurred = struct {
    cx: f32,
    cy: f32,
    hw: f32,
    hh: f32,
    r: f32,
    e: f32,
    sigma: f32,

    const steps = 6;

    /// What `valueIn` needs that depends only on the row, worked out once per row.
    const Row = struct {
        kind: enum { none, sharp, straight, stepped },
        /// sqrt(1/2) / sigma.
        k: f32 = 0,
        /// Straight rows: erf(hi * k) - erf(lo * k), the Gaussian's share down the column.
        span: f32 = 0,
        /// Stepped rows: the box's half width at each step's row, and the Gaussian there.
        half: [steps]f32 = undefined,
        weight: [steps]f32 = undefined,
        step: f32 = 0,
    };

    fn row(b: *const Blurred, py: f32) Row {
        if (b.sigma < 0.25) return .{ .kind = .sharp };
        const y = py - b.cy;
        const k = std.math.sqrt1_2 / b.sigma;
        // The Gaussian's offsets t (from the pixel, down) whose rows y - t are inside the box.
        const lo = @max(-3 * b.sigma, y - b.hh);
        const hi = @min(3 * b.sigma, y + b.hh);
        if (hi <= lo) return .{ .kind = .none };
        // All those rows straight (clear of the corners): exact in both directions.
        const straight = b.hh - b.r;
        if (y - hi >= -straight and y - lo <= straight) {
            return .{ .kind = .straight, .k = k, .span = erf(hi * k) - erf(lo * k) };
        }
        const shape: Shape = .{ .cx = b.cx, .cy = b.cy, .hw = b.hw, .hh = b.hh, .r = b.r, .e = b.e };
        var r: Row = .{ .kind = .stepped, .k = k, .step = (hi - lo) / steps };
        var t = lo + r.step / 2;
        for (&r.half, &r.weight) |*half, *weight| {
            half.* = shape.halfWidthAt(y - t);
            weight.* = gaussian(t, b.sigma);
            t += r.step;
        }
        return r;
    }

    /// The shadow's value at (`px`, `py`) on row `r`. `full` is `across(px - cx, hw, k)` when the
    /// caller worked it out for the column; it stands in for every step at the box's full width.
    fn valueIn(b: *const Blurred, r: *const Row, px: f32, py: f32, full: ?f32) f32 {
        const x = px - b.cx;
        switch (r.kind) {
            .none => return 0,
            .sharp => {
                const shape: Shape = .{ .cx = b.cx, .cy = b.cy, .hw = b.hw, .hh = b.hh, .r = b.r, .e = b.e };
                return coverage(shape.distance(px, py));
            },
            .straight => return (full orelse across(x, b.hw, r.k)) * 0.5 * r.span,
            .stepped => {
                var total: f32 = 0;
                for (r.half, r.weight) |half, weight| {
                    const a = if (half == b.hw) (full orelse across(x, half, r.k)) else across(x, half, r.k);
                    total += a * weight * r.step;
                }
                return total;
            },
        }
    }

    fn value(b: *const Blurred, px: f32, py: f32) f32 {
        const r = b.row(py);
        return b.valueIn(&r, px, py, null);
    }

    /// The share of a Gaussian across `x` that lies within `-half .. half`.
    fn across(x: f32, half: f32, k: f32) f32 {
        if (half <= 0) return 0;
        return 0.5 * (erfFast((x + half) * k) - erfFast((x - half) * k));
    }

    fn gaussian(x: f32, sigma: f32) f32 {
        return @exp(-(x * x) / (2 * sigma * sigma)) / (std.math.sqrt2 * @sqrt(std.math.pi) * sigma);
    }
};

const erf_samples = 4096;
const erf_step: f32 = 4.0 / @as(f32, erf_samples);
/// `erf` at `erf_samples` + 1 even steps over 0 to 4, worked out when compiling.
const erf_table: [erf_samples + 2]f32 = blk: {
    @setEvalBranchQuota(1_000_000);
    var t: [erf_samples + 2]f32 = undefined;
    for (&t, 0..) |*v, i| v.* = erf(@as(f32, @floatFromInt(i)) * erf_step);
    break :blk t;
};

/// `erf` read from a table, linear between samples: within 5e-7 of `erf` (measured), far below
/// what 8-bit colour can show, and several times cheaper. Past 4 it is ±1 (erf(4) is 1 - 1.5e-8).
/// The shadow's hot path uses it.
fn erfFast(x: f32) f32 {
    const f = @abs(x) * (1.0 / erf_step);
    if (!(f < erf_samples)) return if (x < 0) -1 else 1;
    const i: usize = @intFromFloat(f);
    const frac = f - @as(f32, @floatFromInt(i));
    const v = erf_table[i] + (erf_table[i + 1] - erf_table[i]) * frac;
    return if (x < 0) -v else v;
}

/// The error function (Abramowitz and Stegun 7.1.26; error under 1.5e-7).
pub fn erf(x: f32) f32 {
    const sign: f32 = if (x < 0) -1 else 1;
    const a = @abs(x);
    const t = 1 / (1 + 0.3275911 * a);
    const y = 1 - (((((1.061405429 * t - 1.453152027) * t) + 1.421413741) * t - 0.284496736) * t + 0.254829592) * t * @exp(-a * a);
    return sign * y;
}

/// The premultiplied colour at `k` (0 to 1) along a gradient's stops, interpolated premultiplied.
fn colorAt(stops: []const Stop, k: f32) Premul {
    if (stops.len == 0) return .zero;
    if (!(k > stops[0].at)) return stops[0].color.premultiplied();
    for (stops[0 .. stops.len - 1], stops[1..]) |a, b| {
        if (k <= b.at) {
            const span = b.at - a.at;
            const t = if (span > 0) (k - a.at) / span else 1;
            const pa = premulF(a.color);
            const pb = premulF(b.color);
            return .{
                .r = color_mod.byte(pa[0] + (pb[0] - pa[0]) * t),
                .g = color_mod.byte(pa[1] + (pb[1] - pa[1]) * t),
                .b = color_mod.byte(pa[2] + (pb[2] - pa[2]) * t),
                .a = color_mod.byte(pa[3] + (pb[3] - pa[3]) * t),
            };
        }
    }
    return stops[stops.len - 1].color.premultiplied();
}

fn premulF(c: Color) [4]f32 {
    // As `Color.premultiplied`: NaN gives 0, so a gradient stop can't turn opaque or exceed alpha.
    const a = color_mod.unit(c.a);
    return .{ color_mod.unit(c.r) * a, color_mod.unit(c.g) * a, color_mod.unit(c.b) * a, a };
}

fn bilinear(px: []const u32, stride: usize, w: u32, h: u32, fx: f32, fy: f32) Premul {
    const x0: usize = @intFromFloat(fx);
    const y0: usize = @intFromFloat(fy);
    const x1 = @min(x0 + 1, w - 1);
    const y1 = @min(y0 + 1, h - 1);
    const wx = fx - @as(f32, @floatFromInt(x0));
    const wy = fy - @as(f32, @floatFromInt(y0));
    const a = px[y0 * stride + x0];
    const b = px[y0 * stride + x1];
    const cc = px[y1 * stride + x0];
    const d = px[y1 * stride + x1];
    var out: u32 = 0;
    inline for (.{ 24, 16, 8, 0 }) |shift| {
        const ch = struct {
            fn ch(p: u32) f32 {
                return @floatFromInt((p >> shift) & 0xff);
            }
        }.ch;
        const top = ch(a) * (1 - wx) + ch(b) * wx;
        const bottom = ch(cc) * (1 - wx) + ch(d) * wx;
        out |= @as(u32, @intFromFloat(@round(std.math.clamp(top * (1 - wy) + bottom * wy, 0, 255)))) << shift;
    }
    return .fromPixel(out);
}

const Mapping = struct {
    sx: f32,
    sy: f32,
    ox: f32,
    oy: f32,

    fn apply(m: Mapping, p: [2]f32) [2]f32 {
        return .{ m.ox + p[0] * m.sx, m.oy + p[1] * m.sy };
    }
};

/// View-box points to device pixels, relative to `origin`'s top-left.
fn mapping(c: *const Canvas, rect: Rect, view: [2]f32, origin: DeviceRect) Mapping {
    const s = c.scale.factor();
    return .{
        .sx = rect.w * s / view[0],
        .sy = rect.h * s / view[1],
        .ox = rect.x * s - @as(f32, @floatFromInt(origin.x0)),
        .oy = rect.y * s - @as(f32, @floatFromInt(origin.y0)),
    };
}

fn segmentDistance(p: [2]f32, a: [2]f32, b: [2]f32) f32 {
    const dx = b[0] - a[0];
    const dy = b[1] - a[1];
    const len2 = dx * dx + dy * dy;
    const t = if (len2 > 0) std.math.clamp(((p[0] - a[0]) * dx + (p[1] - a[1]) * dy) / len2, 0, 1) else 0;
    const qx = a[0] + dx * t - p[0];
    const qy = a[1] + dy * t - p[1];
    return @sqrt(qx * qx + qy * qy);
}

/// The rows of a box shape as whole-pixel rectangles, for a Wayland region (blur behind, input,
/// opaque): a row's pixels are in when their centres are inside the shape. Rows with the same
/// extent share one rectangle. `rect` is in logical pixels and so is the answer, since regions are
/// in surface coordinates. Returns the part of `out` used; a shape that needs more rectangles than
/// `out` holds gets its last one stretched to the bottom (a little more blur, never less).
pub fn shapeRegion(rect: Rect, radius: f32, exponent: f32, out: []DeviceRect) []DeviceRect {
    if (out.len == 0) return out[0..0];
    const d = rect.snap(.one);
    if (d.isEmpty()) return out[0..0];
    const shape = Shape.init(d, radius, exponent);
    var n: usize = 0;
    var y = d.y0;
    while (y < d.y1) : (y += 1) {
        const half = shape.halfWidthAt(@as(f32, @floatFromInt(y)) + 0.5 - shape.cy);
        // Pixel centres inside: |x + 0.5 - cx| <= half.
        const x0 = geom.toInt(@ceil(shape.cx - half - 0.5));
        const x1 = geom.toInt(@floor(shape.cx + half - 0.5)) + 1;
        if (x1 <= x0) continue;
        if (n > 0 and out[n - 1].x0 == x0 and out[n - 1].x1 == x1 and out[n - 1].y1 == y) {
            out[n - 1].y1 = y + 1;
            continue;
        }
        if (n == out.len) {
            out[n - 1].x0 = @min(out[n - 1].x0, x0);
            out[n - 1].x1 = @max(out[n - 1].x1, x1);
            out[n - 1].y1 = y + 1;
            continue;
        }
        out[n] = .{ .x0 = x0, .y0 = y, .x1 = x1, .y1 = y + 1 };
        n += 1;
    }
    return out[0..n];
}

const testing = std.testing;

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
        const d = shape.distance(@as(f32, @floatFromInt(x)) + 0.5, @as(f32, @floatFromInt(y)) + 0.5);
        const inner = coverage(d + bw);
        if (coverage(d) < 1 or inner <= 0.05 or inner >= 0.95) continue;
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

test "the blurred box sums to its area" {
    // A Gaussian keeps the total: integrate the shadow of a 10 × 10 box with sigma 3.
    const b: Blurred = .{ .cx = 0, .cy = 0, .hw = 5, .hh = 5, .r = 3, .e = g2_exponent, .sigma = 3 };
    var total: f32 = 0;
    var y: f32 = -20;
    while (y < 20) : (y += 0.5) {
        var x: f32 = -20;
        while (x < 20) : (x += 0.5) total += b.value(x, y) * 0.25;
    }
    const shape: Shape = .{ .cx = 0, .cy = 0, .hw = 5, .hh = 5, .r = 3, .e = g2_exponent };
    var area: f32 = 0;
    y = -5;
    while (y < 5) : (y += 0.01) area += 2 * shape.halfWidthAt(y + 0.005) * 0.01;
    try testing.expectApproxEqRel(area, total, 0.02);
}

test "the erf table is as close as erf itself" {
    var worst: f32 = 0;
    var x: f32 = -5;
    while (x < 5) : (x += 0.000731) worst = @max(worst, @abs(erfFast(x) - erf(x)));
    // Measured 4.9e-7: far below what 8-bit colour can show (1/255 is 3.9e-3).
    try testing.expect(worst < 1e-6);
    try testing.expectEqual(@as(f32, 0), erfFast(0));
    try testing.expectEqual(@as(f32, 1), erfFast(std.math.inf(f32)));
    try testing.expectEqual(@as(f32, -1), erfFast(-std.math.inf(f32)));
}

test "erf matches known values" {
    try testing.expectApproxEqAbs(@as(f32, 0.8427008), erf(1), 1e-6);
    try testing.expectApproxEqAbs(@as(f32, -0.5204999), erf(-0.5), 1e-6);
    try testing.expectEqual(@as(f32, 0), erf(0));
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

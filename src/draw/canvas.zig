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

/// Optional storage for repeated corners and shadows. Initialise with `.{}`.
/// Masks depend only on geometry. They can be reused across frames and colours.
pub const PaintCache = struct {
    busy: std.atomic.Mutex = .unlocked,
    shadows: ShadowTiles = .{},
    corners: [Corner.max_radius]Corner = @splat(.{}),

    /// Works out the corners strips asked for (`Canvas.Split.corners`). With the lock held.
    pub fn addCorners(cache: *PaintCache, wanted: u32) void {
        for (&cache.corners, 0..) |*corner, i| {
            if (wanted >> @intCast(i) & 1 != 0 and !corner.ready) corner.build(i + 1);
        }
    }
};

/// The default scratch, for the UI thread.
pub var shared_scratch: Scratch = .{};

/// Shared by default. As with scratch, unused pages cost no resident memory.
pub var shared_cache: PaintCache = .{};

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
    /// Set to null to draw without caching or supply a private cache.
    /// A busy cache never stalls a frame. Path scratch remains per thread.
    cache: ?*PaintCache = &shared_cache,
    /// Set by `draw.replay` on a canvas that paints one strip of a picture while other threads
    /// paint the rest. Leave it null.
    split: ?Split = null,

    /// How a canvas shares its caches with other strips of the same picture: nobody changes them
    /// meanwhile. Whoever splits holds the paint cache's lock, and paints it all again on its own
    /// when something was missing.
    pub const Split = struct {
        /// Set when something wasn't in a cache that belongs there.
        missed: *std.atomic.Value(bool),
        /// Corners the cache lacked, a bit for each radius from 1. The strip did without: a box
        /// painted whole doesn't need one, so painting it all again would never add it.
        corners: *std.atomic.Value(u32),
        /// What `clip` would be if the picture weren't split.
        clip: DeviceRect,
    };

    fn tryCache(c: *const Canvas) ?*PaintCache {
        const cache = c.cache orelse return null;
        if (c.split != null) return cache;
        return if (cache.busy.tryLock()) cache else null;
    }

    /// Gives back what `tryCache` returned.
    fn doneWith(c: *const Canvas, cache: *PaintCache) void {
        if (c.split == null) cache.busy.unlock();
    }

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
        // Streaming a whole 4K buffer with explicit vector stores regressed on
        // Alder Lake. Keep the original memset for large clears (bench-canvas).
        const large = area.area() >= 4 * 1024 * 1024;
        for (@intCast(area.y0)..@intCast(area.y1)) |y| {
            const line = c.row(y)[@intCast(area.x0)..@intCast(area.x1)];
            if (large) @memset(line, value) else fillWords(line, value);
        }
    }

    /// Blends one premultiplied colour over pixel (`x`, `y`). No clip check.
    pub fn blendAt(c: *Canvas, x: usize, y: usize, src: Premul) void {
        const at = y * c.stride + x;
        c.pixels[at] = if (src.a == 255) src.pixel() else over(c.format, c.pixels[at], src);
    }

    fn blendSpan(c: *Canvas, y: usize, x0: usize, x1: usize, src: Premul) void {
        if (x1 <= x0 or src.a == 0) return;
        const line = c.row(y)[x0..x1];
        if (src.a == 255) {
            fillWords(line, src.pixel());
            return;
        }
        overSpan(c.format, line, src);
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

    /// `box` with its edges between pixels, where they are, and its shadow: for a box that moves
    /// (`Glide`).
    pub fn boxBetween(c: *Canvas, rect: Rect, style: BoxStyle, sh: ?Shadow) void {
        if (rect.isEmpty()) return;
        // The shadow stays on whole pixels, and reaches a pixel under the box: its soft edge
        // would show a line without shadow.
        if (sh) |shade| c.shadowAround(rect, style.radius, style.exponent, shade, 1);
        const area = c.bounds(rect.cover(c.scale, 1));
        if (area.isEmpty()) return;
        const s = c.scale.factor();
        const hw = rect.w * s / 2;
        const hh = rect.h * s / 2;
        const radius = c.scale.px(style.radius);
        const shape: Shape = .{ .cx = rect.x * s + hw, .cy = rect.y * s + hh, .hw = hw, .hh = hh, .r = if (radius > 0) @min(radius, @min(hw, hh)) else 0, .e = clampExponent(style.exponent) };
        const bw = @min(c.scale.line(style.border.width), @min(hw, hh));
        const fill = style.fill.premultiplied();
        const edge = if (bw > 0) style.border.color.premultiplied() else Premul.zero;
        if (fill.a == 0 and edge.a == 0) return;
        for (@intCast(area.y0)..@intCast(area.y1)) |y| {
            const py = @as(f32, @floatFromInt(y)) + 0.5;
            var x: usize = @intCast(area.x0);
            const end: usize = @intCast(area.x1);
            const span0, const span1 = shape.solidSpan(py, 0.5 + bw, x, end);
            // Between the corners the top and bottom rows are one colour.
            const reach = shape.hw - @max(shape.r, 0.5 + bw);
            const row_d = @abs(py - shape.cy) - shape.hh;
            const flat0: usize = @intFromFloat(std.math.clamp(@ceil(shape.cx - reach - 0.5), @as(f32, @floatFromInt(x)), @as(f32, @floatFromInt(end))));
            const flat1: usize = @intFromFloat(std.math.clamp(@floor(shape.cx + reach - 0.5) + 1, @as(f32, @floatFromInt(flat0)), @as(f32, @floatFromInt(end))));
            const flat = span1 <= span0 and reach > 0 and flat1 > flat0 and row_d > -@max(shape.r, 0.5 + bw);
            while (x < end) : (x += 1) {
                if (x == span0 and span1 > span0) {
                    c.blendSpan(y, span0, span1, fill);
                    x = span1 - 1;
                    continue;
                }
                const d = shape.distance(@as(f32, @floatFromInt(x)) + 0.5, py);
                const cover = coverage(d);
                if (flat and x == flat0) {
                    if (cover > 0) c.blendSpan(y, flat0, flat1, boxColor(fill, edge, bw, d, cover));
                    x = flat1 - 1;
                    continue;
                }
                if (cover > 0) c.blendAt(x, y, boxColor(fill, edge, bw, d, cover));
            }
        }
    }

    /// A box: filled, with an optional border inside its edge. Corners are superellipses.
    pub fn box(c: *Canvas, rect: Rect, style: BoxStyle) void {
        const outer = rect.snap(c.scale);
        // Snapped square edges cover whole pixels. No distance calculation is needed.
        if (style.radius == 0 and style.border.width == 0) return c.fillRect(outer, style.fill);
        const area = c.bounds(outer);
        if (area.isEmpty()) return;
        const shape = Shape.init(outer, c.scale.px(style.radius), style.exponent);
        const bw = @min(c.scale.line(style.border.width), @min(shape.hw, shape.hh));
        const fill = style.fill.premultiplied();
        const edge = if (bw > 0) style.border.color.premultiplied() else Premul.zero;
        if (fill.a == 0 and edge.a == 0) return;
        // Pixels at least this far inside are solid fill: no edge, no border.
        const solid = 0.5 + bw;
        // A quarter at a time, mirrored; the paths below are for small clips of big boxes.
        if (c.boxQuarters(outer, area, shape, bw, fill, edge, solid)) return;
        const cache = if (shape.r > 0) c.tryCache() else null;
        defer if (cache) |owned| c.doneWith(owned);
        const corner = if (cache) |owned| Corner.get(owned, shape, outer, c.split) else null;
        const radius: i32 = if (corner != null) @intFromFloat(shape.r) else 0;
        for (@intCast(area.y0)..@intCast(area.y1)) |y| {
            const py = @as(f32, @floatFromInt(y)) + 0.5;
            const iy: i32 = @intCast(y);
            const cy = @min(iy - outer.y0, outer.y1 - 1 - iy);
            var x0: usize, const x_end = shape.coverSpan(py, @intCast(area.x0), @intCast(area.x1));
            const span0, const span1 = shape.solidSpan(py, solid, x0, x_end);
            // On the top and bottom edges, between the corners, every pixel is as far from the
            // edge as the next: one colour, worked out once and blended a span at a time (the
            // edge rows were a tenth of a full frame, one pixel at a time; zui 2026-12-11).
            const flat0, const flat1 = shape.flatSpan(py, x0, x_end);
            while (x0 < x_end) : (x0 += 1) {
                if (x0 == span0 and span1 > span0) {
                    c.blendSpan(y, span0, span1, fill);
                    x0 = span1 - 1;
                    continue;
                }
                const px = @as(f32, @floatFromInt(x0)) + 0.5;
                const ix: i32 = @intCast(x0);
                const cx = @min(ix - outer.x0, outer.x1 - 1 - ix);
                const d = if (cy < radius and cx < radius) corner.?.distances[@intCast(cy)][@intCast(cx)] else shape.distance(px, py);
                const cover = coverage(d);
                if (x0 == flat0 and flat1 > flat0) {
                    if (cover > 0) overSpan(c.format, c.row(y)[flat0..flat1], boxColor(fill, edge, bw, d, cover));
                    x0 = flat1 - 1;
                    continue;
                }
                if (cover <= 0) continue;
                c.blendAt(x0, y, boxColor(fill, edge, bw, d, cover));
            }
        }
    }

    /// `box` a quarter at a time. A snapped box is symmetric to the bit: pixel x and pixel
    /// `x0 + x1 - 1 - x` have the same `|px - cx|` (both sides are whole or half numbers, exact in
    /// f32), so the same `distance`, and so have rows y and `y0 + y1 - 1 - y`. Each row of the top
    /// half is walked once, from where its cover starts to where its solid or flat middle starts;
    /// each distance worked out there is drawn up to four times. No span searches: the walk itself
    /// finds the ends. Returns false (and draws nothing) when the clip is so small against the
    /// box that walking the box's own edges would cost more than the old way.
    fn boxQuarters(c: *Canvas, outer: DeviceRect, area: DeviceRect, s: Shape, bw: f32, fill: Premul, edge: Premul, solid: f32) bool {
        // The mirror is exact while `px` and `|px - cx|` are: whole and half numbers well under 2^23.
        const limit = 1 << 22;
        if (@max(@abs(outer.x0), @abs(outer.x1), @abs(outer.y0), @abs(outer.y1)) > limit) return false;
        // XRGB under a clear fill: the solid run here can end a pixel off from `solidSpan`'s. A
        // solid pixel is left alone and one blended alone gets the alpha byte XRGB doesn't show,
        // so only that byte would differ; the old path keeps it byte for byte.
        if (fill.a == 0 and c.format == .xrgb8888) return false;
        const n: i32 = @intCast(outer.width());
        const m: i32 = @intCast(outer.height());
        if (2 * @as(i64, area.width()) + 64 < n or 2 * @as(i64, area.height()) + 64 < m) return false;
        const left = outer.x0;
        const top = outer.y0;
        const xm = left + @divFloor(n + 1, 2); // the left half, with the middle column when n is odd
        const ym = top + @divFloor(m + 1, 2);
        const mirror_x = outer.x0 + outer.x1 - 1;
        const mirror_y = outer.y0 + outer.y1 - 1;
        // Out here: ReleaseSafe fills an `undefined` array with 0xaa wherever it is declared, and per
        // row that was a tenth of a circle's time.
        var buf: [64]Edge = undefined;
        var t = top;
        // Only the rows of the top half that are, or mirror, a row of the area.
        const last_t = @min(ym, @max(area.y1, mirror_y + 1 - area.y0));
        t = @max(top, @min(area.y0, mirror_y + 1 - area.y1));
        while (t < last_t) : (t += 1) {
            const rows: [2]?usize = .{
                if (t >= area.y0 and t < area.y1) @intCast(t) else null,
                if (mirror_y - t != t and mirror_y - t >= area.y0 and mirror_y - t < area.y1) @intCast(mirror_y - t) else null,
            };
            if (rows[0] == null and rows[1] == null) continue;
            const py = @as(f32, @floatFromInt(t)) + 0.5;
            const qy = @abs(py - s.cy) - (s.hh - s.r);
            const corner_row = qy > 0 and s.r > 0;
            // On corner rows the solid run is taken only where `solidSpan` would take it, with
            // its margin: there the run inside the curve is one run (see `solidSpan`).
            var deep = solid;
            var solid_ok = true;
            if (corner_row) {
                deep = solid + (1 + s.r) / 65536;
                solid_ok = deep <= s.r / 2 and qy < s.r - deep;
            }
            // `distance` takes its straight branch, and gives the same value, from the first
            // column with `qx <= flat_q` to its mirror.
            const flat_q = @min(qy, 0);
            var x = left;
            if (s.e == 2 and corner_row) {
                // A circle's cover starts near where `coverSpan` estimates; pixels further out
                // than an uncovered one are uncovered (`coverSpan`).
                const outer_r = s.r + 0.5;
                const reach = s.hw - s.r + @sqrt(@max(outer_r * outer_r - qy * qy, 0));
                const est = @ceil(s.cx - reach - 0.5);
                x = if (est <= @as(f32, @floatFromInt(left))) left else if (est >= @as(f32, @floatFromInt(xm))) xm else @intFromFloat(est);
                while (x > left and coverage(s.distance(@as(f32, @floatFromInt(x - 1)) + 0.5, py)) > 0) x -= 1;
            }
            var count: usize = 0;
            var mid = xm;
            var mid_d: ?f32 = null; // null: solid fill
            while (x < xm) : (x += 1) {
                const px = @as(f32, @floatFromInt(x)) + 0.5;
                const qx = @abs(px - s.cx) - (s.hw - s.r);
                const d = s.distance(px, py);
                if (solid_ok and d <= -deep) {
                    mid = x;
                    break;
                }
                if (qx <= flat_q) {
                    mid = x;
                    mid_d = d;
                    break;
                }
                const cover = coverage(d);
                if (cover <= 0) continue;
                buf[count] = .{ .x = x, .color = boxColor(fill, edge, bw, d, cover) };
                count += 1;
                if (count == buf.len) {
                    c.edgesAt(rows, area, mirror_x, buf[0..count]);
                    count = 0;
                }
            }
            c.edgesAt(rows, area, mirror_x, buf[0..count]);
            // The middle, from `mid` to its mirror.
            const lo = @max(mid, area.x0);
            const hi = @min(mirror_x + 1 - mid, area.x1);
            if (lo < hi) for (rows) |maybe| if (maybe) |y| {
                if (mid_d) |d| {
                    const cover = coverage(d);
                    if (cover > 0) overSpan(c.format, c.row(y)[@intCast(lo)..@intCast(hi)], boxColor(fill, edge, bw, d, cover));
                } else c.blendSpan(y, @intCast(lo), @intCast(hi), fill);
            };
        }
        return true;
    }

    const Edge = struct { x: i32, color: Premul };

    /// Blends each edge pixel at its column and the mirrored one, on both rows. `edges` run left
    /// to right in the left half, so the clip is checked for the run, not for each pixel.
    fn edgesAt(c: *Canvas, rows: [2]?usize, area: DeviceRect, mirror_x: i32, edges: []const Edge) void {
        if (edges.len == 0) return;
        const first = edges[0].x;
        const last = edges[edges.len - 1].x;
        const in_clip = first >= area.x0 and mirror_x - first < area.x1 and mirror_x - last > last;
        if (in_clip and rows[0] != null and rows[1] != null) {
            // The usual case: all four mirrored pixels drawn, one 4-lane blend for the four.
            const up = c.row(rows[0].?);
            const down = c.row(rows[1].?);
            for (edges) |e| {
                const a: usize = @intCast(e.x);
                const b: usize = @intCast(mirror_x - e.x);
                const p = e.color.pixel();
                if (e.color.a == 255) {
                    up[a] = p;
                    up[b] = p;
                    down[a] = p;
                    down[b] = p;
                    continue;
                }
                const out = overQuad(c.format, .{ up[a], up[b], down[a], down[b] }, @bitCast(@as(Quad, @splat(p))));
                up[a] = out[0];
                up[b] = out[1];
                down[a] = out[2];
                down[b] = out[3];
            }
            return;
        }
        for (rows) |maybe| if (maybe) |y| {
            const line = c.row(y);
            if (in_clip) {
                for (edges) |e| {
                    const a: usize = @intCast(e.x);
                    const b: usize = @intCast(mirror_x - e.x);
                    if (e.color.a == 255) {
                        line[a] = e.color.pixel();
                        line[b] = e.color.pixel();
                    } else {
                        line[a] = over(c.format, line[a], e.color);
                        line[b] = over(c.format, line[b], e.color);
                    }
                }
                continue;
            }
            for (edges) |e| {
                if (e.x >= area.x0 and e.x < area.x1) c.blendAt(@intCast(e.x), y, e.color);
                const mx = mirror_x - e.x;
                if (mx != e.x and mx >= area.x0 and mx < area.x1) c.blendAt(@intCast(mx), y, e.color);
            }
        };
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

    /// The device row in the middle of a box's shadow.
    pub fn shadowMiddle(c: *const Canvas, rect: Rect, sh: Shadow) f32 {
        const s = c.scale.factor();
        const spread = sh.spread * s;
        return rect.y * s + sh.dy * s - spread + (rect.h * s + 2 * spread) / 2;
    }

    fn shadowShapes(c: *const Canvas, rect: Rect, radius: f32, exponent: f32, sh: Shadow) struct { Shape, Blurred } {
        const s = c.scale.factor();
        const owner = Shape.init(rect.snap(c.scale), c.scale.px(radius), exponent);
        const spread = sh.spread * s;
        const sx0 = rect.x * s + sh.dx * s - spread;
        const blurred: Blurred = .{
            .cx = sx0 + (rect.w * s + 2 * spread) / 2,
            .cy = c.shadowMiddle(rect, sh),
            .hw = @max(rect.w * s / 2 + spread, 0),
            .hh = @max(rect.h * s / 2 + spread, 0),
            .r = std.math.clamp((radius + sh.spread) * s, 0, @max(@min(rect.w * s / 2 + spread, rect.h * s / 2 + spread), 0)),
            .e = clampExponent(exponent),
            .sigma = @max(sh.blur, 0) * s / 2,
        };
        return .{ owner, blurred };
    }

    /// Whether this shadow can be replayed in small clips without rebuilding the mask.
    /// A hint only. Another painter can use or evict the mask before the next draw.
    pub fn shadowCached(c: *const Canvas, rect: Rect, style: BoxStyle, sh: Shadow) bool {
        if (rect.isEmpty()) return false;
        const cache = c.tryCache() orelse return false;
        defer c.doneWith(cache);
        const owner, const blur = c.shadowShapes(rect, style.radius, style.exponent, sh);
        const key = ShadowTiles.keyOf(c.shadowBounds(rect, sh), owner, blur) orelse return false;
        return cache.shadows.find(key) != null;
    }

    /// A soft shadow outside the box `rect` (with corners `radius`, `exponent`), as CSS `box-shadow`
    /// draws one: a Gaussian blur of the box, worked out per pixel from the error function (no blur
    /// pass), and left out under the box itself so see-through glass doesn't show it.
    pub fn shadow(c: *Canvas, rect: Rect, radius: f32, exponent: f32, sh: Shadow) void {
        c.shadowAround(rect, radius, exponent, sh, 0);
    }

    /// `shadow`, reaching `under` device pixels under the box.
    fn shadowAround(c: *Canvas, rect: Rect, radius: f32, exponent: f32, sh: Shadow, under: f32) void {
        const p = sh.color.premultiplied();
        if (p.a == 0 or rect.isEmpty()) return;
        const bounds_rect = c.shadowBounds(rect, sh);
        const area = c.bounds(bounds_rect);
        if (area.isEmpty()) return;
        var owner, const blurred = c.shadowShapes(rect, radius, exponent, sh);
        owner.hw = @max(0, owner.hw - under);
        owner.hh = @max(0, owner.hh - under);
        owner.r = @max(0, owner.r - under);
        if (blurred.hw <= 0 or blurred.hh <= 0) return;
        if (c.tryCache()) |cache| {
            defer c.doneWith(cache);
            if (cache.shadows.paint(c, bounds_rect, area, owner, blurred, p)) return;
        }
        // This strip will be painted again.
        if (c.split) |split| if (split.missed.load(.monotonic)) return;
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
            // Under the box nothing is drawn: skip its solid middle without working out a distance
            // for each pixel (most of a window's shadow area; zui, 2026-12-11).
            const under0, const under1 = owner.solidSpan(py, 0.5, x0, x0 + width);
            const clear_row = @abs(py - owner.cy) >= owner.hh + 1;
            // Each pixel's value worked out alone, a stretch at a time; then rounded, scaled and
            // blended `lanes` at a time. A pixel whose share rounds to 0 is left alone: before
            // 2026-12-11 a zero colour was blended there, which changed nothing but an XRGB
            // pixel's unused alpha byte.
            for ([2][2]usize{ .{ x0, under0 }, .{ under1, x0 + width } }) |part| {
                var x = part[0];
                while (x < part[1]) {
                    var values: [256]f32 = undefined;
                    const n = @min(values.len, part[1] - x);
                    for (values[0..n], x..) |*v, at| {
                        const px = @as(f32, @floatFromInt(at)) + 0.5;
                        // A pixel a whole pixel clear of the box's rectangle has none of the box
                        // over it, whatever the corners: no distance (with its powers) to work out.
                        const off_box = clear_row or @abs(px - owner.cx) >= owner.hw + 1;
                        const covered = if (off_box) 0 else coverage(owner.distance(px, py));
                        // Nothing under the box: a value of 0 draws nothing.
                        if (covered >= 1) {
                            v.* = 0;
                            continue;
                        }
                        // Away from the corners every step of a stepped row has the whole
                        // Gaussian: the same value all along, worked out once for the row.
                        const value = if (shade.kind == .stepped and @abs(px - blurred.cx) <= shade.inner_reach)
                            shade.inner
                        else
                            blurred.valueIn(&shade, px, py, if (have_columns) columns[at - x0] else null);
                        v.* = value * (1 - covered);
                    }
                    coverRow(c.format, c.row(y)[x..][0..n], values[0..n], p);
                    x += n;
                }
            }
        }
    }

    /// A linear gradient inside a box shape. A gentle one has fewer colours than rows, so plain
    /// rounding would show stripes: each pixel's rounding follows its place in a fixed 8 × 8
    /// pattern instead (`Ramp`), which the eye takes for the colours in between.
    pub fn gradient(c: *Canvas, g: Gradient) void {
        if (g.stop_count == 0) return;
        const outer = g.rect.snap(c.scale);
        const area = c.bounds(outer);
        if (area.isEmpty()) return;
        const shape = Shape.init(outer, c.scale.px(g.radius), g.exponent);
        const ramp: Ramp = .init(outer, g);
        for (@intCast(area.y0)..@intCast(area.y1)) |y| {
            const py = @as(f32, @floatFromInt(y)) + 0.5;
            // The straight part between two rounded corners may be solid
            // even when the row reaches the top or bottom of the shape.
            var solid = shape.solidSpan(py, 0.5, @intCast(area.x0), @intCast(area.x1));
            if (solid[0] == solid[1]) {
                const flat = shape.flatSpan(py, @intCast(area.x0), @intCast(area.x1));
                if (flat[0] < flat[1] and coverage(shape.distance(@as(f32, @floatFromInt(flat[0])) + 0.5, py)) >= 1) solid = flat;
            }
            const row_ = ramp.row(y);
            const pixels = c.row(y);
            var x: usize = @intCast(area.x0);
            while (x < area.x1) {
                const covered = x >= solid[0] and x < solid[1];
                // Steps start on the pattern's first column.
                if (covered and x % Ramp.step == 0) {
                    const part = ramp.partOf(row_.at(x));
                    const n = ramp.stepsLeft(row_, x, part, solid[1]) * Ramp.step;
                    if (n > 0) {
                        ramp.steps(c.format, pixels[x..][0..n], row_, x, part);
                        x += n;
                        continue;
                    }
                }
                const cover = if (covered) 1 else coverage(shape.distance(@as(f32, @floatFromInt(x)) + 0.5, py));
                if (cover > 0) {
                    const p = ramp.colour(row_, x);
                    if (p.a != 0) c.blendAt(x, y, p.scale(color_mod.byte(cover)));
                }
                x += 1;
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
        // From the shape's own corner, so that its pixels are the same wherever it is.
        const m = mapping(c, rect, view, full);
        // The segments in device pixels, once per call rather than once per pixel: the same
        // floats `segmentDistance` worked out from the mapped ends, in the same order.
        var buf: [max_stroke_segments]StrokeSegment = undefined;
        const segs = strokeSegments(m, points, ends, closed, &buf) orelse return strokePlain(c, rect, view, points, ends, closed, width, color);
        // A segment whose box is farther than this from a pixel centre can't reach it: its
        // distance is at least the gap along either axis, and the stroke covers nothing past
        // half + 0.5. The extra pixel is room for rounding in `segmentDistance`.
        const reach = half + 1.5;
        var near: [max_stroke_segments]u8 = undefined;
        for (@intCast(area.y0)..@intCast(area.y1)) |y| {
            const py = @as(f32, @floatFromInt(@as(i32, @intCast(y)) - full.y0)) + 0.5;
            // The segments this row can reach, in their order, and the columns they span.
            var n: usize = 0;
            var lo: f32 = std.math.inf(f32);
            var hi: f32 = -std.math.inf(f32);
            for (segs, 0..) |sg, i| {
                // NaN ends compare false and are kept, as the plain loop keeps them.
                if (sg.y0 - py > reach or py - sg.y1 > reach) continue;
                near[n] = @intCast(i);
                n += 1;
                lo = @min(lo, sg.x0);
                hi = @max(hi, sg.x1);
                if (!(sg.x0 == sg.x0 and sg.x1 == sg.x1)) {
                    lo = -std.math.inf(f32);
                    hi = std.math.inf(f32);
                }
            }
            if (n == 0) continue;
            // Columns whose centres lie within `reach` of [lo, hi].
            const left: f32 = @floatFromInt(area.x0 - full.x0);
            const right: f32 = @floatFromInt(area.x1 - full.x0);
            const first: usize = @intFromFloat(std.math.clamp(@floor(lo - reach - 0.5), left, right));
            const last: usize = @intFromFloat(std.math.clamp(@ceil(hi + reach + 0.5), left, right));
            for (first..last) |at| {
                const px = @as(f32, @floatFromInt(at)) + 0.5;
                const x: usize = @intCast(@as(i32, @intCast(at)) + full.x0);
                var nearest: f32 = std.math.inf(f32);
                for (near[0..n]) |i| {
                    const sg = &segs[i];
                    if (sg.x0 - px > reach or px - sg.x1 > reach) continue;
                    nearest = @min(nearest, sg.distance(px, py));
                }
                const cover = std.math.clamp(half + 0.5 - nearest, 0, 1);
                if (cover > 0) c.blendAt(x, y, p.scale(color_mod.byte(cover)));
            }
        }
    }

    /// `stroke` as it was: every segment for every pixel. For paths with more segments than
    /// `stroke` keeps on the stack, and the reference its tests compare with.
    fn strokePlain(c: *Canvas, rect: Rect, view: [2]f32, points: []const [2]f32, ends: []const u32, closed: bool, width: f32, color: Color) void {
        const p = color.premultiplied();
        if (p.a == 0 or !(view[0] > 0 and view[1] > 0) or !(width > 0)) return;
        const half = width * c.scale.factor() / 2;
        const full = rect.cover(c.scale, geom.toInt(@ceil(half)) + 1);
        const area = c.bounds(full);
        if (area.isEmpty()) return;
        const m = mapping(c, rect, view, full);
        for (@intCast(area.y0)..@intCast(area.y1)) |y| for (@intCast(area.x0)..@intCast(area.x1)) |x| {
            const q = [2]f32{
                @as(f32, @floatFromInt(@as(i32, @intCast(x)) - full.x0)) + 0.5,
                @as(f32, @floatFromInt(@as(i32, @intCast(y)) - full.y0)) + 0.5,
            };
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
        if (area.x0 == dest.x0 and area.x1 == dest.x1 and
            c.glyph(area, cov[@as(usize, @intCast(area.y0 - y)) * stride ..], stride, color)) return;
        const x0: usize = @intCast(area.x0 - x);
        for (@intCast(area.y0)..@intCast(area.y1)) |py| {
            const src = cov[@as(usize, @intCast(@as(i32, @intCast(py)) - y)) * stride + x0 ..][0..area.width()];
            maskRow(c.format, c.row(py)[@intCast(area.x0)..@intCast(area.x1)], src, color);
        }
    }

    /// `mask` for one that isn't cut left or right, whole vector steps at a time: a step that reaches past the
    /// mask's right edge has a coverage of 0 there, which leaves those pixels as they are. A letter
    /// is about one step and a bit wide, so blending the bit a pixel at a time took most of its
    /// time. Returns false (and draws nothing) when a step would reach past the clip.
    fn glyph(c: *Canvas, area: DeviceRect, cov: []const u8, stride: usize, color: Premul) bool {
        const w: usize = area.width();
        // Whole steps, and half of one when that is enough for the rest.
        const rest = w % lanes;
        const wide = if (rest == 0) w else if (rest <= half_lanes) w - rest + half_lanes else w - rest + lanes;
        const x: usize = @intCast(area.x0);
        if (wide > 8 * lanes or x + wide > @min(@as(usize, @intCast(c.clip.x1)), c.width)) return false;
        const at = @as(usize, @intCast(area.y0)) * c.stride + x;
        switch (c.format) {
            inline else => |format| switch (color.a == 255) {
                inline else => |solid| glyphRows(format, c.pixels[at..], c.stride, area.height(), cov, stride, w, wide, color.pixel(), solid),
            },
        }
        return true;
    }

    fn blendMask(c: *Canvas, full: DeviceRect, area: DeviceRect, m: []const f32, p: Premul) void {
        const w = full.width();
        const mx: usize = @intCast(area.x0 - full.x0);
        for (@intCast(area.y0)..@intCast(area.y1)) |y| {
            const my: usize = @intCast(@as(i32, @intCast(y)) - full.y0);
            coverRow(c.format, c.row(y)[@intCast(area.x0)..@intCast(area.x1)], m[my * w + mx ..][0..area.width()], p);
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
        if (same and !(radius > 0) and fade == 255) {
            // A square copy at full strength (lull's ring, 30 times a second): every pixel is
            // inside the box, so no shape and no scaling; opaque pixels are stored, others blended.
            for (@intCast(area.y0)..@intCast(area.y1)) |y| {
                const ly: usize = @intCast(@as(i32, @intCast(y)) - dest.y0);
                const lx0: usize = @intCast(area.x0 - dest.x0);
                const src = img.pixels[ly * stride + lx0 ..][0..area.width()];
                const dst = c.row(y)[@intCast(area.x0)..@intCast(area.x1)];
                overRow(c.format, dst, src);
            }
            return;
        }
        const pixels: Pixels = .{ .img = img, .stride = stride, .dest = dest, .same = same };
        // A stretch of columns at a time: where each reads the picture is the same on every row.
        var columns: Columns = undefined;
        var x0: usize = @intCast(area.x0);
        while (x0 < area.x1) : (x0 += Columns.most) {
            const x1 = @min(x0 + Columns.most, @as(usize, @intCast(area.x1)));
            if (!same) columns.prepare(pixels, x0, x1);
            for (@intCast(area.y0)..@intCast(area.y1)) |y| {
                const py = @as(f32, @floatFromInt(y)) + 0.5;
                // Between these every pixel is whole, and drawn many at a time.
                const whole0, const whole1 = if (shape.r > 0) shape.solidSpan(py, 0.5, x0, x1) else .{ x0, x1 };
                if (whole0 < whole1) {
                    var row_buf: [Columns.most]u32 = undefined;
                    const n = whole1 - whole0;
                    const src = if (same) pixels.rowOf(y)[pixels.across(whole0)..][0..n] else blk: {
                        columns.row(pixels, y, whole0 - x0, row_buf[0..n]);
                        break :blk row_buf[0..n];
                    };
                    fadedRow(c.format, c.row(y)[whole0..whole1], src, fade);
                }
                for ([2][2]usize{ .{ x0, whole0 }, .{ whole1, x1 } }) |part| for (part[0]..part[1]) |x| {
                    const cover = coverage(shape.distance(@as(f32, @floatFromInt(x)) + 0.5, py));
                    if (cover <= 0) continue;
                    var src = pixels.at(x, y);
                    const k = color_mod.mul255(fade, color_mod.byte(cover));
                    if (k < 255) src = src.scale(k);
                    if (src.a == 0 and src.r == 0 and src.g == 0 and src.b == 0) continue;
                    c.blendAt(x, y, src);
                };
            }
        }
    }
};

/// A picture as it lies on the canvas: what each device pixel of `dest` shows of it.
const Pixels = struct {
    img: Image,
    stride: usize,
    dest: DeviceRect,
    /// Drawn at its own size: nothing to scale.
    same: bool,

    /// Row `y` of the canvas in a picture drawn at its own size.
    fn rowOf(p: Pixels, y: usize) []const u32 {
        return p.img.pixels[p.down(y) * p.stride ..][0..p.img.width];
    }
    fn down(p: Pixels, y: usize) usize {
        return @intCast(@as(i32, @intCast(y)) - p.dest.y0);
    }
    fn across(p: Pixels, x: usize) usize {
        return @intCast(@as(i32, @intCast(x)) - p.dest.x0);
    }
    /// Where the centre of pixel `i` of `n` falls among `of` picture pixels.
    fn place(i: usize, of: u32, n: u32) f32 {
        const ratio = @as(f32, @floatFromInt(of)) / @as(f32, @floatFromInt(n));
        return std.math.clamp((@as(f32, @floatFromInt(i)) + 0.5) * ratio - 0.5, 0, @as(f32, @floatFromInt(of - 1)));
    }
    fn at(p: Pixels, x: usize, y: usize) Premul {
        if (p.same) return .fromPixel(p.rowOf(y)[p.across(x)]);
        return bilinear(p.img.pixels, p.stride, p.img.width, p.img.height, place(p.across(x), p.img.width, p.dest.width()), place(p.down(y), p.img.height, p.dest.height()));
    }
};

/// Where a stretch of columns reads a scaled picture: the two pixels each lies between, and how far
/// it is towards the second.
const Columns = struct {
    const most = 256;
    first: [most]u32,
    second: [most]u32,
    share: [most]f32,

    fn prepare(c: *Columns, p: Pixels, x0: usize, x1: usize) void {
        for (x0..x1, 0..) |x, i| {
            const fx = Pixels.place(p.across(x), p.img.width, p.dest.width());
            c.first[i] = @intFromFloat(fx);
            c.second[i] = @min(c.first[i] + 1, p.img.width - 1);
            c.share[i] = fx - @as(f32, @floatFromInt(c.first[i]));
        }
    }

    const at_once = 4;
    const Channels = @Vector(at_once * 4, f32);
    fn channels(row_px: []const u32, places: *const [at_once]u32) Channels {
        var w: @Vector(at_once, u32) = undefined;
        inline for (0..at_once) |i| w[i] = row_px[places[i]];
        return @floatFromInt(@as(@Vector(at_once * 4, u8), @bitCast(w)));
    }

    /// Row `y` of the canvas from column `from` of the stretch: what `bilinear` gives for each, the
    /// same operations in the same order on `at_once` pixels at a time.
    fn row(c: *const Columns, p: Pixels, y: usize, from: usize, out: []u32) void {
        const fy = Pixels.place(p.down(y), p.img.height, p.dest.height());
        const y0: usize = @intFromFloat(fy);
        const y1 = @min(y0 + 1, p.img.height - 1);
        const wy = fy - @as(f32, @floatFromInt(y0));
        const above = p.img.pixels[y0 * p.stride ..][0..p.img.width];
        const below = p.img.pixels[y1 * p.stride ..][0..p.img.width];
        const one: Channels = @splat(1);
        const down: Channels = @splat(wy);
        const spread: @Vector(at_once * 4, i32) = comptime placesOf(at_once);
        var i: usize = 0;
        while (i + at_once <= out.len) : (i += at_once) {
            const first = c.first[from + i ..][0..at_once];
            const second = c.second[from + i ..][0..at_once];
            const share: Channels = @shuffle(f32, @as(@Vector(at_once, f32), c.share[from + i ..][0..at_once].*), undefined, spread);
            const top = channels(above, first) * (one - share) + channels(above, second) * share;
            const bottom = channels(below, first) * (one - share) + channels(below, second) * share;
            const sum = top * (one - down) + bottom * down;
            const kept = @round(@min(@max(sum, @as(Channels, @splat(0))), @as(Channels, @splat(255))));
            out[i..][0..at_once].* = @as(@Vector(at_once, u32), @bitCast(@as(@Vector(at_once * 4, u8), @intFromFloat(kept))));
        }
        for (out[i..], from + i..) |*o, at| {
            o.* = blend4(above[c.first[at]], above[c.second[at]], below[c.first[at]], below[c.second[at]], c.share[at], wy);
        }
    }
};

/// `src` at the strength `fade`, then `over` `dst`. A clear pixel leaves the one under it as it was.
fn fadedRow(format: Format, dst: []u32, src: []const u32, fade: u8) void {
    std.debug.assert(dst.len == src.len);
    const strength: Wide = @splat(fade);
    var i: usize = 0;
    while (i + lanes <= dst.len) : (i += lanes) {
        var s: Bytes = @bitCast(load(src, i));
        if (fade < 255) s = mul255Bytes(s, strength);
        const d = load(dst, i);
        dst[i..][0..lanes].* = @select(u32, @as(Words, @bitCast(s)) != @as(Words, @splat(0)), overWords(format, d, s), d);
    }
    for (dst[i..], src[i..]) |*d, px| {
        const p: Premul = if (fade < 255) Premul.fromPixel(px).scale(fade) else .fromPixel(px);
        if (p.pixel() != 0) d.* = over(format, d.*, p);
    }
}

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

/// Pixels per step of the vector blends: 8 with AVX2, 4 with SSE2 or NEON. Zig 0.17 doesn't
/// vectorize loops by itself (knowledge bank, lesson 2026-12-11), so the hot loops say it. Each
/// gives exactly the bytes its plain version gives: the same integer arithmetic, and the same
/// float operations in the same order (Zig doesn't fuse or reorder them unless asked); the tests
/// compare them pixel for pixel.
const lanes = std.simd.suggestVectorLength(u32) orelse 4;
const Bytes = @Vector(lanes * 4, u8);
const Wide = @Vector(lanes * 4, u16);
const Words = @Vector(lanes, u32);
const Floats = @Vector(lanes, f32);
const PerPixel = @Vector(lanes, u8);

// A run of equal pixels can end with an overlapping store, unlike a blend.
// Keep every store within the slice, including on clipped and padded rows.
fn fillWords(line: []u32, pixel: u32) void {
    if (line.len < lanes) return @memset(line, pixel);
    const batch: Words = @splat(pixel);
    var i: usize = 0;
    while (i + 4 * lanes <= line.len) : (i += 4 * lanes) {
        // One bounds check for the four stores: in ReleaseSafe each slice of `line` checks its
        // own, which cost more than the stores themselves (2.2× fillWords' instructions).
        const chunk = line[i..][0 .. 4 * lanes];
        inline for (0..4) |j| chunk[j * lanes ..][0..lanes].* = batch;
    }
    while (i + lanes <= line.len) : (i += lanes) line[i..][0..lanes].* = batch;
    if (i < line.len) line[line.len - lanes ..][0..lanes].* = batch;
}

/// Shuffle masks: each pixel's alpha (byte 3 of its little-endian word) to all four of its bytes,
/// and one byte per pixel (a `PerPixel`) to all four bytes of that pixel.
const alpha_places: [lanes * 4]i32 = blk: {
    var m: [lanes * 4]i32 = undefined;
    for (&m, 0..) |*to, b| to.* = @intCast(b / 4 * 4 + 3);
    break :blk m;
};
const byte_places: [lanes * 4]i32 = placesOf(lanes);
fn placesOf(comptime n: comptime_int) [n * 4]i32 {
    var m: [n * 4]i32 = undefined;
    for (&m, 0..) |*to, b| to.* = @intCast(b / 4);
    return m;
}
const alpha_to_pixel: @Vector(lanes * 4, i32) = alpha_places;
const byte_to_pixel: @Vector(lanes * 4, i32) = byte_places;

/// `mul255` on every byte: `d * k / 255`, rounded the same way. Narrowed with `@truncate`, which
/// can't fail here and keeps ReleaseSafe from checking each lane.
fn mul255Bytes(d: Bytes, k: Wide) Bytes {
    return mul255Of(lanes * 4, d, k);
}
inline fn mul255Of(comptime n: comptime_int, d: @Vector(n, u8), k: @Vector(n, u16)) @Vector(n, u8) {
    const W = @Vector(n, u16);
    // The most this comes to is 255 * 255 + 128 + 254: it can't wrap.
    const t = @as(W, d) *% k +% @as(W, @splat(128));
    return @truncate((t +% (t >> @splat(8))) >> @splat(8));
}

/// `over` on `lanes` pixels at once: premultiplied `s` over `d`.
fn overWords(format: Format, d: Words, s: Bytes) Words {
    const keep = @as(Wide, @splat(255)) - @as(Wide, @shuffle(u8, s, undefined, alpha_to_pixel));
    const out: Words = @bitCast(s +| mul255Bytes(@bitCast(d), keep));
    return if (format == .xrgb8888) out | @as(Words, @splat(0xff000000)) else out;
}

/// `overWords` on 4 pixels: the four mirrored copies of one edge pixel of a box.
const Quad = @Vector(4, u32);
fn overQuad(format: Format, d: Quad, s: @Vector(16, u8)) Quad {
    return overAny(4, format, d, s);
}

/// `overWords` on `n` pixels, whatever the processor's own width.
inline fn overAny(comptime n: comptime_int, format: Format, d: @Vector(n, u32), s: @Vector(n * 4, u8)) @Vector(n, u32) {
    const to_pixel: @Vector(n * 4, i32) = comptime blk: {
        var m: [n * 4]i32 = undefined;
        for (&m, 0..) |*to, b| to.* = @intCast(b / 4 * 4 + 3);
        break :blk m;
    };
    const W = @Vector(n * 4, u16);
    const keep = @as(W, @splat(255)) - @as(W, @shuffle(u8, s, undefined, to_pixel));
    const out: @Vector(n, u32) = @bitCast(s +| mul255Of(n * 4, @bitCast(d), keep));
    return if (format == .xrgb8888) out | @as(@Vector(n, u32), @splat(0xff000000)) else out;
}

/// `color.byte` on every lane: 0 for NaN and below, 255 from 1 up, rounded between.
fn bytesOf(v: Floats) PerPixel {
    const zero: Floats = @splat(0);
    const kept = @select(f32, v > zero, @min(v, @as(Floats, @splat(1))), zero);
    return @intFromFloat(@round(kept * @as(Floats, @splat(255))));
}

/// Loads `lanes` pixels. As words, then bitcast where bytes are wanted: straight from `[n]u32` to
/// bytes compiles to one byte insert per lane (lesson 2026-12-11 (later)).
fn load(row: []const u32, i: usize) Words {
    return row[i..][0..lanes].*;
}

/// `over` with one colour on a whole span. About 5x faster than the plain loop.
pub fn overSpan(format: Format, line: []u32, src: Premul) void {
    const s: Bytes = @bitCast(@as(Words, @splat(src.pixel())));
    var i: usize = 0;
    while (i + lanes <= line.len) : (i += lanes) line[i..][0..lanes].* = overWords(format, load(line, i), s);
    for (line[i..]) |*px| px.* = over(format, px.*, src);
}

/// `over` for a row of premultiplied pixels onto a row of the same length: each source pixel's
/// own alpha says how much of the destination shows through.
pub fn overRow(format: Format, dst: []u32, src: []const u32) void {
    std.debug.assert(dst.len == src.len);
    var i: usize = 0;
    while (i + lanes <= dst.len) : (i += lanes) dst[i..][0..lanes].* = overWords(format, load(dst, i), @bitCast(load(src, i)));
    for (dst[i..], src[i..]) |*d, px| d.* = over(format, d.*, .fromPixel(px));
}

const half_lanes = lanes / 2;

/// `ink` scaled by each of `n` coverage bytes, then `over` each pixel; 0 leaves one as it was.
/// `solid` is an ink whose alpha is 255: scaled, its alpha is the coverage itself.
inline fn maskStep(comptime n: comptime_int, comptime solid: bool, comptime format: Format, dst: *[n]u32, a: @Vector(n, u8), ink: u32) void {
    if (@as(@Int(.unsigned, n * 8), @bitCast(a)) == 0) return;
    const W = @Vector(n * 4, u16);
    const spread: W = @shuffle(u8, a, undefined, @as([n * 4]i32, byte_places[0 .. n * 4].*));
    const s = mul255Of(n * 4, @bitCast(@as(@Vector(n, u32), @splat(ink))), spread);
    const d: @Vector(n, u32) = dst.*;
    const alpha: W = if (solid) spread else @shuffle(u8, s, undefined, @as([n * 4]i32, alpha_places[0 .. n * 4].*));
    const blended: @Vector(n, u32) = @bitCast(s +| mul255Of(n * 4, @bitCast(d), @as(W, @splat(255)) - alpha));
    // Where nothing is covered, `blended` is `d` again; only XRGB's alpha byte would change.
    const made: @Vector(n, u32) = if (format == .argb8888) @splat(0) else @select(u32, a != @as(@Vector(n, u8), @splat(0)), @as(@Vector(n, u32), @splat(0xff000000)), @as(@Vector(n, u32), @splat(0)));
    dst.* = blended | made;
}

/// The rows of `Canvas.glyph`: `wide` pixels of each, of which the mask has `w`.
fn glyphRows(comptime format: Format, pixels: []u32, pitch: usize, rows: usize, cov: []const u8, stride: usize, w: usize, wide: usize, ink: u32, comptime solid: bool) void {
    var padded: [8 * lanes]u8 = undefined;
    const last = wide - wide % lanes - if (wide % lanes == 0) @as(usize, lanes) else 0;
    // The last step's coverage: only what belongs to this row.
    const own = steps_across < @as(PerPixel, @splat(@intCast(w - last)));
    for (0..rows) |y| {
        const line = pixels[y * pitch ..][0..wide];
        // The mask's last rows may end before the step does.
        const src = if (y * stride + wide <= cov.len) cov[y * stride ..][0..wide] else blk: {
            @memcpy(padded[0..w], cov[y * stride ..][0..w]);
            @memset(padded[w..wide], 0);
            break :blk padded[0..wide];
        };
        var i: usize = 0;
        while (i < last) : (i += lanes) maskStep(lanes, solid, format, line[i..][0..lanes], src[i..][0..lanes].*, ink);
        if (wide - last == lanes) {
            const a = @select(u8, own, @as(PerPixel, src[last..][0..lanes].*), @as(PerPixel, @splat(0)));
            maskStep(lanes, solid, format, line[last..][0..lanes], a, ink);
        } else {
            const mine = std.simd.extract(own, 0, half_lanes);
            const a = @select(u8, mine, @as(@Vector(half_lanes, u8), src[last..][0..half_lanes].*), @as(@Vector(half_lanes, u8), @splat(0)));
            maskStep(half_lanes, solid, format, line[last..][0..half_lanes], a, ink);
        }
    }
}

/// `color` scaled by each coverage byte, then `over` each pixel of `dst`: a glyph's row. The same
/// bytes as `over(dst, color.scale(a))`, with 0 leaving a pixel as it was, alpha byte and all.
pub fn maskRow(format: Format, dst: []u32, cov: []const u8, color: Premul) void {
    std.debug.assert(dst.len == cov.len);
    var i: usize = 0;
    switch (format) {
        inline else => |f| while (i + lanes <= dst.len) : (i += lanes) maskStep(lanes, false, f, dst[i..][0..lanes], cov[i..][0..lanes].*, color.pixel()),
    }
    for (dst[i..], cov[i..]) |*d, a| {
        if (a != 0) d.* = over(format, d.*, if (a == 255) color else color.scale(a));
    }
}

/// `color` scaled by `byte(value)` for each pixel, then `over` it: a row of a shadow or a path. A
/// value that rounds to 0 leaves its pixel as it was (alpha byte and all), as a path always did.
fn coverRow(format: Format, dst: []u32, values: []const f32, color: Premul) void {
    std.debug.assert(dst.len == values.len);
    const ink: Bytes = @bitCast(@as(Words, @splat(color.pixel())));
    var i: usize = 0;
    while (i + lanes <= dst.len) : (i += lanes) {
        const b = bytesOf(values[i..][0..lanes].*);
        const on = b != @as(PerPixel, @splat(0));
        if (!@reduce(.Or, on)) continue;
        const s = mul255Bytes(ink, @as(Wide, @shuffle(u8, b, undefined, byte_to_pixel)));
        const d = load(dst, i);
        dst[i..][0..lanes].* = @select(u32, on, overWords(format, d, s), d);
    }
    for (dst[i..], values[i..]) |*d, v| {
        const b = color_mod.byte(v);
        if (b > 0) d.* = over(format, d.*, color.scale(b));
    }
}

/// The colour drawn over black at full strength: what an XRGB clear writes for a see-through colour.
fn opaqueOf(c: Color) Premul {
    var p = c.premultiplied();
    p.a = 255;
    return p;
}

/// A box's colour at a pixel `d` from its edge, with coverage `cover` (> 0).
fn boxColor(fill: Premul, edge: Premul, bw: f32, d: f32, cover: f32) Premul {
    if (!(bw > 0)) return fill.scale(color_mod.byte(cover));
    // The fill and the border cover parts of the pixel that don't overlap, so their shares add
    // up. Blended one after the other, the second would also cover the first's share and let the
    // background through (25% at an even split; zui review 2026-12-09).
    const inner = coverage(d + bw);
    return fill.scale(color_mod.byte(inner)).plus(edge.scale(color_mod.byte(cover - inner)));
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
        var g = @sqrt(gx * gx + gy * gy) * n / sum;
        // Far from a corner with a high exponent, gx * gx passes f32's range and g came out
        // infinite: a distance of 0, half covered, many pixels away (a shadow's box at exponent
        // 20 showed through; found by a test, zui 2026-12-11). Only then, the long way round.
        if (std.math.isInf(g)) g = std.math.hypot(gx, gy) * (n / sum);
        if (!(g > 1e-6)) return s.r * (n - 1);
        return s.r * (n - 1) / g;
    }

    /// The pixels of the row whose centre is at `py` that lie at least `depth` device pixels inside
    /// the edge, as [start, end) within [`x0`, `x_end`); empty (both `x_end`) on rows within
    /// `depth` of the top or bottom edge. A depth of 0.5 is "fully covered". Every pixel in it has
    /// `distance <= -depth`, so callers can skip the distance there (tested pixel by pixel).
    pub fn solidSpan(s: *const Shape, py: f32, depth: f32, x0: usize, x_end: usize) [2]usize {
        const none: [2]usize = .{ x_end, x_end };
        const first: f32 = @floatFromInt(x0);
        const last: f32 = @floatFromInt(x_end);
        // Rows clear of the top and bottom edges and of the corners: the straight middle.
        if (@abs(py - s.cy) - s.hh <= -@max(s.r, depth)) {
            const reach = s.hw - depth;
            if (!(reach > 0)) return none;
            const lo = std.math.clamp(@ceil(s.cx - reach - 0.5), first, last);
            const hi = std.math.clamp(@floor(s.cx + reach - 0.5) + 1, lo, last);
            return .{ @intFromFloat(lo), @intFromFloat(hi) };
        }
        // Rows through the corners. A circle is nothing but corners: before 2026-12-14 every
        // pixel of one worked out its own distance (a calculator's 35 round keys took 6 of its
        // 7.5 ms). The run inside the corner curve drawn `depth` further in is solid. Its ends
        // are estimated from that curve, then checked with `distance` itself, a little deeper
        // than asked (`margin`); a failed end gives up pixels rather than take one that fails.
        //
        // Why two checked ends hold for every pixel between them: along a row, `distance` is
        // flat between the corners and, in each corner, has no bump above -r/2. It may dip
        // below the flat value first (high exponents), then grows to the edge. So above -r/2,
        // "at least `depth` in" is one run, as long as `depth` is at most r/2 and the flat
        // middle passes too. Below -r/2 the corner estimate does have bumps: up to 0.09 r for
        // exponents under 2, and its f32 underflow deep inside corners of exponent 20. All
        // checked against the f64 formula and this f32 code (zui-stress/tally-2026-12-14-a/
        // probes, 2026-12-14): bumps above -r/2 and f32 errors stayed under 4e-7 r, which
        // `margin` covers many times over.
        const margin = (1 + s.r) / 65536;
        const deep = depth + margin;
        const qy = @abs(py - s.cy) - (s.hh - s.r);
        const inset = s.r - deep;
        if (!(deep <= s.r / 2 and qy > 0 and qy < inset)) return none;
        const v = qy / inset;
        const u = if (s.e == 2) @sqrt(@max(1 - v * v, 0)) else std.math.pow(f32, @max(1 - powE(v, s.e), 0), 1 / s.e);
        const reach = s.hw - s.r + inset * u;
        var lo: usize = @intFromFloat(std.math.clamp(@ceil(s.cx - reach - 0.5), first, last));
        var hi: usize = @intFromFloat(std.math.clamp(@floor(s.cx + reach - 0.5) + 1, @as(f32, @floatFromInt(lo)), last));
        // The inset curve is exact for circles and within a pixel or two otherwise: step in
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
    /// within [`x0`, `x_end`): every pixel outside it has a `coverage` of 0 (tested pixel by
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
        const outer = s.r + 0.5;
        const reach = s.hw - s.r + @sqrt(@max(outer * outer - qy * qy, 0));
        const first: f32 = @floatFromInt(x0);
        const last: f32 = @floatFromInt(x_end);
        // The estimates sit left and right of the centre, so the uncovered pixel found next to
        // each end lies on its own side.
        var lo: usize = @intFromFloat(std.math.clamp(@ceil(s.cx - reach - 0.5), first, last));
        var hi: usize = @intFromFloat(std.math.clamp(@floor(s.cx + reach - 0.5) + 1, first, last));
        while (lo > x0 and s.covers(lo - 1, py)) lo -= 1;
        while (hi < x_end and s.covers(hi, py)) hi += 1;
        // Then in past any uncovered pixels, each checked.
        while (lo < hi and !s.covers(lo, py)) lo += 1;
        while (hi > lo and !s.covers(hi - 1, py)) hi -= 1;
        return .{ lo, hi };
    }

    /// Whether pixel column `x` on the row at `py` has any coverage, as `distance` says.
    fn covers(s: *const Shape, x: usize, py: f32) bool {
        return coverage(s.distance(@as(f32, @floatFromInt(x)) + 0.5, py)) > 0;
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
        var lo: usize = @intFromFloat(std.math.clamp(@ceil(s.cx - reach - 0.5), first, last));
        var hi: usize = @intFromFloat(std.math.clamp(@floor(s.cx + reach - 0.5) + 1, first, last));
        // The estimate is within a pixel of the true ends; a few checked steps settle it.
        for (0..3) |_| {
            if (lo > x0 and s.straightAt(lo - 1)) lo -= 1;
            if (lo < hi and !s.straightAt(lo)) lo += 1;
            if (hi < x_end and s.straightAt(hi)) hi += 1;
            if (hi > lo and !s.straightAt(hi - 1)) hi -= 1;
        }
        if (!(hi > lo and s.straightAt(lo) and s.straightAt(hi - 1))) return none;
        return .{ lo, hi };
    }

    /// `distance`'s test for "between the corners" at pixel column `x`.
    fn straightAt(s: *const Shape, x: usize) bool {
        const px = @as(f32, @floatFromInt(x)) + 0.5;
        return @abs(px - s.cx) - (s.hw - s.r) <= 0;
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
        /// Stepped rows: within `inner_reach` of the centre (across) every step's share across is
        /// exactly 1 (`erfFast` is ±1 from 4 on, and this keeps a margin), so the value there is
        /// `inner`, summed as `valueIn` sums it. A negative reach: no such pixels.
        inner_reach: f32 = -1,
        inner: f32 = 0,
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
        var narrowest = b.hw;
        for (&r.half, &r.weight) |*half, *weight| {
            half.* = shape.halfWidthAt(y - t);
            weight.* = gaussian(t, b.sigma);
            narrowest = @min(narrowest, half.*);
            t += r.step;
        }
        // Where (x ± half) * k is at least 4.01 for every step's half, with a pixel to spare.
        r.inner_reach = narrowest - 4.01 / k - 1;
        const one: f32 = 1;
        for (r.weight) |weight| r.inner += one * weight * r.step;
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

/// Every snapped G2 corner of the same whole-pixel radius has the same
/// distances. Store one quadrant and mirror the indices at the other edges.
const Corner = struct {
    const max_radius = 24;
    ready: bool = false,
    distances: [max_radius][max_radius]f32 = undefined,

    fn get(cache: *PaintCache, s: Shape, outer: DeviceRect, split: ?Canvas.Split) ?*const Corner {
        if (s.e != g2_exponent or s.r < 1 or s.r > max_radius or @trunc(s.r) != s.r or
            outer.x0 < -1048576 or outer.y0 < -1048576 or outer.x1 > 1048576 or outer.y1 > 1048576) return null;
        const r: usize = @intFromFloat(s.r);
        const corner = &cache.corners[r - 1];
        if (!corner.ready) {
            if (split) |strip| {
                _ = strip.corners.fetchOr(@as(u32, 1) << @intCast(r - 1), .monotonic);
                return null;
            }
            corner.build(r);
        }
        return corner;
    }

    fn build(corner: *Corner, r: usize) void {
        const side: f32 = @floatFromInt(r);
        const shape: Shape = .{ .hw = side, .hh = side, .cx = side, .cy = side, .r = side, .e = g2_exponent };
        for (0..r) |y| for (0..r) |x| {
            corner.distances[y][x] = shape.distance(@as(f32, @floatFromInt(x)) + 0.5, @as(f32, @floatFromInt(y)) + 0.5);
        };
        corner.ready = true;
    }
};

/// The coverage of a blurred box, independent of its colour and background.
/// In the straight middle the same column (or row) repeats, so a large panel
/// needs only the four corners and one sample along each straight edge.
const ShadowTiles = struct {
    const Key = struct { owner: Shape, blur: Blurred, w: u32, h: u32 };
    const Tile = struct {
        key: ?Key = null,
        /// When it was last drawn, counted in draws. The one longest ago makes room for a new one.
        used: u64 = 0,
        x: Axis = undefined,
        y: Axis = undefined,
        mask: [128 * 1024]u8 = undefined,
    };
    /// At a fractional scale, equal boxes start at different parts of a pixel, and each part needs a
    /// mask of its own: nine for a grid at 4/3. With only 4 kept, every one was made again on every
    /// frame, 8 of a 1440p frame's 12 ms (zui-stress, 2026-12-22). Only what is drawn into costs
    /// memory: about 8 KB for a card's shadow.
    tiles: [32]Tile = @splat(.{}),
    draws: u64 = 0,

    const Axis = struct {
        first: usize,
        last: usize,
        stride: usize,

        fn init(n: usize, a: f32, inner_a: f32, b: f32, inner_b: f32) Axis {
            // Stay two pixels clear of the limits so rounding of the
            // distance and Gaussian calculations cannot change a sample.
            const start = @max(a - inner_a, b - inner_b) + 2;
            const end = @min(a + inner_a, b + inner_b) - 2;
            const limit: f32 = @floatFromInt(n);
            const left: usize = @intFromFloat(std.math.clamp(@ceil(start), 0, limit));
            const right: usize = @intFromFloat(std.math.clamp(@floor(end), 0, limit));
            if (left >= right) return .{ .first = n, .last = n, .stride = n };
            return .{ .first = left, .last = right, .stride = n - (right - left) + 1 };
        }

        fn source(axis: Axis, i: usize) usize {
            if (i < axis.first) return i;
            if (i < axis.last) return axis.first;
            return axis.first + 1 + (i - axis.last);
        }

        fn centre(axis: Axis, i: usize) f32 {
            const pos = if (i <= axis.first) i else axis.last + (i - axis.first - 1);
            return @as(f32, @floatFromInt(pos)) + 0.5;
        }
    };

    fn keyOf(bounds: DeviceRect, owner: Shape, blur: Blurred) ?Key {
        if (blur.sigma < 0.25 or bounds.width() > 16384 or bounds.height() > 16384 or
            bounds.x1 > 1 << 22 or bounds.y1 > 1 << 22) return null;
        var key: Key = .{ .owner = owner, .blur = blur, .w = bounds.width(), .h = bounds.height() };
        // Only normalise a centre if translating it by whole pixels loses
        // no precision. A fractional shift changes the coverage.
        if (!relative(&key.owner.cx, bounds.x0) or !relative(&key.owner.cy, bounds.y0) or
            !relative(&key.blur.cx, bounds.x0) or !relative(&key.blur.cy, bounds.y0)) return null;
        return key;
    }

    fn paint(cache: *ShadowTiles, c: *Canvas, bounds: DeviceRect, area: DeviceRect, owner: Shape, blur: Blurred, p: Premul) bool {
        const key = keyOf(bounds, owner, blur) orelse return false;
        // Reuse the mask on partial redraws too, but don't build one for a small clip.
        const seen = if (c.split) |strip| strip.clip.meet(bounds).meet(c.whole()) else area;
        const tile = cache.get(key, seen.area() * 2 >= bounds.area(), c.split) orelse return false;
        const left: usize = @intCast(area.x0 - bounds.x0);
        const right: usize = @intCast(area.x1 - bounds.x0);
        const mid0 = std.math.clamp(tile.x.first, left, right);
        const mid1 = std.math.clamp(tile.x.last, mid0, right);
        for (@intCast(area.y0)..@intCast(area.y1)) |y| {
            const row = tile.y.source(@intCast(@as(i32, @intCast(y)) - bounds.y0));
            const cov = tile.mask[row * tile.x.stride ..][0..tile.x.stride];
            const dst = c.row(y)[@intCast(area.x0)..@intCast(area.x1)];
            if (left < mid0) maskRow(c.format, dst[0 .. mid0 - left], cov[left..mid0], p);
            if (mid0 < mid1 and cov[tile.x.first] > 0) overSpan(c.format, dst[mid0 - left .. mid1 - left], p.scale(cov[tile.x.first]));
            if (mid1 < right) maskRow(c.format, dst[mid1 - left ..], cov[tile.x.source(mid1)..][0 .. right - mid1], p);
        }
        return true;
    }

    fn relative(v: *f32, origin: i32) bool {
        const exact = @as(f64, v.*) - @as(f64, @floatFromInt(origin));
        v.* = @floatCast(exact);
        return @abs(v.*) <= 32768 and @as(f64, v.*) == exact;
    }

    fn find(cache: *ShadowTiles, key: Key) ?*Tile {
        for (&cache.tiles) |*tile| if (tile.key) |*k| {
            if (k.w == key.w and k.h == key.h and std.meta.eql(k.*, key)) return tile;
        };
        return null;
    }

    fn get(cache: *ShadowTiles, key: Key, build: bool, split: ?Canvas.Split) ?*const Tile {
        if (split == null) cache.draws += 1;
        if (cache.find(key)) |tile| {
            // Strips on other threads may say the same of it now.
            @atomicStore(u64, &tile.used, cache.draws, .monotonic);
            return tile;
        }
        if (!build) return null;
        const o = key.owner;
        const b = key.blur;
        const r = @max(o.r, 1);
        // Across, erfFast has saturated at both edges for every step.
        // Down, the whole six-sigma interval lies on the straight sides.
        const xs = Axis.init(key.w, o.cx, o.hw - r, b.cx, b.hw - b.r - 4.01 * b.sigma / std.math.sqrt1_2);
        const ys = Axis.init(key.h, o.cy, o.hh - r, b.cy, b.hh - b.r - 3 * b.sigma);
        var tile = &cache.tiles[0];
        if (xs.stride * ys.stride > tile.mask.len) return null;
        if (split) |strip| {
            strip.missed.store(true, .monotonic);
            return null;
        }
        for (cache.tiles[1..]) |*t| if (t.used < tile.used) {
            tile = t;
        };
        tile.used = cache.draws;
        tile.x = xs;
        tile.y = ys;
        tile.key = key;
        for (0..ys.stride) |row| {
            const py = ys.centre(row);
            const shade = b.row(py);
            for (0..xs.stride) |col| {
                const px = xs.centre(col);
                const off = @abs(px - o.cx) >= o.hw + 1 or @abs(py - o.cy) >= o.hh + 1;
                const under = if (off) 0 else coverage(o.distance(px, py));
                tile.mask[row * xs.stride + col] = if (under >= 1) 0 else color_mod.byte(b.valueIn(&shade, px, py, null) * (1 - under));
            }
        }
        return tile;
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

/// A gradient's colours along its line, and the pattern each pixel is rounded with. Every pixel's
/// colour follows from its place alone, so a partial redraw gives what a whole one gives.
const Ramp = struct {
    /// Pixels per step, on every processor: the pattern's width.
    const step = 8;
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

    fn init(outer: DeviceRect, g: Gradient) Ramp {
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

        fn at(row_: Row, x: usize) f32 {
            return row_.start + row_.per * (@as(f32, @floatFromInt(x)) + 0.5);
        }
    };

    fn row(r: *const Ramp, y: usize) Row {
        const py = @as(f32, @floatFromInt(y)) + 0.5;
        return .{
            .start = ((py - r.cy) * r.dy - r.cx * r.dx) / r.len + 0.5,
            .per = r.dx / r.len,
            .bias = &pattern[y % 8],
        };
    }

    /// Which part `k` falls in; NaN in the last.
    fn partOf(r: *const Ramp, k: f32) usize {
        return for (r.parts[0 .. r.n - 1], 0..) |*p, i| {
            if (k <= p.end) break i;
        } else r.n - 1;
    }

    /// One pixel, worked out as `steps` works out each of its own.
    fn colour(r: *const Ramp, row_: Row, x: usize) Premul {
        const p = &r.parts[r.partOf(row_.at(x))];
        const px = @as(f32, @floatFromInt(x)) + 0.5;
        var ch: [4]u8 = undefined;
        for (&ch, p.from, p.slope) |*out, from, slope| {
            const v = (from + slope * row_.start + row_.bias[x % step]) + (slope * row_.per) * px;
            out.* = @intFromFloat(@max(0, @min(255, v)));
        }
        return .{ .r = ch[0], .g = ch[1], .b = ch[2], .a = ch[3] };
    }

    /// How many whole steps from `x` surely stay in `part`: up to a pixel short of its end, for
    /// rounding. Never past `end`.
    fn stepsLeft(r: *const Ramp, row_: Row, x: usize, part: usize, end: usize) usize {
        const room: f32 = @floatFromInt(end - x);
        const far = if (row_.per > 0)
            (r.parts[part].end - row_.at(x)) / row_.per - 1
        else if (row_.per < 0) blk: {
            // Stops may be out of order: the first of the earlier parts it falls back into.
            var bound = -std.math.inf(f32);
            for (r.parts[0..part]) |*p| bound = @max(bound, p.end);
            break :blk (bound - row_.at(x)) / row_.per - 1;
        } else room;
        return @as(usize, @intFromFloat(std.math.clamp(@floor(far), 0, room))) / step;
    }

    /// Whole steps inside one part, over what `dst` holds.
    fn steps(r: *const Ramp, format: Format, dst: []u32, row_: Row, x0: usize, part: usize) void {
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
            const v: @Vector(step, i32) = @intFromFloat(@max(zero, @min(most, b + s * px)));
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

/// 0, 1, 2 ... across one vector step.
const steps_across: PerPixel = std.simd.iota(u8, lanes);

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
    return .fromPixel(blend4(px[y0 * stride + x0], px[y0 * stride + x1], px[y1 * stride + x0], px[y1 * stride + x1], wx, wy));
}

/// Four pixels (two above, two below) mixed: `wx` towards the right ones, `wy` towards the lower.
fn blend4(a: u32, b: u32, cc: u32, d: u32, wx: f32, wy: f32) u32 {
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
    return out;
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

/// The most segments `stroke` keeps on the stack; longer paths take `strokePlain`.
const max_stroke_segments = 64;

/// One segment of a stroke in device pixels, with what `segmentDistance` works out from its
/// ends alone, and its bounding box.
const StrokeSegment = struct {
    a: [2]f32,
    dx: f32,
    dy: f32,
    len2: f32,
    x0: f32,
    x1: f32,
    y0: f32,
    y1: f32,

    fn of(a: [2]f32, b: [2]f32) StrokeSegment {
        const dx = b[0] - a[0];
        const dy = b[1] - a[1];
        return .{ .a = a, .dx = dx, .dy = dy, .len2 = dx * dx + dy * dy, .x0 = @min(a[0], b[0]), .x1 = @max(a[0], b[0]), .y0 = @min(a[1], b[1]), .y1 = @max(a[1], b[1]) };
    }

    /// `segmentDistance` from (`px`, `py`), the same operations in the same order.
    fn distance(s: *const StrokeSegment, px: f32, py: f32) f32 {
        const t = if (s.len2 > 0) std.math.clamp(((px - s.a[0]) * s.dx + (py - s.a[1]) * s.dy) / s.len2, 0, 1) else 0;
        const qx = s.a[0] + s.dx * t - px;
        const qy = s.a[1] + s.dy * t - py;
        return @sqrt(qx * qx + qy * qy);
    }
};

/// The segments `strokePlain` measures, in its order, or null if there are more than `out` holds.
fn strokeSegments(m: Mapping, points: []const [2]f32, ends: []const u32, closed: bool, out: []StrokeSegment) ?[]StrokeSegment {
    var n: usize = 0;
    var start: usize = 0;
    for (ends) |end_raw| {
        const end = @min(end_raw, points.len);
        if (end <= start) continue;
        const contour = points[start..end];
        const count = if (contour.len == 1) 1 else contour.len - 1 + @intFromBool(closed and contour.len > 2);
        if (n + count > out.len) return null;
        for (contour) |point| if (farOff(m.apply(point))) return null;
        if (contour.len == 1) {
            out[n] = .of(m.apply(contour[0]), m.apply(contour[0]));
            n += 1;
        }
        for (contour[0..contour.len -| 1], contour[@min(1, contour.len)..]) |a, b| {
            out[n] = .of(m.apply(a), m.apply(b));
            n += 1;
        }
        if (closed and contour.len > 2) {
            out[n] = .of(m.apply(contour[contour.len - 1]), m.apply(contour[0]));
            n += 1;
        }
        start = end;
    }
    return out[0..n];
}

/// A mapped point too far out for culling: `segmentDistance` finds the near end as `a + (b - a)`,
/// which past about 2^25 lands more than the cull's pixel of room away (a review measured 4 px
/// at 1e8). Strokes with one go the plain way. NaN is not far: the cull keeps NaN segments.
fn farOff(p: [2]f32) bool {
    const limit = 1 << 22;
    return @abs(p[0]) > limit or @abs(p[1]) > limit;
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
        const cleared = if (format == .xrgb8888) opaqueOf(bg).pixel() else bg.premultiplied().pixel();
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
        for (0..4096) |_| {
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

test "a stroke gives the plain stroke's pixels: random icons, scales, clips and NaN points" {
    var rng: std.Random.DefaultPrng = .init(41);
    const r = rng.random();
    const w = 97;
    const h = 83;
    var a: [w * h]u32 = undefined;
    var b: [w * h]u32 = undefined;
    var pts: [80][2]f32 = undefined;
    var ends: [6]u32 = undefined;
    for (0..3000) |round| {
        const n_pts = 1 + r.uintLessThan(usize, if (round % 10 == 0) 80 else 16);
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
        cb.strokePlain(rect, view, pts[0..n_pts], ends[0..n_ends], closed, width, color);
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
        cb.strokePlain(rect, .{ 64, 64 }, &seg, &.{2}, false, 2, .white);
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
        const cover = coverage(shape.distance(@as(f32, @floatFromInt(x)) + 0.5, @as(f32, @floatFromInt(y)) + 0.5));
        if (cover <= 0) continue;
        const p = ramp.colour(ramp.row(y), x);
        if (p.a != 0) c.blendAt(x, y, p.scale(color_mod.byte(cover)));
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

/// `shadow` as it was before its solid span and vector blend (zui 2347b20).
fn shadowPlain(c: *Canvas, rect: Rect, radius: f32, exponent: f32, sh: Shadow) void {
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

/// `box` one pixel at a time: every pixel's own distance, every pixel blended alone.
fn boxPlain(c: *Canvas, rect: Rect, style: BoxStyle) void {
    const outer = rect.snap(c.scale);
    const area = c.bounds(outer);
    if (area.isEmpty()) return;
    const shape = Shape.init(outer, c.scale.px(style.radius), style.exponent);
    const bw = @min(c.scale.line(style.border.width), @min(shape.hw, shape.hh));
    const fill = style.fill.premultiplied();
    const edge = if (bw > 0) style.border.color.premultiplied() else Premul.zero;
    if (fill.a == 0 and edge.a == 0) return;
    for (@intCast(area.y0)..@intCast(area.y1)) |y| {
        const py = @as(f32, @floatFromInt(y)) + 0.5;
        for (@intCast(area.x0)..@intCast(area.x1)) |x| {
            const px = @as(f32, @floatFromInt(x)) + 0.5;
            const d = shape.distance(px, py);
            const cover = coverage(d);
            if (cover <= 0) continue;
            c.blendAt(x, y, boxColor(fill, edge, bw, d, cover));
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
            .border = .{ .width = if (r.boolean()) 0 else r.float(f32) * 4, .color = colors[r.uintLessThan(usize, colors.len)] },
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
            .border = .{ .width = if (r.boolean()) 0 else r.float(f32) * 3, .color = .white },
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
                try testing.expect(shape.straightAt(x));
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

test "a shadow's solid span and vector blend paint what painting each pixel alone paints" {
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

test "coverRow draws what blending each pixel alone draws" {
    const n = 3 * lanes + 1;
    // Around the rounding edges of a byte, and the odd ones: NaN, infinities, below zero.
    const specials = [_]f32{ 0, -0.0, -1, 1e-9, 0.5 / 255.0, 0.5 / 255.0 + 1e-7, 1.5 / 255.0, 0.5, 254.5 / 255.0, 0.999, 1, 1.5, std.math.inf(f32), -std.math.inf(f32), std.math.nan(f32) };
    var prng: std.Random.DefaultPrng = .init(7);
    const r = prng.random();
    for ([_]Format{ .argb8888, .xrgb8888 }) |format| for (0..2000) |round| {
        const color: Premul = .fromPixel(r.int(u32));
        var values: [n]f32 = undefined;
        for (&values) |*v| v.* = if (r.boolean()) specials[r.uintLessThan(usize, specials.len)] else r.float(f32) * 1.2 - 0.1;
        // Whole steps with nothing to draw, so the skip is taken too.
        if (round % 4 == 0) @memset(values[0..lanes], 0);
        var want: [n]u32 = undefined;
        for (&want) |*w| w.* = r.int(u32);
        var got = want;
        for (&want, values) |*w, v| {
            if (color_mod.byte(v) > 0) w.* = over(format, w.*, color.scale(color_mod.byte(v)));
        }
        coverRow(format, &got, &values, color);
        try testing.expectEqualSlices(u32, &want, &got);
    };
}

test "every pixel of a solid span is fully inside its shape" {
    var prng: std.Random.DefaultPrng = .init(99);
    const r = prng.random();
    for (0..3000) |_| {
        const d: DeviceRect = .{ .x0 = r.intRangeLessThan(i32, -5, 20), .y0 = r.intRangeLessThan(i32, -5, 20), .x1 = r.intRangeLessThan(i32, 21, 90), .y1 = r.intRangeLessThan(i32, 21, 70) };
        const shape: Shape = .init(d, r.float(f32) * 30, 1 + r.float(f32) * 10);
        const depth = 0.5 + r.float(f32) * 4;
        var y: i32 = -6;
        while (y < 72) : (y += 1) {
            const py = @as(f32, @floatFromInt(y)) + 0.5;
            const x0 = r.uintLessThan(usize, 10);
            const lo, const hi = shape.solidSpan(py, depth, x0, 80);
            try testing.expect(lo >= x0 and lo <= hi and hi <= 80);
            for (lo..hi) |x| {
                const px = @as(f32, @floatFromInt(x)) + 0.5;
                // Full coverage, and with `depth` the box's border band too.
                try testing.expectEqual(@as(u8, 255), color_mod.byte(coverage(shape.distance(px, py) + depth - 0.5)));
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
        const depth = 0.5 + r.float(f32) * shape.r * deepest[r.uintLessThan(usize, deepest.len)];
        const x0 = r.uintLessThan(usize, 30);
        const x_end: usize = @intCast(@max(left + long + 2 - r.intRangeLessThan(i32, 0, 30), 1));
        var y: i32 = 0;
        while (y < side) : (y += 1) {
            const py = @as(f32, @floatFromInt(y)) + 0.5;
            const lo, const hi = shape.solidSpan(py, depth, x0, @max(x_end, x0));
            try testing.expect(lo >= x0 and lo <= hi);
            taken += hi - lo;
            for (lo..hi) |x| try testing.expect(shape.distance(@as(f32, @floatFromInt(x)) + 0.5, py) <= -depth);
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
            for (x0..lo) |x| try testing.expectEqual(0, coverage(shape.distance(@as(f32, @floatFromInt(x)) + 0.5, py)));
            for (hi..x_end) |x| try testing.expectEqual(0, coverage(shape.distance(@as(f32, @floatFromInt(x)) + 0.5, py)));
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
            try testing.expectEqual(@as(f32, 0), coverage(shape.distance(px, py)));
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

test "G2 corner distances match all four corners at every cached radius" {
    var a: [73 * 60]u32 = undefined;
    var b: [73 * 60]u32 = undefined;
    var plain = Canvas.init(&a, 73, 60, .argb8888, .one);
    var fast = Canvas.init(&b, 73, 60, .argb8888, .one);
    for (1..Corner.max_radius + 1) |r| {
        const rect: Rect = .{ .x = 1, .y = 2, .w = 69, .h = 56 };
        const style: BoxStyle = .{ .radius = @floatFromInt(r), .fill = .hexAlpha(0xff8844, 0.75), .border = .{ .width = 2, .color = .white } };
        @memset(&a, 0x40102030);
        b = a;
        boxPlain(&plain, rect, style);
        fast.box(rect, style);
        try testing.expectEqualSlices(u32, &a, &b);
    }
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
    const dest = rect.snap(c.scale);
    const area = c.bounds(dest);
    if (area.isEmpty()) return;
    const shape = Shape.init(dest, c.scale.px(radius), exponent);
    const fade = color_mod.byte(opacity);
    const same = dest.width() == img.width and dest.height() == img.height;
    const rx = @as(f32, @floatFromInt(img.width)) / @as(f32, @floatFromInt(dest.width()));
    const ry = @as(f32, @floatFromInt(img.height)) / @as(f32, @floatFromInt(dest.height()));
    for (@intCast(area.y0)..@intCast(area.y1)) |y| for (@intCast(area.x0)..@intCast(area.x1)) |x| {
        const cover = coverage(shape.distance(@as(f32, @floatFromInt(x)) + 0.5, @as(f32, @floatFromInt(y)) + 0.5));
        if (cover <= 0) continue;
        const lx: usize = @intCast(@as(i32, @intCast(x)) - dest.x0);
        const ly: usize = @intCast(@as(i32, @intCast(y)) - dest.y0);
        var src: Premul = if (same) .fromPixel(img.pixels[ly * stride + lx]) else blk: {
            const fx = std.math.clamp((@as(f32, @floatFromInt(lx)) + 0.5) * rx - 0.5, 0, @as(f32, @floatFromInt(img.width - 1)));
            const fy = std.math.clamp((@as(f32, @floatFromInt(ly)) + 0.5) * ry - 0.5, 0, @as(f32, @floatFromInt(img.height - 1)));
            break :blk bilinear(img.pixels, stride, img.width, img.height, fx, fy);
        };
        const k = color_mod.mul255(fade, color_mod.byte(cover));
        if (k < 255) src = src.scale(k);
        if (src.pixel() != 0) c.blendAt(x, y, src);
    };
}

test "a picture paints what painting each pixel alone paints: scaled, faded, see-through, round and cut" {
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
        const img: Image = .{ .pixels = &px, .width = rng.intRangeAtMost(u32, 1, 70), .height = rng.intRangeAtMost(u32, 1, 40), .stride = 70 };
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
        try testing.expect(std.mem.eql(u32, &a, &b));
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
            canvas.shadow(.{ .x = 20, .y = 20, .w = 40 + @as(f32, @floatFromInt(i)), .h = 30 }, 6, 5, .{ .blur = 8, .color = .black });
        }
    }.f;
    const has = struct {
        fn f(canvas: *const Canvas, i: usize) bool {
            return canvas.shadowCached(.{ .x = 20, .y = 20, .w = 40 + @as(f32, @floatFromInt(i)), .h = 30 }, .{ .radius = 6, .exponent = 5, .fill = .white }, .{ .blur = 8, .color = .black });
        }
    }.f;
    const n = cache.shadows.tiles.len;
    for (0..n) |i| draw(&c, i);
    for (0..n) |i| try testing.expect(has(&c, i));
    draw(&c, 0);
    draw(&c, n);
    try testing.expect(has(&c, 0) and !has(&c, 1) and has(&c, 2) and has(&c, n));
}

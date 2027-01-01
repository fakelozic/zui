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

const meter = @import("metrics");
const std = @import("std");
const color_mod = @import("color.zig");
const geom = @import("geom.zig");
const raster = @import("raster.zig");
const blend_mod = @import("blend.zig");
const border_mod = @import("border.zig");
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

const onlyLifts = blend_mod.onlyLifts;
const fadedRow = blend_mod.fadedRow;
const inOneInk = blend_mod.inOneInk;
const fillWords = blend_mod.fillWords;
const Quad = blend_mod.Quad;
const overQuad = blend_mod.overQuad;
const half_lanes = blend_mod.half_lanes;
const inkStep = blend_mod.inkStep;
const glyphRows = blend_mod.glyphRows;
const coverRow = blend_mod.coverRow;
const inksOf = border_mod.inksOf;
const shows = border_mod.shows;
const Inks = border_mod.Inks;
const Corners = corners_mod.Corners;
const Ramp = gradient_mod.Ramp;
const lanes = many_mod.lanes;
const bytesOf = many_mod.bytesOf;
const Mapping = mapping_mod.Mapping;
const wholeWidth = mapping_mod.wholeWidth;
const Grid = mapping_mod.Grid;
const mapping = mapping_mod.mapping;
const inkOf = picture_mod.inkOf;
const Pixels = picture_mod.Pixels;
const Columns = picture_mod.Columns;
const Means = picture_mod.Means;
const castReach = shadow_mod.castReach;
const Blurred = shadow_mod.Blurred;
const ShadowTiles = shadow_mod.ShadowTiles;
const Share = shape_mod.Share;
const diagonal = shape_mod.diagonal;
const Runs = shape_mod.Runs;
const solidRow = shape_mod.solidRow;
const shares = shape_mod.shares;
const nearRow = shape_mod.nearRow;
const middles = shape_mod.middles;
const coverStep = shape_mod.coverStep;
const cornerDepth = shape_mod.cornerDepth;
const columnsBetween = shape_mod.columnsBetween;
const fine_side = stroke_mod.fine_side;
const segmentsOf = stroke_mod.segmentsOf;
const max_stroke_segments = stroke_mod.max_stroke_segments;
const Meeting = stroke_mod.Meeting;
const StrokeSegment = stroke_mod.StrokeSegment;
const StrokeWalk = stroke_mod.StrokeWalk;
const StrokeTile = stroke_mod.StrokeTile;
const strokeSegments = stroke_mod.strokeSegments;

/// The pixel formats the canvas writes.
pub const Format = blend_mod.Format;
/// How edges are mixed: letters, symbols and paths, and the round corners of boxes and pictures.
pub const Tone = blend_mod.Tone;
/// A colour ready to be drawn through coverage.
pub const Ink = blend_mod.Ink;
/// Premultiplied source-over, in either format.
pub const over = blend_mod.over;
/// `color.byte` of each value.
pub const coverBytes = blend_mod.coverBytes;
/// `over` with one colour on a whole span.
pub const overSpan = blend_mod.overSpan;
/// `over` for a row of premultiplied pixels onto a row of the same length.
pub const overRow = blend_mod.overRow;
/// A row of coverage in `ink`.
pub const inkRow = blend_mod.inkRow;
/// `color` scaled by each coverage byte, then `over` each pixel of `dst`: a glyph's row.
pub const maskRow = blend_mod.maskRow;
/// A border drawn inside a box's edge.
pub const Border = border_mod.Border;
/// One colour stop of a gradient: `at` runs from 0 (start) to 1 (end).
pub const Stop = gradient_mod.Stop;
/// The most stops a gradient has.
pub const max_stops = gradient_mod.max_stops;
/// A linear gradient inside a box shape (the frost sheen of ryos's glass is one).
pub const Gradient = gradient_mod.Gradient;
/// A picture: premultiplied `0xAARRGGBB` pixels, top row first.
pub const Image = picture_mod.Image;
/// A soft shadow, as CSS `box-shadow` describes one (outer shadows only).
pub const Shadow = shadow_mod.Shadow;
/// Where a shadow lies, against the box it belongs to, in device pixels.
pub const Cast = shadow_mod.Cast;
/// The default corner exponent: a superellipse `|x|^5 + |y|^5 = r^5` in each corner.
pub const g2_exponent = shape_mod.g2_exponent;
/// A plain circular arc ("G1").
pub const circle_exponent = shape_mod.circle_exponent;
/// Exponents are kept in this range: 1 is a straight chamfer, 20 is nearly square.
pub const exponent_range = shape_mod.exponent_range;
/// Where a pixel is against an edge: all it takes to know how much of it is inside.
pub const Near = shape_mod.Near;
/// `e` as shapes use it: within `exponent_range`.
pub const clampExponent = shape_mod.clampExponent;
/// A box in device space: centre, half sizes, corner radius and exponent.
pub const Shape = shape_mod.Shape;
/// The rows of a box shape as whole-pixel rectangles, for a Wayland region (blur behind, input, opaque).
pub const ShapeRows = shape_mod.ShapeRows;
/// `ShapeRows` into `out`.
pub const shapeRegion = shape_mod.shapeRegion;
/// Scratch for one path: a coverage mask and the rasteriser's accumulator.
pub const Scratch = stroke_mod.Scratch;

/// How a box is filled and edged.
pub const BoxStyle = struct {
    /// Corner radius in logical pixels; capped at half the shorter side.
    radius: f32 = 0,
    /// The corners' superellipse exponent: 5 (G2) by default, 2 for circular arcs.
    exponent: f32 = g2_exponent,
    fill: Color = .transparent,
    border: Border = .{},

    /// How much its edge hides of what lies behind, in thirds: `Cast.solid`.
    pub fn solid(b: *const BoxStyle) u2 {
        const fill = std.math.clamp(b.fill.a, 0, 1);
        var a = fill;
        if (b.border.width > 0) {
            const line = if (b.border.bottom) |last| (b.border.color.a + last.a) / 2 else b.border.color.a;
            a = std.math.clamp(line, 0, 1);
            if (b.border.over) a += fill * (1 - a);
        }
        return @trunc(@round(a * 3));
    }
};

/// How a path is painted: filled, stroked, or both (fill first).
pub const PathStyle = struct {
    fill: Color = .transparent,
    stroke: Color = .transparent,
    /// Stroke width in logical pixels.
    stroke_width: f32 = 0,
    /// Whether the stroke joins each contour's end to its start.
    closed: bool = false,
    /// How sharp its upright and level lines are, from 0 to 1. At 0 it is drawn where it is, soft where a line lies
    /// between two device pixels. Up to 0.5 the lines move onto the pixels, as thick as they are, and what lies
    /// between them moves along, so the shape stays whole. From there to 1 the thickness goes to a whole number of
    /// pixels too: as clear as can be, and a little lighter or bolder at 1.25× than at 1×. For symbols; keep 0 for what
    /// moves, which would jump from pixel to pixel.
    sharp: f32 = 0,

    /// How far beyond its rectangle it can reach, in device pixels.
    pub fn reach(p: PathStyle, scale: Scale) i32 {
        const line = geom.toInt(@ceil(scale.px(@max(p.stroke_width, 0)) / 2)) + 1;
        return if (p.sharp > 0) line + Grid.most_moved else line;
    }
};

/// Optional storage for repeated corners and shadows. Initialise with `.{}`.
/// Masks depend only on geometry. They can be reused across frames and colours.
pub const PaintCache = struct {
    busy: std.atomic.Mutex = .unlocked,
    shadows: ShadowTiles = .{},
    corners: Corners = .{},
    /// How often in a row a shared repaint lacked something, such as with more shadows than are kept, and all was painted again.
    missed: u8 = 0,

    /// The corners that strips of a picture lacked (`Canvas.Split.corners`).
    pub const Wanted = corners_mod.Wanted;

    /// Works out the corners strips asked for. With the lock held, and nobody asking any more.
    pub fn addCorners(cache: *PaintCache, wanted: *const Wanted) void {
        for (&wanted.keys) |*slot| {
            const v = slot.load(.monotonic);
            if (v != 0) _ = cache.corners.of(@bitCast(v));
        }
    }
};

/// The default scratch, for the UI thread.
pub var shared_scratch: Scratch = .{};

/// Shared by default. As with scratch, unused pages cost no resident memory.
pub var shared_cache: PaintCache = .{};

/// Gives back `shared_scratch`'s memory and the shadows of `shared_cache`, which are worked out again when they are drawn.
/// On the thread that draws.
pub fn giveBack() void {
    forget(std.mem.asBytes(&shared_scratch));
    const cache = &shared_cache;
    if (!cache.busy.tryLock()) return;
    defer cache.busy.unlock();
    cache.shadows.tiles = @splat(.{});
    forget(std.mem.asBytes(&cache.shadows.masks));
    forget(std.mem.asBytes(&cache.shadows.wide));
}

/// Hands the whole pages of `all` back to the kernel: what is in them is lost, and they cost memory again when written to.
pub fn forget(all: []u8) void {
    const page = std.heap.pageSize();
    const from = std.mem.alignForward(usize, @intFromPtr(all.ptr), page);
    const to = std.mem.alignBackward(usize, @intFromPtr(all.ptr) + all.len, page);
    if (to > from) _ = std.os.linux.madvise(@ptrFromInt(from), to - from, std.os.linux.MADV.DONTNEED);
}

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
    /// How edges are mixed.
    tone: Tone = .{},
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
        /// Corners the cache lacked. The strip did without: they save time, and that is all.
        corners: *PaintCache.Wanted,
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

    /// Writes `background` over `r` (cut to the clip) without blending: the window's colour, and usually
    /// transparent on ARGB. This is how a dirty rectangle starts. On XRGB nothing can be behind the window, so a
    /// see-through colour is written solid: a glass theme looks like the plain one there.
    pub fn clear(c: *Canvas, r: DeviceRect, background: Color) void {
        const area = c.bounds(r);
        if (area.isEmpty()) return;
        const value = (if (c.format == .xrgb8888) background.withAlpha(1) else background).pixel();
        // Streaming a whole 4K buffer with explicit vector stores regressed on
        // Alder Lake. Keep the original memset for large clears (bench-canvas).
        const large = area.area() >= 4 * 1024 * 1024;
        for (@intCast(area.y0)..@intCast(area.y1)) |y| {
            const line = c.row(y)[@intCast(area.x0)..@intCast(area.x1)];
            if (large) @memset(line, value) else fillWords(line, value);
            if (comptime meter.enabled) if (y == area.y0) meter.firstRow();
        }
    }

    /// Blends one premultiplied colour over pixel (`x`, `y`). No clip check.
    pub fn blendAt(c: *Canvas, x: usize, y: usize, src: Premul) void {
        const at = y * c.stride + x;
        c.pixels[at] = if (src.a == 255) src.pixel() else over(c.format, c.pixels[at], src);
    }

    /// `color` on the part `cover` / 255 of a pixel: the edge of a box, a picture, a gradient.
    fn blendPart(c: *Canvas, x: usize, y: usize, color: Premul, cover: u8) void {
        if (cover == 255) return c.blendAt(x, y, color);
        if (cover > 0) inkRow(c.format, c.row(y)[x..][0..1], &.{cover}, &.init(color, c.tone));
    }

    /// `blendPart` on a stretch of a row.
    fn blendPartSpan(c: *Canvas, y: usize, x0: usize, x1: usize, color: Premul, cover: u8) void {
        if (cover == 255) return overSpan(c.format, c.row(y)[x0..x1], color);
        if (cover == 0) return;
        const ink: Ink = .init(color, c.tone);
        const part: [64]u8 = @splat(cover);
        var x = x0;
        while (x < x1) : (x += part.len) {
            const n = @min(part.len, x1 - x);
            inkRow(c.format, c.row(y)[x..][0..n], part[0..n], &ink);
        }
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
    /// (`Glide`), and for a dot (`circle`).
    pub fn boxBetween(c: *Canvas, rect: Rect, style: BoxStyle, sh: ?Shadow) void {
        if (rect.isEmpty()) return;
        const shape: Shape = .between(rect, c.scale, style.radius, style.exponent);
        if (sh) |shade| c.shadowAround(rect, shape, style.solid(), shade);
        const area = c.bounds(rect.cover(c.scale, 1));
        if (area.isEmpty()) return;
        const bw = @min(c.scale.line(style.border.width), @min(shape.hw, shape.hh));
        const fill = style.fill.premultiplied();
        const whole_box = rect.snap(c.scale);
        const inks = inksOf(style.border, fill, whole_box.y0, whole_box.y1);
        if (fill.a == 0 and !(bw > 0 and shows(style.border))) return;
        var paints: Paints = .{ .fill = .init(fill, c.tone), .edge = .init(if (bw > 0) inks.at(@intCast(area.y0)) else Premul.zero, c.tone) };
        const two = bw > 0 and inks.bottom != null;
        const sides = 0.5 + bw;
        const corners = @max(shape.r, sides);
        const between_sides = columnsBetween(&shape, sides, area);
        const between_corners = columnsBetween(&shape, corners, area);
        for (@intCast(area.y0)..@intCast(area.y1)) |y| {
            if (two) paints.edge = .init(inks.at(y), c.tone);
            const py = @as(f32, @floatFromInt(y)) + 0.5;
            var row_: Runs = .{ .from = area.x0, .to = area.x1, .whole = between_sides };
            var solid = false;
            if (@abs(py - shape.cy) - shape.hh > -corners) {
                row_ = runsOf(&shape, py, bw, area);
                solid = row_.whole[0] < row_.whole[1];
                if (!solid) row_.whole = between_corners;
            }
            const from, const to = row_.whole;
            c.edgeStretch(y, row_.from, from, &shape, bw, &paints);
            if (solid)
                c.blendSpan(y, @intCast(from), @intCast(to), fill)
            else if (from < to) {
                // Past the corners, or the sides, a row is all alike.
                const at: Share = .of(shape.near(@as(f32, @floatFromInt(from)) + 0.5, py, bw), bw);
                if (at == Share.whole)
                    c.blendSpan(y, @intCast(from), @intCast(to), fill)
                else
                    c.blendPartSpan(y, @intCast(from), @intCast(to), at.color(fill, paints.edge.color), at.cover);
            }
            c.edgeStretch(y, to, row_.to, &shape, bw, &paints);
        }
    }

    /// Row `y` of a box from `x0` to `x1`, each pixel by where it is against the box's edge.
    fn edgeStretch(c: *Canvas, y: usize, x0: i32, x1: i32, shape: *const Shape, border: f32, paints: *const Paints) void {
        if (border == 0) return c.edgeInked(y, x0, x1, shape, &paints.fill);
        var parts: [64]Share = undefined;
        var x = x0;
        while (x < x1) {
            const n: usize = @intCast(@min(x1 - x, parts.len));
            shares(shape, x, @as(f32, @floatFromInt(y)) + 0.5, border, parts[0..n]);
            const line = c.row(y)[@intCast(x)..][0..n];
            var i: usize = 0;
            while (i < n) {
                const from = i;
                while (i < n and parts[i] == Share.whole) i += 1;
                if (i > from) {
                    c.blendSpan(y, @as(usize, @intCast(x)) + from, @as(usize, @intCast(x)) + i, paints.fill.color);
                    continue;
                }
                c.blendShare(&line[i], parts[i], paints);
                i += 1;
            }
            x += @intCast(n);
        }
    }

    /// `edgeStretch` for a box of one colour: many pixels at once.
    fn edgeInked(c: *Canvas, y: usize, x0: i32, x1: i32, shape: *const Shape, ink: *const Ink) void {
        const py = @as(f32, @floatFromInt(y)) + 0.5;
        var covers: [64]u8 = undefined;
        var x = x0;
        while (x < x1) {
            const n: usize = @intCast(@min(x1 - x, covers.len));
            var i: usize = 0;
            while (i < n) : (i += lanes) covers[i..][0..lanes].* = bytesOf(nearRow(shape, middles(x + @as(i32, @intCast(i))), py, 0).cover(0));
            inkRow(c.format, c.row(y)[@intCast(x)..][0..n], covers[0..n], ink);
            x += @intCast(n);
        }
    }

    /// One pixel of a box's edge.
    fn blendShare(c: *const Canvas, pixel: *u32, part: Share, paints: *const Paints) void {
        if (part.cover == 0) return;
        if (part.cover == 255) {
            pixel.* = over(c.format, pixel.*, part.color(paints.fill.color, paints.edge.color));
            return;
        }
        var mixed: Ink = undefined;
        inkRow(c.format, pixel[0..1], &.{part.cover}, paints.at(part, c.tone, &mixed));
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
        const inks = inksOf(style.border, fill, outer.y0, outer.y1);
        if (fill.a == 0 and !(bw > 0 and shows(style.border))) return;
        const key = Corners.keyOf(shape, outer, bw);
        const cache = if (key != null) c.tryCache() else null;
        defer if (cache) |owned| c.doneWith(owned);
        const corner = if (cache) |owned| owned.corners.get(key.?, if (c.split) |strip| strip.corners else null) else null;
        // A quarter at a time, mirrored; the paths below are for small clips of big boxes.
        if (c.boxQuarters(outer, area, shape, corner, bw, fill, &inks)) return;
        for (@intCast(area.y0)..@intCast(area.y1)) |y| {
            const edge = if (bw > 0) inks.at(y) else Premul.zero;
            const py = @as(f32, @floatFromInt(y)) + 0.5;
            const iy: i32 = @intCast(y);
            const cy = @min(iy - outer.y0, outer.y1 - 1 - iy);
            var x0: usize, const x_end = shape.coverSpan(py, @intCast(area.x0), @intCast(area.x1));
            const span0, const span1 = shape.solidSpan(py, bw, x0, x_end);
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
                const at: Share = if (corner) |k| k.at(cx, cy) orelse .of(shape.near(px, py, bw), bw) else .of(shape.near(px, py, bw), bw);
                if (x0 == flat0 and flat1 > flat0) {
                    c.blendPartSpan(y, flat0, flat1, at.color(fill, edge), at.cover);
                    x0 = flat1 - 1;
                    continue;
                }
                c.blendPart(x0, y, at.color(fill, edge), at.cover);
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
    ///
    /// A border of two colours has another on each row: the two rows' edges are then kept apart.
    fn boxQuarters(c: *Canvas, outer: DeviceRect, area: DeviceRect, s: Shape, corner: ?*const Corners.Corner, bw: f32, fill: Premul, inks: *const Inks) bool {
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
        const two = bw > 0 and inks.bottom != null;
        var paints: Paints = .{ .fill = .init(fill, c.tone), .edge = .init(if (bw > 0) inks.at(@intCast(area.y0)) else Premul.zero, c.tone) };
        var below = paints.edge.color;
        // Between the corners a row is its border and its fill, and all of them are alike.
        const border: i32 = @trunc(bw);
        const even = @trunc(bw) == bw and 2 * bw + 1 <= 2 * s.hw;
        const straight = @min(0, s.r - 0.5 - bw);
        // Only the rows of the top half that are, or mirror, a row of the area.
        const last_t = @min(ym, @max(area.y1, mirror_y + 1 - area.y0));
        var t = @max(top, @min(area.y0, mirror_y + 1 - area.y1));
        while (t < last_t) : (t += 1) {
            const rows: [2]?usize = .{
                if (t >= area.y0 and t < area.y1) @intCast(t) else null,
                if (mirror_y - t != t and mirror_y - t >= area.y0 and mirror_y - t < area.y1) @intCast(mirror_y - t) else null,
            };
            if (rows[0] == null and rows[1] == null) continue;
            if (two) {
                if (rows[0]) |y| paints.edge.color = inks.at(y);
                if (rows[1]) |y| below = inks.at(y);
            } else below = paints.edge.color;
            const colors = [2]Premul{ paints.edge.color, below };
            const py = @as(f32, @floatFromInt(t)) + 0.5;
            const qy = @abs(py - s.cy) - (s.hh - s.r);
            if (even and qy <= straight) {
                for (rows, colors) |maybe, color| if (maybe) |y| {
                    c.stretch(y, area, left, left + border, color);
                    c.stretch(y, area, left + border, outer.x1 - border, fill);
                    c.stretch(y, area, outer.x1 - border, outer.x1, color);
                };
                continue;
            }
            const corner_row = qy > 0 and s.r > 0;
            var count: usize = 0;
            var x = left;
            var mid = xm;
            var middle: ?Share = null; // null: solid fill
            var found = false;
            if (corner_row) if (corner) |k| {
                const row_ = &k.rows[@intCast(t - top)];
                for (row_.first..row_.end) |i| {
                    buf[count] = .{ .x = left + @as(i32, @intCast(i)), .part = row_.parts[i] };
                    count += 1;
                }
                x += row_.end;
                if (row_.solid) {
                    mid = x;
                    found = true;
                }
            };
            if (!found) {
                // On corner rows the solid run is taken only where `solidSpan` would take it, with
                // its margin: there the run inside the curve is one run (see `solidSpan`).
                var deep = 0.5 + bw;
                var solid_ok = true;
                if (corner_row) {
                    deep = bw + cornerDepth(&s);
                    solid_ok = solidRow(&s, qy, deep);
                }
                // `distance` takes its straight branch, and gives the same value, from the first
                // column with `qx <= flat_q` to its mirror.
                const flat_q = @min(qy, 0);
                if (s.e == 2 and corner_row and x == left) {
                    // A circle's cover starts near where `coverSpan` estimates; pixels further out
                    // than an uncovered one are uncovered (`coverSpan`).
                    const outer_r = s.r + diagonal;
                    const reach = s.hw - s.r + @sqrt(@max(outer_r * outer_r - qy * qy, 0));
                    const est = @ceil(s.cx - reach - 0.5);
                    x = if (est <= @as(f32, @floatFromInt(left))) left else if (est >= @as(f32, @floatFromInt(xm))) xm else @trunc(est);
                    while (x > left and s.distance(@as(f32, @floatFromInt(x - 1)) + 0.5, py) < diagonal) x -= 1;
                }
                while (x < xm) : (x += 1) {
                    const px = @as(f32, @floatFromInt(x)) + 0.5;
                    const qx = @abs(px - s.cx) - (s.hw - s.r);
                    const at = s.near(px, py, bw);
                    if (solid_ok and at.d <= -deep) {
                        mid = x;
                        break;
                    }
                    if (qx <= flat_q) {
                        mid = x;
                        middle = .of(at, bw);
                        break;
                    }
                    const part: Share = .of(at, bw);
                    if (part.cover == 0) continue;
                    buf[count] = .{ .x = x, .part = part };
                    count += 1;
                    if (count == buf.len) {
                        c.edgesOf(rows, area, mirror_x, buf[0..count], &paints, colors, two);
                        count = 0;
                    }
                }
            }
            c.edgesOf(rows, area, mirror_x, buf[0..count], &paints, colors, two);
            // The middle, from `mid` to its mirror.
            const lo = @max(mid, area.x0);
            const hi = @min(mirror_x + 1 - mid, area.x1);
            if (lo < hi) for (rows, colors) |maybe, color| if (maybe) |y| {
                if (middle) |at| {
                    c.blendPartSpan(y, @intCast(lo), @intCast(hi), at.color(fill, color), at.cover);
                } else c.blendSpan(y, @intCast(lo), @intCast(hi), fill);
            };
        }
        return true;
    }

    /// The columns from `x0` to `x1` of a row, as far as they are in `area`.
    fn stretch(c: *Canvas, y: usize, area: DeviceRect, x0: i32, x1: i32, color: Premul) void {
        const from = @max(x0, area.x0);
        const to = @min(x1, area.x1);
        if (from < to) c.blendSpan(y, @intCast(from), @intCast(to), color);
    }

    /// A pixel of a box's edge.
    const Edge = struct { x: i32, part: Share };

    /// The two colours a box has.
    const Paints = struct {
        fill: Ink,
        edge: Ink,

        /// The ink of a pixel of which the box has a part: one of the two, or both `mixed`.
        inline fn at(paints: *const Paints, part: Share, tone: Tone, mixed: *Ink) *const Ink {
            if (part.inner == 0) return &paints.edge;
            if (part.inner == 255) return &paints.fill;
            mixed.* = .init(part.color(paints.fill.color, paints.edge.color), tone);
            return mixed;
        }
    };

    /// `edgesAt`, the lower row with a border of its own colour if it has one.
    fn edgesOf(c: *Canvas, rows: [2]?usize, area: DeviceRect, mirror_x: i32, edges: []const Edge, paints: *Paints, colors: [2]Premul, two: bool) void {
        if (edges.len == 0) return;
        if (!two) return c.edgesAt(rows, area, mirror_x, edges, paints);
        paints.edge = .init(colors[0], c.tone);
        c.edgesAt(.{ rows[0], null }, area, mirror_x, edges, paints);
        paints.edge = .init(colors[1], c.tone);
        c.edgesAt(.{ null, rows[1] }, area, mirror_x, edges, paints);
    }

    /// Blends each edge pixel at its column and the mirrored one, on both rows. `edges` run left
    /// to right in the left half, so the clip is checked for the run, not for each pixel.
    fn edgesAt(c: *Canvas, rows: [2]?usize, area: DeviceRect, mirror_x: i32, edges: []const Edge, paints: *const Paints) void {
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
                if (e.part.cover < 255) {
                    // Outside the solid part a box has one colour, its border's or its own.
                    var mixed: Ink = undefined;
                    const ink = paints.at(e.part, c.tone, &mixed);
                    if (ink.color.a == 0) continue;
                    var four: [4]u32 = .{ up[a], up[b], down[a], down[b] };
                    switch (c.format) {
                        inline else => |f| inkStep(4, false, false, f, &four, @splat(e.part.cover), ink),
                    }
                    up[a] = four[0];
                    up[b] = four[1];
                    down[a] = four[2];
                    down[b] = four[3];
                    continue;
                }
                const color = e.part.color(paints.fill.color, paints.edge.color);
                const p = color.pixel();
                if (color.a == 255) {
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
            for (edges) |e| {
                const mx = mirror_x - e.x;
                if (in_clip or (e.x >= area.x0 and e.x < area.x1)) c.blendShare(&line[@intCast(e.x)], e.part, paints);
                if (in_clip or (mx != e.x and mx >= area.x0 and mx < area.x1)) c.blendShare(&line[@intCast(mx)], e.part, paints);
            }
        };
    }

    /// A circle of `radius` logical pixels around (`cx`, `cy`), drawn there and not on the nearest whole pixels as a
    /// box is: circles around one point fit into one another.
    pub fn circle(c: *Canvas, cx: f32, cy: f32, radius: f32, fill: Color) void {
        c.boxBetween(.{ .x = cx - radius, .y = cy - radius, .w = 2 * radius, .h = 2 * radius }, .{
            .radius = radius,
            .exponent = circle_exponent,
            .fill = fill,
        }, null);
    }

    /// The device pixels a shadow can touch, of a box that rests or moves.
    pub fn shadowBounds(c: *const Canvas, rect: Rect, sh: Shadow) DeviceRect {
        const cast: Cast = .of(sh, c.scale);
        if (rect.isEmpty() or cast.hidden()) return .{};
        const d = rect.snap(c.scale);
        // A box that moves is up to half a pixel from where it would rest.
        const reach = castReach(cast) + 1;
        const r: DeviceRect = .{
            .x0 = d.x0 +| geom.toInt(@floor(cast.dx - reach)),
            .y0 = d.y0 +| geom.toInt(@floor(cast.dy - reach)),
            .x1 = d.x1 +| geom.toInt(@ceil(cast.dx + reach)),
            .y1 = d.y1 +| geom.toInt(@ceil(cast.dy + reach)),
        };
        return if (r.isEmpty()) .{} else r;
    }

    /// The device row in the middle of the shadow of a box that rests.
    pub fn shadowMiddle(c: *const Canvas, rect: Rect, sh: Shadow) f32 {
        const d = rect.snap(c.scale);
        return @as(f32, @floatFromInt(d.y0)) + @as(f32, @floatFromInt(d.height())) / 2 + Cast.of(sh, c.scale).dy;
    }

    /// Whether this shadow can be replayed in small clips without rebuilding the mask.
    /// A hint only. Another painter can use or evict the mask before the next draw.
    pub fn shadowCached(c: *const Canvas, rect: Rect, style: BoxStyle, sh: Shadow) bool {
        if (rect.isEmpty()) return false;
        const cache = c.tryCache() orelse return false;
        defer c.doneWith(cache);
        const owner = c.shapeOf(rect, style.radius, style.exponent);
        const short = ShadowTiles.keyOf(c.shadowBounds(rect, sh), owner, .of(.of(sh, c.scale), owner, style.solid())) orelse return false;
        return cache.shadows.find(short.key) != null;
    }

    /// A soft shadow outside the box `rect` (with corners `radius`, `exponent`), as CSS `box-shadow`
    /// draws one: a Gaussian blur of the box, worked out per pixel from the error function (no blur
    /// pass), and left out under the box itself so see-through glass doesn't show it. For a box that is painted over
    /// it, `shadowOf` meets its edge without a seam.
    pub fn shadow(c: *Canvas, rect: Rect, radius: f32, exponent: f32, sh: Shadow) void {
        const timer = meter.start();
        defer meter.finish(.shadow, timer);
        c.shadowAround(rect, c.shapeOf(rect, radius, exponent), 0, sh);
    }

    /// The shadow of a box that `box` paints next with `style`.
    pub fn shadowOf(c: *Canvas, rect: Rect, style: BoxStyle, sh: Shadow) void {
        c.shadowAround(rect, c.shapeOf(rect, style.radius, style.exponent), style.solid(), sh);
    }

    fn shadowAround(c: *Canvas, rect: Rect, owner: Shape, solid: u2, sh: Shadow) void {
        const p = sh.color.premultiplied();
        if (p.a == 0 or rect.isEmpty()) return;
        const cast: Cast = .of(sh, c.scale);
        if (cast.hidden()) return;
        const bounds_rect = c.shadowBounds(rect, sh);
        const area = c.bounds(bounds_rect);
        if (area.isEmpty()) return;
        const blurred: Blurred = .of(cast, owner, solid);
        if (blurred.hw <= 0 or blurred.hh <= 0) return;
        const kept = ShadowTiles.keyOf(bounds_rect, owner, blurred);
        if (kept) |*short| if (c.tryCache()) |cache| {
            defer c.doneWith(cache);
            if (c.shadowFrom(&cache.shadows, bounds_rect, area, short, p)) return;
        };
        // This strip will be painted again.
        if (c.split) |split| if (split.missed.load(.monotonic)) return;
        // Worked out as a mask is, from the short box: then a pixel is the same whether there was a mask or not.
        const short: ShadowTiles.Short = kept orelse .{ .key = .{ .owner = owner, .blur = blurred, .w = 0, .h = 0 }, .columns = 0, .rows = 0 };
        const from: [2]i32 = if (kept != null) .{ bounds_rect.x0, bounds_rect.y0 } else .{ 0, 0 };
        const key = &short.key;
        const fold_x = if (kept != null) key.across().first else 0;
        const fold_y = if (kept != null) key.down().first else 0;
        const x0: usize = @intCast(area.x0 - from[0]);
        const x1: usize = @intCast(area.x1 - from[0]);
        const y0: usize = @intCast(area.y0 - from[1]);
        const pixels: usize = @intCast(area.x0);
        for (y0..@as(usize, @intCast(area.y1 - from[1]))) |y| {
            const row_y = if (y <= fold_y) y else @max(fold_y, y - @min(y, short.rows));
            const py = @as(f32, @floatFromInt(row_y)) + 0.5;
            const shade = key.blur.row(py);
            if (shade.kind == .none) continue;
            const dst = c.row(@intCast(@as(i32, @intCast(y)) + from[1]))[pixels..][0 .. x1 - x0];
            // Under the box nothing is drawn: skip its solid middle, most of a window's shadow area.
            var under = key.owner.solidSpan(py, 0, 0, @max(key.w, x1));
            if (kept != null and under[0] < under[1]) {
                // It goes over the fold where the box has a middle.
                if (under[0] > fold_x) under[0] += short.columns;
                if (under[1] > fold_x) under[1] += short.columns;
            }
            for ([2][2]usize{ .{ x0, std.math.clamp(under[0], x0, x1) }, .{ std.math.clamp(under[1], x0, x1), x1 } }) |part| {
                var x = part[0];
                while (x < part[1]) {
                    const middle = x >= fold_x and x < fold_x + short.columns;
                    const end = if (middle) @min(part[1], fold_x + short.columns) else if (x < fold_x) @min(part[1], fold_x) else part[1];
                    const column = if (x < fold_x) x else if (middle) fold_x else x - short.columns;
                    var values: [256]f32 = undefined;
                    const n = @min(values.len, end - x);
                    key.blur.beside(&key.owner, &shade, column, py, values[0..if (middle) 1 else n]);
                    if (middle) @memset(values[1..n], values[0]);
                    coverRow(c.format, dst[x - x0 ..][0..n], values[0..n], p);
                    x += n;
                }
            }
        }
    }

    /// Draws a shadow from its mask. False when it has none.
    fn shadowFrom(c: *Canvas, cache: *ShadowTiles, reach: DeviceRect, area: DeviceRect, short: *const ShadowTiles.Short, p: Premul) bool {
        // Reuse the mask on partial redraws too, but don't build one for a small clip.
        const seen = if (c.split) |strip| strip.clip.meet(reach).meet(c.whole()) else area;
        const tile = cache.get(short.key, seen.area() * 2 >= reach.area(), if (c.split) |strip| strip.missed else null) orelse return false;
        const masks = cache.maskOf(tile);
        const xs = tile.x.longer(short.columns);
        const ys = tile.y.longer(short.rows);
        const left: usize = @intCast(area.x0 - reach.x0);
        const right: usize = @intCast(area.x1 - reach.x0);
        const mid0 = std.math.clamp(xs.first, left, right);
        const mid1 = std.math.clamp(xs.last, mid0, right);
        for (@intCast(area.y0)..@intCast(area.y1)) |y| {
            const line = ys.source(@intCast(@as(i32, @intCast(y)) - reach.y0));
            const cov = masks[line * xs.stride ..][0..xs.stride];
            const dst = c.row(y)[@intCast(area.x0)..@intCast(area.x1)];
            if (left < mid0) maskRow(c.format, dst[0 .. mid0 - left], cov[left..mid0], p);
            if (mid0 < mid1 and cov[xs.first] > 0) overSpan(c.format, dst[mid0 - left .. mid1 - left], p.scale(cov[xs.first]));
            if (mid1 < right) maskRow(c.format, dst[mid1 - left ..], cov[xs.source(mid1)..][0 .. right - mid1], p);
        }
        return true;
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
            var solid = shape.solidSpan(py, 0, @intCast(area.x0), @intCast(area.x1));
            if (solid[0] == solid[1]) {
                const flat = shape.flatSpan(py, @intCast(area.x0), @intCast(area.x1));
                if (flat[0] < flat[1] and shape.near(@as(f32, @floatFromInt(flat[0])) + 0.5, py, 0).cover(0) >= 1) solid = flat;
            }
            const row_ = ramp.row(y);
            const pixels = c.row(y);
            var x: usize = @intCast(area.x0);
            // What the shape covers of the pixels up to `known`.
            var covers: [lanes]f32 = undefined;
            var known = x;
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
                if (!covered and x >= known) {
                    covers = coverStep(&shape, x, py);
                    known = x + lanes;
                }
                const cover = if (covered) 1 else covers[x + lanes - known];
                if (cover > 0) {
                    const p = ramp.colour(row_, x);
                    if (p.a != 0) c.blendPart(x, y, p, color_mod.byte(cover));
                }
                x += 1;
            }
        }
    }

    /// A path as `style` says: what a `List`'s `path` draws. The points, `view` and `ends` are as in `path`.
    pub fn symbol(c: *Canvas, rect: Rect, view: [2]f32, points: []const [2]f32, ends: []const u32, style: PathStyle) void {
        c.symbolPart(rect, view, points, ends, style, .both);
    }

    /// What `symbolPart` draws.
    pub const SymbolPart = enum { both, fill, stroke };

    /// `symbol`, or only its fill or its stroke, each where it is in the whole.
    pub fn symbolPart(c: *Canvas, rect: Rect, view: [2]f32, points: []const [2]f32, ends: []const u32, style: PathStyle, which: SymbolPart) void {
        const filled = !style.fill.isClear() and which != .stroke;
        if (!(style.sharp > 0)) {
            if (filled) c.path(rect, view, points, ends, style.fill);
            if (!style.stroke.isClear() and which != .fill) c.stroke(rect, view, points, ends, style.closed, style.stroke_width, style.stroke);
            return;
        }
        if (!(view[0] > 0 and view[1] > 0)) return;
        const full = rect.cover(c.scale, style.reach(c.scale));
        if (c.bounds(full).isEmpty()) return;
        const stroked = !style.stroke.isClear() and style.stroke_width > 0;
        const width = if (stroked) style.stroke_width * c.scale.factor() else 0;
        const m = mapping(c.scale, rect, view, full).sharpened(points, ends, style.closed or !stroked, width, @min(style.sharp * 2, 1));
        if (filled) c.fillMapped(full, m, points, ends, style.fill);
        if (stroked and which != .fill) c.strokeMapped(full, m, points, ends, style.closed, (width + (wholeWidth(width) - width) * std.math.clamp(style.sharp * 2 - 1, 0, 1)) / 2, style.stroke);
    }

    /// A filled path. `points` are in a `view[0]` × `view[1]` box drawn into the logical `rect`;
    /// `ends[i]` is where contour `i` ends in `points` (each contour closes itself). Overlaps join
    /// (non-zero).
    pub fn path(c: *Canvas, rect: Rect, view: [2]f32, points: []const [2]f32, ends: []const u32, fill: Color) void {
        if (!(view[0] > 0 and view[1] > 0)) return;
        const full = rect.cover(c.scale, 1);
        c.fillMapped(full, mapping(c.scale, rect, view, full), points, ends, fill);
    }

    fn fillMapped(c: *Canvas, full: DeviceRect, m: Mapping, points: []const [2]f32, ends: []const u32, fill: Color) void {
        const p = fill.premultiplied();
        if (p.a == 0) return;
        // Rasterise from the whole path's corner, not the clipped part's, so a clipped redraw gives the
        // same coverage as a full one.
        const area = c.bounds(full);
        if (area.isEmpty()) return;
        const ink: Ink = .init(p, c.tone);
        if (full.width() <= Scratch.side and full.height() <= Scratch.side) return c.fillTile(full, full, area, m, points, ends, &ink);
        // A big one a square at a time, from the shape's own corner, so that its pixels are the same wherever the
        // redrawn part is.
        const all = reachOf(full, m, points, ends) orelse return;
        const seen = area.meet(all);
        if (seen.isEmpty()) return;
        const side = Scratch.side;
        var y0 = all.y0 + @divFloor(seen.y0 - all.y0, side) * side;
        while (y0 < seen.y1) : (y0 += side) {
            var x0 = all.x0 + @divFloor(seen.x0 - all.x0, side) * side;
            while (x0 < seen.x1) : (x0 += side) {
                const tile: DeviceRect = .{ .x0 = x0, .y0 = y0, .x1 = @min(x0 + side, all.x1), .y1 = @min(y0 + side, all.y1) };
                c.fillTile(full, tile, seen.meet(tile), m, points, ends, &ink);
            }
        }
    }

    /// The part `area` of a filled path, rasterised for the square `tile`, though only its rows that are needed. The points are
    /// mapped from `full`'s corner.
    fn fillTile(c: *Canvas, full: DeviceRect, tile: DeviceRect, area: DeviceRect, m: Mapping, points: []const [2]f32, ends: []const u32, ink: *const Ink) void {
        if (area.isEmpty()) return;
        const off: [2]f32 = .{ @floatFromInt(tile.x0 - full.x0), @floatFromInt(tile.y0 - full.y0) };
        const w: usize = tile.width();
        const h: usize = tile.height();
        const rows: [2]usize = .{ @intCast(area.y0 - tile.y0), @intCast(area.y1 - tile.y0) };
        const cov = c.scratch.mask[0 .. w * h];
        @memset(cov[w * rows[0] .. w * rows[1]], 0);
        // The contours of an icon can lie over each other, or meet: counted finely, where there is room for it.
        var r: raster.Raster = .initRows(&c.scratch.acc, w, h, ends.len > 1 and @max(w, h) <= fine_side, rows);
        var start: usize = 0;
        for (ends) |end_raw| {
            const end = @min(end_raw, points.len);
            if (end <= start) continue;
            const contour = points[start..end];
            const first = m.apply(contour[0]);
            var from = first;
            for (0..contour.len) |i| {
                const to = if (i + 1 < contour.len) m.apply(contour[i + 1]) else first;
                r.line(.{ from[0] - off[0], from[1] - off[1] }, .{ to[0] - off[0], to[1] - off[1] });
                from = to;
            }
            start = end;
        }
        r.finish(cov);
        c.blendMask(tile, area, cov, ink);
    }

    /// The part of `full` that a path's points reach. Null when there is none.
    fn reachOf(full: DeviceRect, m: Mapping, points: []const [2]f32, ends: []const u32) ?DeviceRect {
        const used = if (ends.len == 0) 0 else @min(ends[ends.len - 1], points.len);
        var lo: [2]f32 = @splat(std.math.inf(f32));
        var hi: [2]f32 = @splat(-std.math.inf(f32));
        for (points[0..used]) |raw| {
            const at = m.apply(raw);
            for (0..2) |i| {
                lo[i] = @min(lo[i], at[i]);
                hi[i] = @max(hi[i], at[i]);
            }
        }
        for (&lo, &hi, [2]u32{ full.width(), full.height() }) |*a, *b, side| {
            a.* = @floor(@max(a.*, 0));
            b.* = @ceil(@min(b.*, @as(f32, @floatFromInt(side))));
            if (!(b.* > a.*)) return null;
        }
        return .{ .x0 = full.x0 + geom.toInt(lo[0]), .y0 = full.y0 + geom.toInt(lo[1]), .x1 = full.x0 + geom.toInt(hi[0]), .y1 = full.y0 + geom.toInt(hi[1]) };
    }

    /// Strokes the contours of a path `width` logical pixels wide, with round ends and joins
    /// (distance to the nearest segment, as lull and tape draw their icons). `closed` joins each
    /// contour's last point to its first.
    pub fn stroke(c: *Canvas, rect: Rect, view: [2]f32, points: []const [2]f32, ends: []const u32, closed: bool, width: f32, color: Color) void {
        if (!(view[0] > 0 and view[1] > 0) or !(width > 0)) return;
        const half = width * c.scale.factor() / 2;
        const full = rect.cover(c.scale, geom.toInt(@ceil(half)) + 1);
        // From the shape's own corner, so that its pixels are the same wherever it is.
        c.strokeMapped(full, mapping(c.scale, rect, view, full), points, ends, closed, half, color);
    }

    fn strokeMapped(c: *Canvas, full: DeviceRect, m: Mapping, points: []const [2]f32, ends: []const u32, closed: bool, half: f32, color: Color) void {
        const p = color.premultiplied();
        if (p.a == 0) return;
        const area = c.bounds(full);
        if (area.isEmpty()) return;
        const ink: Ink = .init(p, c.tone);
        // The segments in device pixels, once per call rather than once per pixel. A long line's, a chart's, go
        // where a filled path would.
        var buf: [max_stroke_segments]StrokeSegment = undefined;
        const segs = strokeSegments(m, points, ends, closed, half, &buf) orelse
            strokeSegments(m, points, ends, closed, half, segmentsOf(c.scratch)) orelse return strokePlain(c, full, m, points, ends, closed, half, color);
        const runs = segs.len > 0 and segs[segs.len - 1].run > 0;
        // The part of the canvas in the shape's own pixels, some rows at a time.
        const left: u32 = @intCast(area.x0 - full.x0);
        const wide = area.width();
        const top: u32 = @intCast(area.y0 - full.y0);
        var x: u32 = 0;
        while (x < wide) : (x += StrokeTile.side) {
            const w = @min(wide - x, StrokeTile.side);
            const rows = StrokeTile.rowsFor(w);
            var y: u32 = 0;
            while (y < area.height()) : (y += rows) {
                const h = @min(area.height() - y, rows);
                var tile: StrokeTile = .init(c.scratch, left + x, top + y, w, h, half, runs);
                for (segs) |*sg| tile.add(sg);
                for (0..h) |i| {
                    var cov: [StrokeTile.side + lanes]u8 = undefined;
                    const from, const to = tile.covers(i, &cov, half);
                    if (from < to) inkRow(c.format, c.row(@intCast(@as(u32, @intCast(area.y0)) + y + i))[@as(u32, @intCast(area.x0)) + x ..][from..to], cov[from..to], &ink);
                }
            }
        }
    }

    /// `stroke` the plain way: every segment for every pixel. For paths with more segments than there
    /// is room for, or points very far out, and what the tests hold `stroke` to.
    fn strokePlain(c: *Canvas, full: DeviceRect, m: Mapping, points: []const [2]f32, ends: []const u32, closed: bool, half: f32, color: Color) void {
        const p = color.premultiplied();
        const area = c.bounds(full);
        if (p.a == 0 or area.isEmpty()) return;
        const ink: Ink = .init(p, c.tone);
        for (@intCast(area.y0)..@intCast(area.y1)) |y| for (@intCast(area.x0)..@intCast(area.x1)) |x| {
            const px = @as(f32, @floatFromInt(@as(i32, @intCast(x)) - full.x0)) + 0.5;
            const py = @as(f32, @floatFromInt(@as(i32, @intCast(y)) - full.y0)) + 0.5;
            var nearest: Meeting(f32) = .{};
            var walk: StrokeWalk = .{ .m = m, .points = points, .ends = ends, .closed = closed, .half = half };
            while (walk.next()) |sg| nearest.take(&sg, px, py);
            inkRow(c.format, c.row(y)[x..][0..1], &.{color_mod.byte(nearest.cover(half))}, &ink);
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
            c.glyph(area, cov[@as(usize, @intCast(area.y0 - y)) * stride ..], stride, &color)) return;
        const x0: usize = @intCast(area.x0 - x);
        for (@intCast(area.y0)..@intCast(area.y1)) |py| {
            const src = cov[@as(usize, @intCast(@as(i32, @intCast(py)) - y)) * stride + x0 ..][0..area.width()];
            maskRow(c.format, c.row(py)[@intCast(area.x0)..@intCast(area.x1)], src, color);
        }
    }

    /// `mask` for a letter: `ink` corrects its edges for what is under them.
    pub fn letter(c: *Canvas, x: i32, y: i32, w: u32, h: u32, cov: []const u8, stride: usize, ink: *const Ink) void {
        if (ink.color.a == 0) return;
        const dest = DeviceRect.sized(x, y, @intCast(w), @intCast(h));
        const area = c.bounds(dest);
        if (area.isEmpty()) return;
        if (area.x0 == dest.x0 and area.x1 == dest.x1 and
            c.glyph(area, cov[@as(usize, @intCast(area.y0 - y)) * stride ..], stride, ink)) return;
        const x0: usize = @intCast(area.x0 - x);
        for (@intCast(area.y0)..@intCast(area.y1)) |py| {
            const src = cov[@as(usize, @intCast(@as(i32, @intCast(py)) - y)) * stride + x0 ..][0..area.width()];
            inkRow(c.format, c.row(py)[@intCast(area.x0)..@intCast(area.x1)], src, ink);
        }
    }

    /// `mask` for one that isn't cut left or right, whole vector steps at a time: a step that reaches past the
    /// mask's right edge has a coverage of 0 there, which leaves those pixels as they are. A letter
    /// is about one step and a bit wide, so blending the bit a pixel at a time took most of its
    /// time. Returns false (and draws nothing) when a step would reach past the clip.
    /// `ink` is a `*const Premul` or a `*const Ink`.
    fn glyph(c: *Canvas, area: DeviceRect, cov: []const u8, stride: usize, ink: anytype) bool {
        const w: usize = area.width();
        // Whole steps, and half of one when that is enough for the rest.
        const rest = w % lanes;
        const wide = if (rest == 0) w else if (rest <= half_lanes) w - rest + half_lanes else w - rest + lanes;
        const x: usize = @intCast(area.x0);
        if (wide > 8 * lanes or x + wide > @min(@as(usize, @intCast(c.clip.x1)), c.width)) return false;
        const at = @as(usize, @intCast(area.y0)) * c.stride + x;
        const rows = area.height();
        switch (c.format) {
            inline else => |format| if (@TypeOf(ink) != *const Ink) switch (ink.a == 255) {
                inline else => |solid| glyphRows(format, c.pixels[at..], c.stride, rows, cov, stride, w, wide, ink, solid, false),
            } else if (ink.color.a != 255) {
                glyphRows(format, c.pixels[at..], c.stride, rows, cov, stride, w, wide, ink, false, false);
            } else switch (onlyLifts(ink)) {
                inline else => |lifts| glyphRows(format, c.pixels[at..], c.stride, rows, cov, stride, w, wide, ink, true, lifts),
            },
        }
        return true;
    }

    /// `full`'s coverage, at most `Scratch.side` wide, on the part `area` of it.
    fn blendMask(c: *Canvas, full: DeviceRect, area: DeviceRect, m: []const f32, ink: *const Ink) void {
        const w = full.width();
        const mx: usize = @intCast(area.x0 - full.x0);
        var buf: [Scratch.side]u8 = undefined;
        for (@intCast(area.y0)..@intCast(area.y1)) |y| {
            const my: usize = @intCast(@as(i32, @intCast(y)) - full.y0);
            const values = m[my * w + mx ..][0..area.width()];
            if (coverBytes(buf[0..values.len], values)) inkRow(c.format, c.row(y)[@intCast(area.x0)..@intCast(area.x1)], buf[0..values.len], ink);
        }
    }

    /// `image` for one made smaller, in either direction.
    fn shrunk(c: *Canvas, p: Pixels, area: DeviceRect, shape: Shape, fade: u8) void {
        var means: Means = undefined;
        var x0: usize = @intCast(area.x0);
        while (x0 < area.x1) : (x0 += Means.most) {
            const x1 = @min(x0 + Means.most, @as(usize, @intCast(area.x1)));
            means.prepare(p, x0, x1);
            for (@intCast(area.y0)..@intCast(area.y1)) |y| {
                const py = @as(f32, @floatFromInt(y)) + 0.5;
                const from, const to = if (shape.r > 0) shape.coverSpan(py, x0, x1) else .{ x0, x1 };
                if (from >= to) continue;
                var buf: [Means.most]u32 = undefined;
                const src = buf[0 .. to - from];
                means.row(p, y, from - x0, src);
                if (p.ink) |ink| inOneInk(src, src, ink);
                const whole0, const whole1 = if (shape.r > 0) shape.solidSpan(py, 0, from, to) else .{ from, to };
                if (whole0 < whole1) fadedRow(c.format, c.row(y)[whole0..whole1], src[whole0 - from ..][0 .. whole1 - whole0], fade);
                for ([2][2]usize{ .{ from, @min(whole0, to) }, .{ @max(whole1, from), to } }) |part| {
                    var x = part[0];
                    while (x < part[1]) : (x += lanes) {
                        const n = @min(lanes, part[1] - x);
                        for (src[x - from ..][0..n], coverStep(&shape, x, py)[0..n], x..) |pixel, cover, at| {
                            const one = Premul.fromPixel(pixel).scale(fade);
                            if (one.pixel() != 0) c.blendPart(at, y, one, color_mod.byte(cover));
                        }
                    }
                }
            }
        }
    }

    /// Draws `img` into the logical `rect`, its corners cut by a box shape, at `opacity`: copied when it is as big
    /// as that in device pixels, scaled when it isn't. Made bigger, it is drawn smoothly between its pixels (bilinear,
    /// in premultiplied space). Made smaller, each pixel is the mean of all it covers, so nothing thin goes missing;
    /// that reads all of the picture that is redrawn, each time. A replay with a `Smaller` does it once; `Fitted` does it once, and sharper.
    pub fn image(c: *Canvas, rect: Rect, radius: f32, exponent: f32, img: Image, opacity: f32) void {
        if (img.width == 0 or img.height == 0) return;
        const stride: usize = if (img.stride == 0) img.width else img.stride;
        if (img.pixels.len < stride * (img.height - 1) + img.width) return;
        const dest = img.place(rect, c.scale);
        const area = c.bounds(dest);
        if (area.isEmpty()) return;
        const shape = Shape.init(dest, c.scale.px(radius), exponent);
        const fade = color_mod.byte(opacity);
        if (fade == 0) return;
        const same = dest.width() == img.width and dest.height() == img.height;
        const ink = inkOf(&img);
        if (same and !(radius > 0) and fade == 255 and ink == null) {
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
        const pixels: Pixels = .{ .img = img, .stride = stride, .dest = dest, .same = same, .ink = ink };
        // A stretch of columns at a time: where each reads the picture is the same on every row.
        var columns: Columns = undefined;
        var x0: usize = @intCast(area.x0);
        if (dest.width() < img.width or dest.height() < img.height) return c.shrunk(pixels, area, shape, fade);
        while (x0 < area.x1) : (x0 += Columns.most) {
            const x1 = @min(x0 + Columns.most, @as(usize, @intCast(area.x1)));
            if (!same) columns.prepare(pixels, x0, x1);
            for (@intCast(area.y0)..@intCast(area.y1)) |y| {
                const py = @as(f32, @floatFromInt(y)) + 0.5;
                // Between these every pixel is whole, and drawn many at a time.
                const whole0, const whole1 = if (shape.r > 0) shape.solidSpan(py, 0, x0, x1) else .{ x0, x1 };
                if (whole0 < whole1) {
                    var row_buf: [Columns.most]u32 = undefined;
                    const n = whole1 - whole0;
                    var src = if (same) pixels.rowOf(y)[pixels.across(whole0)..][0..n] else blk: {
                        columns.row(pixels, y, whole0 - x0, row_buf[0..n]);
                        break :blk row_buf[0..n];
                    };
                    if (ink) |v| {
                        inOneInk(row_buf[0..n], src, v);
                        src = row_buf[0..n];
                    }
                    fadedRow(c.format, c.row(y)[whole0..whole1], src, fade);
                }
                for ([2][2]usize{ .{ x0, whole0 }, .{ whole1, x1 } }) |part| {
                    var x = part[0];
                    while (x < part[1]) : (x += lanes) {
                        const n = @min(lanes, part[1] - x);
                        for (coverStep(&shape, x, py)[0..n], x..) |cover, at| {
                            if (cover <= 0) continue;
                            var src = pixels.at(at, y);
                            if (fade < 255) src = src.scale(fade);
                            if (src.pixel() != 0) c.blendPart(at, y, src, color_mod.byte(cover));
                        }
                    }
                }
            }
        }
    }
};

/// A row through the corners of a shape between pixels, as far as it is in `area`. Its `whole` is empty where there
/// is none, or where finding it takes longer than it saves (small corners, measured 2027-01-01).
fn runsOf(s: *const Shape, py: f32, inset: f32, area: DeviceRect) Runs {
    var out: Runs = .{ .from = area.x0, .to = area.x1, .whole = .{ area.x1, area.x1 } };
    const qy = @abs(py - s.cy) - (s.hh - s.r);
    if (s.r <= @as(f32, if (s.e == 2) 10 else 20)) return out;
    if (s.e != 2) {
        const lo, const hi = s.solidSpan(py, inset, @intCast(area.x0), @intCast(area.x1));
        out.whole = .{ @intCast(lo), @intCast(hi) };
        return out;
    }
    if (!(qy > 0)) return out;
    // A circle says it itself. `cornerDepth`'s margin is far more than these sums are off.
    const first: f32 = @floatFromInt(area.x0);
    const last: f32 = @floatFromInt(area.x1);
    const outer = s.r + cornerDepth(s);
    const wide = s.hw - s.r + @sqrt(@max(outer * outer - qy * qy, 0));
    const from = std.math.clamp(@floor(s.cx - wide - 0.5), first, last);
    out.from = @trunc(from);
    out.to = @trunc(std.math.clamp(@ceil(s.cx + wide - 0.5) + 1, from, last));
    const inner = s.r - inset - cornerDepth(s);
    if (!(inner > qy)) return out;
    const reach = s.hw - s.r + @sqrt(inner * inner - qy * qy);
    const lo = std.math.clamp(@ceil(s.cx - reach - 0.5), first, last);
    const hi = std.math.clamp(@floor(s.cx + reach - 0.5) + 1, lo, last);
    if (lo < hi) out.whole = .{ @trunc(lo), @trunc(hi) };
    return out;
}

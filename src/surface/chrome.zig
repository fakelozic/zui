//! The window without a title bar: `Chrome` cuts the window's round corners, keeps the blur and the
//! opaque region behind that shape, draws the faint outline and says which edge a press resizes.
//! For a `Toplevel` with `Options.decorations = .client`, a transparent buffer
//! (`Options.surface.format = .argb8888`) and no shadow `margin`.
//!
//! ```zig
//! var chrome: Chrome = .{};
//! // the pointer: the edges resize before anything inside sees the press
//! const edge = chrome.edgeAt(&window, x, y);
//! // on every update, before drawing
//! if (try chrome.blur(&window)) window.surface.damageAll();
//! // after painting a frame
//! chrome.finish(&window, frame.pixels, frame.width, frame.height, frame.scale, frame.redraw.items());
//! ```
//!
//! RyOS rounds every window and draws its edge itself. There `Chrome` cuts and draws nothing; the edges
//! still resize.
//!
//! The cursor for an edge is `input.Shape.forEdge`.
//!
//! From ryos's buzz, glance and tally, which had this file each, with tally's corner table (the
//! corner pixels worked out once: 0.25 ms less a frame at 2× for a window drawn whole) and folio's,
//! which had an earlier blur region.

const std = @import("std");
const draw = @import("draw");
const wl = @import("wl");
const toplevel_mod = @import("toplevel.zig");

const Toplevel = toplevel_mod.Toplevel;
const Display = @import("display.zig").Display;
const Edge = wl.protocol.xdg_toplevel.ResizeEdge;
const Shape = draw.canvas.Shape;

/// The biggest `Chrome.radius`, in logical pixels.
pub const max_radius = 40;

/// What a region was last sent for: the window's logical size, whether it floated (its corners
/// cut), the scale it was drawn at in 120ths (the regions follow its device pixels), and whether there
/// was to be a region at all (`glassy`; drawn opaque).
const Shown = struct { size: [2]u32 = .{ 0, 0 }, round: bool = false, scale: u32 = 0, on: bool = false };

/// The most rectangles a region takes: one per row of the two corner bands, one between them.
pub const region_max: usize = 2 * (max_radius + 1) + 1;
/// A region's rectangles, in whole logical pixels.
pub const Region = [region_max]draw.DeviceRect;

/// One window's frame: how it looks, and what was last sent and worked out for it. Change the
/// look before the first frame only.
pub const Chrome = struct {
    /// How far along each side the corner's curve reaches, in logical pixels, up to `max_radius`.
    radius: f32 = 10,
    /// The corners' superellipse exponent: 2 is a circle, `draw.g2_exponent` zui's boxes. The
    /// default, 2^1.25, is rounder than those and still above 2, so the curve meets the sides
    /// without a jump in curvature. A box a few pixels inside the corner keeps an even band to it
    /// when its own exponent is higher than the window's (`draw.corner.band` measures it).
    exponent: f32 = 2.3784142,
    /// The faint line that keeps the window apart from what is behind it, as there is no frame or
    /// compositor shadow; null for none.
    outline: ?draw.Color = draw.Color.white.withAlpha(0.09),
    /// How far in from a side a press resizes the window.
    side: f32 = 5,
    /// How far along the sides a corner's grip reaches. At least `radius`, to cover the curve.
    corner: f32 = 20,

    /// Whether to ask for blur behind the window. Set it at any time; the next `blur` asks, or
    /// takes the region back.
    glass: bool = true,

    // What was last sent, with which request, and the corner's pixels: `Chrome`'s own.
    blur_shown: Shown = .{},
    blur_stamp: u64 = 0,
    opaque_shown: Shown = .{},
    opaque_stamp: u64 = 0,
    table: CornerTable = .{},

    /// Whether the window cuts its corners and draws its outline: only while it floats. Maximized, tiled or
    /// full screen it meets the screen's edges, and square corners belong there. On a desktop that does both
    /// for every window (`Display.frames`) it never does, and fills its corners.
    pub fn rounded(t: *const Toplevel) bool {
        return t.states.floating() and !t.surface.display.frames;
    }

    /// The `xdg_toplevel.ResizeEdge` a press at (`x`, `y`), in logical window pixels, would resize
    /// from, or 0 for none.
    pub fn edgeAt(c: *const Chrome, t: *const Toplevel, x: f32, y: f32) u32 {
        if (!t.states.floating()) return 0;
        // A length whose least and most are the same doesn't change (0 is no limit): its sides are no
        // grips, and a corner is only the side that moves.
        var fixed: [2]bool = .{ false, false };
        if (t.min_size) |least| if (t.max_size) |most| for (&fixed, least, most) |*f, a, b| {
            f.* = a != 0 and a == b;
        };
        const size = t.size();
        const w: f32 = @floatFromInt(size[0]);
        const h: f32 = @floatFromInt(size[1]);
        const left = !fixed[0] and x < c.side;
        const right = !fixed[0] and x >= w - c.side;
        const top = !fixed[1] and y < c.side;
        const bottom = !fixed[1] and y >= h - c.side;
        const near_left = !fixed[0] and x < c.corner;
        const near_right = !fixed[0] and x >= w - c.corner;
        const near_top = !fixed[1] and y < c.corner;
        const near_bottom = !fixed[1] and y >= h - c.corner;
        if ((top and near_left) or (left and near_top)) return Edge.top_left;
        if ((top and near_right) or (right and near_top)) return Edge.top_right;
        if ((bottom and near_left) or (left and near_bottom)) return Edge.bottom_left;
        if ((bottom and near_right) or (right and near_bottom)) return Edge.bottom_right;
        if (top) return Edge.top;
        if (bottom) return Edge.bottom;
        if (left) return Edge.left;
        if (right) return Edge.right;
        return 0;
    }

    /// Whether what is behind the window is blurred: `glass` is on, the compositor blurs, and the window's
    /// buffer can be see-through (`argb8888`). Paint a see-through background only while it is; without
    /// blur, text over whatever is behind the window is hard to read. `ui.Theme.of` takes it as `glass`.
    pub fn glassy(c: *const Chrome, t: *const Toplevel) bool {
        return c.glass and t.surface.display.blur and t.surface.options.format == .argb8888;
    }

    /// Asks for blur behind the window's drawn shape only (`blurRegion`), so its cut corners stay
    /// clear. Call it on every update: it sends nothing while the size, states, scale and `glassy`
    /// stay the same, and says when they changed, so the whole window is drawn again (its corners
    /// or its glass came or went). It is the only one to set the window's blur: a region someone
    /// else set or cleared is replaced at the next call.
    pub fn blur(c: *Chrome, t: *Toplevel) toplevel_mod.Error!bool {
        const now = shownOf(t, c.glassy(t)) orelse return false;
        const same = std.meta.eql(now, c.blur_shown);
        const s = &t.surface;
        if (!now.on) {
            if (s.blur_stamp != 0) try t.setBlur(null);
        } else if (!same or s.blur_stamp == 0 or s.blur_stamp != c.blur_stamp) {
            var region: Region = undefined;
            var rects: [region_max][4]i32 = undefined;
            try t.setBlur(rectsOf(c.blurRegion(now.size, .{ .per120 = now.scale }, now.round, &region), &rects));
            c.blur_stamp = s.blur_stamp;
        }
        // Only now: a request that failed is made again at the next call.
        c.blur_shown = now;
        return !same;
    }

    /// Tells the compositor what of the window is opaque, when the app drew all of it opaque
    /// (`solid`): all of it while it is maximized, tiled or full screen, and while it floats only the
    /// logical pixels the corners leave wholly drawn (`opaqueRegion`). A compositor may skip what lies
    /// under an opaque region, and would show black through a cut corner. Call it on every update
    /// and whenever `solid` may have changed: it sends nothing while nothing changed.
    pub fn markOpaque(c: *Chrome, t: *Toplevel, solid: bool) toplevel_mod.Error!void {
        const now = shownOf(t, solid) orelse return;
        const s = &t.surface;
        if (!solid) {
            if (s.opaque_stamp != 0) try s.setOpaqueRegion(null);
        } else if (!std.meta.eql(now, c.opaque_shown) or s.opaque_stamp == 0 or s.opaque_stamp != c.opaque_stamp) {
            var region: Region = undefined;
            var rects: [region_max][4]i32 = undefined;
            try s.setOpaqueRegion(rectsOf(c.opaqueRegion(now.size, .{ .per120 = now.scale }, now.round, &region), &rects));
            c.opaque_stamp = s.opaque_stamp;
        }
        c.opaque_shown = now;
    }

    /// Where to ask for blur behind a window of logical `size` drawn at `scale`, as rectangles of
    /// whole logical pixels: all of it when it doesn't float (`round` false). Wayland regions are
    /// whole logical pixels and the drawn curve isn't, so each row of a corner ends where the fewest
    /// device pixels go wrong: at the whole-pixel edge with the least Σ (blurred ? 1 − coverage :
    /// coverage) over the device pixels whose centres lie in that row, `coverage` being how much of
    /// the pixel the window draws once its corners are cut (`coverAt`). A tie takes less blur. A
    /// device pixel counts as blurred when its centre lies in the region, as when a compositor rounds
    /// the scaled region to device pixels. Every device pixel lies in one row, and each row's ends
    /// are free, so these edges also give the least sum over the whole window. The answer depends on
    /// the scale: send it again when the scale changes (`blur` does).
    pub fn blurRegion(c: *const Chrome, size: [2]u32, scale: draw.Scale, round: bool, out: *Region) []draw.DeviceRect {
        return c.regionOf(size, scale, round, out, .blur);
    }

    /// The window's opaque part, for an app that draws every pixel opaque: all of it when it doesn't
    /// float, and while it floats every logical pixel all of whose device pixels the corners leave
    /// wholly drawn. A device pixel that the logical pixel only partly overlaps counts too, so a
    /// compositor that rounds the region outwards never takes a cut pixel for an opaque one.
    pub fn opaqueRegion(c: *const Chrome, size: [2]u32, scale: draw.Scale, round: bool, out: *Region) []draw.DeviceRect {
        return c.regionOf(size, scale, round, out, .solid);
    }

    /// The window's shape on its buffer at `scale`, as `cutCorners` cuts it.
    pub fn shapeAt(c: *const Chrome, size: [2]u32, scale: draw.Scale) Shape {
        const box: draw.Rect = .{ .w = @floatFromInt(size[0]), .h = @floatFromInt(size[1]) };
        return .init(box.snap(scale), scale.px(c.radius), c.exponent);
    }

    fn regionOf(c: *const Chrome, size: [2]u32, scale: draw.Scale, round: bool, out: *Region, kind: Kind) []draw.DeviceRect {
        const w: i64 = size[0];
        const h: i64 = size[1];
        if (w == 0 or h == 0) return out[0..0];
        if (!round) {
            out[0] = .{ .x0 = 0, .y0 = 0, .x1 = @intCast(w), .y1 = @intCast(h) };
            return out[0..1];
        }
        const shape = c.shapeAt(size, scale);
        const buffer = scale.bufferSize(size[0], size[1]);
        std.debug.assert(c.radius <= max_radius);
        // The regions are worked out pixel by pixel `rim` logical rows and columns in from each corner:
        // the curve reaches `radius` in, and one more takes a device pixel that straddles it. Past
        // that every device pixel is drawn whole.
        const rim = @as(i64, @intFromFloat(@ceil(c.radius))) + 1;
        // In a window smaller than two of them both sides look at the row or column in the middle.
        const rows = @min(rim, @divFloor(h + 1, 2));
        const cols = @min(rim, @divFloor(w + 1, 2));
        const per: i64 = scale.per120;
        var n: usize = 0;
        var y: i64 = 0;
        while (y < h) {
            if (y >= rows and y < h - rows) {
                n = put(out, n, .{ .x0 = 0, .y0 = @intCast(rows), .x1 = @intCast(w), .y1 = @intCast(h - rows) });
                y = h - rows;
                continue;
            }
            const x0 = rowEnd(&shape, per, buffer, y, 0, cols, true, kind);
            const x1 = rowEnd(&shape, per, buffer, y, w - cols, w, false, kind);
            if (x1 > x0) n = put(out, n, .{ .x0 = @intCast(x0), .y0 = @intCast(y), .x1 = @intCast(x1), .y1 = @intCast(y + 1) });
            y += 1;
        }
        return out[0..n];
    }

    /// What `finish` paints over, for `Surface.damageChange`: a scrolled list takes its pixels along,
    /// but not the window's corners and outline.
    pub fn edges(c: *const Chrome, t: *const Toplevel) draw.Edges {
        if (!rounded(t)) return .{};
        return c.edgesAt(t.surface.wanted());
    }

    fn edgesAt(c: *const Chrome, scale: draw.Scale) draw.Edges {
        return .{ .corner = c.reach(scale), .line = if (c.outline == null) 0 else @intFromFloat(@ceil(scale.line(1))) };
    }

    /// How far a corner's curve stays within both sides, in device pixels.
    fn reach(c: *const Chrome, scale: draw.Scale) i32 {
        return @intFromFloat(@ceil(scale.px(c.radius)) + 1);
    }

    /// After the app has painted: clears what lies outside the corners, smooths the curve, and draws
    /// the outline. Only inside `redraw`, the pixels painted this frame, so none is cut twice.
    /// `scale` is the window's own scale (not an app's zoom).
    pub fn finish(c: *Chrome, t: *const Toplevel, pixels: []u32, width: usize, height: usize, scale: draw.Scale, redraw: []const draw.DeviceRect) void {
        if (rounded(t)) c.cutCorners(pixels, width, height, scale, t.size(), redraw);
    }

    /// `finish` for a window of logical `size` that floats, without the window (pictures of the app).
    pub fn cutCorners(c: *Chrome, pixels: []u32, width: usize, height: usize, scale: draw.Scale, size: [2]u32, redraw: []const draw.DeviceRect) void {
        const box: draw.Rect = .{ .x = 0, .y = 0, .w = @floatFromInt(size[0]), .h = @floatFromInt(size[1]) };
        var canvas: draw.Canvas = .init(pixels, width, height, .argb8888, scale);
        const shape = canvas.shapeOf(box, c.radius, c.exponent);
        const k = c.reach(scale);
        const w: i32 = @intCast(width);
        const h: i32 = @intCast(height);
        // In a window smaller than two of them they meet in the middle: no pixel is cut twice.
        const x0 = @min(k, @divFloor(w, 2));
        const x1 = @max(w - k, x0);
        const y0 = @min(k, @divFloor(h, 2));
        const y1 = @max(h - k, y0);
        const corners = [4]draw.DeviceRect{
            .{ .x0 = 0, .y0 = 0, .x1 = x0, .y1 = y0 },
            .{ .x0 = x1, .y0 = 0, .x1 = w, .y1 = y0 },
            .{ .x0 = 0, .y0 = y1, .x1 = x0, .y1 = h },
            .{ .x0 = x1, .y0 = y1, .x1 = w, .y1 = h },
        };
        const table = c.table.get(&shape, k);
        for (redraw) |r| {
            const area = r.meet(draw.DeviceRect.whole(width, height));
            if (area.isEmpty()) continue;
            for (corners) |corner| cut(pixels, width, &shape, area.meet(corner), table);
            canvas.clip = area;
            if (c.outline) |color| canvas.box(box, .{ .radius = c.radius, .exponent = c.exponent, .border = .{ .width = 1, .color = color } });
        }
    }
};

/// How much of device pixel (`x`, `y`) the window draws once its corners are cut: 1 inside, 0
/// outside, between on the curve. The same sum as `cut`'s.
pub fn coverAt(shape: *const Shape, x: i64, y: i64) f32 {
    return shape.near(@as(f32, @floatFromInt(x)) + 0.5, @as(f32, @floatFromInt(y)) + 0.5, 0).cover(0);
}

const Kind = enum { blur, solid };

fn shownOf(t: *const Toplevel, on: bool) ?Shown {
    const size = t.size();
    if (size[0] == 0 or size[1] == 0) return null;
    return .{ .size = size, .round = Chrome.rounded(t), .scale = t.surface.wanted().per120, .on = on };
}

/// Adds row `r` to the region, joined to the one above when they line up.
fn put(out: *Region, n: usize, r: draw.DeviceRect) usize {
    if (n > 0 and out[n - 1].x0 == r.x0 and out[n - 1].x1 == r.x1 and out[n - 1].y1 == r.y0) {
        out[n - 1].y1 = r.y1;
        return n;
    }
    out[n] = r;
    return n + 1;
}

/// Row `y`'s end within logical columns [`c0`, `c1`), at the `left` side or the right.
fn rowEnd(shape: *const Shape, per: i64, buffer: [2]u32, y: i64, c0: i64, c1: i64, left: bool, kind: Kind) i64 {
    switch (kind) {
        .blur => {
            const ys = within(centred(y, y + 1, per), buffer[1]);
            const xs = within(centred(c0, c1, per), buffer[0]);
            // From the least blur to the most; only a smaller sum moves the edge.
            var best: i64 = if (left) c1 else c0;
            var least = std.math.inf(f64);
            var i: i64 = 0;
            while (i <= c1 - c0) : (i += 1) {
                const e = if (left) c1 - i else c0 + i;
                var sum: f64 = 0;
                var dy = ys[0];
                while (dy < ys[1]) : (dy += 1) {
                    var dx = xs[0];
                    while (dx < xs[1]) : (dx += 1) {
                        const c: f64 = coverAt(shape, dx, dy);
                        // Pixel dx's centre is (2 dx + 1) / 2 device px, e × per / 120 is the edge.
                        const blurred = if (left) (2 * dx + 1) * 60 >= e * per else (2 * dx + 1) * 60 < e * per;
                        sum += if (blurred) 1 - c else c;
                    }
                }
                if (sum < least) {
                    least = sum;
                    best = e;
                }
            }
            return best;
        },
        .solid => {
            const ys = within(touched(y, y + 1, per), buffer[1]);
            // From the inside out, while every device pixel the next logical pixel touches is
            // wholly drawn.
            var e: i64 = if (left) c1 else c0;
            while (if (left) e > c0 else e < c1) {
                const c = if (left) e - 1 else e;
                const xs = within(touched(c, c + 1, per), buffer[0]);
                if (!whole(shape, xs, ys)) break;
                e = if (left) e - 1 else e + 1;
            }
            return e;
        },
    }
}

/// Whether the window draws every device pixel in columns `xs` and rows `ys` whole.
fn whole(shape: *const Shape, xs: [2]i64, ys: [2]i64) bool {
    var dy = ys[0];
    while (dy < ys[1]) : (dy += 1) {
        var dx = xs[0];
        while (dx < xs[1]) : (dx += 1) if (coverAt(shape, dx, dy) < 1) return false;
    }
    return true;
}

/// The device pixels whose centres lie in logical [`a`, `b`) at `per` 120ths, as [first, end):
/// pixel i's centre is at (2i + 1) × 60 / `per` logical.
fn centred(a: i64, b: i64, per: i64) [2]i64 {
    return .{ divCeil(a * per - 60, 120), divCeil(b * per - 60, 120) };
}

/// The device pixels that logical [`a`, `b`) overlaps at all, as [first, end).
fn touched(a: i64, b: i64, per: i64) [2]i64 {
    return .{ @divFloor(a * per, 120), divCeil(b * per, 120) };
}

/// `span` cut to the buffer's [0, `len`).
fn within(span: [2]i64, len: u32) [2]i64 {
    const end: i64 = len;
    return .{ std.math.clamp(span[0], 0, end), std.math.clamp(span[1], 0, end) };
}

fn divCeil(a: i64, b: i64) i64 {
    return -@divFloor(-a, b);
}

/// A region's rectangles as `wl_region` takes them: x, y, width, height.
fn rectsOf(region: []const draw.DeviceRect, out: *[region_max][4]i32) []const [4]i32 {
    for (region, out[0..region.len]) |r, *o| o.* = .{ r.x0, r.y0, @intCast(r.width()), @intCast(r.height()) };
    return out[0..region.len];
}

/// What `cut` does to each pixel of the top-left corner square, kept while the shape stays the
/// same: the other three corners are its mirror images. Mirrored about the shape's centre, a
/// pixel's distance is the same float (`|px - cx|` of whole and half numbers is exact).
const CornerTable = struct {
    /// Room for radius 10 at 6×; a bigger corner is worked out pixel by pixel each time.
    const size = 64;
    const keep: u16 = 0xffff;
    shape: ?Shape = null,
    reach: i32 = 0,
    /// `fade`'s factor (0 clears), or `keep` for a pixel wholly inside.
    k: [size * size]u16 = undefined,

    fn get(t: *CornerTable, shape: *const Shape, reach: i32) ?*const CornerTable {
        if (reach > size or reach <= 0) return null;
        // The mirror of the top-left corner must be a whole pixel away: 2 * cx and 2 * cy whole.
        if (@floor(2 * shape.cx) != 2 * shape.cx or @floor(2 * shape.cy) != 2 * shape.cy) return null;
        if (@floor(shape.cx - shape.hw) != shape.cx - shape.hw or @floor(shape.cy - shape.hh) != shape.cy - shape.hh) return null;
        if (t.shape) |s| if (std.meta.eql(s, shape.*) and t.reach == reach) return t;
        const x0: i32 = @intFromFloat(shape.cx - shape.hw);
        const y0: i32 = @intFromFloat(shape.cy - shape.hh);
        for (0..@intCast(reach)) |j| for (0..@intCast(reach)) |i| {
            const x = x0 + @as(i32, @intCast(i));
            const y = y0 + @as(i32, @intCast(j));
            const cover = coverAt(shape, x, y);
            t.k[j * size + i] = if (cover >= 1) keep else if (cover <= 0) 0 else @intFromFloat(@round(cover * 256));
        };
        t.shape = shape.*;
        t.reach = reach;
        return t;
    }

    /// The factor for pixel (`x`, `y`), or null when its mirror lies outside the table.
    fn at(t: *const CornerTable, x: i32, y: i32) ?u16 {
        const s = t.shape.?;
        const x0: i32 = @intFromFloat(s.cx - s.hw);
        const y0: i32 = @intFromFloat(s.cy - s.hh);
        const mx: i32 = @intFromFloat(2 * s.cx);
        const my: i32 = @intFromFloat(2 * s.cy);
        // Pixel x mirrors to 2cx - 1 - x.
        const fx = if (@as(f32, @floatFromInt(x)) + 0.5 < s.cx) x else mx - 1 - x;
        const fy = if (@as(f32, @floatFromInt(y)) + 0.5 < s.cy) y else my - 1 - y;
        const i = fx - x0;
        const j = fy - y0;
        if (i < 0 or j < 0 or i >= t.reach or j >= t.reach) return null;
        return t.k[@as(usize, @intCast(j)) * size + @as(usize, @intCast(i))];
    }
};

/// Scales each pixel of `r` by how much of it lies inside `shape`: 0 outside, a fraction on the
/// curve. Premultiplied pixels, so all four channels scale together.
fn cut(pixels: []u32, stride: usize, shape: *const Shape, r: draw.DeviceRect, table: ?*const CornerTable) void {
    if (r.isEmpty()) return;
    var y = r.y0;
    while (y < r.y1) : (y += 1) {
        var x = r.x0;
        while (x < r.x1) : (x += 1) {
            const i = @as(usize, @intCast(y)) * stride + @as(usize, @intCast(x));
            if (table) |t| if (t.at(x, y)) |k| {
                if (k != CornerTable.keep) pixels[i] = scaleBy(pixels[i], k);
                continue;
            };
            const cover = coverAt(shape, x, y);
            if (cover >= 1) continue;
            pixels[i] = fade(pixels[i], cover);
        }
    }
}

/// `fade` with its factor already worked out (0 clears).
fn scaleBy(px: u32, k: u32) u32 {
    if (k == 0) return 0;
    const rb = ((px & 0x00ff00ff) * k >> 8) & 0x00ff00ff;
    const ag = ((px >> 8 & 0x00ff00ff) * k) & 0xff00ff00;
    return rb | ag;
}

fn fade(px: u32, cover: f32) u32 {
    if (cover <= 0) return 0;
    const k: u32 = @intFromFloat(@round(cover * 256));
    const rb = ((px & 0x00ff00ff) * k >> 8) & 0x00ff00ff;
    const ag = ((px >> 8 & 0x00ff00ff) * k) & 0xff00ff00;
    return rb | ag;
}

const testing = std.testing;
const look: Chrome = .{};
/// `regionOf`'s, at the default radius.
const test_rim: i64 = 11;

test "fade keeps a pixel whole at full cover and clears it at none" {
    try testing.expectEqual(@as(u32, 0x80402010), fade(0x80402010, 1));
    try testing.expectEqual(@as(u32, 0), fade(0xffffffff, 0));
    try testing.expectEqual(@as(u32, 0x7f7f7f7f), fade(0xfefefefe, 0.5));
}

test "a side whose length is fixed doesn't resize, the others do" {
    var t: Toplevel = undefined;
    t.states = .{};
    t.surface.size = .{ 300, 200 };
    // Fixed in width only: 0 is no limit.
    t.min_size = .{ 300, 0 };
    t.max_size = .{ 300, 0 };
    try testing.expectEqual(@as(u32, 0), look.edgeAt(&t, 1, 100));
    try testing.expectEqual(@as(u32, 0), look.edgeAt(&t, 299, 100));
    try testing.expectEqual(Edge.top, look.edgeAt(&t, 150, 1));
    try testing.expectEqual(Edge.top, look.edgeAt(&t, 1, 1));
    try testing.expectEqual(Edge.bottom, look.edgeAt(&t, 299, 199));
    // Down the side of a corner there is only the side, which doesn't move.
    try testing.expectEqual(@as(u32, 0), look.edgeAt(&t, 1, 15));
    // In height only.
    t.min_size = .{ 100, 200 };
    t.max_size = .{ 0, 200 };
    try testing.expectEqual(Edge.left, look.edgeAt(&t, 1, 1));
    try testing.expectEqual(@as(u32, 0), look.edgeAt(&t, 150, 199));
    // No limits at all.
    t.min_size = .{ 0, 0 };
    t.max_size = .{ 0, 0 };
    try testing.expectEqual(Edge.top_left, look.edgeAt(&t, 1, 1));
}

test "a window smaller than its corners is cut once" {
    const w = 20;
    const h = 14;
    var c: Chrome = .{ .radius = 12, .exponent = 2, .outline = null };
    var px: [w * h]u32 = @splat(0xffffffff);
    c.cutCorners(&px, w, h, .one, .{ w, h }, &.{.{ .x1 = w, .y1 = h }});
    const shape = c.shapeAt(.{ w, h }, .one);
    for (px, 0..) |p, i| {
        const cover = coverAt(&shape, @intCast(i % w), @intCast(i / w));
        try testing.expectApproxEqAbs(cover * 255, @as(f32, @floatFromInt(p >> 24)), 1.5);
    }
}

test "the edges resize, the inside doesn't" {
    var t: Toplevel = undefined;
    t.states = .{};
    t.min_size = null;
    t.max_size = null;
    t.surface.size = .{ 300, 200 };
    try testing.expectEqual(Edge.top_left, look.edgeAt(&t, 1, 1));
    try testing.expectEqual(Edge.top_left, look.edgeAt(&t, 12, 2));
    try testing.expectEqual(Edge.top, look.edgeAt(&t, 150, 2));
    try testing.expectEqual(Edge.bottom_right, look.edgeAt(&t, 298, 190));
    try testing.expectEqual(Edge.right, look.edgeAt(&t, 297, 100));
    try testing.expectEqual(@as(u32, 0), look.edgeAt(&t, 150, 100));
    t.states.maximized = true;
    try testing.expectEqual(@as(u32, 0), look.edgeAt(&t, 1, 1));
}

// ── the regions ───────────────────────────────────

/// The scales the regions are tested at, in 120ths: 1, 1.25, 1.5, 2 and 2.5.
const region_scales = [_]u32{ 120, 150, 180, 240, 300 };
/// Window sizes for them: small ones whose corners meet, odd ones, a usual one.
const region_sizes = [_][2]u32{ .{ 1, 1 }, .{ 1, 10 }, .{ 9, 1 }, .{ 3, 5 }, .{ 2, 19 }, .{ 21, 7 }, .{ 24, 21 }, .{ 61, 37 }, .{ 64, 48 }, .{ 300, 201 }, .{ 641, 427 } };

/// Row `y` of a region, as [x0, x1); [0, 0) when the region leaves it out.
fn rowIn(region: []const draw.DeviceRect, y: i64) [2]i64 {
    for (region) |r| if (r.y0 <= y and y < r.y1) return .{ r.x0, r.x1 };
    return .{ 0, 0 };
}

/// The long way round, for row `y` with [`ends`) blurred: Σ (blurred ? 1 − coverage : coverage)
/// over every device pixel of the buffer whose centre lies in that row, and how many are blurred.
fn rowCost(size: [2]u32, per: u32, y: i64, ends: [2]i64) struct { sum: f64, blurred: usize } {
    const scale: draw.Scale = .{ .per120 = per };
    const shape = look.shapeAt(size, scale);
    const buffer = scale.bufferSize(size[0], size[1]);
    const p: i64 = per;
    var sum: f64 = 0;
    var blurred: usize = 0;
    // The device rows near the logical row (each tested below), and every column.
    const first: usize = @intCast(@max(@divFloor(y * p, 120) - 1, 0));
    const end: usize = @intCast(std.math.clamp(@divFloor((y + 1) * p, 120) + 2, 0, buffer[1]));
    for (first..end) |row| for (0..buffer[0]) |col| {
        const dy: i64 = @intCast(row);
        const dx: i64 = @intCast(col);
        // A pixel's centre is (2d + 1) / 2 device px; logical n is n × p / 120 device px.
        const cy = (2 * dy + 1) * 60;
        const cx = (2 * dx + 1) * 60;
        if (cy < y * p or cy >= (y + 1) * p or cx >= @as(i64, size[0]) * p) continue;
        const c: f64 = coverAt(&shape, dx, dy);
        if (cx >= ends[0] * p and cx < ends[1] * p) {
            sum += 1 - c;
            blurred += 1;
        } else sum += c;
    };
    return .{ .sum = sum, .blurred = blurred };
}

test "the blur region is the least wrong fit in whole logical pixels at 1, 1.25, 1.5, 2 and 2.5" {
    for (region_sizes) |size| for (region_scales) |per| {
        var region: Region = undefined;
        const got = look.blurRegion(size, .{ .per120 = per }, true, &region);
        const w: i64 = size[0];
        const h: i64 = size[1];
        var y: i64 = 0;
        while (y < h) : (y += 1) {
            const ends = rowIn(got, y);
            const here = rowCost(size, per, y, ends);
            if (y >= test_rim and y < h - test_rim) {
                // Clear of the corners every pixel is drawn whole, and blurred.
                try testing.expectEqual([2]i64{ 0, w }, ends);
                try testing.expectEqual(@as(f64, 0), here.sum);
                if (y > 2 * test_rim and y < h - 2 * test_rim) y = h - 2 * test_rim;
                continue;
            }
            // Every other left end, and every other right end: none is less wrong, and none as
            // wrong blurs less.
            // (In a wide window, the ends within 3 × `test_rim` of a side: further in, every pixel
            // is drawn whole, and leaving it out can only cost more.)
            var e: i64 = 0;
            while (e <= w) : (e += 1) for ([2][2]i64{ .{ e, ends[1] }, .{ ends[0], e } }) |other| {
                if (w > 8 * test_rim and e > 3 * test_rim and e < w - 3 * test_rim) continue;
                if (std.meta.eql(other, ends) or other[1] < other[0]) continue;
                const there = rowCost(size, per, y, other);
                const ok = there.sum > here.sum or (there.sum == here.sum and there.blurred >= here.blurred);
                if (!ok) std.debug.print("{d}x{d} at {d}/120, row {d}: {any} costs {d} ({d} blurred), {any} costs {d} ({d})\n", .{ w, h, per, y, ends, here.sum, here.blurred, other, there.sum, there.blurred });
                try testing.expect(ok);
            };
        }
    };
}

test "the opaque region holds only pixels drawn whole, and all of them it can" {
    for (region_sizes) |size| for (region_scales) |per| {
        const scale: draw.Scale = .{ .per120 = per };
        var region: Region = undefined;
        const got = look.opaqueRegion(size, scale, true, &region);
        const shape = look.shapeAt(size, scale);
        const buffer = scale.bufferSize(size[0], size[1]);
        const p: i64 = per;
        // Whether every device pixel that logical [x0, x1) × [y0, y1) overlaps is drawn whole.
        const Check = struct {
            fn whole(s: *const Shape, b: [2]u32, q: i64, x0: i64, y0: i64, x1: i64, y1: i64) bool {
                for (0..b[1]) |row| for (0..b[0]) |col| {
                    const dy: i64 = @intCast(row);
                    const dx: i64 = @intCast(col);
                    const over = dx * 120 < x1 * q and (dx + 1) * 120 > x0 * q and dy * 120 < y1 * q and (dy + 1) * 120 > y0 * q;
                    if (over and coverAt(s, dx, dy) < 1) return false;
                };
                return true;
            }
        };
        for (got) |r| try testing.expect(Check.whole(&shape, buffer, p, r.x0, r.y0, r.x1, r.y1));
        // The logical pixel past each end of a row touches a pixel drawn only in part.
        const w: i64 = size[0];
        const h: i64 = size[1];
        var y: i64 = 0;
        while (y < h) : (y += 1) {
            const ends = rowIn(got, y);
            if (ends[1] <= ends[0]) {
                // A row left out: none of its pixels is drawn whole... at least the middle one.
                try testing.expect(!Check.whole(&shape, buffer, p, @divFloor(w, 2), y, @divFloor(w, 2) + 1, y + 1));
                continue;
            }
            if (ends[0] > 0) try testing.expect(!Check.whole(&shape, buffer, p, ends[0] - 1, y, ends[0], y + 1));
            if (ends[1] < w) try testing.expect(!Check.whole(&shape, buffer, p, ends[1], y, ends[1] + 1, y + 1));
        }
        // And on the window as `cutCorners` draws it: opaque where the region is, clear where
        // `coverAt` says nothing is drawn.
        const pixels = try testing.allocator.alloc(u32, buffer[0] * buffer[1]);
        defer testing.allocator.free(pixels);
        @memset(pixels, 0xff204060);
        var c: Chrome = .{};
        c.cutCorners(pixels, buffer[0], buffer[1], scale, size, &.{draw.DeviceRect.whole(buffer[0], buffer[1])});
        for (0..buffer[1]) |row| for (0..buffer[0]) |col| {
            const dy: i64 = @intCast(row);
            const dx: i64 = @intCast(col);
            const alpha = pixels[row * buffer[0] + col] >> 24;
            for (got) |r| if (dx * 120 < r.x1 * p and (dx + 1) * 120 > r.x0 * p and dy * 120 < r.y1 * p and (dy + 1) * 120 > r.y0 * p)
                try testing.expectEqual(@as(u32, 255), alpha);
            if (coverAt(&shape, dx, dy) == 0) try testing.expectEqual(@as(u32, 0), alpha);
        };
    };
}

test "what `finish` paints lies within `edges`, and is alike down the sides" {
    for (region_scales) |per| {
        const scale: draw.Scale = .{ .per120 = per };
        const size = [2]u32{ 64, 48 };
        const buffer = scale.bufferSize(size[0], size[1]);
        const w: usize = buffer[0];
        const h: usize = buffer[1];
        const pixels = try std.testing.allocator.alloc(u32, w * h);
        defer std.testing.allocator.free(pixels);
        const plain: u32 = 0xff406080;
        @memset(pixels, plain);
        var c: Chrome = .{};
        c.cutCorners(pixels, w, h, scale, size, &.{.whole(w, h)});
        const e = c.edgesAt(scale);
        const k: usize = @intCast(e.corner);
        const line: usize = @intCast(e.line);
        for (0..h) |y| for (0..w) |x| {
            const in_x = @min(x, w - 1 - x);
            const in_y = @min(y, h - 1 - y);
            const got = pixels[y * w + x];
            if (in_x < k and in_y < k) continue;
            if (in_x >= line and in_y >= line) try std.testing.expectEqual(plain, got);
            if (in_y >= k) try std.testing.expectEqual(pixels[h / 2 * w + x], got);
        };
    }
}

test "maximized, tiled and full screen, both regions are the whole window" {
    var display: Display = undefined;
    display.frames = false;
    var t: Toplevel = undefined;
    t.surface.display = &display;
    t.min_size = null;
    t.max_size = null;
    for ([_]toplevel_mod.States{ .{ .maximized = true }, .{ .tiled = true }, .{ .fullscreen = true }, .{} }) |states| {
        t.states = states;
        for ([_][2]u32{ .{ 641, 427 }, .{ 61, 37 } }) |size| for (region_scales) |per| {
            const whole_window = [1]draw.DeviceRect{.{ .x0 = 0, .y0 = 0, .x1 = @intCast(size[0]), .y1 = @intCast(size[1]) }};
            var a: Region = undefined;
            var b: Region = undefined;
            const blurred = look.blurRegion(size, .{ .per120 = per }, Chrome.rounded(&t), &a);
            const solid = look.opaqueRegion(size, .{ .per120 = per }, Chrome.rounded(&t), &b);
            if (states.floating()) {
                // Floating, the corners are cut out of both.
                try testing.expect(blurred.len > 1 and solid.len > 1);
                try testing.expect(blurred[0].x0 > 0 and solid[0].x0 > 0);
            } else {
                try testing.expectEqualDeep(@as([]const draw.DeviceRect, &whole_window), blurred);
                try testing.expectEqualDeep(@as([]const draw.DeviceRect, &whole_window), solid);
            }
        };
    }
}

test "the default look: the curve is 2.53 px deep at 45°, and the grips cover it" {
    const depth = look.radius * (1 - std.math.pow(f32, 2, -1 / look.exponent));
    try testing.expectApproxEqAbs(@as(f32, 2.528), depth, 1e-3);
    try testing.expectApproxEqAbs(std.math.pow(f32, 2, 1.25), look.exponent, 1e-5);
    // Where the curve crosses the diagonal, measured with the window's own shape.
    const window = look.shapeAt(.{ 100, 100 }, .one);
    try testing.expectApproxEqAbs(@as(f32, 0), window.distance(depth, depth), 1e-4);
    // A press on the first pixels drawn at 45° still resizes.
    try testing.expect(look.side > depth and look.corner >= look.radius);
}

test "the corner table cuts the same pixels as working out each one, whole or in pieces" {
    for ([_]Chrome{ .{}, .{ .radius = 26, .exponent = 5 }, .{ .radius = 0 } }) |style| for ([_]u32{ 120, 140, 150, 180, 240, 720 }) |per| {
        const size = [2]u32{ 141, 97 };
        const scale: draw.Scale = .{ .per120 = per };
        const buffer = scale.bufferSize(size[0], size[1]);
        const n = buffer[0] * buffer[1];
        const all = try testing.allocator.alloc(u32, 3 * n);
        defer testing.allocator.free(all);
        for (all, 0..) |*p, i| p.* = 0xff000000 | @as(u32, @truncate((i % n) *% 2654435761)) >> 8;
        const whole_window = draw.DeviceRect.whole(buffer[0], buffer[1]);
        // By the table: whole, then in strips of 7 rows, which reuse it.
        var c = style;
        c.cutCorners(all[0..n], buffer[0], buffer[1], scale, size, &.{whole_window});
        var y: i32 = 0;
        while (y < whole_window.y1) : (y += 7) {
            const strip: draw.DeviceRect = .{ .x0 = 0, .y0 = y, .x1 = whole_window.x1, .y1 = @min(y + 7, whole_window.y1) };
            c.cutCorners(all[n..][0..n], buffer[0], buffer[1], scale, size, &.{strip});
        }
        // By hand: cut, then the outline.
        const plain = all[2 * n ..][0..n];
        const shape = style.shapeAt(size, scale);
        cut(plain, buffer[0], &shape, whole_window, null);
        var canvas: draw.Canvas = .init(plain, buffer[0], buffer[1], .argb8888, scale);
        canvas.box(.{ .w = size[0], .h = size[1] }, .{ .radius = style.radius, .exponent = style.exponent, .border = .{ .width = 1, .color = style.outline.? } });
        try testing.expectEqualSlices(u32, plain, all[0..n]);
        try testing.expectEqualSlices(u32, plain, all[n..][0..n]);
    };
}

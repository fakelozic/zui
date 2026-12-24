//! Colour glyphs: the `COLR` table (versions 0 and 1) and the colours in `CPAL`, drawn into
//! premultiplied pixels.
//!
//! A version 1 glyph is a graph of paints: outlines filled with a colour or a gradient, layers,
//! transforms, and two pictures put together with a blend mode. This walks the graph and paints as
//! it goes, in 32-bit floats and with the exact coverage `draw.Raster` gives letters. Everything in
//! the OpenType 1.9.1 text is drawn, but for the deltas of a variable colour font, which is drawn at
//! its defaults. Colours are mixed as Skia mixes them: in sRGB, gradients before their alpha is
//! multiplied in.
//!
//! Fonts are outside input. Every read is checked, a graph may only nest so deep, and each picture has
//! a budget of work (`Painter.work`): a font whose graph runs in circles or never seems to end gives
//! what was painted until then. A broken part of a picture loses only itself.
//!
//! Written from the OpenType text; Skia's reading of it (SkFontHost_FreeType_common.cpp) was looked at
//! for what the text leaves open. No code is copied.

const std = @import("std");
const draw = @import("draw");
const read = @import("bytes.zig");
const font_mod = @import("font.zig");

const Font = font_mod.Font;
const Error = read.Error;
const byteAt = read.byteAt;
const u16At = read.u16At;
const i16At = read.i16At;
const u32At = read.u32At;
const f2dot14 = read.f2dot14;

/// A colour: red, green, blue, alpha, each from 0 to 1.
const Rgba = @Vector(4, f32);

/// How deep paints may nest. Noto's go 9 deep.
const most_depth = 48;
/// How many pairs of layers may be open at once.
const most_layers = 8;
/// The most stops of a gradient that are read.
const most_stops = 64;
/// A picture is painted this many pixels at a time, so that a big one needs no more memory.
const band_area = 64 * 1024;

/// A box in font units, y up.
pub const Box = struct { x0: f32, y0: f32, x1: f32, y1: f32 };

/// `base` and an offset from the font, which on a 32-bit processor might not fit.
fn after(base: usize, offset: usize) Error!usize {
    return std.math.add(usize, base, offset) catch error.BadFont;
}

/// Where the 24-bit offset at `at` leads, counted from `base`.
fn follow(data: []const u8, base: usize, at: usize) Error!usize {
    const high: usize = try byteAt(data, at);
    const offset = high << 16 | try u16At(data, at + 1);
    if (offset == 0) return error.BadFont;
    return after(base, offset);
}

/// Where a font's colour glyphs are. Holds a slice of the caller's bytes.
pub const Colr = struct {
    data: []const u8,
    /// Version 0: glyphs made of flat layers. Each list is 0 long when the font has none.
    flat: usize = 0,
    flat_count: u16 = 0,
    flat_layers: usize = 0,
    flat_layer_count: u16 = 0,
    /// Version 1: the glyphs' paints, the layers paints share, and the boxes glyphs are cut to.
    bases: usize = 0,
    base_count: u32 = 0,
    layers: usize = 0,
    layer_count: u32 = 0,
    clips: usize = 0,
    clip_count: u32 = 0,
    /// The first palette's colours.
    colors: usize = 0,
    color_count: u16 = 0,

    /// Finds the tables. `error.BadFont` when the font has no colour glyphs this can draw.
    pub fn init(data: []const u8) Error!Colr {
        const at = try read.table(data, "COLR");
        var c: Colr = .{ .data = data };
        const version = try u16At(data, at);
        c.flat_count = try u16At(data, at + 2);
        c.flat = try after(at, try u32At(data, at + 4));
        c.flat_layers = try after(at, try u32At(data, at + 8));
        c.flat_layer_count = try u16At(data, at + 12);
        if (version >= 1) {
            const bases = try u32At(data, at + 14);
            if (bases != 0) {
                c.bases = try after(at, bases);
                c.base_count = try fits(data, c.bases, 4, 6, try u32At(data, c.bases));
            }
            const layers = try u32At(data, at + 18);
            if (layers != 0) {
                c.layers = try after(at, layers);
                c.layer_count = try fits(data, c.layers, 4, 4, try u32At(data, c.layers));
            }
            const clips = try u32At(data, at + 22);
            if (clips != 0) {
                c.clips = try after(at, clips);
                if (try byteAt(data, c.clips) == 1) c.clip_count = try fits(data, c.clips, 5, 7, try u32At(data, c.clips + 1));
            }
        }
        if (c.base_count == 0 and c.flat_count == 0) return error.BadFont;
        const cpal = try read.table(data, "CPAL");
        const entries = try u16At(data, cpal + 2);
        if (try u16At(data, cpal + 4) == 0) return error.BadFont;
        const first = @as(usize, try u16At(data, cpal + 12)) * 4;
        c.colors = try after(try after(cpal, try u32At(data, cpal + 8)), first);
        c.color_count = @intCast(@min(entries, (data.len -| c.colors) / 4));
        return c;
    }

    /// `count`, or an error when that many records of `size` bytes would reach past the font.
    fn fits(data: []const u8, at: usize, head: usize, size: usize, count: u32) Error!u32 {
        if (count > (data.len -| (at + head)) / size) return error.BadFont;
        return count;
    }

    const Root = union(enum) {
        /// The first paint of a version 1 glyph.
        paint: usize,
        /// The first of a version 0 glyph's layers, and how many it has.
        flat: [2]u16,
    };

    fn find(c: *const Colr, glyph: u16) Error!Root {
        // Both lists are in the order of their glyphs.
        var lo: usize = 0;
        var hi: usize = c.base_count;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            const at = c.bases + 4 + mid * 6;
            const id = try u16At(c.data, at);
            if (id == glyph) return .{ .paint = try after(c.bases, try u32At(c.data, at + 2)) };
            if (id < glyph) lo = mid + 1 else hi = mid;
        }
        lo = 0;
        hi = c.flat_count;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            const at = c.flat + mid * 6;
            const id = try u16At(c.data, at);
            if (id == glyph) return .{ .flat = .{ try u16At(c.data, at + 2), try u16At(c.data, at + 4) } };
            if (id < glyph) lo = mid + 1 else hi = mid;
        }
        return error.BadFont;
    }

    /// Whether the font has a colour picture for `glyph`.
    pub fn has(c: *const Colr, glyph: u16) bool {
        _ = c.find(glyph) catch return false;
        return true;
    }

    /// The box the font says the picture stays in, or null when it doesn't say.
    pub fn clipBox(c: *const Colr, glyph: u16) ?Box {
        return c.clipOf(glyph) catch null;
    }

    fn clipOf(c: *const Colr, glyph: u16) Error!?Box {
        var lo: usize = 0;
        var hi: usize = c.clip_count;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            const at = c.clips + 5 + mid * 7;
            if (glyph < try u16At(c.data, at)) {
                hi = mid;
            } else if (glyph > try u16At(c.data, at + 2)) {
                lo = mid + 1;
            } else {
                const box = try follow(c.data, c.clips, at + 4);
                var b: [4]f32 = undefined;
                for (&b, 0..) |*v, i| v.* = @floatFromInt(try i16At(c.data, box + 1 + i * 2));
                if (!(b[0] < b[2] and b[1] < b[3])) return null;
                return .{ .x0 = b[0], .y0 = b[1], .x1 = b[2], .y1 = b[3] };
            }
        }
        return null;
    }

    /// A colour of the palette at `alpha`, not premultiplied. 0xffff is the text's own colour.
    fn color(c: *const Colr, index: u16, alpha: f32, p: *Painter) Error!Rgba {
        var out: Rgba = undefined;
        if (index == 0xffff) {
            p.inked = true;
            out = p.ink;
        } else {
            if (index >= c.color_count) return error.BadFont;
            const at = c.colors + @as(usize, index) * 4;
            const bgra: @Vector(4, u8) = c.data[at..][0..4].*;
            out = @as(Rgba, @floatFromInt(@shuffle(u8, bgra, undefined, [4]i32{ 2, 1, 0, 3 }))) / @as(Rgba, @splat(255));
        }
        out[3] *= std.math.clamp(alpha, 0, 1);
        return out;
    }

    /// What `paint` needs to know, and what it found.
    pub const Job = struct {
        /// Device pixels for each font unit.
        scale: f32,
        /// Where the picture's top left pixel is, in device pixels right of and below the glyph's
        /// origin.
        left: i32,
        top: i32,
        /// How big it is.
        w: u32,
        h: u32,
        /// The text's colour, for the parts a font leaves to it: straight alpha, 0 to 1.
        ink: [4]f32 = .{ 0, 0, 0, 1 },
        /// Set when the glyph has such parts.
        inked: bool = false,
        /// How much was done, in about nanoseconds: for tests and tuning.
        work: u64 = 0,
    };

    /// Paints `glyph` of `font` into `out` (`w` × `h` premultiplied ARGB pixels, all of them written).
    /// `gpa` lends memory until this returns. `error.BadFont` when there is no such picture.
    pub fn paint(c: *const Colr, gpa: std.mem.Allocator, font: *const Font, glyph: u16, job: *Job, out: []u32) (Error || error{OutOfMemory})!void {
        const root = try c.find(glyph);
        const w: usize = job.w;
        std.debug.assert(out.len == w * job.h);
        if (out.len == 0) return;
        const rows = std.math.clamp(band_area / w, 16, @max(job.h, 16));
        const acc = try gpa.alloc(f32, (w + 2) * @min(rows, job.h));
        defer gpa.free(acc);
        const px = try gpa.alloc(Rgba, w * @min(rows, job.h));
        defer gpa.free(px);
        const area: i64 = @intCast(w * job.h);
        var p: Painter = .{
            .gpa = gpa,
            .colr = c,
            .font = font,
            .acc = acc,
            .ink = job.ink,
            .work = 0,
        };
        // The heaviest of Noto's takes 2 million at 64 pixels an em, and 76 for each pixel at 600.
        const budget = 16_000_000 + area * 300;
        var y: usize = 0;
        while (y < job.h) : (y += rows) {
            const h = @min(rows, job.h - y);
            const band = px[0 .. w * h];
            @memset(band, @splat(0));
            const whole: Rect = .{ .x0 = 0, .y0 = 0, .x1 = @intCast(w), .y1 = @intCast(h) };
            const onto: Layer = .{ .box = whole, .px = band };
            const m: Affine = .{
                .xx = job.scale,
                .yy = -job.scale,
                .dx = @floatFromInt(-job.left),
                .dy = @as(f32, @floatFromInt(-job.top)) - @as(f32, @floatFromInt(y)),
            };
            // Each band has its share, so a glyph out of work isn't cut at some row.
            p.work += @intCast(@divFloor(budget, @as(i64, @intCast(std.math.divCeil(usize, job.h, rows) catch unreachable))));
            const had = p.work;
            p.layers = 0;
            const done = switch (root) {
                .paint => |at| p.paint(at, m, p.cut(glyph, m, .{ .box = whole }), onto, 0),
                .flat => |range| p.flat(range, m, .{ .box = whole }, onto),
            };
            done catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                // What is there stays.
                error.Spent, error.BadFont => {},
            };
            job.work += @intCast(had - p.work);
            p.work = 0;
            for (out[y * w ..][0 .. w * h], band) |*to, v| to.* = pixelOf(v);
        }
        job.inked = p.inked;
    }
};

/// A premultiplied colour as a pixel.
fn pixelOf(v: Rgba) u32 {
    const zero: Rgba = @splat(0);
    const a: Rgba = @splat(v[3]);
    // Never brighter than its alpha allows. Written so that a NaN gives 0.
    const most = @min(a, @as(Rgba, @splat(1)));
    const kept = @select(f32, v > zero, @min(v, most), zero);
    const bytes: @Vector(4, u8) = @intFromFloat(@round(@select(f32, kept == kept, kept, zero) * @as(Rgba, @splat(255))));
    return @as(u32, bytes[3]) << 24 | @as(u32, bytes[0]) << 16 | @as(u32, bytes[1]) << 8 | bytes[2];
}

/// Pixels from (`x0`, `y0`) up to and not including (`x1`, `y1`).
const Rect = struct {
    x0: i32,
    y0: i32,
    x1: i32,
    y1: i32,

    fn meet(a: Rect, b: Rect) Rect {
        const x0 = @max(a.x0, b.x0);
        const y0 = @max(a.y0, b.y0);
        return .{ .x0 = x0, .y0 = y0, .x1 = @max(x0, @min(a.x1, b.x1)), .y1 = @max(y0, @min(a.y1, b.y1)) };
    }
    fn width(r: Rect) usize {
        return @intCast(r.x1 - r.x0);
    }
    fn height(r: Rect) usize {
        return @intCast(r.y1 - r.y0);
    }
    fn area(r: Rect) usize {
        return r.width() * r.height();
    }
    /// Where row `y` starts in something that has this box.
    fn row(r: Rect, y: i32) usize {
        return @as(usize, @intCast(y - r.y0)) * r.width();
    }
};

/// Maps font units, y up, to pixels, y down: (`xx`·x + `xy`·y + `dx`, `yx`·x + `yy`·y + `dy`).
const Affine = struct {
    xx: f32 = 1,
    yx: f32 = 0,
    xy: f32 = 0,
    yy: f32 = 1,
    dx: f32 = 0,
    dy: f32 = 0,

    fn apply(m: Affine, x: f32, y: f32) [2]f32 {
        return .{ m.xx * x + m.xy * y + m.dx, m.yx * x + m.yy * y + m.dy };
    }

    /// `m` after `inner`.
    fn of(m: Affine, inner: Affine) Affine {
        const d = m.apply(inner.dx, inner.dy);
        return .{
            .xx = m.xx * inner.xx + m.xy * inner.yx,
            .yx = m.yx * inner.xx + m.yy * inner.yx,
            .xy = m.xx * inner.xy + m.xy * inner.yy,
            .yy = m.yx * inner.xy + m.yy * inner.yy,
            .dx = d[0],
            .dy = d[1],
        };
    }

    /// `m` after `inner` done about the point (`x`, `y`).
    fn about(m: Affine, inner: Affine, x: f32, y: f32) Affine {
        return m.of(.{ .dx = x, .dy = y }).of(inner).of(.{ .dx = -x, .dy = -y });
    }

    /// Null when everything lands on one line.
    fn inverse(m: Affine) ?Affine {
        const det = m.xx * m.yy - m.xy * m.yx;
        const one = 1 / det;
        if (!std.math.isFinite(one)) return null;
        const xx = m.yy * one;
        const xy = -m.xy * one;
        const yx = -m.yx * one;
        const yy = m.xx * one;
        const out: Affine = .{ .xx = xx, .yx = yx, .xy = xy, .yy = yy, .dx = -(xx * m.dx + xy * m.dy), .dy = -(yx * m.dx + yy * m.dy) };
        return if (std.math.isFinite(out.dx) and std.math.isFinite(out.dy)) out else null;
    }

    /// The pixels a box can touch, inside `within`.
    fn bounds(m: Affine, b: Box, within: Rect) Rect {
        var lo: [2]f32 = @splat(std.math.inf(f32));
        var hi: [2]f32 = @splat(-std.math.inf(f32));
        for ([4][2]f32{ .{ b.x0, b.y0 }, .{ b.x1, b.y0 }, .{ b.x0, b.y1 }, .{ b.x1, b.y1 } }) |corner| {
            const q = m.apply(corner[0], corner[1]);
            for (0..2) |i| {
                // A NaN counts as everywhere.
                lo[i] = if (q[i] >= lo[i]) lo[i] else if (q[i] == q[i]) q[i] else -std.math.inf(f32);
                hi[i] = if (q[i] <= hi[i]) hi[i] else if (q[i] == q[i]) q[i] else std.math.inf(f32);
            }
        }
        const Edge = struct {
            fn of(v: f32) i32 {
                return @intFromFloat(std.math.clamp(v, -1 << 24, 1 << 24));
            }
        };
        return within.meet(.{ .x0 = Edge.of(@floor(lo[0])), .y0 = Edge.of(@floor(lo[1])), .x1 = Edge.of(@ceil(hi[0])), .y1 = Edge.of(@ceil(hi[1])) });
    }
};

/// Premultiplied pixels being painted on: `box` of the picture.
const Layer = struct { box: Rect, px: []Rgba };

/// What may be painted: `box`, and within it as much as `mask` says (all of it without one).
const Clip = struct { box: Rect, mask: ?Mask = null };

/// How much of each pixel of `box` is inside a shape, from 0 to 1.
const Mask = struct { box: Rect, cover: []const f32 };

/// Takes an outline in font units to lines on a raster whose top left pixel is (`x`, `y`).
const Edges = struct {
    raster: *draw.Raster,
    m: Affine,
    work: *i64,
    pen: [2]f32 = .{ 0, 0 },
    start: [2]f32 = .{ 0, 0 },

    pub fn moveTo(e: *Edges, x: f32, y: f32) void {
        e.pen = e.m.apply(x, y);
        e.start = e.pen;
    }

    pub fn lineTo(e: *Edges, x: f32, y: f32) void {
        const to = e.m.apply(x, y);
        e.line(e.pen, to);
        e.pen = to;
    }

    pub fn quadTo(e: *Edges, cx: f32, cy: f32, x: f32, y: f32) void {
        const from = e.pen;
        const by = e.m.apply(cx, cy);
        const to = e.m.apply(x, y);
        e.pen = to;
        const w: f32 = @floatFromInt(e.raster.width);
        const h: f32 = @floatFromInt(e.raster.height);
        // Above, below and to the right nothing is covered, and to the left only how far down it
        // goes counts: a line does.
        if ((from[1] <= 0 and by[1] <= 0 and to[1] <= 0) or (from[1] >= h and by[1] >= h and to[1] >= h) or (from[0] >= w and by[0] >= w and to[0] >= w)) return;
        const dev = [2]f32{ from[0] - 2 * by[0] + to[0], from[1] - 2 * by[1] + to[1] };
        const square = dev[0] * dev[0] + dev[1] * dev[1];
        // As fine as letters (`draw.Raster.fineness`): at 20, big ones were up to 21 levels in 255 off.
        const fine = 256;
        if (!(square * fine >= 1) or (from[0] <= 0 and by[0] <= 0 and to[0] <= 0)) return e.line(from, to);
        const n: usize = @intFromFloat(std.math.clamp(@ceil(@sqrt(@sqrt(square * fine))), 1, 512));
        const step = 1 / @as(f32, @floatFromInt(n));
        var last = from;
        for (1..n) |i| {
            const t = @as(f32, @floatFromInt(i)) * step;
            const u = 1 - t;
            const next: [2]f32 = .{ u * u * from[0] + 2 * u * t * by[0] + t * t * to[0], u * u * from[1] + 2 * u * t * by[1] + t * t * to[1] };
            e.line(last, next);
            last = next;
        }
        e.line(last, to);
    }

    pub fn close(e: *Edges) void {
        if (e.pen[0] != e.start[0] or e.pen[1] != e.start[1]) e.line(e.pen, e.start);
        e.pen = e.start;
    }

    fn line(e: *Edges, a: [2]f32, b: [2]f32) void {
        if (e.work.* < 0) return;
        const h: f32 = @floatFromInt(e.raster.height);
        // A line costs about as much as the rows it crosses.
        const rows = @min(@max(a[1], b[1]), h) - @max(@min(a[1], b[1]), 0);
        e.work.* -= 8 + 6 * @as(i64, @intFromFloat(std.math.clamp(rows, 0, 4096)));
        e.raster.line(a, b);
    }
};

/// A gradient's colours along its line.
const ColorLine = struct {
    at: [most_stops]f32 = undefined,
    color: [most_stops]Rgba = undefined,
    count: usize = 0,
    extend: enum { pad, repeat, reflect } = .pad,

    /// Reads it, with `more` bytes after each stop (a variable one's). False when nothing is drawn.
    fn load(l: *ColorLine, p: *Painter, at: usize, more: usize) (Error || error{Spent})!bool {
        const d = p.colr.data;
        l.extend = switch (try byteAt(d, at)) {
            1 => .repeat,
            2 => .reflect,
            else => .pad,
        };
        l.count = @min(try u16At(d, at + 1), most_stops);
        if (l.count == 0) return false;
        // Reading them, and the most that putting them in order can take.
        try p.spend(l.count * (10 + l.count));
        for (0..l.count) |i| {
            const s = at + 3 + i * (6 + more);
            const where = try f2dot14(d, s);
            const color = try p.colr.color(try u16At(d, s + 2), try f2dot14(d, s + 4), p);
            // They are used in order, two in one place as the font has them.
            var k = i;
            while (k > 0 and l.at[k - 1] > where) : (k -= 1) {
                l.at[k] = l.at[k - 1];
                l.color[k] = l.color[k - 1];
            }
            l.at[k] = where;
            l.color[k] = color;
        }
        // A pattern with no length can't be repeated.
        return l.extend == .pad or l.at[l.count - 1] > l.at[0];
    }

    /// The colour at `t`, premultiplied.
    fn colorAt(l: *const ColorLine, t_in: f32) Rgba {
        const first = l.at[0];
        const last = l.at[l.count - 1];
        var t = t_in;
        if (l.extend != .pad) {
            const length = last - first;
            const turns = (t - first) / length;
            const turn = @floor(turns);
            const part = turns - turn;
            // Every other one is the other way round.
            const back = l.extend == .reflect and @mod(turn, 2) == 1;
            t = first + (if (back) 1 - part else part) * length;
        }
        // Written so that a NaN is the first.
        if (!(t >= first)) return premultiplied(l.color[0]);
        if (t >= last) return premultiplied(l.color[l.count - 1]);
        var i: usize = 1;
        while (i < l.count - 1 and t >= l.at[i]) i += 1;
        const share: Rgba = @splat((t - l.at[i - 1]) / (l.at[i] - l.at[i - 1]));
        return premultiplied(l.color[i - 1] + (l.color[i] - l.color[i - 1]) * share);
    }
};

fn premultiplied(c: Rgba) Rgba {
    return c * Rgba{ c[3], c[3], c[3], 1 };
}

/// One colour everywhere.
const Solid = struct {
    color: Rgba,

    fn at(s: *const Solid, _: f32, _: f32) Rgba {
        return s.color;
    }
};

const Linear = struct {
    line: *const ColorLine,
    /// How far along the line a pixel is: x, y and 1 times these.
    k: [3]f32,

    fn at(g: *const Linear, x: f32, y: f32) Rgba {
        return g.line.colorAt(g.k[0] * x + g.k[1] * y + g.k[2]);
    }
};

/// Between two circles: each pixel has the colour of the last circle that passes through it.
const Radial = struct {
    line: *const ColorLine,
    /// From pixels to units with the first circle's centre at 0, 0.
    m: Affine,
    r0: f32,
    dr: f32,
    d: [2]f32,
    /// d·d - dr·dr
    a: f32,

    fn at(g: *const Radial, px: f32, py: f32) Rgba {
        const none: Rgba = @splat(0);
        const x, const y = g.m.apply(px, py);
        const b = x * g.d[0] + y * g.d[1] + g.r0 * g.dr;
        const c = x * x + y * y - g.r0 * g.r0;
        var t: f32 = undefined;
        if (g.a == 0) {
            t = c / (2 * b);
        } else {
            const disc = b * b - g.a * c;
            if (!(disc >= 0)) return none;
            const root = @sqrt(disc);
            const one = (b + root) / g.a;
            const two = (b - root) / g.a;
            t = @max(one, two);
            if (!(g.r0 + t * g.dr >= 0)) t = @min(one, two);
        }
        if (!(g.r0 + t * g.dr >= 0)) return none;
        return g.line.colorAt(t);
    }
};

/// Around a point, against the clock from the right.
const Sweep = struct {
    line: *const ColorLine,
    /// From pixels to units with the centre at 0, 0.
    m: Affine,
    /// In turns.
    start: f32,
    length: f32,

    fn at(g: *const Sweep, px: f32, py: f32) Rgba {
        const x, const y = g.m.apply(px, py);
        var turn = std.math.atan2(y, x) / (2 * std.math.pi);
        if (turn < 0) turn += 1;
        const from = turn - g.start;
        // With no length there are only the two ends.
        return g.line.colorAt(if (g.length != 0) from / g.length else if (from < 0) -std.math.inf(f32) else std.math.inf(f32));
    }
};

/// One picture being painted.
const Painter = struct {
    gpa: std.mem.Allocator,
    colr: *const Colr,
    font: *const Font,
    /// For the rasteriser: as big as a band.
    acc: []f32,
    /// The text's colour.
    ink: Rgba,
    /// Whether it was asked for.
    inked: bool = false,
    /// What may still be done, in about nanoseconds.
    work: i64,
    layers: u8 = 0,

    const Fault = Error || error{ OutOfMemory, Spent };

    fn spend(p: *Painter, cost: usize) error{Spent}!void {
        p.work -= @intCast(cost);
        if (p.work < 0) return error.Spent;
    }

    /// `clip` cut to the box the font gives `glyph`.
    fn cut(p: *Painter, glyph: u16, m: Affine, clip: Clip) Clip {
        const box = p.colr.clipBox(glyph) orelse return clip;
        return .{ .box = m.bounds(box, clip.box), .mask = clip.mask };
    }

    /// A version 0 glyph: outlines, each in one colour, one on the other.
    fn flat(p: *Painter, range: [2]u16, m: Affine, clip: Clip, onto: Layer) Fault!void {
        const c = p.colr;
        for (range[0]..@as(usize, range[0]) + range[1]) |i| {
            if (i >= c.flat_layer_count) return error.BadFont;
            const at = c.flat_layers + i * 4;
            const color = try c.color(try u16At(c.data, at + 2), 1, p);
            p.shape(try u16At(c.data, at), m, clip, onto, Solid{ .color = premultiplied(color) }) catch |err| switch (err) {
                error.BadFont => continue,
                else => |e| return e,
            };
        }
    }

    /// Paints the paint at `first` and all below it.
    fn paint(p: *Painter, first: usize, m_in: Affine, clip: Clip, onto: Layer, depth: u8) Fault!void {
        // Before anything can be refused: a graph that runs in circles is mostly paints that are too deep,
        // and for free they took ten times the budget (178 ms at 28 px).
        try p.spend(60);
        if (depth > most_depth) return error.BadFont;
        const d = p.colr.data;
        const at, const m = try p.unwrap(first, m_in);
        switch (try byteAt(d, at)) {
            1 => { // PaintColrLayers
                const count = try byteAt(d, at + 1);
                const start = try u32At(d, at + 2);
                for (0..count) |i| {
                    const index = @as(u64, start) + i;
                    if (index >= p.colr.layer_count) return error.BadFont;
                    const layer = after(p.colr.layers, try u32At(d, p.colr.layers + 4 + @as(usize, @intCast(index)) * 4)) catch continue;
                    p.paint(layer, m, clip, onto, depth + 1) catch |err| switch (err) {
                        error.BadFont => continue,
                        else => |e| return e,
                    };
                }
            },
            2...9 => try p.fill(at, m, clip, onto, null),
            10 => { // PaintGlyph
                const glyph = try u16At(d, at + 4);
                const child, const inner = try p.unwrap(try follow(d, at, at + 1), m);
                switch (try byteAt(d, child)) {
                    2...9 => return p.fill(child, inner, clip, onto, .{ .glyph = glyph, .m = m }),
                    else => {},
                }
                // Anything else is painted through the outline.
                const box = try p.outlineBox(glyph, m, clip.box);
                if (box.area() == 0) return;
                const cover = try p.gpa.alloc(f32, box.area());
                defer p.gpa.free(cover);
                @memset(cover, 0);
                var r = try p.raster(glyph, m, box);
                r.finish(cover);
                if (clip.mask) |outer| for (@intCast(box.y0)..@intCast(box.y1)) |y| {
                    const row = cover[box.row(@intCast(y))..][0..box.width()];
                    for (row, outer.cover[outer.box.row(@intCast(y)) + @as(usize, @intCast(box.x0 - outer.box.x0)) ..][0..row.len]) |*v, k| v.* *= k;
                };
                try p.paint(child, inner, .{ .box = box, .mask = .{ .box = box, .cover = cover } }, onto, depth + 1);
            },
            11 => { // PaintColrGlyph
                const glyph = try u16At(d, at + 1);
                switch (try p.colr.find(glyph)) {
                    .paint => |root| try p.paint(root, m, p.cut(glyph, m, clip), onto, depth + 1),
                    .flat => return error.BadFont,
                }
            },
            32 => { // PaintComposite
                const mode = std.enums.fromInt(Mode, try byteAt(d, at + 4)) orelse return error.BadFont;
                if (clip.box.area() == 0) return;
                if (p.layers == most_layers) return error.BadFont;
                p.layers += 1;
                defer p.layers -= 1;
                const n = clip.box.area();
                try p.spend(12 * n);
                const both = try p.gpa.alloc(Rgba, 2 * n);
                defer p.gpa.free(both);
                @memset(both, @splat(0));
                const under: Layer = .{ .box = clip.box, .px = both[0..n] };
                const over: Layer = .{ .box = clip.box, .px = both[n..] };
                // The shape around both is cut out once, at the end.
                const open: Clip = .{ .box = clip.box };
                inline for (.{ .{ under, 5 }, .{ over, 1 } }) |side| {
                    if (follow(d, at, at + side[1])) |child| {
                        p.paint(child, m, open, side[0], depth + 1) catch |err| switch (err) {
                            error.BadFont => {},
                            else => |e| return e,
                        };
                    } else |_| {}
                }
                blend(mode, under.px, over.px);
                p.put(under, clip, onto);
            },
            else => return error.BadFont,
        }
    }

    /// The first paint from `first` on that isn't a transform, and `m` with the transforms before it.
    fn unwrap(p: *Painter, first: usize, m_in: Affine) Fault!struct { usize, Affine } {
        const d = p.colr.data;
        var at = first;
        var m = m_in;
        for (0..most_depth) |_| {
            const format = try byteAt(d, at);
            if (format < 12 or format > 31) return .{ at, m };
            try p.spend(20);
            // Everything after the child, four bytes in.
            const a = at + 4;
            const turn = struct {
                /// An angle: 1 is half a turn, against the clock.
                fn turn(data: []const u8, where: usize) Error!f32 {
                    return try f2dot14(data, where) * std.math.pi;
                }
                fn unit(data: []const u8, where: usize) Error!f32 {
                    return @floatFromInt(try i16At(data, where));
                }
            };
            // An odd format is the even one before it, with deltas this doesn't read.
            switch (format & 0xfe) {
                12 => {
                    const t = try follow(d, at, a);
                    var v: [6]f32 = undefined;
                    for (&v, 0..) |*to, i| to.* = @floatCast(try read.fixedAt(d, t + i * 4));
                    m = m.of(.{ .xx = v[0], .yx = v[1], .xy = v[2], .yy = v[3], .dx = v[4], .dy = v[5] });
                },
                14 => m = m.of(.{ .dx = try turn.unit(d, a), .dy = try turn.unit(d, a + 2) }),
                16 => m = m.of(.{ .xx = try f2dot14(d, a), .yy = try f2dot14(d, a + 2) }),
                18 => m = m.about(.{ .xx = try f2dot14(d, a), .yy = try f2dot14(d, a + 2) }, try turn.unit(d, a + 4), try turn.unit(d, a + 6)),
                20 => m = m.of(.{ .xx = try f2dot14(d, a), .yy = try f2dot14(d, a) }),
                22 => m = m.about(.{ .xx = try f2dot14(d, a), .yy = try f2dot14(d, a) }, try turn.unit(d, a + 2), try turn.unit(d, a + 4)),
                24, 26 => {
                    const angle = try turn.turn(d, a);
                    const r: Affine = .{ .xx = @cos(angle), .yx = @sin(angle), .xy = -@sin(angle), .yy = @cos(angle) };
                    m = if (format < 26) m.of(r) else m.about(r, try turn.unit(d, a + 2), try turn.unit(d, a + 4));
                },
                28, 30 => {
                    // Against the clock leans what points up to the left.
                    const s: Affine = .{ .xy = -@tan(try turn.turn(d, a)), .yx = @tan(try turn.turn(d, a + 2)) };
                    m = if (format < 30) m.of(s) else m.about(s, try turn.unit(d, a + 4), try turn.unit(d, a + 6));
                },
                else => unreachable,
            }
            at = try follow(d, at, at + 1);
        }
        return error.BadFont;
    }

    const Outline = struct { glyph: u16, m: Affine };

    /// Fills `through`, or everything, with the colour or gradient at `at`.
    fn fill(p: *Painter, at: usize, m: Affine, clip: Clip, onto: Layer, through: ?Outline) Fault!void {
        const d = p.colr.data;
        const format = try byteAt(d, at);
        if (format < 4) {
            const color = try p.colr.color(try u16At(d, at + 1), try f2dot14(d, at + 3), p);
            if (color[3] == 0) return;
            return p.pour(through, clip, onto, Solid{ .color = premultiplied(color) });
        }
        var line: ColorLine = .{};
        // An odd format has 4 more bytes after each stop.
        if (!try line.load(p, try follow(d, at, at + 1), (format & 1) * 4)) return;
        // From pixels back to the gradient's own units, at each pixel's middle.
        const back = (m.inverse() orelse return).of(.{ .dx = 0.5, .dy = 0.5 });
        var v: [6]f32 = undefined;
        for (0..switch (format) {
            4...7 => @as(usize, 6),
            else => 2,
        }) |i| v[i] = @floatFromInt(try i16At(d, at + 4 + i * 2));
        switch (format) {
            4, 5 => {
                // Colours run along what is square to p0p2.
                const n = [2]f32{ -(v[5] - v[1]), v[4] - v[0] };
                const length = (v[2] - v[0]) * n[0] + (v[3] - v[1]) * n[1];
                if (length == 0) return;
                const kx = n[0] / length;
                const ky = n[1] / length;
                return p.pour(through, clip, onto, Linear{ .line = &line, .k = .{
                    kx * back.xx + ky * back.yx,
                    kx * back.xy + ky * back.yy,
                    kx * (back.dx - v[0]) + ky * (back.dy - v[1]),
                } });
            },
            6, 7 => {
                // The radii have no sign.
                const r0: f32 = @floatFromInt(try u16At(d, at + 8));
                const r1: f32 = @floatFromInt(try u16At(d, at + 14));
                v[3] = @floatFromInt(try i16At(d, at + 10));
                v[4] = @floatFromInt(try i16At(d, at + 12));
                const dx = v[3] - v[0];
                const dy = v[4] - v[1];
                if (dx == 0 and dy == 0 and r0 == r1) return;
                return p.pour(through, clip, onto, Radial{
                    .line = &line,
                    .m = (Affine{ .dx = -v[0], .dy = -v[1] }).of(back),
                    .r0 = r0,
                    .dr = r1 - r0,
                    .d = .{ dx, dy },
                    .a = dx * dx + dy * dy - (r1 - r0) * (r1 - r0),
                });
            },
            8, 9 => {
                // The angles are counted from half a turn, so that a whole one fits.
                const start = (try f2dot14(d, at + 8) + 1) / 2;
                const end = (try f2dot14(d, at + 10) + 1) / 2;
                if (start == end and line.extend != .pad) return;
                return p.pour(through, clip, onto, Sweep{
                    .line = &line,
                    .m = (Affine{ .dx = -v[0], .dy = -v[1] }).of(back),
                    .start = start,
                    .length = end - start,
                });
            },
            else => unreachable,
        }
    }

    fn pour(p: *Painter, through: ?Outline, clip: Clip, onto: Layer, source: anytype) Fault!void {
        if (through) |o| return p.shape(o.glyph, o.m, clip, onto, source);
        // Cut to nothing it may lie outside the layer (`Rect.meet`): there is no row to begin.
        if (clip.box.area() == 0) return;
        try p.spend(8 * clip.box.area());
        for (@intCast(clip.box.y0)..@intCast(clip.box.y1)) |y| spread(@intCast(y), clip.box, null, clip.mask, onto, &source);
    }

    /// The pixels `glyph` can touch.
    fn outlineBox(p: *Painter, glyph: u16, m: Affine, within: Rect) Error!Rect {
        const b = try p.font.box(glyph) orelse return .{ .x0 = 0, .y0 = 0, .x1 = 0, .y1 = 0 };
        return m.bounds(.{ .x0 = b[0], .y0 = b[1], .x1 = b[2], .y1 = b[3] }, within);
    }

    /// The outline of `glyph`, drawn into `acc` for the pixels of `box`.
    fn raster(p: *Painter, glyph: u16, m: Affine, box: Rect) Fault!draw.Raster {
        try p.spend(300 + 6 * box.area());
        var r: draw.Raster = .init(p.acc, box.width(), box.height());
        var edges: Edges = .{ .raster = &r, .m = m, .work = &p.work };
        edges.m.dx -= @floatFromInt(box.x0);
        edges.m.dy -= @floatFromInt(box.y0);
        try p.font.outline(glyph, &edges, .identity);
        if (p.work < 0) return error.Spent;
        return r;
    }

    /// Fills an outline.
    fn shape(p: *Painter, glyph: u16, m: Affine, clip: Clip, onto: Layer, source: anytype) Fault!void {
        const box = try p.outlineBox(glyph, m, clip.box);
        if (box.area() == 0) return;
        const r = try p.raster(glyph, m, box);
        const w = r.width + 2;
        for (@min(r.top, r.bottom)..r.bottom) |y|
            spread(box.y0 + @as(i32, @intCast(y)), box, r.acc[y * w ..][0..w], clip.mask, onto, &source);
    }

    /// Lays `source` over row `y` of `onto` from `box.x0` to `box.x1`: as much as the row of a raster
    /// (`acc`) and `mask` let through.
    inline fn spread(y: i32, box: Rect, acc: ?[]const f32, mask: ?Mask, onto: Layer, source: anytype) void {
        const n = box.width();
        const to = onto.px[onto.box.row(y) + @as(usize, @intCast(box.x0 - onto.box.x0)) ..][0..n];
        const cover: ?[]const f32 = if (mask) |k| k.cover[k.box.row(y) + @as(usize, @intCast(box.x0 - k.box.x0)) ..][0..n] else null;
        const fy: f32 = @floatFromInt(y);
        var sum: f32 = 0;
        for (to, 0..) |*px, i| {
            var k: f32 = 1;
            if (acc) |row| {
                sum += row[i];
                k = @min(@abs(sum), 1);
            }
            if (cover) |c| k *= c[i];
            if (k < 1.0 / 1024.0) continue;
            const src = source.at(@floatFromInt(box.x0 + @as(i32, @intCast(i))), fy) * @as(Rgba, @splat(k));
            px.* = src + px.* * @as(Rgba, @splat(1 - src[3]));
        }
    }

    /// Lays a whole layer over another, as much as `clip` lets through.
    fn put(_: *Painter, from: Layer, clip: Clip, onto: Layer) void {
        const Copy = struct {
            from: Layer,
            fn at(s: *const @This(), x: f32, y: f32) Rgba {
                const b = s.from.box;
                return s.from.px[b.row(@intFromFloat(y)) + @as(usize, @intFromFloat(x)) - @as(usize, @intCast(b.x0))];
            }
        };
        const source: Copy = .{ .from = from };
        for (@intCast(clip.box.y0)..@intCast(clip.box.y1)) |y| spread(@intCast(y), clip.box, null, clip.mask, onto, &source);
    }
};

/// How a source and what is behind it are put together, as `PaintComposite` numbers them.
const Mode = enum(u8) {
    clear,
    src,
    dest,
    src_over,
    dest_over,
    src_in,
    dest_in,
    src_out,
    dest_out,
    src_atop,
    dest_atop,
    xor,
    plus,
    screen,
    overlay,
    darken,
    lighten,
    color_dodge,
    color_burn,
    hard_light,
    soft_light,
    difference,
    exclusion,
    multiply,
    hue,
    saturation,
    color,
    luminosity,
};

/// Puts `over` on `under` and leaves the result there, both premultiplied: the Compositing and
/// Blending text of the W3C.
fn blend(mode: Mode, under: []Rgba, over: []const Rgba) void {
    switch (mode) {
        inline else => |m| for (under, over) |*d, s| {
            d.* = blended(m, s, d.*);
        },
    }
}

fn blended(comptime mode: Mode, s: Rgba, d: Rgba) Rgba {
    const one: Rgba = @splat(1);
    const zero: Rgba = @splat(0);
    const sa: Rgba = @splat(s[3]);
    const da: Rgba = @splat(d[3]);
    switch (mode) {
        .clear => return zero,
        .src => return s,
        .dest => return d,
        .src_over => return s + d * (one - sa),
        .dest_over => return d + s * (one - da),
        .src_in => return s * da,
        .dest_in => return d * sa,
        .src_out => return s * (one - da),
        .dest_out => return d * (one - sa),
        .src_atop => return s * da + d * (one - sa),
        .dest_atop => return d * sa + s * (one - da),
        .xor => return s * (one - da) + d * (one - sa),
        .plus => return @min(s + d, one),
        .screen => return s + d - s * d,
        else => {},
    }
    // The rest mix the two colours where both are, and leave each alone where only it is.
    if (s[3] <= 0 or d[3] <= 0) return s + d;
    const cs = s / sa;
    const cb = d / da;
    const half: Rgba = @splat(0.5);
    const two: Rgba = @splat(2);
    const mixed: Rgba = switch (mode) {
        .multiply => cs * cb,
        .overlay => hardLight(cb, cs),
        .hard_light => hardLight(cs, cb),
        .darken => @min(cs, cb),
        .lighten => @max(cs, cb),
        .color_dodge => @select(f32, cb <= zero, zero, @select(f32, cs >= one, one, @min(one, cb / (one - cs)))),
        .color_burn => @select(f32, cb >= one, one, @select(f32, cs <= zero, zero, one - @min(one, (one - cb) / cs))),
        .soft_light => blk: {
            const dark = cb - (one - two * cs) * cb * (one - cb);
            const quarter: Rgba = @splat(0.25);
            const curve = @select(f32, cb <= quarter, ((@as(Rgba, @splat(16)) * cb - @as(Rgba, @splat(12))) * cb + @as(Rgba, @splat(4))) * cb, @sqrt(cb));
            break :blk @select(f32, cs <= half, dark, cb + (two * cs - one) * (curve - cb));
        },
        .difference => @abs(cs - cb),
        .exclusion => cs + cb - two * cs * cb,
        .hue => withLight(withSpread(cs, spreadOf(cb)), light(cb)),
        .saturation => withLight(withSpread(cb, spreadOf(cs)), light(cb)),
        .color => withLight(cs, light(cb)),
        .luminosity => withLight(cb, light(cs)),
        else => unreachable,
    };
    var out = s * (one - da) + d * (one - sa) + sa * da * mixed;
    out[3] = s[3] + d[3] - s[3] * d[3];
    return out;
}

fn hardLight(top: Rgba, below: Rgba) Rgba {
    const one: Rgba = @splat(1);
    const two: Rgba = @splat(2);
    return @select(f32, top <= @as(Rgba, @splat(0.5)), two * top * below, one - two * (one - top) * (one - below));
}

/// How light a colour is.
fn light(c: Rgba) f32 {
    return 0.3 * c[0] + 0.59 * c[1] + 0.11 * c[2];
}

fn leastOf(c: Rgba) f32 {
    return @min(c[0], c[1], c[2]);
}

fn mostOf(c: Rgba) f32 {
    return @max(c[0], c[1], c[2]);
}

/// How far a colour is from grey.
fn spreadOf(c: Rgba) f32 {
    return mostOf(c) - leastOf(c);
}

/// `c` as far from grey as `spread`.
fn withSpread(c: Rgba, spread: f32) Rgba {
    const had = spreadOf(c);
    if (!(had > 0)) return @splat(0);
    return (c - @as(Rgba, @splat(leastOf(c)))) * @as(Rgba, @splat(spread / had));
}

/// `c` moved to be as light as `to`, and pulled towards grey where that leaves 0 to 1.
fn withLight(c: Rgba, to: f32) Rgba {
    var out = c + @as(Rgba, @splat(to - light(c)));
    const l: Rgba = @splat(light(out));
    const least = leastOf(out);
    const most = mostOf(out);
    if (least < 0) out = l + (out - l) * l / (l - @as(Rgba, @splat(least)));
    if (most > 1) out = l + (out - l) * (@as(Rgba, @splat(1)) - l) / (@as(Rgba, @splat(most)) - l);
    return out;
}

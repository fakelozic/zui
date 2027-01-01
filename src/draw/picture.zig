//! Reading a picture at another size: one pixel of the screen from several of the picture's.

const std = @import("std");
const color_mod = @import("color.zig");
const geom = @import("geom.zig");
const blend_mod = @import("blend.zig");

const Color = color_mod.Color;
const Premul = color_mod.Premul;
const Rect = geom.Rect;
const DeviceRect = geom.DeviceRect;

const placesOf = blend_mod.placesOf;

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
    /// Draws it all in this colour: of its pixels only how much they cover counts. For a symbol painted once and shown in the
    /// colour of the words beside it, also while that changes.
    ink: ?Color = null,

    /// The device pixels it covers when it is drawn in `rect`. Where that is as big as the picture, each of its pixels is on one of the
    /// screen's, wherever `rect` begins. With both edges rounded by themselves, a box of 17 at 125 %, 21.25 pixels, is 21 wide in
    /// one place and 22 in another, and a picture of 21 was mixed anew there.
    pub fn place(img: *const Image, rect: Rect, scale: geom.Scale) DeviceRect {
        const dest = rect.snap(scale);
        const wide = @abs(scale.device(rect.w) - @as(f64, @floatFromInt(img.width)));
        const high = @abs(scale.device(rect.h) - @as(f64, @floatFromInt(img.height)));
        // A size of its own, rounded to logical pixels, may be half a pixel off.
        if (dest.isEmpty() or !(wide < 0.51 and high < 0.51)) return dest;
        return .{
            .x0 = dest.x0,
            .y0 = dest.y0,
            .x1 = dest.x0 +| std.math.lossyCast(i32, img.width),
            .y1 = dest.y0 +| std.math.lossyCast(i32, img.height),
        };
    }
};

/// The one colour it is all drawn in, if it has one.
pub fn inkOf(img: *const Image) ?Premul {
    return if (img.ink) |c| c.premultiplied() else null;
}

/// A picture as it lies on the canvas: what each device pixel of `dest` shows of it.
pub const Pixels = struct {
    img: Image,
    stride: usize,
    dest: DeviceRect,
    /// Drawn at its own size: nothing to scale.
    same: bool,
    /// The one colour it is drawn in, if it is.
    ink: ?Premul,

    /// Row `y` of the canvas in a picture drawn at its own size.
    pub fn rowOf(p: Pixels, y: usize) []const u32 {
        return p.img.pixels[p.down(y) * p.stride ..][0..p.img.width];
    }
    fn down(p: Pixels, y: usize) usize {
        return @intCast(@as(i32, @intCast(y)) - p.dest.y0);
    }
    /// The picture's column for the column `x` of the screen.
    pub fn across(p: Pixels, x: usize) usize {
        return @intCast(@as(i32, @intCast(x)) - p.dest.x0);
    }
    /// Where the centre of pixel `i` of `n` falls among `of` picture pixels.
    fn place(i: usize, of: u32, n: u32) f32 {
        const ratio = @as(f32, @floatFromInt(of)) / @as(f32, @floatFromInt(n));
        return std.math.clamp((@as(f32, @floatFromInt(i)) + 0.5) * ratio - 0.5, 0, @as(f32, @floatFromInt(of - 1)));
    }
    /// The colour of the screen's pixel (`x`, `y`).
    pub fn at(p: Pixels, x: usize, y: usize) Premul {
        const own = p.as(x, y);
        return if (p.ink) |ink| ink.scale(own.a) else own;
    }
    fn as(p: Pixels, x: usize, y: usize) Premul {
        if (p.same) return .fromPixel(p.rowOf(y)[p.across(x)]);
        return bilinear(p.img.pixels, p.stride, p.img.width, p.img.height, place(p.across(x), p.img.width, p.dest.width()), place(p.down(y), p.img.height, p.dest.height()));
    }
};

/// Where a stretch of columns reads a scaled picture: the two pixels each lies between, and how far
/// it is towards the second.
pub const Columns = struct {
    /// The widest stretch, in pixels.
    pub const most = 256;
    first: [most]u32,
    second: [most]u32,
    share: [most]f32,

    /// Gets ready for the columns from `x0` to `x1`.
    pub fn prepare(c: *Columns, p: Pixels, x0: usize, x1: usize) void {
        for (x0..x1, 0..) |x, i| {
            const fx = Pixels.place(p.across(x), p.img.width, p.dest.width());
            c.first[i] = @trunc(fx);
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
    pub fn row(c: *const Columns, p: Pixels, y: usize, from: usize, out: []u32) void {
        const fy = Pixels.place(p.down(y), p.img.height, p.dest.height());
        const y0: usize = @trunc(fy);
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
            out[i..][0..at_once].* = @as(@Vector(at_once, u32), @bitCast(@as(@Vector(at_once * 4, u8), @trunc(kept))));
        }
        for (out[i..], from + i..) |*o, at| {
            o.* = blend4(above[c.first[at]], above[c.second[at]], below[c.first[at]], below[c.second[at]], c.share[at], wy);
        }
    }
};

/// The pixels of a picture that a stretch of columns covers, for one made smaller: each column is the mean of its
/// own, the first and the last of them only in part.
pub const Means = struct {
    /// The widest stretch, in pixels.
    pub const most = 256;
    spans: [most]Span,
    each: f32,

    const Sum = @Vector(4, f32);
    const Whole = @Vector(4, u32);

    const Span = struct {
        from: u32,
        /// How many lie between the first and the last.
        between: u32,
        first: f32,
        /// 0 where the first is the only one.
        last: f32,

        /// What pixel `i` of `n` takes from `of` pixels. When there are fewer of those, the two it lies between.
        fn at(i: usize, of: u32, n: u32) Span {
            if (of < n) {
                const place = Pixels.place(i, of, n);
                const part = place - @floor(place);
                return .{ .from = @trunc(place), .between = 0, .first = 1 - part, .last = part };
            }
            const start = @as(u64, i) * of;
            const end = start + of;
            const from = start / n;
            const to = (end - 1) / n;
            const first = @as(f32, @floatFromInt(n - start % n)) / @as(f32, @floatFromInt(n));
            if (to == from) return .{ .from = @intCast(from), .between = 0, .first = 1, .last = 0 };
            return .{ .from = @intCast(from), .between = @intCast(to - from - 1), .first = first, .last = @as(f32, @floatFromInt(end - to * n)) / @as(f32, @floatFromInt(n)) };
        }
        fn share(of: u32, n: u32) f32 {
            return if (of < n) 1 else @as(f32, @floatFromInt(n)) / @as(f32, @floatFromInt(of));
        }
    };

    /// Gets ready for the columns from `x0` to `x1`.
    pub fn prepare(m: *Means, p: Pixels, x0: usize, x1: usize) void {
        for (m.spans[0 .. x1 - x0], x0..) |*s, x| s.* = .at(p.across(x), p.img.width, p.dest.width());
        m.each = Span.share(p.img.width, p.dest.width()) * Span.share(p.img.height, p.dest.height());
    }

    /// Row `y` of the canvas from column `from` of the stretch.
    pub fn row(m: *const Means, p: Pixels, y: usize, from: usize, out: []u32) void {
        var sums: [most]Sum = undefined;
        @memset(sums[0..out.len], @splat(0));
        const down: Span = .at(p.down(y), p.img.height, p.dest.height());
        m.add(p, down.from, down.first, from, sums[0..out.len]);
        for (0..down.between) |i| m.add(p, down.from + 1 + i, 1, from, sums[0..out.len]);
        if (down.last > 0) m.add(p, down.from + 1 + down.between, down.last, from, sums[0..out.len]);
        for (out, sums[0..out.len]) |*o, sum| {
            const mean: @Vector(4, u8) = @trunc(@round(@min(sum * @as(Sum, @splat(m.each)), @as(Sum, @splat(255)))));
            o.* = @bitCast(mean);
        }
    }

    fn add(m: *const Means, p: Pixels, y: usize, weight: f32, from: usize, sums: []Sum) void {
        const line = p.img.pixels[y * p.stride ..][0..p.img.width];
        for (sums, m.spans[from..][0..sums.len]) |*sum, s| {
            var one = @as(Sum, @floatFromInt(channels(line[s.from]))) * @as(Sum, @splat(s.first));
            var whole: Whole = @splat(0);
            for (line[s.from + 1 ..][0..s.between]) |v| whole += channels(v);
            one += @floatFromInt(whole);
            if (s.last > 0) one += @as(Sum, @floatFromInt(channels(line[s.from + 1 + s.between]))) * @as(Sum, @splat(s.last));
            sum.* += one * @as(Sum, @splat(weight));
        }
    }

    fn channels(v: u32) Whole {
        return @as(@Vector(4, u8), @bitCast(v));
    }
};

/// The colour at (`fx`, `fy`), mixed from the four pixels around it.
pub fn bilinear(px: []const u32, stride: usize, w: u32, h: u32, fx: f32, fy: f32) Premul {
    const x0: usize = @trunc(fx);
    const y0: usize = @trunc(fy);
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
        out |= @as(u32, @trunc(@round(std.math.clamp(top * (1 - wy) + bottom * wy, 0, 255)))) << shift;
    }
    return out;
}

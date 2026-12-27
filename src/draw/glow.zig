//! The Glow look: the colours our apps share, for a dark and a light desktop, and its light, blue with
//! orange low in it, breaking into fine grain. From Watchtower. docs/concepts/drawing.md#the-glow-look
//!
//! The light is painted into pixels of its own, clear where there is none, and again only when its size, the
//! scale or the mode changes. It stands still. Put it where nobody reads: words over it get a solid plate.

const std = @import("std");
const color = @import("color.zig");
const Color = color.Color;
const Image = @import("canvas.zig").Image;

/// Greys that take nothing from a picture beside them, blue, and one orange for what is chosen or matters most now.
pub const Colors = struct {
    /// The window.
    bg: Color,
    /// Titles, names, digits.
    ink: Color,
    /// Text.
    txt: Color,
    /// What explains, and symbols.
    sub: Color,
    /// The quietest that is still read.
    dim: Color,
    /// Lines between parts.
    hair: Color,
    /// A button or a card that lies in the window, and one that is raised.
    flat: Color,
    elev: Color,
    /// A menu or a dialog.
    pop: Color,
    /// Under the pointer, over any of the surfaces. Not over `sel`: what is chosen stays as it is.
    fade: Color,
    /// Behind what is chosen, over any of the surfaces. A `hot` line goes in front.
    sel: Color,
    /// The orange, and the letters on it.
    hot: Color,
    hot_ink: Color,
    /// The blue.
    cool: Color,
    bad: Color,
    good: Color,
    /// The rest of a slider or a bar.
    track: Color,
};

/// For a dark desktop.
pub const dark: Colors = .{
    .bg = .hex(0x181b1d),
    .ink = .hex(0xf3f5f6),
    .txt = .hex(0xcdd2d5),
    .sub = .hex(0xaab1b6),
    .dim = .hex(0x979fa5),
    .hair = .hex(0x2b3033),
    .flat = .hex(0x202427),
    .elev = .hex(0x272b2e),
    .pop = .hex(0x202427),
    .fade = .hexAlpha(0xffffff, 0.043),
    .sel = .hexAlpha(0xff6b25, 0.10),
    .hot = .hex(0xff8045),
    .hot_ink = .hex(0x1f0a02),
    .cool = .hex(0x8f9fff),
    .bad = .hex(0xff8888),
    .good = .hex(0x62d5ac),
    .track = .hex(0x3a4044),
};

/// For a light desktop.
pub const light: Colors = .{
    .bg = .hex(0xf2f4f5),
    .ink = .hex(0x1a1e20),
    .txt = .hex(0x353b3f),
    .sub = .hex(0x50575d),
    .dim = .hex(0x5b6369),
    .hair = .hex(0xd9dde0),
    .flat = .hex(0xe6e9eb),
    .elev = .hex(0xffffff),
    .pop = .hex(0xfbfcfd),
    .fade = .hexAlpha(0x14181a, 0.04),
    .sel = .hexAlpha(0xff6b25, 0.10),
    .hot = .hex(0xb33500),
    .hot_ink = .hex(0xffffff),
    .cool = .hex(0x364ddc),
    .bad = .hex(0xb82236),
    .good = .hex(0x007053),
    .track = .hex(0xcdd3d7),
};

/// The set for a dark desktop, or for a light one.
pub fn colors(is_dark: bool) *const Colors {
    return if (is_dark) &dark else &light;
}

/// A desktop's own colours in place of the blue and the orange, each 0xRRGGBB. RyOS tells our apps its own,
/// the right ones for its dark or light: `dbus.look` hears them from it.
pub const Accent = struct {
    /// What is chosen, and the letters on it.
    hot: u24,
    hot_ink: u24,
    /// In place of the blue.
    cool: u24,
    /// The light: its body, its depth, and the colour low in it.
    blue: u24,
    deep: u24,
    warm: u24,

    /// From anything with the same names, as `dbus.portal.Colors`.
    pub fn from(other: anytype) Accent {
        var a: Accent = undefined;
        inline for (@typeInfo(Accent).@"struct".field_names) |name| @field(a, name) = @field(other, name);
        return a;
    }
};

/// The set in one soft blue instead of the blue and the orange: for an app on a desktop without colours of its own. It is
/// the blue RyOS begins with, without the yellow that RyOS has beside it. The light is blue as well, and pale low in it.
pub fn softBlue(is_dark: bool) Accent {
    return if (is_dark)
        .{ .hot = 0x7db3e0, .hot_ink = 0x101112, .cool = 0x7db3e0, .blue = 0x6d9fca, .deep = 0x33618a, .warm = 0xc9d6de }
    else
        .{ .hot = 0x28639a, .hot_ink = 0xffffff, .cool = 0x28639a, .blue = 0x79b0dc, .deep = 0xb4d8f3, .warm = 0xfff0c9 };
}

/// `colors` with `accent` in it, or as they are without one. The greys are always the same.
pub fn with(is_dark: bool, accent: ?Accent) Colors {
    var c = colors(is_dark).*;
    const a = accent orelse return c;
    c.hot = .hex(a.hot);
    c.hot_ink = .hex(a.hot_ink);
    c.cool = .hex(a.cool);
    // Fainter than the orange's: a blue is brighter at the same strength, and quiet letters on it would be hard to read.
    c.sel = Color.hex(a.hot).withAlpha(0.08);
    return c;
}

const n = 8;
const V = @Vector(n, f32);
const U = @Vector(n, u32);

/// What the light is painted for.
pub const Picture = struct {
    /// Device pixels.
    width: u32,
    height: u32,
    /// Device pixels for a logical one.
    scale: f32,
    dark: bool,
    /// A desktop's own colours, or the blue and the orange.
    accent: ?Accent = null,
    /// How big the shape is. At 1 the blue is about 140 logical pixels high at the right.
    size: f32 = 1,

    /// How tall the picture has to be, logical pixels, at size 1.
    pub const tall = 232;
};

const Ink = struct { blue: [3]f32, deep: [3]f32, warm: [3]f32, dark: f32, low: f32 };
const light_ink: Ink = .{ .blue = .{ 38, 57, 215 }, .deep = .{ 13, 15, 62 }, .warm = .{ 255, 84, 30 }, .dark = 0.0, .low = 0.56 };
const dark_ink: Ink = .{ .blue = .{ 56, 75, 255 }, .deep = .{ 18, 13, 70 }, .warm = .{ 255, 84, 30 }, .dark = 0.64, .low = 0.22 };

/// No colour is this.
const none: u32 = 1 << 24;

fn channels(c: u24) [3]f32 {
    return .{ @floatFromInt(c >> 16), @floatFromInt(c >> 8 & 0xff), @floatFromInt(c & 0xff) };
}

/// How high the blue and the orange reach at `u` from the right edge, logical pixels at size 1.
fn heights(u: f32) [2]f32 {
    const right = @exp(-u * u / (2 * 120 * 120));
    const wave = 13 * @sin(u / 41 + 0.6) + 8 * @sin(u / 23 + 2.1);
    const blue = 62 + 74 * right + wave;
    const hill = (u - 205) / 88;
    const far = (u - 520) / 120;
    const orange = 12 + 58 * @exp(-hill * hill) + 40 * @exp(-far * far) + 5 * @sin(u / 29);
    return .{ blue, orange };
}

/// The heights of eight columns, the last of them `done` device pixels from the right edge. Each has its
/// own: one line for all eight breaks where the next eight start, and a small picture shows it.
fn columns(done: f32, unit: f32) [2]V {
    var blue: [n]f32 = undefined;
    var orange: [n]f32 = undefined;
    for (&blue, &orange, 0..) |*b, *o, i| b.*, o.* = heights((done + @as(f32, @floatFromInt(n - i)) - 0.5) * unit);
    return .{ blue, orange };
}

/// The light and its pixels. One for each place it shows in.
pub const Painter = struct {
    gpa: std.mem.Allocator,
    pixels: []u32 = &.{},
    /// What is painted.
    now: ?Picture = null,
    /// Made from what is painted: another picture has another, whichever painter's it is.
    id: u64 = 0,

    /// Frees the pixels.
    pub fn deinit(p: *Painter) void {
        p.forget();
    }

    /// The painted picture, for `Canvas.image` or `List.image`.
    pub fn image(p: *const Painter) Image {
        const pic = p.now orelse return .{ .pixels = &.{}, .width = 0, .height = 0 };
        return .{ .pixels = p.pixels, .width = pic.width, .height = pic.height, .id = p.id };
    }

    /// Gives the pixels back, for when the light isn't shown.
    pub fn forget(p: *Painter) void {
        p.gpa.free(p.pixels);
        p.pixels = &.{};
        p.now = null;
    }

    /// Paints `pic` unless it is there: premultiplied, the shape at the right and the bottom. The pixels
    /// stay the same until then.
    pub fn want(p: *Painter, pic: Picture) error{OutOfMemory}!void {
        if (p.now) |x| if (std.meta.eql(x, pic)) return;
        const w: usize = pic.width;
        const h: usize = pic.height;
        if (p.pixels.len != w * h) {
            p.forget();
            p.pixels = try p.gpa.alloc(u32, w * h);
        }
        p.now = pic;
        p.id = std.hash.Wyhash.hash(0, std.mem.asBytes(&[_]u32{ pic.width, pic.height, @bitCast(pic.scale), @intFromBool(pic.dark), @bitCast(pic.size), if (pic.accent) |a| a.blue else none, if (pic.accent) |a| a.deep else none, if (pic.accent) |a| a.warm else none }));

        // From here on in the shape's own units.
        const unit = 1 / (pic.scale * pic.size);
        var ink: Ink = if (pic.dark) dark_ink else light_ink;
        if (pic.accent) |a| {
            ink.blue = channels(a.blue);
            ink.deep = channels(a.deep);
            ink.warm = channels(a.warm);
        }
        const one: V = @splat(1);
        const nil: V = @splat(0);
        var done: usize = 0;
        while (done < w) : (done += n) {
            const left = @min(n, w - done);
            const skip = n - left;
            // Counted from the right, as the shape: the whole blocks lie there, and what is cut at the left
            // changes nothing else.
            const x = w - done - left;
            const all, const low = columns(@floatFromInt(done), unit);
            const rise = one / (@as(V, @splat(24)) + @as(V, @splat(22)) * @min(one, all * @as(V, @splat(1.0 / 110.0))));
            const seam = one / (@as(V, @splat(12)) + @as(V, @splat(0.34)) * @abs(all - low));
            for (0..h) |py| {
                const row = p.pixels[py * w + x ..];
                const y: V = @splat((@as(f32, @floatFromInt(h - py)) - 0.5) * unit);
                const over = @max(nil, (y - all) * rise);
                if (@reduce(.And, over > @as(V, @splat(1.95)))) {
                    @memset(row[0..left], 0);
                    continue;
                }
                // It has faded before the picture's top edge.
                const roof: f32 = @min(1, (@as(f32, @floatFromInt(py)) + 0.5) * unit / 24);
                var alpha = @as(V, @splat(roof)) * exp(over * over * @as(V, @splat(-1.45)));
                alpha = alpha * alpha * (@as(V, @splat(3)) - alpha - alpha);
                // Counted from the right, as the shape: it stands still in a window made wider.
                const grain = noise(0 -% @as(u32, @intCast(done + n)), @as(u32, @intCast(py)) -% pic.height);
                var g = @as(V, @splat(0.42)) * alpha + @as(V, @splat(0.58)) * clamp01((alpha * @as(V, @splat(1.42)) - grain) * @as(V, @splat(1.0 / 0.42)));
                g = @select(f32, g < @as(V, @splat(0.002)), nil, g);

                const mix = clamp01(low * @as(V, @splat(0.125))) / (one + exp((y - low) * @as(V, @splat(1.0 / 11.0))));
                const away = (y - (all + low) * @as(V, @splat(0.49))) * seam;
                const mid = exp(-away * away) * @as(V, @splat(ink.dark));
                const pale = @min(one, over) * @as(V, @splat(0.36)) + clamp01(one - y / (low * @as(V, @splat(0.6)) + @as(V, @splat(7)))) * @as(V, @splat(ink.low)) * mix;
                const jitter = (grain - @as(V, @splat(0.5))) * @as(V, @splat(39));
                var out: U = @intFromFloat(g * @as(V, @splat(255)) + @as(V, @splat(0.5)));
                inline for (0..3) |k| {
                    const blue: V = @splat(ink.blue[k]);
                    var v = blue + (@as(V, @splat(ink.warm[k])) - blue) * mix;
                    v += (@as(V, @splat(ink.deep[k])) - v) * mid;
                    v += (@as(V, @splat(255)) - v) * pale + jitter;
                    v = @min(@as(V, @splat(255)), @max(nil, v)) * g;
                    out = (out << @splat(8)) | @as(U, @intFromFloat(v + @as(V, @splat(0.5))));
                }
                const pixels: [n]u32 = out;
                @memcpy(row[0..left], pixels[skip..]);
            }
        }
    }
};

fn clamp01(v: V) V {
    return @min(@as(V, @splat(1)), @max(@as(V, @splat(0)), v));
}

/// e^v, to about a thousandth: colours need no more.
fn exp(v: V) V {
    const x = @max(@as(V, @splat(-80)), @min(@as(V, @splat(80)), v)) * @as(V, @splat(std.math.log2e));
    const whole = @floor(x);
    const part = x - whole;
    const p = @as(V, @splat(1)) + part * (@as(V, @splat(0.695556)) + part * (@as(V, @splat(0.226173)) + part * @as(V, @splat(0.0781455))));
    const bits: U = @intCast(@as(@Vector(n, i32), @intFromFloat(whole)) + @as(@Vector(n, i32), @splat(127)));
    return p * @as(V, @bitCast(bits << @splat(23)));
}

/// The grain at eight pixels from (x, y), 0 to 1: always the same there.
fn noise(x: u32, y: u32) V {
    var v = (@as(U, @splat(x)) +% std.simd.iota(u32, n)) *% @as(U, @splat(0x9e3779b1)) +% @as(U, @splat(y *% 0x85ebca77));
    v ^= v >> @splat(15);
    v *%= @splat(0x2c1b3c6d);
    v ^= v >> @splat(12);
    v *%= @splat(0x297a2d39);
    v ^= v >> @splat(15);
    return @as(V, @floatFromInt(@as(@Vector(n, i32), @intCast(v >> @splat(8))))) * @as(V, @splat(1.0 / 16777216.0));
}

const testing = std.testing;

test "painted once, clear at its top, premultiplied, and the same at the right however wide" {
    var p: Painter = .{ .gpa = testing.allocator };
    defer p.deinit();
    var q: Painter = .{ .gpa = testing.allocator };
    defer q.deinit();
    for ([_]bool{ true, false }) |night| for ([_]f32{ 1, 1.25, 2 }) |scale| {
        const h: u32 = @intFromFloat(@ceil(Picture.tall * scale));
        try p.want(.{ .width = 256, .height = h, .scale = scale, .dark = night });
        const id = p.id;
        try p.want(.{ .width = 256, .height = h, .scale = scale, .dark = night });
        try testing.expectEqual(id, p.id);
        for (p.pixels[0..256]) |x| try testing.expectEqual(@as(u32, 0), x);
        var lit: usize = 0;
        for (p.pixels) |x| {
            const a = x >> 24;
            lit += @intFromBool(a > 0);
            for ([_]u5{ 16, 8, 0 }) |s| try testing.expect(x >> s & 255 <= a);
        }
        try testing.expect(lit > p.pixels.len / 4);
        // Dragged wider a pixel at a time, not only by eights.
        for ([_]u32{ 520, 257, 263 }) |wide| {
            try q.want(.{ .width = wide, .height = h, .scale = scale, .dark = night });
            try testing.expect(q.id != id);
            for (0..h) |y| try testing.expectEqualSlices(u32, p.pixels[y * 256 ..][0..256], q.pixels[(y + 1) * wide - 256 ..][0..256]);
        }
    };
    // An odd width, and a small picture of it.
    try p.want(.{ .width = 109, .height = 86, .scale = 1, .dark = true, .size = 0.37 });
    try testing.expectEqual(@as(usize, 109 * 86), p.pixels.len);
    try testing.expectEqual(@as(u32, 109), p.image().width);
    p.forget();
    try testing.expectEqual(@as(usize, 0), p.pixels.len);
    try testing.expectEqual(@as(u32, 0), p.image().width);
}

test "every column has the height of its own middle, so nothing breaks between one eight and the next" {
    for ([_]f32{ 1, 0.5, 1.0 / 0.37 }) |unit| {
        var before = heights(0.5 * unit);
        for (0..60) |block| {
            const blue: [n]f32, const orange: [n]f32 = columns(@floatFromInt(block * n), unit);
            for (0..n) |k| {
                // From the right, as the shape.
                const want = heights((@as(f32, @floatFromInt(block * n + k)) + 0.5) * unit);
                try testing.expectApproxEqAbs(want[0], blue[n - 1 - k], 0.001);
                try testing.expectApproxEqAbs(want[1], orange[n - 1 - k], 0.001);
                // No steeper than the shape is anywhere.
                try testing.expect(@abs(blue[n - 1 - k] - before[0]) < 1.1 * unit);
                try testing.expect(@abs(orange[n - 1 - k] - before[1]) < 1.1 * unit);
                before = .{ blue[n - 1 - k], orange[n - 1 - k] };
            }
        }
    }
}

test "every colour of letters reads at 4.5:1 or better on every surface, under the pointer and chosen" {
    for ([_]*const Colors{ &dark, &light, &with(true, softBlue(true)), &with(false, softBlue(false)) }) |c| {
        for ([_]Color{ c.bg, c.flat, c.elev, c.pop }) |surface| {
            for ([_]Color{ .transparent, c.fade, c.sel }) |over| {
                const under = over.premultiplied().on(surface.premultiplied()).straight();
                for ([_]Color{ c.ink, c.txt, c.sub, c.dim, c.hot, c.cool, c.bad, c.good }) |letters| try testing.expect(color.contrast(letters, under) >= 4.5);
                // One stands out from the next, so that what is quieter looks it.
                try testing.expect(color.contrast(c.sub, under) > 1.1 * color.contrast(c.dim, under));
            }
            // Both at once is more than the palette is made for: what is chosen stays as it is under the pointer.
        }
        try testing.expect(color.contrast(c.hot_ink, c.hot) >= 4.5);
    }
}

test "e^v is right to a thousandth, and the grain is spread evenly" {
    var v: f32 = -20;
    while (v < 20) : (v += 0.37) {
        const got: [n]f32 = exp(@splat(v));
        try testing.expectApproxEqRel(@exp(v), got[0], 0.0015);
    }
    var bins: [10]u32 = @splat(0);
    for (0..64) |y| for (0..32) |x| {
        const grain: [n]f32 = noise(@intCast(x * n), @intCast(y));
        for (grain) |g| {
            try testing.expect(g >= 0 and g < 1);
            bins[@intFromFloat(g * 10)] += 1;
        }
    };
    // 16,384 grains: about 1,638 in each tenth.
    for (bins) |b| try testing.expect(b > 1450 and b < 1830);
}

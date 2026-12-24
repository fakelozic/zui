//! Colours: straight (not premultiplied) channels from 0 to 1, with alpha.
//!
//! One type replaces lull's `Colour` (no alpha), ryos's `draw.Color` and tape's `gfx.Color`. Colours are
//! written straight, as people and CSS write them, and premultiplied only when they meet pixels
//! (`premultiplied`, `pixel`): blending is premultiplied source-over in both pixel formats.

const std = @import("std");

/// A colour with straight alpha. Each channel is 0 to 1.
pub const Color = struct {
    r: f32,
    g: f32,
    b: f32,
    a: f32 = 1,

    /// Fully transparent black: draws nothing.
    pub const transparent: Color = .{ .r = 0, .g = 0, .b = 0, .a = 0 };
    /// Opaque black.
    pub const black: Color = .{ .r = 0, .g = 0, .b = 0 };
    /// Opaque white.
    pub const white: Color = .{ .r = 1, .g = 1, .b = 1 };

    /// An opaque colour from `0xRRGGBB`.
    pub fn hex(h: u24) Color {
        return .{
            .r = @as(f32, @floatFromInt(h >> 16)) / 255.0,
            .g = @as(f32, @floatFromInt((h >> 8) & 0xff)) / 255.0,
            .b = @as(f32, @floatFromInt(h & 0xff)) / 255.0,
        };
    }

    /// A colour from `0xRRGGBB` and an alpha from 0 to 1 (tape's `rgba`).
    pub fn hexAlpha(h: u24, a: f32) Color {
        var c = hex(h);
        c.a = a;
        return c;
    }

    /// A colour from 8-bit channels and an alpha from 0 to 1 (ryos's `rgba`).
    pub fn rgba(r: u8, g: u8, b: u8, a: f32) Color {
        return .{
            .r = @as(f32, @floatFromInt(r)) / 255,
            .g = @as(f32, @floatFromInt(g)) / 255,
            .b = @as(f32, @floatFromInt(b)) / 255,
            .a = a,
        };
    }

    /// The same colour with its alpha multiplied by `k` (tape's `alpha`): fades and opacity. For what goes away:
    /// `mix` with `.transparent` darkens it on the way, as that is a clear black.
    pub fn fade(c: Color, k: f32) Color {
        return .{ .r = c.r, .g = c.g, .b = c.b, .a = c.a * k };
    }

    /// The same colour with alpha `a`.
    pub fn withAlpha(c: Color, a: f32) Color {
        return .{ .r = c.r, .g = c.g, .b = c.b, .a = a };
    }

    /// `t` of the way from `a` to `b`, alpha included, in straight channels. From one solid colour to another; for
    /// what fades, `fade`.
    pub fn mix(a: Color, b: Color, t: f32) Color {
        return .{
            .r = a.r + (b.r - a.r) * t,
            .g = a.g + (b.g - a.g) * t,
            .b = a.b + (b.b - a.b) * t,
            .a = a.a + (b.a - a.a) * t,
        };
    }

    /// What is seen of this colour laid over an opaque one, as the canvas blends it: for `contrast` and
    /// `Border.on`, which take opaque colours.
    pub fn on(c: Color, under: Color) Color {
        return c.premultiplied().on(under.withAlpha(1).premultiplied()).straight();
    }

    /// Slint's `brighter` (from lull): HSV value times `1 + factor`, kept in range.
    pub fn brighter(c: Color, factor: f32) Color {
        const most = @max(c.r, @max(c.g, c.b));
        if (most <= 0) return c;
        const k = @min(1 + factor, 1 / most);
        return .{ .r = c.r * k, .g = c.g * k, .b = c.b * k, .a = c.a };
    }

    /// Slint's `darker` (from lull): HSV value divided by `1 + factor`.
    pub fn darker(c: Color, factor: f32) Color {
        const k = 1 / (1 + factor);
        return .{ .r = c.r * k, .g = c.g * k, .b = c.b * k, .a = c.a };
    }

    /// Whether two colours are exactly the same.
    pub fn eql(a: Color, b: Color) bool {
        return a.r == b.r and a.g == b.g and a.b == b.b and a.a == b.a;
    }

    /// Whether drawing this colour changes nothing: alpha 0 or below, or NaN.
    pub fn isClear(c: Color) bool {
        return !(c.a > 0);
    }

    /// Premultiplied 8-bit channels, ready to blend. Each channel is kept within 0 to 1 first
    /// (`unit`), so a NaN or non-positive alpha gives `Premul.zero` and no colour channel ends up
    /// above alpha. `std.math.clamp(NaN, 0, 1)` is 1: it made a NaN alpha opaque (zui review
    /// 2026-12-09).
    pub fn premultiplied(c: Color) Premul {
        const a = unit(c.a);
        if (a == 0) return .zero;
        return .{ .r = byte(unit(c.r) * a), .g = byte(unit(c.g) * a), .b = byte(unit(c.b) * a), .a = byte(a) };
    }

    /// The colour as one premultiplied `0xAARRGGBB` pixel (opaque colours give `0xffRRGGBB`, which is
    /// also what XRGB8888 wants).
    pub fn pixel(c: Color) u32 {
        return c.premultiplied().pixel();
    }
};

/// A premultiplied colour in 8-bit channels: each colour channel is at most `a`.
pub const Premul = struct {
    r: u8,
    g: u8,
    b: u8,
    a: u8,

    /// Nothing at all.
    pub const zero: Premul = .{ .r = 0, .g = 0, .b = 0, .a = 0 };

    /// As one `0xAARRGGBB` pixel.
    pub fn pixel(p: Premul) u32 {
        return @as(u32, p.a) << 24 | @as(u32, p.r) << 16 | @as(u32, p.g) << 8 | p.b;
    }

    /// The premultiplied channels of a `0xAARRGGBB` pixel.
    pub fn fromPixel(v: u32) Premul {
        return .{ .a = @truncate(v >> 24), .r = @truncate(v >> 16), .g = @truncate(v >> 8), .b = @truncate(v) };
    }

    /// Every channel scaled by `cover` (0 to 255), rounded.
    pub fn scale(p: Premul, cover: u8) Premul {
        return .{ .r = mul255(p.r, cover), .g = mul255(p.g, cover), .b = mul255(p.b, cover), .a = mul255(p.a, cover) };
    }

    /// Two colours that cover parts of a pixel that don't overlap, added (saturating): one blend
    /// of the sum is what both together put over the pixel.
    pub fn plus(p: Premul, q: Premul) Premul {
        return .{ .r = p.r +| q.r, .g = p.g +| q.g, .b = p.b +| q.b, .a = p.a +| q.a };
    }

    /// Laid over `under`, byte for byte as the canvas blends a colour that isn't an edge.
    pub fn on(p: Premul, under: Premul) Premul {
        return under.scale(255 - p.a).plus(p);
    }

    /// Back to straight channels. Fully transparent gives transparent black.
    pub fn straight(p: Premul) Color {
        if (p.a == 0) return .transparent;
        const a: f32 = @floatFromInt(p.a);
        return .{
            .r = @as(f32, @floatFromInt(p.r)) / a,
            .g = @as(f32, @floatFromInt(p.g)) / a,
            .b = @as(f32, @floatFromInt(p.b)) / a,
            .a = a / 255,
        };
    }
};

/// WCAG 2's contrast ratio of two opaque colours, 1 to 21. Alpha is not looked at: lay what is see-through over
/// what is under it first (`Premul.on`).
pub fn contrast(a: Color, b: Color) f32 {
    const la = luminance(a);
    const lb = luminance(b);
    return (@max(la, lb) + 0.05) / (@min(la, lb) + 0.05);
}

/// WCAG 2's relative luminance of an opaque colour.
pub fn luminance(c: Color) f32 {
    return 0.2126 * linear(c.r) + 0.7152 * linear(c.g) + 0.0722 * linear(c.b);
}

/// How light one channel is, 0 to 1: sRGB's curve as WCAG 2 has it.
pub fn linear(v: f32) f32 {
    return if (v <= 0.04045) v / 12.92 else std.math.pow(f32, (v + 0.055) / 1.055, 2.4);
}

/// `a * b / 255`, rounded, exact for every pair of bytes.
pub fn mul255(a: u8, b: u8) u8 {
    const t = @as(u32, a) * b + 128;
    return @intCast((t + (t >> 8)) >> 8);
}

/// `v` kept within 0 to 1, with NaN as 0.
pub fn unit(v: f32) f32 {
    if (!(v > 0)) return 0;
    return @min(v, 1);
}

/// 0 to 1 as a byte, rounded and clamped.
pub fn byte(v: f32) u8 {
    if (!(v > 0)) return 0; // also NaN
    if (v >= 1) return 255;
    return @intFromFloat(@round(v * 255));
}

test "a colour on another is what the canvas blends, and what is under it is solid" {
    try std.testing.expectEqual(@as(u32, 0xff37393f), Color.hexAlpha(0x1b1e24, 0.88).on(.white).pixel());
    try std.testing.expectEqual(@as(u32, 0xff181a20), Color.hexAlpha(0x1b1e24, 0.88).on(.black).pixel());
    try std.testing.expectEqual(@as(u32, 0xffffffff), Color.transparent.on(Color.white.withAlpha(0.3)).pixel());
    try std.testing.expectEqual(@as(u32, 0xff123456), Color.hex(0x123456).on(.white).pixel());
}

test "what fades keeps its colour, and what is mixed with a clear black darkens" {
    try std.testing.expectEqual(@as(u32, 0x80800000), Color.hex(0xff0000).fade(0.5).pixel());
    try std.testing.expectEqual(@as(u32, 0x80400000), Color.hex(0xff0000).mix(.transparent, 0.5).pixel());
}

test "hex and rgba agree, and opaque colours pack as 0xffRRGGBB" {
    try std.testing.expectEqual(@as(u32, 0xff336699), Color.hex(0x336699).pixel());
    try std.testing.expect(Color.hex(0x336699).eql(Color.rgba(0x33, 0x66, 0x99, 1)));
    try std.testing.expectEqual(@as(u32, 0x80800000), Color.hexAlpha(0xff0000, 0.5).pixel());
}

test "premultiplied channels never exceed alpha" {
    var a: f32 = 0;
    while (a <= 1) : (a += 0.01) {
        const p = Color.white.withAlpha(a).premultiplied();
        try std.testing.expect(p.r <= p.a and p.g <= p.a and p.b <= p.a);
    }
}

test "a NaN or non-positive alpha draws nothing, and channels out of range stay within alpha" {
    const nan = std.math.nan(f32);
    // `std.math.clamp(NaN, 0, 1)` is 1: a NaN alpha drew opaque (zui review 2026-12-09).
    for ([_]f32{ nan, -nan, 0, -0.0, -1, -std.math.inf(f32) }) |a| {
        const c = Color.white.withAlpha(a);
        try std.testing.expect(c.isClear());
        try std.testing.expectEqual(Premul.zero, c.premultiplied());
    }
    try std.testing.expect(!Color.white.withAlpha(std.math.inf(f32)).isClear());
    try std.testing.expectEqual(@as(u32, 0xffffffff), Color.white.withAlpha(std.math.inf(f32)).pixel());
    for ([_]f32{ 2, std.math.inf(f32), nan, -3 }) |v| {
        const p = (Color{ .r = v, .g = v, .b = v, .a = 0.5 }).premultiplied();
        try std.testing.expect(p.r <= p.a and p.g <= p.a and p.b <= p.a);
        try std.testing.expectEqual(@as(u8, 128), p.a);
    }
}

test "mul255 is exact rounding" {
    for (0..256) |x| for (0..256) |y| {
        const want: u32 = (@as(u32, @intCast(x)) * @as(u32, @intCast(y)) * 2 + 255) / 510;
        try std.testing.expectEqual(want, mul255(@intCast(x), @intCast(y)));
    };
}

test "brighter and darker keep alpha and stay in range" {
    const c = Color.hexAlpha(0x804020, 0.5);
    const up = c.brighter(10);
    try std.testing.expect(up.r <= 1.0001 and up.a == 0.5);
    try std.testing.expectApproxEqAbs(@as(f32, 0.25), c.darker(1).r, 0.01);
}

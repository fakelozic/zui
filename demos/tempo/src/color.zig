//! Colours: sRGB with straight alpha in the app, premultiplied for the GPU, and mixed in OKLab
//! (Björn Ottosson, 2020) so a theme or mode change passes through clean in-between colours
//! instead of muddy greys.

const std = @import("std");

pub const Color = [4]f32;

pub fn hex(comptime v: u24) Color {
    return .{
        @as(f32, @floatFromInt((v >> 16) & 0xff)) / 255.0,
        @as(f32, @floatFromInt((v >> 8) & 0xff)) / 255.0,
        @as(f32, @floatFromInt(v & 0xff)) / 255.0,
        1,
    };
}

pub fn alpha(c: Color, a: f32) Color {
    return .{ c[0], c[1], c[2], c[3] * a };
}

pub fn premul(c: Color) Color {
    return .{ c[0] * c[3], c[1] * c[3], c[2] * c[3], c[3] };
}

fn toLinear(v: f32) f32 {
    return if (v <= 0.04045) v / 12.92 else std.math.pow(f32, (v + 0.055) / 1.055, 2.4);
}

fn toSrgb(v: f32) f32 {
    const x = std.math.clamp(v, 0, 1);
    return if (x <= 0.0031308) x * 12.92 else 1.055 * std.math.pow(f32, x, 1.0 / 2.4) - 0.055;
}

pub fn toOklab(c: Color) [3]f32 {
    const r = toLinear(c[0]);
    const g = toLinear(c[1]);
    const b = toLinear(c[2]);
    const l = std.math.cbrt(0.4122214708 * r + 0.5363325363 * g + 0.0514459929 * b);
    const m = std.math.cbrt(0.2119034982 * r + 0.6806995451 * g + 0.1073969566 * b);
    const s = std.math.cbrt(0.0883024619 * r + 0.2817188376 * g + 0.6299787005 * b);
    return .{
        0.2104542553 * l + 0.7936177850 * m - 0.0040720468 * s,
        1.9779984951 * l - 2.4285922050 * m + 0.4505937099 * s,
        0.0259040371 * l + 0.7827717662 * m - 0.8086757660 * s,
    };
}

pub fn fromOklab(lab: [3]f32, a: f32) Color {
    const l_ = lab[0] + 0.3963377774 * lab[1] + 0.2158037573 * lab[2];
    const m_ = lab[0] - 0.1055613458 * lab[1] - 0.0638541728 * lab[2];
    const s_ = lab[0] - 0.0894841775 * lab[1] - 1.2914855480 * lab[2];
    const l = l_ * l_ * l_;
    const m = m_ * m_ * m_;
    const s = s_ * s_ * s_;
    return .{
        toSrgb(4.0767416621 * l - 3.3077115913 * m + 0.2309699292 * s),
        toSrgb(-1.2684380046 * l + 2.6097574011 * m - 0.3413193965 * s),
        toSrgb(-0.0041960863 * l - 0.7034186147 * m + 1.7076147010 * s),
        a,
    };
}

/// `a` to `b` by `t` (0..1), through OKLab.
pub fn mix(a: Color, b: Color, t: f32) Color {
    if (t <= 0) return a;
    if (t >= 1) return b;
    const la = toOklab(a);
    const lb = toOklab(b);
    return fromOklab(.{
        la[0] + (lb[0] - la[0]) * t,
        la[1] + (lb[1] - la[1]) * t,
        la[2] + (lb[2] - la[2]) * t,
    }, a[3] + (b[3] - a[3]) * t);
}

/// WCAG contrast ratio of two opaque colours.
pub fn contrast(a: Color, b: Color) f32 {
    const la = luminance(a);
    const lb = luminance(b);
    return (@max(la, lb) + 0.05) / (@min(la, lb) + 0.05);
}

fn luminance(c: Color) f32 {
    return 0.2126 * toLinear(c[0]) + 0.7152 * toLinear(c[1]) + 0.0722 * toLinear(c[2]);
}

test "OKLab round trip" {
    const c = hex(0xE0512B);
    const back = fromOklab(toOklab(c), 1);
    for (0..3) |i| try std.testing.expectApproxEqAbs(c[i], back[i], 1e-4);
}

test "mixing black and white in OKLab passes a perceptual mid grey" {
    const mid = mix(hex(0x000000), hex(0xffffff), 0.5);
    // L = 0.5 is about sRGB 0.39 (99/255), not 0.5 as a plain sRGB average would give.
    try std.testing.expectApproxEqAbs(@as(f32, 0.388), mid[0], 0.01);
}

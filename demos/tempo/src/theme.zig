//! Tempo's design tokens: warm paper and ink, one accent per session kind (vermilion for focus,
//! sage for a short break, ocean for a long one) threaded through the dial, the button, the mode
//! switch and the wash behind the dial. Light and dark redefine the same names; the app mixes
//! them in OKLab while the theme switch animates. The tests hold every pair to WCAG AA.

const std = @import("std");
const color = @import("color.zig");
const Color = color.Color;
const hex = color.hex;

pub const Palette = struct {
    bg: Color,
    surface: Color,
    sunken: Color,
    ink: Color,
    muted: Color,
    faint: Color,
    track: Color,
    shadow: Color,
    inverse: Color,
    inverse_ink: Color,
    danger: Color,
    amber: Color,
    /// Frosted glass surface tint (pre-alpha) and luminous specular hairline rim.
    glass_tint: Color,
    glass_rim: Color,
    /// Per session kind (focus, short, long): the accent, and text on it.
    accent: [3]Color,
    on_accent: Color,
};

pub const light: Palette = .{
    .bg = hex(0xF4EFE6),
    .surface = hex(0xFCFAF6),
    .sunken = hex(0xEAE3D6),
    .ink = hex(0x1D1A16),
    .muted = hex(0x655D52),
    .faint = hex(0xCFC5B4),
    .track = hex(0xE5DDCF),
    .shadow = .{ 0.24, 0.17, 0.09, 1 },
    .inverse = hex(0x24201B),
    .inverse_ink = hex(0xF6F1E8),
    .danger = hex(0xB3261E),
    .amber = hex(0xB5690A),
    .glass_tint = .{ 0.99, 0.98, 0.96, 0.62 },
    .glass_rim = .{ 1.0, 1.0, 1.0, 0.72 },
    .accent = .{ hex(0xC8401B), hex(0x2B7655), hex(0x2D5DAA) },
    .on_accent = hex(0xFFFFFF),
};

pub const dark: Palette = .{
    .bg = hex(0x12100D),
    .surface = hex(0x1D1A16),
    .sunken = hex(0x0B0A08),
    .ink = hex(0xF3EDE3),
    .muted = hex(0xA59C8E),
    .faint = hex(0x4A433A),
    .track = hex(0x2C2822),
    .shadow = .{ 0, 0, 0, 1 },
    .inverse = hex(0xF0EAE0),
    .inverse_ink = hex(0x1D1A16),
    .danger = hex(0xFF8A80),
    .amber = hex(0xF2AD4E),
    .glass_tint = .{ 0.12, 0.11, 0.10, 0.56 },
    .glass_rim = .{ 1.0, 0.98, 0.95, 0.22 },
    .accent = .{ hex(0xFF7146), hex(0x5CC495), hex(0x7AA2FF) },
    .on_accent = hex(0x140F0B),
};

/// Frosted Glass theme: deep obsidian-slate canvas with restrained mode-tinted ambient pools
/// behind smoked translucent glass surfaces and directional top-bevel specular rims.
pub const frosted: Palette = .{
    .bg = hex(0x0B0E15),
    .surface = hex(0x171D29),
    .sunken = hex(0x0F131C),
    .ink = hex(0xF2F5FA),
    .muted = hex(0xA6B1C3),
    .faint = hex(0x3B4557),
    .track = hex(0x232B3A),
    .shadow = .{ 0.0, 0.01, 0.03, 1 },
    .inverse = hex(0xEEF2F8),
    .inverse_ink = hex(0x111620),
    .danger = hex(0xFF8A80),
    .amber = hex(0xF5B95A),
    .glass_tint = .{ 34.0 / 255.0, 40.0 / 255.0, 54.0 / 255.0, 0.50 },
    .glass_rim = .{ 1.0, 1.0, 1.0, 0.26 },
    .accent = .{ hex(0xFF7A52), hex(0x5AD09E), hex(0x7EA8FF) },
    .on_accent = hex(0x0E121B),
};

/// Blend across the 3 themes: 0 = light paper, 1 = dark carbon, 2 = frosted glass.
pub fn at(t: f32) Palette {
    if (t <= 1.0) return mix(&light, &dark, std.math.clamp(t, 0, 1));
    return mix(&dark, &frosted, std.math.clamp(t - 1.0, 0, 1));
}

/// `a` to `b` by `t`, every token through OKLab.
pub fn mix(a: *const Palette, b: *const Palette, t: f32) Palette {
    var out: Palette = undefined;
    inline for (@typeInfo(Palette).@"struct".field_names) |name| {
        const FT = @FieldType(Palette, name);
        if (FT == Color) {
            @field(out, name) = color.mix(@field(a, name), @field(b, name), t);
        } else {
            for (&@field(out, name), @field(a, name), @field(b, name)) |*o, x, y| o.* = color.mix(x, y, t);
        }
    }
    return out;
}

test "every text pair meets WCAG AA in all three themes" {
    for ([_]*const Palette{ &light, &dark, &frosted }) |p| {
        try std.testing.expect(color.contrast(p.ink, p.bg) >= 7);
        try std.testing.expect(color.contrast(p.muted, p.bg) >= 4.5);
        try std.testing.expect(color.contrast(p.muted, p.surface) >= 4.5);
        try std.testing.expect(color.contrast(p.muted, p.sunken) >= 4.5);
        try std.testing.expect(color.contrast(p.inverse_ink, p.inverse) >= 7);
        try std.testing.expect(color.contrast(p.amber, p.surface) >= 3);
        for (p.accent) |a| {
            // Button labels on the accent; the accent as large text and as a control on the page.
            try std.testing.expect(color.contrast(p.on_accent, a) >= 4.5);
            try std.testing.expect(color.contrast(a, p.bg) >= 3);
            try std.testing.expect(color.contrast(a, p.surface) >= 3);
        }
    }
}

test "palettes mix" {
    const m = mix(&light, &dark, 0.5);
    try std.testing.expect(m.bg[0] < light.bg[0] and m.bg[0] > dark.bg[0]);
}

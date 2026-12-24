//! `Theme`: the colours, sizes, text styles and motion every widget is drawn with (PLAN.md §4.9).
//!
//! A theme is plain data. zui has a dark one and a light one; an app can copy either and change
//! any token. Widget states (hover, pressed, focus, disabled) are their own tokens rather than
//! being worked out at draw time, so each can be checked: the tests below hold every button
//! state's text to WCAG's 4.5:1 contrast and the focus ring to 3:1 against the window, on the
//! theme's own background. contrast_test.zig measures the controls' pixels, also as they move.
//!
//! The dark palette is hello's (examples/hello); the accent is darker than hello's so white text
//! on a primary button stays legible (white on hello's 0x6aa0ff is 2.6:1).

const std = @import("std");
const draw = @import("draw");

const Color = draw.Color;

/// How a run of text looks: its size and the weight of the face to draw it with.
pub const TextStyle = struct {
    /// The em size in logical pixels.
    size: f32 = 14,
    /// 400 regular, 500 medium, 700 bold: the nearest face in the app's fonts is used
    /// (`text.Fonts.byWeight`).
    weight: u16 = 500,
};

/// The fills of one kind of button in each state.
pub const ButtonColors = struct {
    /// At rest.
    fill: Color,
    /// With the pointer over it.
    hover: Color,
    /// Held down (pointer, or Space).
    pressed: Color,
    /// The label.
    text: Color,
    /// The edge, drawn inside the box; transparent for none.
    border: Color = .transparent,
    /// The shadow under it; transparent for none.
    shadow: Color = .transparent,
};

/// The look of an app's widgets.
pub const Theme = struct {
    /// The window behind everything (what each dirty rectangle is cleared to).
    background: Color,
    /// Text.
    text: Color,
    /// Less important text.
    dim: Color,
    /// The focus ring: drawn around the control the keyboard is on.
    focus: Color,
    /// A primary button: the one main action of a screen.
    primary: ButtonColors,
    /// A normal button.
    normal: ButtonColors,
    /// A plain button: text only until the pointer is over it.
    plain: ButtonColors,
    /// The label of a disabled button.
    disabled_text: Color,
    /// How much a disabled button's fill shows, 0 to 1.
    disabled_fill: f32 = 0.45,

    /// Corner radius of controls, logical pixels.
    radius: f32 = 8,
    /// Corner exponent (5: G2, 2: circular).
    exponent: f32 = draw.g2_exponent,
    /// Height of a button.
    control_height: f32 = 36,
    /// Space between a button's edge and its label.
    control_pad: f32 = 16,
    /// The narrowest a button gets.
    control_min_width: f32 = 64,
    /// Width of the focus ring.
    focus_width: f32 = 2,
    /// Gap between a control and its focus ring.
    focus_gap: f32 = 2,

    /// The track of a switch that is off and of a segmented control, in each state; `text` is the
    /// label of a choice that isn't selected and `border` the track's edge. A switch that is on and
    /// the selected choice take `primary`. The default is the dark theme's.
    track: ButtonColors = dark_track,
    /// The knob of a switch that is off (on, it is `primary.text`). The default is the dark theme's.
    thumb: Color = .hex(0xc9cdd5),
    /// The edge of what is on or chosen: a switch that is on, the picked choice. For a theme whose accent is
    /// too close to the track to be told from it in grey, as the dark one's. Transparent for none.
    chosen_edge: Color = .transparent,
    /// A switch's track, logical pixels: width and height.
    switch_size: [2]f32 = .{ 44, 24 },
    /// Space between a track's edge and its knob, or a segmented control's selected choice.
    track_inset: f32 = 3,
    /// Space between a choice's edge and its label in a segmented control, where there is room.
    segment_pad: f32 = 12,
    /// Space between a toggle's or segmented control's own label and the control.
    label_gap: f32 = 12,

    /// Ordinary text.
    body: TextStyle = .{ .size = 14, .weight = 500 },
    /// A heading.
    heading: TextStyle = .{ .size = 20, .weight = 700 },
    /// A button's label.
    button: TextStyle = .{ .size = 14, .weight = 500 },

    /// How long the hover tint takes to come in, and to go, in ns.
    hover_in_ns: u64 = 90 * std.time.ns_per_ms,
    /// See `hover_in_ns`.
    hover_out_ns: u64 = 160 * std.time.ns_per_ms,
    /// How long a press takes to let go, in ns. The press itself shows on the next frame: a
    /// press that eases in reads as lag (knowledge bank, 2026-12-11).
    release_ns: u64 = 140 * std.time.ns_per_ms,
    /// How long a switch's knob, or a segmented control's selection, takes to slide to its new
    /// place, in ns. Reduced motion jumps.
    slide_ns: u64 = 150 * std.time.ns_per_ms,

    /// What someone wants to look at.
    pub const Taste = struct {
        light: bool = false,
        /// More contrast than usual (`stronger`): the desktop's setting, or the app's own.
        strong: bool = false,
    };

    /// zui's theme for a taste. The two are asked apart: more contrast isn't darker or lighter.
    pub fn of(taste: Taste) *const Theme {
        const Kept = struct {
            const dark_strong: Theme = dark.stronger();
            const light_strong: Theme = light.stronger();
        };
        if (taste.light) return if (taste.strong) &Kept.light_strong else &light;
        return if (taste.strong) &Kept.dark_strong else &dark;
    }

    /// The theme for someone who asked for more contrast. What tells a control or its state is stronger:
    /// every button and track has an edge (4.5:1), what is on or chosen too, the focus ring is wider, and quiet
    /// words are clearer, also those of what can't be used now. The fills stay, so it is the same theme.
    pub fn stronger(t: Theme) Theme {
        var s = t;
        const edge = t.track.border.mix(t.text, 0.4);
        s.dim = t.dim.mix(t.text, 0.5);
        s.disabled_text = t.disabled_text.mix(t.text, 0.5);
        for ([_]*ButtonColors{ &s.normal, &s.plain, &s.track }) |b| b.border = edge;
        s.primary.border = t.primary.fill.mix(t.text, 0.5);
        s.chosen_edge = t.primary.fill.mix(t.text, 0.7);
        s.focus_width = t.focus_width + 1;
        return s;
    }

    /// The theme for a window that shows what is behind it, blurred: its background is `cover` opaque (0.88
    /// keeps text legible over anything). The words of plain buttons are the text's, as an accent isn't clear
    /// enough on every backdrop once the pointer is on them, and the edges of tracks are stronger. Only while
    /// the compositor blurs (`Chrome.glassy`): solid otherwise, and for someone who asked for more contrast.
    pub fn glass(t: Theme, cover: f32) Theme {
        var s = t;
        s.background = t.background.withAlpha(cover);
        s.plain.text = t.text;
        s.track.border = t.track.border.mix(t.text, 0.3);
        if (!t.chosen_edge.isClear()) s.chosen_edge = t.chosen_edge.mix(t.text, 0.3);
        return s;
    }

    const dark_track: ButtonColors = .{
        .fill = .hex(0x2f343e),
        .hover = .hex(0x393e49),
        .pressed = .hex(0x434854),
        .text = .hex(0xf2f3f5),
        .border = .hex(0x6b7280),
    };

    /// zui's dark theme.
    pub const dark: Theme = .{
        .background = .hex(0x1b1e24),
        .text = .hex(0xf2f3f5),
        .dim = .hex(0xb8bcc6),
        .focus = .hex(0x8ab4ff),
        .primary = .{
            .fill = .hex(0x2b5fd9),
            .hover = .hex(0x3c6cdc),
            .pressed = .hex(0x2551b8),
            .text = .hex(0xffffff),
            .shadow = .hexAlpha(0x000000, 0.35),
        },
        .normal = .{
            .fill = .hex(0x2a2f39),
            .hover = .hex(0x363b44),
            .pressed = .hex(0x424750),
            .text = .hex(0xf2f3f5),
            .border = .hex(0x3a404c),
        },
        .plain = .{
            .fill = .transparent,
            .hover = .hexAlpha(0xf2f3f5, 0.08),
            .pressed = .hexAlpha(0xf2f3f5, 0.14),
            .text = .hex(0x8ab4ff),
        },
        .disabled_text = .hex(0x7d8390),
        .chosen_edge = .hex(0x5a80e2),
    };

    /// zui's light theme.
    pub const light: Theme = .{
        .background = .hex(0xf4f5f7),
        .text = .hex(0x1b1e24),
        .dim = .hex(0x4c5260),
        .focus = .hex(0x1d4ed8),
        .primary = .{
            .fill = .hex(0x2563eb),
            .hover = .hex(0x2159d4),
            .pressed = .hex(0x1d4db7),
            .text = .hex(0xffffff),
            .shadow = .hexAlpha(0x1b1e24, 0.18),
        },
        .normal = .{
            .fill = .hex(0xffffff),
            .hover = .hex(0xf4f4f4),
            .pressed = .hex(0xe8e8e9),
            .text = .hex(0x1b1e24),
            .border = .hex(0xd5d9e0),
        },
        .plain = .{
            .fill = .transparent,
            .hover = .hexAlpha(0x1b1e24, 0.06),
            .pressed = .hexAlpha(0x1b1e24, 0.12),
            .text = .hex(0x1d4ed8),
        },
        .disabled_text = .hex(0x8a909c),
        .track = .{
            .fill = .hex(0xe3e6eb),
            .hover = .hex(0xd9dde3),
            .pressed = .hex(0xcfd3da),
            .text = .hex(0x1b1e24),
            .border = .hex(0x858b97),
        },
        .thumb = .hex(0x5f6572),
    };
};

/// WCAG 2's contrast ratio of two opaque colours, 1 to 21.
pub const contrast = draw.color.contrast;

/// WCAG 2's relative luminance of an opaque colour.
pub const luminance = draw.color.luminance;

/// `top` laid over the opaque `under`, as source-over blends it.
pub fn over(top: Color, under: Color) Color {
    return .{
        .r = top.r * top.a + under.r * (1 - top.a),
        .g = top.g * top.a + under.g * (1 - top.a),
        .b = top.b * top.a + under.b * (1 - top.a),
    };
}

const every = [_]*const Theme{ .of(.{}), .of(.{ .light = true }), .of(.{ .strong = true }), .of(.{ .light = true, .strong = true }) };

test "every button state's label is legible: 4.5:1 or more (WCAG AA)" {
    for (every) |t| {
        for ([_]ButtonColors{ t.primary, t.normal, t.plain }) |b| {
            for ([_]Color{ b.fill, b.hover, b.pressed }) |fill| {
                const shown = over(fill, t.background);
                try std.testing.expect(contrast(b.text, shown) >= 4.5);
            }
        }
        try std.testing.expect(contrast(t.text, t.background) >= 7);
        try std.testing.expect(contrast(t.dim, t.background) >= 4.5);
    }
}

test "the focus ring stands out from the window: 3:1 or more (WCAG 1.4.11)" {
    for (every) |t| try std.testing.expect(contrast(t.focus, t.background) >= 3);
}

test "switches and segmented controls are legible in every state (WCAG 1.4.3 and 1.4.11)" {
    for (every) |t| {
        for ([_]Color{ t.track.fill, t.track.hover, t.track.pressed }) |fill| {
            const shown = over(fill, t.background);
            // A choice's label on the track, and an off knob against its track.
            try std.testing.expect(contrast(t.track.text, shown) >= 4.5);
            try std.testing.expect(contrast(t.thumb, shown) >= 3);
        }
        // The off track's edge against the window, and an on knob against the accent.
        try std.testing.expect(contrast(t.track.border, t.background) >= 3);
        for ([_]Color{ t.primary.fill, t.primary.hover, t.primary.pressed }) |fill|
            try std.testing.expect(contrast(t.primary.text, fill) >= 3);
    }
    // The defaults are the dark theme's, so a theme written from scratch still has a track.
    const plain: Theme = .{
        .background = Theme.dark.background,
        .text = Theme.dark.text,
        .dim = Theme.dark.dim,
        .focus = Theme.dark.focus,
        .primary = Theme.dark.primary,
        .normal = Theme.dark.normal,
        .plain = Theme.dark.plain,
        .disabled_text = Theme.dark.disabled_text,
    };
    try std.testing.expectEqual(Theme.dark.track, plain.track);
    try std.testing.expect(plain.thumb.eql(Theme.dark.thumb));
}

test "the stronger themes: every control has an edge that shows, and words that can't be used read" {
    for ([_]*const Theme{ .of(.{ .strong = true }), .of(.{ .light = true, .strong = true }) }) |t| {
        for ([_]ButtonColors{ t.normal, t.plain, t.track }) |b| {
            try std.testing.expect(contrast(b.border, t.background) >= 4.5);
            for ([_]Color{ b.fill, b.hover, b.pressed }) |fill| try std.testing.expect(contrast(b.border, over(fill, t.background)) >= 3);
        }
        for ([_]Color{ t.background, t.track.fill }) |under| {
            try std.testing.expect(contrast(t.chosen_edge, under) >= 4.5);
            try std.testing.expect(contrast(t.disabled_text, under) >= 4.5);
        }
        try std.testing.expect(contrast(t.primary.border, t.background) >= 4.5);
        try std.testing.expect(contrast(t.dim, t.background) >= 7);
    }
}

test "on glass, over black or white: words read, and edges and the focus ring show" {
    for (every) |solid| {
        const t = solid.glass(0.88);
        for ([_]Color{ .black, .white }) |behind| {
            const panel = t.background.premultiplied();
            const shown = struct {
                /// What is seen of `c` on the window, once the compositor has laid that over `back`.
                fn on(window: draw.color.Premul, c: Color, back: Color) Color {
                    return c.premultiplied().on(window).on(back.premultiplied()).straight();
                }
            }.on;
            const bare = shown(panel, .transparent, behind);
            try std.testing.expect(contrast(t.text, bare) >= 7);
            try std.testing.expect(contrast(t.dim, bare) >= 4.5);
            for ([_]Color{ t.focus, t.track.border, if (t.chosen_edge.isClear()) t.primary.fill else t.chosen_edge }) |c| try std.testing.expect(contrast(c, bare) >= 3);
            for (0..101) |i| {
                const k = @as(f32, @floatFromInt(i)) / 100;
                for ([_]Color{ t.plain.hover.fade(k), t.plain.hover.mix(t.plain.pressed, k) }) |fill|
                    try std.testing.expect(contrast(t.plain.text, shown(panel, fill, behind)) >= 4.5);
            }
        }
    }
}

test "contrast of black and white is 21" {
    try std.testing.expectApproxEqAbs(@as(f32, 21), contrast(.black, .white), 0.01);
    try std.testing.expectApproxEqAbs(@as(f32, 1), contrast(.white, .white), 0.001);
}

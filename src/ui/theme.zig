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

/// How menus and tips look (menu.zig).
pub const Menu = struct {
    /// What they are drawn on (`fill`), the row that is lit (`hover`), their words, edge and shadow.
    colors: ButtonColors,
    /// Their corners. A lit row's follow them: the space between the two is as wide round the corner as along the sides
    /// (`draw.corner.inside`). For circles (`Theme.exponent` 2), 11 looks as round as 18 does here.
    radius: f32 = 18,
    /// Space between the edge and the rows.
    pad: f32 = 5,
    /// How high a row is.
    row: f32 = 24,
    /// Space between two rows.
    gap: f32 = 2,
    /// Space between a row's edge, its symbol and its words.
    side: f32 = 8,
    /// How wide and high a row's symbol is.
    symbol: f32 = 16,
    /// The narrowest a menu gets, and the widest: longer words are cut.
    narrowest: f32 = 120,
    /// See `narrowest`.
    widest: f32 = 480,
    /// A row's words.
    words: TextStyle = .{ .size = 13, .weight = 500 },
    /// Shortcuts, headings and tips.
    hint: TextStyle = .{ .size = 12, .weight = 500 },
    /// How a menu and the one that opens from it belong together.
    join: Join = .joined,
    /// How long a menu takes to grow open, in ns. It can be used from the first moment. 0, or reduced motion: at once.
    open_ns: u64 = 150 * std.time.ns_per_ms,
    /// How long a row's own menu takes to go back into the row.
    close_ns: u64 = 90 * std.time.ns_per_ms,
    /// How far the shadow is moved down, and how soft it is.
    shadow_dy: f32 = 7,
    /// See `shadow_dy`.
    shadow_blur: f32 = 22,

    /// See `Menu.join`.
    pub const Join = enum {
        /// One shape, with curves where their edges meet. Where that can't be (a see-through `fill`, or a menu that had to
        /// turn back over the one before), they are as with `apart`.
        joined,
        /// Two menus that touch: the lit row runs into the one it opened.
        apart,
    };
};

/// How the words look that show beside something the pointer rests on (`Ui.tip`). Their colours, shadow and letters are the menus'.
pub const Tip = struct {
    /// Its corners.
    radius: f32 = 7,
    /// Space beside the words, and above and below them.
    pad_x: f32 = 8,
    /// See `pad_x`.
    pad_y: f32 = 4,
};

/// How links in a text look (`Ui.richText`).
pub const Link = struct {
    /// Their colour. Null: as the words of a plain button.
    color: ?Color = null,
    /// How much of that colour the line under them has, and has while the pointer is on them. 0 is no line.
    line: f32 = 0.5,
    /// See `line`.
    line_hover: f32 = 1,
    /// How much of their colour is left while they are pressed.
    pressed: f32 = 0.75,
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
    /// How far down a button's shadow is moved, and how soft it is. Its colour is the button's (`ButtonColors.shadow`).
    shadow_dy: f32 = 1,
    /// See `shadow_dy`.
    shadow_blur: f32 = 3,
    /// Under the knob of a switch and the thumb of a slider. Null for none.
    knob_shadow: ?draw.Shadow = .{ .dy = 1, .blur = 2, .color = .hexAlpha(0x000000, 0.25) },
    /// Height of a button.
    control_height: f32 = 36,
    /// Space between a button's edge and its label.
    control_pad: f32 = 16,
    /// The narrowest a button gets.
    control_min_width: f32 = 64,
    /// How thick the edges of controls, menus and what stands on the window are.
    border_width: f32 = 1,
    /// How thick the lines of zui's own small symbols are: arrows, the eye of a password field.
    symbol_line: f32 = 1.5,
    /// Between a symbol or an arrow and the words beside it.
    symbol_gap: f32 = 8,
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
    /// How thick the line under the picked tab is.
    tab_line: f32 = 2,
    /// Space between a toggle's, segmented control's or slider's own label and the control, and between a
    /// slider and its value.
    label_gap: f32 = 12,
    /// How wide a slider's rail is where there is room.
    slider_width: f32 = 160,
    /// How thick a slider's rail is. Thick and with no thumb (`slider_thumb` 0), it is a bar that fills up.
    slider_rail: f32 = 4,
    /// How wide and high a slider's thumb is. 0 for none.
    slider_thumb: f32 = 14,
    /// How far the glow round a slider's thumb reaches while it is held.
    slider_glow: f32 = 4,
    /// How wide a text field is where there is room.
    field_width: f32 = 200,
    /// Space between a text field's edge and its words.
    field_pad: f32 = 10,

    /// Menus and tips. The default is the dark theme's.
    menu: Menu = .{ .colors = dark_menu },
    /// The words beside something the pointer rests on.
    tip: Tip = .{},
    /// Links in a text.
    link: Link = .{},

    /// Ordinary text.
    body: TextStyle = .{ .size = 14, .weight = 500 },
    /// A heading.
    heading: TextStyle = .{ .size = 20, .weight = 700 },
    /// A button's label.
    button: TextStyle = .{ .size = 14, .weight = 500 },
    /// Quieter words that explain something (`Ui.note`), in `dim`.
    note: TextStyle = .{ .size = 13, .weight = 400 },
    /// The thin line between the rows of a settings page. The default is faint on dark and on light.
    rule: Color = .hexAlpha(0x808694, 0.28),

    /// What lies over the window while a dialog has it to itself (`zui.parts.dialog`).
    shade: Color = .hexAlpha(0x000000, 0.5),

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
        /// What is behind the window shows through, blurred: `Chrome.glassy`, asked before each frame. Someone
        /// who wants more contrast gets a solid window all the same.
        glass: bool = false,
    };

    /// zui's theme for a taste. All three are asked apart: more contrast isn't darker or lighter. It is always the
    /// same pointer for the same taste, so `Ui.setTheme` knows when it changed.
    pub fn of(taste: Taste) *const Theme {
        const Kept = struct {
            const dark_strong: Theme = dark.stronger();
            const light_strong: Theme = light.stronger();
            const dark_glass: Theme = dark.glass(0.88);
            const light_glass: Theme = light.glass(0.88);
        };
        if (taste.strong) return if (taste.light) &Kept.light_strong else &Kept.dark_strong;
        if (taste.glass) return if (taste.light) &Kept.light_glass else &Kept.dark_glass;
        return if (taste.light) &light else &dark;
    }

    /// The theme for someone who asked for more contrast. What tells a control or its state is stronger:
    /// every button and track has an edge (4.5:1), what is on or chosen too, the focus ring is wider, and quiet
    /// words are clearer, also those of what can't be used now. The fills stay, so it is the same theme, and
    /// words that can't be read on a fill of your own still can't: `faults` finds them.
    pub fn stronger(t: Theme) Theme {
        var s = t;
        const edge = t.track.border.mix(t.text, 0.4);
        s.dim = t.dim.mix(t.text, 0.5);
        s.disabled_text = t.disabled_text.mix(t.text, 0.5);
        for ([_]*ButtonColors{ &s.normal, &s.plain, &s.track, &s.menu.colors }) |b| b.border = edge;
        s.primary.border = t.primary.fill.mix(t.text, 0.5);
        s.chosen_edge = t.primary.fill.mix(t.text, 0.7);
        s.rule = edge;
        s.focus_width = t.focus_width + 1;
        s.link.line = t.link.line_hover;
        return s;
    }

    /// The theme for a window that shows what is behind it, blurred: its background is `cover` opaque. 0.88
    /// keeps text legible over anything where the compositor mixes colours as they are stored, as KWin and
    /// ryo-cage do. One that mixes light itself lets more of a bright desktop through a dark window: 0.95
    /// holds there too. `Theme.of` has zui's own. The words of plain buttons are the text's, as an accent isn't clear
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

    /// What of a theme can't be read or found well enough, the worst of each kind: for a test of a theme of your own,
    /// or of one made from a person's accent colour, and not for every frame.
    ///
    /// Letters need 4.5:1, and what tells a control or its state 3:1 (WCAG AA), in every state and on the way from
    /// one to the next. A see-through background is looked at over black and over white. Edges of normal buttons
    /// are left out: they are quiet on purpose, and the label tells the button.
    pub fn faults(t: *const Theme) Faults {
        var f: Faults = .{};
        for ([_]Color{ .black, .white }) |behind| {
            const window = t.background.on(behind);
            f.see(.words, t.text, window, 4.5);
            f.see(.quiet_words, t.dim, window, 4.5);
            f.see(.focus_ring, t.focus, window, 3);
            f.see(.link, t.link.color orelse t.plain.text, window, 4.5);
            f.see(.track_edge, t.track.border, window, 3);
            for ([_]struct { Fault.What, *const ButtonColors }{ .{ .primary_label, &t.primary }, .{ .normal_label, &t.normal }, .{ .plain_label, &t.plain }, .{ .track_label, &t.track } }) |b| {
                for ([_][2]Color{ .{ b[1].fill, b[1].hover }, .{ b[1].hover, b[1].pressed } }) |way| for (0..5) |i| {
                    // One that comes out of nothing keeps its colour, as `button.look` has it.
                    const from = if (way[0].isClear()) way[1].withAlpha(0) else way[0];
                    const fill = from.mix(way[1], @as(f32, @floatFromInt(i)) / 4).on(window);
                    f.see(b[0], b[1].text, fill, 4.5);
                    if (b[1] == &t.track) f.see(.knob, t.thumb, fill, 3);
                };
            }
            const menu = t.menu.colors.fill.on(window);
            for ([_]Color{ menu, t.menu.colors.hover.on(menu) }) |under| {
                f.see(.menu_label, t.menu.colors.text, under, 4.5);
                f.see(.quiet_words, t.dim, under, 4.5);
            }
            // What is on or chosen is told by its fill or by its edge.
            for ([_]Color{ window, t.track.fill.on(window) }) |under| {
                const by_edge = !t.chosen_edge.isClear() and contrast(t.chosen_edge.on(under), under) > contrast(t.primary.fill.on(under), under);
                f.see(.chosen, if (by_edge) t.chosen_edge else t.primary.fill, under, 3);
            }
        }
        return f;
    }

    const dark_track: ButtonColors = .{
        .fill = .hex(0x2f343e),
        .hover = .hex(0x393e49),
        .pressed = .hex(0x434854),
        .text = .hex(0xf2f3f5),
        .border = .hex(0x6b7280),
    };

    const dark_menu: ButtonColors = .{
        .fill = .hex(0x262a32),
        .hover = .hexAlpha(0xf2f3f5, 0.10),
        .pressed = .hexAlpha(0xf2f3f5, 0.14),
        .text = .hex(0xf2f3f5),
        .border = .hex(0x434955),
        .shadow = .hexAlpha(0x000000, 0.40),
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
        .shade = .hexAlpha(0x1b1e24, 0.34),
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
        .menu = .{ .colors = .{
            .fill = .hex(0xffffff),
            .hover = .hexAlpha(0x1b1e24, 0.08),
            .pressed = .hexAlpha(0x1b1e24, 0.12),
            .text = .hex(0x1b1e24),
            .border = .hex(0xcdd2da),
            .shadow = .hexAlpha(0x1b1e24, 0.20),
        } },
    };
};

/// Two colours of a theme that are too close (`Theme.faults`).
pub const Fault = struct {
    what: What,
    /// As they are seen.
    front: Color,
    under: Color,
    /// How far apart they are, and have to be.
    ratio: f32,
    least: f32,

    /// Which two colours: the letters or the part named here, and what is under it.
    pub const What = enum { words, quiet_words, focus_ring, track_edge, primary_label, normal_label, plain_label, track_label, menu_label, link, knob, chosen };

    /// `primary_label: #ffffff on #ff8000 is 2.52, needs 4.5`.
    pub fn format(f: Fault, w: *std.Io.Writer) std.Io.Writer.Error!void {
        try w.print("{t}: #{x:0>6} on #{x:0>6} is {d:.2}, needs {d}", .{ f.what, f.front.pixel() & 0xffffff, f.under.pixel() & 0xffffff, f.ratio, f.least });
    }
};

/// The faults of a theme, at most one of each kind.
pub const Faults = struct {
    buf: [@typeInfo(Fault.What).@"enum".field_names.len]Fault = undefined,
    len: usize = 0,

    /// Those that were found.
    pub fn slice(f: *const Faults) []const Fault {
        return f.buf[0..f.len];
    }
    fn see(f: *Faults, what: Fault.What, front: Color, under: Color, least: f32) void {
        const seen = front.on(under);
        const now: Fault = .{ .what = what, .front = seen, .under = under, .ratio = contrast(seen, under), .least = least };
        // Not a number is a fault too.
        if (now.ratio >= least) return;
        for (f.buf[0..f.len]) |*q| if (q.what == what) {
            if (now.ratio < q.ratio) q.* = now;
            return;
        };
        f.buf[f.len] = now;
        f.len += 1;
    }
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

const every = [_]*const Theme{ .of(.{}), .of(.{ .light = true }), .of(.{ .strong = true }), .of(.{ .light = true, .strong = true }), .of(.{ .glass = true }), .of(.{ .light = true, .glass = true }) };

fn expectNoFaults(t: *const Theme) !void {
    const f = t.faults();
    for (f.slice()) |q| std.debug.print("{f}\n", .{q});
    try std.testing.expectEqual(0, f.len);
}

test "every theme of zui's reads and is found, in every state, on glass too" {
    for (every) |t| {
        try expectNoFaults(t);
        for ([_]Color{ .black, .white }) |behind| try std.testing.expect(contrast(t.text, t.background.on(behind)) >= 7);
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

test "more contrast beats glass, and the same taste is the same theme" {
    try std.testing.expectEqual(Theme.of(.{ .strong = true }), Theme.of(.{ .strong = true, .glass = true }));
    try std.testing.expectEqual(Theme.of(.{ .light = true, .strong = true }), Theme.of(.{ .light = true, .strong = true, .glass = true }));
    for (every, 0..) |a, i| {
        for (every[i + 1 ..]) |b| try std.testing.expect(a != b);
        try std.testing.expectEqual(i >= 4, a.background.a < 1);
    }
}

/// The dark theme with one thing wrong.
fn spoiled(what: Fault.What) Theme {
    var t = Theme.dark;
    const near: Color = .hex(0x2f343e);
    switch (what) {
        .words => t.text = near,
        .quiet_words => t.dim = near,
        .focus_ring => t.focus = near,
        .track_edge => t.track.border = near,
        .primary_label => t.primary.pressed = .hex(0xff8000),
        .normal_label => t.normal.hover = .white,
        .plain_label => t.plain.pressed = .hexAlpha(0xffffff, 0.6),
        .track_label => t.track.text = .hex(0x6b7280),
        .menu_label => t.menu.colors.text = near,
        .link => t.link.color = near,
        .knob => t.thumb = .hex(0x6b7280),
        .chosen => t.chosen_edge = .transparent,
    }
    return t;
}

test "each fault of a theme is found and named" {
    for (std.enums.values(Fault.What)) |what| {
        const f = spoiled(what).faults();
        try std.testing.expectEqual(1, f.len);
        try std.testing.expectEqual(what, f.slice()[0].what);
    }
    // A little too close is a fault too: 4.4 where 4.5 is needed.
    var nearly = Theme.dark;
    nearly.dim = .hex(0xa0a6b3); // on a lit row of a menu
    const close = nearly.faults();
    try std.testing.expect(close.len == 1 and close.slice()[0].ratio > 4.35 and close.slice()[0].ratio < 4.5);
    // White on orange can't be read, and more contrast doesn't cure it: the fills stay.
    var orange = Theme.dark;
    orange.primary.fill = .hex(0xff8000);
    var buf: [80]u8 = undefined;
    for ([_]Theme{ orange, orange.stronger() }) |t| {
        const f = t.faults();
        try std.testing.expectEqualStrings("primary_label: #ffffff on #ff8000 is 2.52, needs 4.5", try std.mem.print(&buf, "{f}", .{f.slice()[0]}));
    }
    // Dark letters on it do; and the way from one state to the next counts, not only its ends.
    orange.primary = .{ .fill = .hex(0xff8000), .hover = .hex(0xff9020), .pressed = .hex(0xf07000), .text = .hex(0x1b1e24) };
    try expectNoFaults(&orange);
    var between = Theme.light;
    between.normal = .{ .fill = .hex(0xff0000), .hover = .hex(0x00ffff), .pressed = .hex(0x00ffff), .text = .black };
    try std.testing.expectEqual(1, between.faults().len);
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

/// What is seen of the stored colour `p` where a compositor mixes light, not stored numbers.
fn inLight(p: draw.color.Premul, back: Color) Color {
    const c = p.straight();
    var out: Color = .black;
    inline for (.{ "r", "g", "b" }) |n| {
        const v = c.a * draw.color.linear(@field(c, n)) + (1 - c.a) * draw.color.linear(@field(back, n));
        @field(out, n) = if (v <= 0.0031308) 12.92 * v else 1.055 * std.math.pow(f32, v, 1.0 / 2.4) - 0.055;
    }
    return out;
}

test "on a compositor that mixes light, a dark window needs 0.95, and a light one is fine at 0.88" {
    for ([_]struct { t: Theme, holds: bool }{
        .{ .t = Theme.dark.glass(0.95), .holds = true },
        .{ .t = Theme.light.glass(0.88), .holds = true },
        .{ .t = Theme.dark.glass(0.88), .holds = false },
    }) |c| {
        const t = c.t;
        const window = t.background.premultiplied();
        var good = true;
        for (0..512) |i| {
            const back: Color = .rgba(@intCast((i & 7) * 255 / 7), @intCast((i >> 3 & 7) * 255 / 7), @intCast((i >> 6) * 255 / 7), 1);
            const bare = inLight(window, back);
            const pressed = inLight(t.plain.pressed.premultiplied().on(window), back);
            for ([_]struct { Color, Color, f32 }{ .{ t.text, bare, 7 }, .{ t.dim, bare, 4.5 }, .{ t.focus, bare, 3 }, .{ t.track.border, bare, 3 }, .{ t.plain.text, pressed, 4.5 } }) |q| {
                if (contrast(q[0], q[1]) < q[2]) good = false;
            }
        }
        try std.testing.expectEqual(c.holds, good);
    }
}

test "contrast of black and white is 21" {
    try std.testing.expectApproxEqAbs(@as(f32, 21), contrast(.black, .white), 0.01);
    try std.testing.expectApproxEqAbs(@as(f32, 1), contrast(.white, .white), 0.001);
}

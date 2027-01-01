//! The button: a label in a rounded box that does something when clicked.
//!
//! Three kinds, from the theme's tokens: **primary** (the one main action of a screen: the
//! accent fill, a soft shadow), **normal** (a raised fill with an edge) and **plain** (text
//! only until the pointer is over it). Every kind has the same states:
//!
//! - **hover**: the pointer is over it (and no other press is held). Fades in and out.
//! - **pressed**: held by the pointer while over it, or by Space. Shows on the next frame and
//!   fades only on release, so the press never feels late.
//! - **focus**: a ring around it, outside a small gap, when the keyboard is on it (ring.zig).
//! - **disabled** (`.enabled = false`): faded, no hover or press, skipped by Tab, and a click on
//!   it does nothing (it still takes the click, so nothing behind it gets one).
//!
//! It activates on release over it after a press on it, on Enter, or on Space released while it
//! still has focus; `Ui.button` returns true in the frame after.
//!
//! The states and their timing are `feel.zig`'s and the colours `shade`'s, both usable without a
//! `Ui` by an app with its own renderer.
//!
//! Its id is its label in the current scope; `.key` replaces the label in the id, for a label
//! that changes ("Play" and "Pause") or repeats.

const std = @import("std");
const draw = @import("draw");
const text = @import("text");
const ui_mod = @import("ui.zig");
const id_mod = @import("id.zig");
const theme_mod = @import("theme.zig");
const feel_mod = @import("feel.zig");
const flex_mod = @import("flex.zig");
const ring_mod = @import("ring.zig");
const layout = @import("layout.zig");

const Ui = ui_mod.Ui;

/// What a button looks like.
pub const Kind = enum {
    /// The one main action: the accent colour.
    primary,
    /// An ordinary action.
    normal,
    /// A quiet action: only its text until the pointer is over it.
    plain,
};

/// How a button is made.
pub const Options = struct {
    /// Its look.
    kind: Kind = .normal,
    /// Its id instead of the label, in the current scope: for a label that changes but should
    /// keep its state, or two buttons with one label.
    key: ?[]const u8 = null,
    /// False: drawn faded, and it never activates.
    enabled: bool = true,
    /// It does what it does when it is pressed, not when it is let go: for one that opens something.
    at_press: bool = false,
    /// It looks pressed: what it opened is open.
    held: bool = false,
    /// A small arrow at its end: for one that opens a menu (`Ui.menuButton`).
    arrow: bool = false,
    /// A picture before its words, in their colour: from `icon.Icons.symbol`, painted for about 16 logical pixels (`Ui.px`). Its
    /// pixels must stay until the frame is painted.
    symbol: ?draw.canvas.Image = null,
    /// What it says, if not its name: for one that shows a value. The name is then only its id and what tests find it by.
    /// Empty, with a `symbol`: a square button with nothing but that.
    shows: ?[]const u8 = null,
    /// Its width. `.fit` is as wide as its words, or as `room`.
    width: ui_mod.Size = .fit,
    /// How wide the widest words are that it may come to show: so it doesn't change its width with them.
    room: ?f32 = null,
    /// What it is, if more than a button. Up and Down press a `.dropdown` too.
    role: ui_mod.Role = .button,
    /// What a query gives as its `Node.value`.
    value: f32 = 0,
};

/// Ids of button elements in the draw list are the widget's id mixed with this, so they don't
/// meet the place-based keys of text.
const paint_domain: u64 = 0x6275_7474_6f6e_0001;

/// Beside the words of a button with an arrow, and the arrow itself: logical pixels.
const arrow_pad: f32 = 12;
const arrow_gap: f32 = 8;
const arrow_size: f32 = 10;
/// Between a symbol and the words.
const symbol_gap: f32 = 8;

/// What `Ui.button` does.
pub fn button(ui: *Ui, name: []const u8, options: Options) bool {
    const t = ui.theme;
    const id = id_mod.of(ui.scopeId(), options.key orelse name);
    const style: text.Style = .{ .face = ui.faces.button, .size = t.button.size };
    const label = options.shows orelse name;
    const label_w = text.measure(ui.fonts, style, label);
    const wide = symbolRoom(ui, options.symbol, label);
    const alone = options.symbol != null and label.len == 0 and !options.arrow;
    const natural = if (alone) @max(t.control_height, wide) else widthFor(t, (options.room orelse label_w) + wide, options.arrow);
    // In a flexible region it has no place yet: it takes its click now and is drawn where the
    // region puts it.
    const flexible = ui.flexible();
    const w = if (flexible) 0 else @min(if (options.width.rule == .fit) natural else ui_mod.immediateSize(options.width, natural, ui.available()), ui.available());
    // Drawn without state (a duplicate id), it is known by its place, as text is.
    const place_key = ui.placeKey();
    const rect: draw.Rect = if (flexible) .{} else ui.place(w, t.control_height);
    const now = ui.info.now;

    var shown: feel_mod.Shown = .{};
    var clicked = false;
    var ring = false;
    var key = place_key;
    var state: ?u32 = null;
    if (ui.claim(id, options.role, name)) |st| {
        key = id ^ paint_domain;
        state = @intCast((@intFromPtr(st) - @intFromPtr(ui.states.items.ptr)) / @sizeOf(ui_mod.WidgetState));
        if (!flexible) {
            st.rect = rect;
            ui.drawn(st);
        }
        st.enabled = options.enabled;
        st.focusable = options.enabled;
        st.value = options.value;
        const took = ui.clicked(id);
        if (options.enabled) {
            clicked = took;
            var on = ui.holds().on(id, true);
            on.held = on.held or options.held;
            st.at_press = options.at_press;
            st.feel.update(on, .of(t, ui.motion), now);
            ring = ui.focus == id and ui.focus_visible and ui.window_focused;
        } else {
            st.feel = .{};
        }
        shown = st.feel.shown(now);
    }

    if (flexible) {
        const span = ui.region.copy(ui.gpa, label) orelse {
            ui.fail(error.OutOfMemory);
            return clicked;
        };
        const face = ui.fonts.get(style.face);
        const lh = face.lineHeight(style.size);
        // As wide as it is elsewhere, and never so narrow that its label is cut.
        const node: layout.Node = .{ .w = options.width, .content = .{
            .w = natural,
            .min_w = if (options.shows != null) @min(natural, 2 * t.control_min_width) else @min(label_w + wide + sides(t, options.arrow), natural),
            .h = t.control_height,
            .baseline = (t.control_height - lh) / 2 + face.ascent(style.size),
        } };
        flex_mod.record(ui, node, .{ .button = .{
            .paint = paintPlaced,
            .key = key,
            .label = span,
            .label_w = label_w,
            .kind = options.kind,
            .enabled = options.enabled,
            .arrow = options.arrow,
            .symbol = options.symbol,
            .shown = shown,
            .ring = ring,
            .state = state,
        } });
        return clicked;
    }

    ui.list.element(key) catch {
        ui.fail(error.OutOfMemory);
        return clicked;
    };
    paint(ui, rect, label, label_w, options, shown, ring) catch ui.fail(error.OutOfMemory);
    return clicked;
}

/// Draws a button of a flexible region in the box it got: from here on input finds it there.
fn paintPlaced(ui: *Ui, rect: draw.Rect, b: *const flex_mod.Button) void {
    if (b.state) |i| {
        const st = &ui.states.items[i];
        st.rect = rect;
        // Its place in drawing order: what is on top, and Tab's order.
        st.order = ui.next_order;
        ui.next_order += 1;
        ui.drawn(st);
    }
    ui.list.element(b.key) catch return ui.fail(error.OutOfMemory);
    paint(ui, rect, ui.region.bytesOf(b.label), b.label_w, .{ .kind = b.kind, .enabled = b.enabled, .arrow = b.arrow, .symbol = b.symbol }, b.shown, b.ring) catch
        ui.fail(error.OutOfMemory);
}

/// How wide the button labelled `label` is where there is room: for placing it, or something beside or
/// behind it, before it is made.
pub fn widthOf(ui: *const Ui, label: []const u8) f32 {
    const t = ui.theme;
    return widthFor(t, text.measure(ui.fonts, .{ .face = ui.faces.button, .size = t.button.size }, label), false);
}

/// What a symbol takes before the words, with the gap.
fn symbolRoom(ui: *const Ui, symbol: ?draw.canvas.Image, label: []const u8) f32 {
    const i = symbol orelse return 0;
    return @as(f32, @floatFromInt(i.width)) / ui.info.scale.factor() + @as(f32, if (label.len == 0) 0 else symbol_gap);
}

/// How wide a button is around a label `label_w` wide, where there is room.
fn widthFor(t: *const theme_mod.Theme, label_w: f32, arrow: bool) f32 {
    return @max(label_w + sides(t, arrow), t.control_min_width);
}

/// How much wider it is than its label.
fn sides(t: *const theme_mod.Theme, arrow: bool) f32 {
    return if (arrow) arrow_pad + arrow_gap + arrow_size + arrow_pad else 2 * t.control_pad;
}

/// The colours a button shows: its kind's tokens mixed by hover and press, faded when disabled.
pub const Look = struct {
    fill: draw.Color,
    text: draw.Color,
    border: draw.Color,
    shadow: draw.Color,
};

/// The look of a button of `kind` at `hover` and `press` (each 0 to 1).
pub fn look(t: *const theme_mod.Theme, kind: Kind, enabled: bool, hover: f32, press: f32) Look {
    const c = switch (kind) {
        // A main action that can't be done yet is as quiet as the rest: grey letters don't read on a faded accent.
        .primary => if (enabled) t.primary else t.normal,
        .normal => t.normal,
        .plain => t.plain,
    };
    if (!enabled) return .{
        .fill = c.fill.fade(t.disabled_fill),
        .text = t.disabled_text,
        .border = c.border.fade(t.disabled_fill),
        .shadow = .transparent,
    };
    return shade(c, .{ .hover = hover, .press = press });
}

/// The look of an enabled button with the colours `c`, as far hovered and pressed as `shown`
/// says. For colours that aren't one of the theme's kinds, and for apps that draw their own.
pub fn shade(c: theme_mod.ButtonColors, shown: feel_mod.Shown) Look {
    const fill = mix(mix(c.fill, c.hover, shown.hover), c.pressed, shown.press);
    // A pressed button sits lower: its shadow tightens.
    return .{ .fill = fill, .text = c.text, .border = c.border, .shadow = c.shadow.fade(1 - 0.5 * shown.press) };
}

/// `t` of the way from `a` to `b`. A transparent end takes the other's colour, so a fade from
/// nothing doesn't pass through grey.
fn mix(a: draw.Color, b: draw.Color, t: f32) draw.Color {
    if (t <= 0) return a;
    if (t >= 1) return b;
    const from = if (a.isClear()) b.withAlpha(0) else a;
    const to = if (b.isClear()) a.withAlpha(0) else b;
    return from.mix(to, t);
}

fn paint(ui: *Ui, rect: draw.Rect, label: []const u8, label_w: f32, options: Options, shown: feel_mod.Shown, ring: bool) error{OutOfMemory}!void {
    const t = ui.theme;
    const l = look(t, options.kind, options.enabled, shown.hover, shown.press);
    const shadow: ?draw.Shadow = if (l.shadow.isClear()) null else .{ .dy = 1, .blur = 3, .color = l.shadow };
    try ui.list.box(rect, .{
        .radius = t.radius,
        .exponent = t.exponent,
        .fill = l.fill,
        .border = .{ .width = if (l.border.isClear()) 0 else 1, .color = l.border },
    }, shadow);

    // The label, centred; cut with "…" when the button is narrower than it.
    const before = symbolRoom(ui, options.symbol, label);
    if (label.len == 0 and !options.arrow) if (options.symbol) |image| {
        try symbolAt(ui, image, l.text, rect.x + (rect.w - before) / 2, rect);
        if (ring) try ring_mod.paint(ui, rect, t.radius, t.exponent);
        return;
    };
    const beside = sides(t, options.arrow) + before;
    const room = @max(rect.w - beside, 0);
    const style: text.Style = .{ .face = ui.faces.button, .size = t.button.size };
    const face = ui.fonts.get(style.face);
    // Asked the way the width was made: `label_w <= room` can be false by a rounding step in a
    // button made exactly wide enough, and cut "Reset" to "Res…" (variable fonts, 2026-12-12).
    const whole = label_w + beside <= rect.w;
    const x = before + (if (options.arrow) rect.x + arrow_pad else if (whole) rect.x + (rect.w - label_w - before) / 2 else rect.x + t.control_pad);
    if (options.symbol) |image| try symbolAt(ui, image, l.text, x - before, rect);
    const top = rect.y + (rect.h - face.lineHeight(style.size)) / 2;
    _ = try text.render.addMeasured(&ui.list, ui.fonts, style, x, top, l.text, label, label_w, if (whole) null else room);
    if (options.arrow) {
        const at: draw.Rect = .{ .x = rect.right() - arrow_pad - arrow_size, .y = rect.y + (rect.h - arrow_size) / 2, .w = arrow_size, .h = arrow_size };
        try ui.list.svg(at, .{ 10, 10 }, "M1.5 3.25l3.5 3.5l3.5-3.5", .{ .stroke = if (options.enabled) l.text.mix(l.fill.on(t.background), 0.25) else l.text, .stroke_width = 1.5 });
    }

    if (ring) try ring_mod.paint(ui, rect, t.radius, t.exponent);
}

/// A symbol in the colour of the words, in the middle from top to bottom.
fn symbolAt(ui: *Ui, image: draw.canvas.Image, ink: draw.Color, x: f32, rect: draw.Rect) error{OutOfMemory}!void {
    var i = image;
    i.ink = ink;
    const high = @as(f32, @floatFromInt(i.height)) / ui.info.scale.factor();
    try ui.list.image(.{ .rect = ui.onPixels(i, x, rect.y + (rect.h - high) / 2), .image = i });
}

test "a disabled button's look is faded, with no shadow" {
    const l = look(&theme_mod.Theme.dark, .primary, false, 1, 1);
    try std.testing.expect(l.fill.a < 1);
    try std.testing.expect(l.shadow.isClear());
    try std.testing.expect(l.text.eql(theme_mod.Theme.dark.disabled_text));
}

test "shade gives a theme's colours exactly at rest, hovered and pressed" {
    const t = &theme_mod.Theme.dark;
    for ([_]Kind{ .primary, .normal, .plain }, [_]theme_mod.ButtonColors{ t.primary, t.normal, t.plain }) |kind, c| {
        try std.testing.expect(shade(c, .{}).fill.eql(c.fill));
        try std.testing.expect(shade(c, .{ .hover = 1 }).fill.eql(c.hover));
        // Held, the pressed colour shows whether or not the hover tint has come in.
        try std.testing.expect(shade(c, .{ .hover = 0.3, .press = 1 }).fill.eql(c.pressed));
        try std.testing.expectEqual(look(t, kind, true, 0.4, 0.6), shade(c, .{ .hover = 0.4, .press = 0.6 }));
    }
}

test "a plain button's hover fades in from nothing without darkening" {
    const t = &theme_mod.Theme.dark;
    const half = look(t, .plain, true, 0.5, 0).fill;
    try std.testing.expectEqual(t.plain.hover.r, half.r);
    try std.testing.expect(half.a > 0 and half.a < t.plain.hover.a);
    try std.testing.expect(look(t, .plain, true, 0, 0).fill.isClear());
}

test "a button's label is placed and cut the same with its width measured once" {
    const harness = @import("testing.zig");
    const fonts_mod = @import("fonts.zig");
    const labels = [_][]const u8{ "", "OK", "Reset", "AVATAR To “Wävy”", "A label far too long for most of these" };
    const Buttons = struct {
        fn view(ui: *Ui, _: void) void {
            ui.column(.{ .pad = 7, .gap = 3 });
            defer ui.end();
            for (labels) |label| _ = button(ui, label, .{ .kind = .plain });
        }
    };
    var fonts: text.Fonts = .{};
    _ = try fonts.addVariable(fonts_mod.inter_variable, &.{.wght(400)});
    var want: draw.List = .init(std.testing.allocator);
    defer want.deinit();
    var cut: usize = 0;
    var nothing: usize = 0;
    for ([_]u32{ 20, 46, 52, 90, 137, 400 }) |width| {
        var h: harness.Harness = undefined;
        try h.init(std.testing.allocator, .{ .size = .{ width, 260 }, .fonts = &fonts });
        defer h.deinit();
        const t = h.ui.theme;
        const style: text.Style = .{ .face = h.ui.faces.button, .size = t.button.size };
        for ([_]f32{ 400, 800, 437, 400 }) |weight| {
            try fonts.vary(0, &.{.wght(weight)});
            const out = try h.frame(Buttons.view, {});
            // What each label is, worked out apart from `button`: measured again, then fitted.
            want.reset();
            for (labels) |label| {
                const rect = h.ui.find(.button, label).?.rect;
                try std.testing.expectEqual(@min(widthOf(&h.ui, label), @as(f32, @floatFromInt(width)) - 14), rect.w);
                const label_w = text.measure(&fonts, style, label);
                const whole = label_w + 2 * t.control_pad <= rect.w;
                const x = if (whole) rect.x + (rect.w - label_w) / 2 else rect.x + t.control_pad;
                const top = rect.y + (rect.h - fonts.get(style.face).lineHeight(style.size)) / 2;
                _ = try text.addText(&want, &fonts, style, x, top, t.plain.text, label, if (whole) null else @max(rect.w - 2 * t.control_pad, 0));
            }
            var n: usize = 0;
            for (out.list.commands.items) |*cmd| if (cmd.* == .text) {
                try std.testing.expect(n < want.commands.items.len);
                const other = &want.commands.items[n].text;
                n += 1;
                try std.testing.expectEqual(other.*, cmd.text);
                const words = out.list.textOf(&cmd.text);
                try std.testing.expectEqualStrings(want.textOf(other), words);
                if (std.mem.endsWith(u8, words, text.ellipsis)) cut += 1;
            };
            try std.testing.expectEqual(want.commands.items.len, n);
            nothing += labels.len - n;
        }
    }
    try std.testing.expect(cut > 10 and nothing > 0);
}

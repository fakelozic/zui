//! The toggle: a switch with its label, on or off, for a `bool` the app keeps.
//!
//! `_ = ui.toggle("Blur behind", &s.blur);` draws the label, then a switch after it whose knob is
//! at the right end while `s.blur` is true. The app owns the value: the toggle reads it every
//! build and flips it only when the person does, so a value the app changes itself shows at once,
//! and a redraw never writes it. The call returns true only in the build that flipped it.
//!
//! It acts like a button (button.zig): a press on it (the label too) and a release over it flip it,
//! as do Enter, and Space released while it has focus; a press dragged off, Escape, losing the
//! window's focus or a cancel flip nothing. Its states are distinct:
//!
//! - **on** (checked): the accent track (`theme.primary`) with the knob at the end. The knob
//!   slides there and the track's colour follows it (`look`; `theme.slide_ns`; reduced motion jumps). A
//!   change while it slides turns it round from where it is.
//! - **hover** and **held**: the track's hover and pressed colours, faded as a button's are.
//! - **focus**: a ring around the switch when the keyboard is on it.
//! - **disabled** (`toggleWith(..., .{ .enabled = false })`): faded, skipped by Tab, and a click on
//!   it does nothing (it still takes the click, so nothing behind it gets one).
//!
//! Its id is its label in the current scope; `.key` replaces the label in the id. In a flexible
//! region (`Ui.flex`) it is as wide as its label and switch, and in a narrow row its label is cut
//! with "…" before the switch shrinks; placed at once, it takes at most `Ui.available`.

const std = @import("std");
const draw = @import("draw");
const text = @import("text");
const ui_mod = @import("ui.zig");
const id_mod = @import("id.zig");
const theme_mod = @import("theme.zig");
const feel_mod = @import("feel.zig");
const flex_mod = @import("flex.zig");
const button_mod = @import("button.zig");
const ring_mod = @import("ring.zig");
const layout = @import("layout.zig");

const Ui = ui_mod.Ui;

/// How a toggle is made (`Ui.toggleWith`).
pub const Options = struct {
    /// Its id instead of the label, in the current scope: for a label that changes but should keep
    /// its state, or two toggles with one label.
    key: ?[]const u8 = null,
    /// False: drawn faded, and it never flips.
    enabled: bool = true,
    /// Draw its label before the switch. False still names it for queries: in a `Ui.setting`, which says it already.
    show_label: bool = true,
};

/// Ids of toggle elements in the draw list are the widget's id mixed with this.
const paint_domain: u64 = 0x746f_6767_6c65_0001;

/// A label this much wider than the room it has is still drawn whole: sizes made by adding and
/// taking away the same widths can differ by a rounding step (button.zig, 2026-12-12).
const slack: f32 = 0.01;

/// What `Ui.toggle` and `Ui.toggleWith` do.
pub fn toggle(ui: *Ui, name: []const u8, value: *bool, options: Options) bool {
    const t = ui.theme;
    const id = id_mod.of(ui.scopeId(), options.key orelse name);
    const label: []const u8 = if (options.show_label) name else "";
    const style = labelStyle(ui);
    const label_w = text.measure(ui.fonts, style, label);
    const flexible = ui.flexible();
    const place_key = ui.placeKey();
    const rect: draw.Rect = if (flexible) .{} else ui.place(@min(widthFor(t, label_w), ui.available()), t.control_height);
    const now = ui.info.now;

    var changed = false;
    var shown: feel_mod.Shown = .{};
    var ring = false;
    var key = place_key;
    var state: ?u32 = null;
    var knob: f32 = if (value.*) 1 else 0;
    if (ui.claim(id, .toggle, name)) |st| {
        key = id ^ paint_domain;
        state = @intCast((@intFromPtr(st) - @intFromPtr(ui.states.items.ptr)) / @sizeOf(ui_mod.WidgetState));
        if (!flexible) {
            st.rect = rect;
            ui.drawn(st);
        }
        st.enabled = options.enabled;
        st.focusable = options.enabled;
        // Taken even when disabled, so a click made before it was disabled doesn't wait forever.
        if (ui.clicked(id) and options.enabled) {
            value.* = !value.*;
            changed = true;
        }
        st.checked = value.*;
        const target: f32 = if (value.*) 1 else 0;
        if (st.fresh) st.slide.jump(target) else st.slide.set(target, ui.eventTime(), if (ui.motion) t.slide_ns else 0);
        knob = st.slide.value(now);
        if (options.enabled) {
            st.feel.update(ui.holds().on(id, true), .of(t, ui.motion), now);
            ring = ui.focus == id and ui.focus_visible and ui.window_focused;
        } else {
            st.feel = .{};
        }
        shown = st.feel.shown(now);
    }

    if (flexible) {
        const span = ui.region.copy(ui.gpa, label) orelse {
            ui.fail(error.OutOfMemory);
            return changed;
        };
        const face = ui.fonts.get(style.face);
        const dots = if (label.len == 0) 0 else @min(label_w, text.measure(ui.fonts, style, text.ellipsis));
        const node: layout.Node = .{ .content = .{
            .w = widthFor(t, label_w),
            .min_w = widthFor(t, dots),
            .h = t.control_height,
            .baseline = (t.control_height - face.lineHeight(style.size)) / 2 + face.ascent(style.size),
        } };
        flex_mod.record(ui, node, .{ .toggle = .{
            .paint = paintPlaced,
            .key = key,
            .label = span,
            .label_w = label_w,
            .knob = knob,
            .enabled = options.enabled,
            .shown = shown,
            .ring = ring,
            .state = state,
        } });
        return changed;
    }

    ui.list.element(key) catch {
        ui.fail(error.OutOfMemory);
        return changed;
    };
    paint(ui, rect, label, label_w, knob, options.enabled, shown, ring) catch ui.fail(error.OutOfMemory);
    return changed;
}

/// Draws a toggle of a flexible region in the box it got: from here on input finds it there.
fn paintPlaced(ui: *Ui, rect: draw.Rect, tg: *const flex_mod.Toggle) void {
    if (tg.state) |i| {
        const st = &ui.states.items[i];
        st.rect = rect;
        st.order = ui.next_order;
        ui.next_order += 1;
        ui.drawn(st);
    }
    ui.list.element(tg.key) catch return ui.fail(error.OutOfMemory);
    paint(ui, rect, ui.region.bytesOf(tg.label), tg.label_w, tg.knob, tg.enabled, tg.shown, tg.ring) catch
        ui.fail(error.OutOfMemory);
}

fn labelStyle(ui: *const Ui) text.Style {
    return .{ .face = ui.faces.body, .size = ui.theme.body.size };
}

/// How wide a toggle is with a label `label_w` wide (0: no label, no gap).
fn widthFor(t: *const theme_mod.Theme, label_w: f32) f32 {
    return if (label_w > 0) label_w + t.label_gap + t.switch_size[0] else t.switch_size[0];
}

/// How wide the toggle labelled `label` is where there is room.
pub fn widthOf(ui: *const Ui, label: []const u8) f32 {
    return widthFor(ui.theme, text.measure(ui.fonts, labelStyle(ui), label));
}

/// The colours a switch shows.
pub const Look = struct {
    /// The track.
    track: draw.Color,
    /// The track's edge.
    border: draw.Color,
    /// The knob.
    knob: draw.Color,
    /// The label.
    text: draw.Color,
};

/// The look of a switch whose knob is `knob` of the way on (0 to 1), hovered and pressed as far
/// as `shown` says: off and on mixed by where the knob is, so the colour follows the slide.
///
/// Not where the knob is darker than its track off and lighter on, as in the light theme: mixed, the two
/// would be equally light on the way, and the knob gone. There the colours change halfway, at once.
pub fn look(t: *const theme_mod.Theme, enabled: bool, knob: f32, shown: feel_mod.Shown) Look {
    const k = std.math.clamp(knob, 0, 1);
    const s: feel_mod.Shown = if (enabled) shown else .{};
    const off = button_mod.shade(t.track, s).fill;
    const on = button_mod.shade(t.primary, s).fill;
    const light = theme_mod.luminance;
    const crosses = k > 0 and k < 1 and (light(t.thumb) > light(off)) != (light(t.primary.text) > light(on));
    const c: f32 = if (!crosses) k else if (k < 0.5) 0 else 1;
    const l: Look = .{
        .track = blend(off, on, c),
        .border = blend(t.track.border, if (t.chosen_edge.isClear()) on else t.chosen_edge, c),
        .knob = blend(t.thumb, t.primary.text, c),
        .text = if (enabled) t.text else t.disabled_text,
    };
    if (enabled) return l;
    return .{ .track = l.track.fade(t.disabled_fill), .border = l.border.fade(t.disabled_fill), .knob = l.knob.fade(t.disabled_fill), .text = l.text };
}

/// `k` of the way from `a` to `b`, exactly `a` at 0 and `b` at 1.
pub fn blend(a: draw.Color, b: draw.Color, k: f32) draw.Color {
    if (!(k > 0)) return a;
    if (k >= 1) return b;
    return a.mix(b, k);
}

/// Where the switch of a toggle in `rect` is drawn.
pub fn switchRect(t: *const theme_mod.Theme, rect: draw.Rect) draw.Rect {
    const w = @min(t.switch_size[0], rect.w);
    const h = @min(t.switch_size[1], rect.h);
    return .{ .x = rect.right() - w, .y = rect.y + (rect.h - h) / 2, .w = w, .h = h };
}

fn paint(ui: *Ui, rect: draw.Rect, label: []const u8, label_w: f32, knob: f32, enabled: bool, shown: feel_mod.Shown, ring: bool) error{OutOfMemory}!void {
    const t = ui.theme;
    const l = look(t, enabled, knob, shown);
    // The label first, cut with "…" when it has less room than it needs.
    const sw = switchRect(t, rect);
    if (label.len > 0) {
        const room = @max(sw.x - t.label_gap - rect.x, 0);
        const style = labelStyle(ui);
        const top = rect.y + (rect.h - ui.fonts.get(style.face).lineHeight(style.size)) / 2;
        const whole = label_w <= room + slack;
        _ = try text.render.addMeasured(&ui.list, ui.fonts, style, rect.x, top, l.text, label, label_w, if (whole) null else room);
    }
    const round = sw.h / 2;
    try ui.list.box(sw, .{
        .radius = round,
        .exponent = 2,
        .fill = l.track,
        .border = .{ .width = 1, .color = l.border },
    }, null);
    const d = @max(sw.h - 2 * t.track_inset, 0);
    const travel = @max(sw.w - 2 * t.track_inset - d, 0);
    const k = std.math.clamp(knob, 0, 1);
    const knob_rect: draw.Rect = .{ .x = sw.x + t.track_inset + travel * k, .y = sw.y + t.track_inset, .w = d, .h = d };
    const shadow: ?draw.Shadow = if (enabled) .{ .dy = 1, .blur = 2, .color = .hexAlpha(0x000000, 0.25) } else null;
    try ui.list.box(knob_rect, .{ .radius = d / 2, .exponent = 2, .fill = l.knob }, shadow);
    if (ring) try ring_mod.paint(ui, sw, round, 2);
}

test "a toggle's look: off and on are the theme's track and accent, and a disabled one is faded" {
    const t = &theme_mod.Theme.dark;
    try std.testing.expect(look(t, true, 0, .{}).track.eql(t.track.fill));
    try std.testing.expect(look(t, true, 1, .{}).track.eql(t.primary.fill));
    try std.testing.expect(look(t, true, 1, .{ .press = 1 }).track.eql(t.primary.pressed));
    try std.testing.expect(look(t, true, 0, .{ .hover = 1 }).track.eql(t.track.hover));
    try std.testing.expect(look(t, true, 1, .{}).knob.eql(t.primary.text));
    try std.testing.expect(look(t, true, 0, .{}).knob.eql(t.thumb));
    const off = look(t, false, 1, .{ .hover = 1, .press = 1 });
    try std.testing.expect(off.track.a < 1 and off.text.eql(t.disabled_text));
    // Disabled ignores hover and press.
    try std.testing.expect(off.track.eql(t.primary.fill.fade(t.disabled_fill)));
}

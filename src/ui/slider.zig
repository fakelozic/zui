//! The slider: a number between two ends that is dragged along a rail, for an `f32` the app keeps.
//!
//! ```zig
//! _ = ui.slider("Volume", &s.volume, .{ .show = zui.ui.slider.percent });
//! _ = ui.slider("Corner size", &s.corner, .{ .max = 24, .step = 1, .show = zui.ui.slider.whole });
//! ```
//!
//! **The value is the app's.** `value.*` is read every build and written only when the person acts
//! on the slider; the call returns true in the build that changed it. A redraw never writes it: a
//! value outside the range shows at the nearer end and stays as it is until the person acts.
//!
//! **Input.** A press on the rail brings the thumb there and the drag goes on from it; a press on the
//! thumb moves nothing, and the thumb keeps its distance to the pointer. The drag goes on wherever the
//! pointer goes, until the release. Escape or a cancel puts back the value from before the press, as
//! does a slider that is disabled under the drag, unless the app has changed it since. A slider that is
//! no longer built just ends its drag, and the value stays as the drag left it. With the keyboard on
//! it, Left and Down make it less, Right and Up more, by one step (or a hundredth of the range),
//! Home and End go to the ends. The rules in full, also for numbers that make no sense, are in
//! slider_model.zig.
//!
//! While it is dragged the call returns true again and again. What is dear to do (writing a file) can
//! wait until `ui.find(.slider, "Volume").?.pressed` is false.
//!
//! **Looks.** The rail up to the thumb is the accent (`theme.primary`), the rest is the colour of a
//! track's edge. The thumb gets a soft ring under the pointer and a stronger one while it is held; the
//! keyboard's focus ring is around the thumb. A disabled slider is faded. Nothing slides by itself: the
//! thumb is where the value is, at once.
//!
//! **Size.** Its label, the rail (`theme.slider_width`), then the value if it is shown. `Options.width`
//! changes that: `.grow` for all there is, `.fixed(300)`. In a narrow place the rail gives way first,
//! down to half, then the label is cut with "…", then the rail again. The value has the room of the longer of the two ends', so
//! the rail stays still as the number changes.
//!
//! Its id is its label in the current scope, or `Options.key`. Queries: `Ui.find(.slider, label)`, whose
//! `Node.value` and `Node.fraction` say where it is and whose `rect` is the rail's.

const std = @import("std");
const draw = @import("draw");
const text = @import("text");
const Ui = @import("ui.zig").Ui;
const types = @import("types.zig");
const state_mod = @import("state.zig");
const id_mod = @import("id.zig");
const theme_mod = @import("theme.zig");
const feel_mod = @import("feel.zig");
const flex_mod = @import("flex.zig");
const ring_mod = @import("ring.zig");
const layout = @import("layout.zig");
const model = @import("slider_model.zig");

/// Writes a slider's value as words, into `buf` or as a text of its own ("Off").
pub const Words = fn (buf: []u8, value: f32) []const u8;

/// How a slider is made.
pub const Options = struct {
    /// The value at the left end.
    min: f32 = 0,
    /// The value at the right end.
    max: f32 = 1,
    /// The distance between the values it can take; null for any value. The right end can always be
    /// reached.
    step: ?f32 = null,
    /// Its id instead of the label, in the current scope.
    key: ?[]const u8 = null,
    /// False: drawn faded; it takes no focus and nothing changes the value.
    enabled: bool = true,
    /// Draw its label before the rail. False still names it for queries.
    show_label: bool = true,
    /// Write the value after the rail, in these words: `percent`, `whole`, or the app's own.
    show: ?*const Words = null,
    /// How wide all of it is. `.fit`: the rail as wide as the theme has it.
    width: types.Size = .fit,
};

/// A value from 0 to 1 as "80%".
pub fn percent(buf: []u8, value: f32) []const u8 {
    return std.mem.print(buf, "{d:.0}%", .{whole0(value * 100)}) catch "";
}

/// A value as a whole number: "12".
pub fn whole(buf: []u8, value: f32) []const u8 {
    return std.mem.print(buf, "{d:.0}", .{whole0(value)}) catch "";
}

/// Rounded, and never "-0".
fn whole0(v: f32) f32 {
    return @round(v) + 0;
}

/// The most bytes the words of a value have room for.
pub const max_words = 64;

/// Ids of slider elements in the draw list are the widget's id mixed with this.
const paint_domain: u64 = 0x736c_6964_6572_0001;

/// How much of the accent the glow round a thumb has while it is held, and how much of that under the pointer.
const glow_ink = 0.32;
const glow_hover = 0.6;
/// The shortest a rail gets where there is little room, in thumbs: less can't be aimed at.
const least_thumbs = 3;

/// What `Ui.slider` does.
pub fn slider(ui: *Ui, label: []const u8, value: *f32, options: Options) bool {
    const t = ui.theme;
    const id = id_mod.of(ui.scopeId(), options.key orelse label);
    const m: model.Model = .{ .min = options.min, .max = options.max, .step = options.step, .enabled = options.enabled };
    const flexible = ui.flexible();
    const place_key = ui.placeKey();

    var changed = false;
    var look: Look = .{ .fraction = 0, .enabled = options.enabled, .shown = .{}, .ring = false };
    var key = place_key;
    var state: ?u32 = null;
    if (ui.claim(id, .slider, label)) |st| {
        key = id ^ paint_domain;
        state = ui.indexOf(st);
        st.enabled = options.enabled;
        st.focusable = options.enabled;
        changed = act(ui, id, st, m, value);
        st.value = value.*;
        st.fraction = m.fraction(value.*);
        if (options.enabled) {
            // Held, it stays lit wherever the pointer is.
            const held = ui.active == id;
            st.feel.update(.{ .hovered = held or ui.holds().on(id, true).hovered, .held = held }, .of(t, ui.motion), ui.info.now);
            look.ring = ui.focus == id and ui.focus_visible and ui.window_focused;
        } else {
            st.feel = .{};
        }
        look.shown = st.feel.shown(ui.info.now);
    }
    look.fraction = m.fraction(value.*);

    const style = labelStyle(ui);
    var parts: Parts = .{ .label = if (options.show_label) label else "" };
    parts.label_w = text.measure(ui.fonts, style, parts.label);
    var buf: [max_words]u8 = undefined;
    if (options.show) |say| {
        var end_buf: [max_words]u8 = undefined;
        for (m.bounds() orelse .{ value.*, value.* }) |end| parts.words_room = @max(parts.words_room, text.measure(ui.fonts, style, say(&end_buf, end)));
        parts.words = say(&buf, value.*);
        parts.words_w = text.measure(ui.fonts, style, parts.words);
        parts.words_room = @ceil(@max(parts.words_room, parts.words_w));
    }

    const natural = widthOf(t, parts, t.slider_width);
    if (flexible) {
        const r = &ui.region;
        const label_at = r.copy(ui.gpa, parts.label);
        const words_at = r.copy(ui.gpa, parts.words);
        if (label_at == null or words_at == null) {
            ui.fail(error.OutOfMemory);
            return changed;
        }
        const face = ui.fonts.get(style.face);
        const dots = if (parts.label.len == 0) 0 else @min(parts.label_w, text.measure(ui.fonts, style, text.ellipsis));
        var least = parts;
        least.label_w = dots;
        const node: layout.Node = .{ .w = options.width, .content = .{
            .w = natural,
            .min_w = widthOf(t, least, least_thumbs * @max(t.slider_thumb, t.slider_rail)),
            .h = t.control_height,
            .baseline = (t.control_height - face.lineHeight(style.size)) / 2 + face.ascent(style.size),
        } };
        flex_mod.record(ui, node, .{ .slider = .{
            .paint = paintPlaced,
            .key = key,
            .label = label_at.?,
            .label_w = parts.label_w,
            .words = words_at.?,
            .words_w = parts.words_w,
            .words_room = parts.words_room,
            .fraction = look.fraction,
            .enabled = look.enabled,
            .shown = look.shown,
            .ring = look.ring,
            .state = state,
        } });
        return changed;
    }

    const room = ui.available();
    const wide = switch (options.width.rule) {
        .fit => @min(natural, room),
        .grow => room,
        .fixed => |v| v,
        .percent => |f| f * room,
    };
    const rect = ui.place(@min(@max(wide, options.width.min), options.width.max), t.control_height);
    show(ui, rect, key, state, parts, look);
    return changed;
}

/// What the person did to it since the last build. True when that changed the value.
///
/// Places are mapped with the rail of the frame on screen: it is what the pointer was aimed at.
fn act(ui: *Ui, id: id_mod.Id, st: *const state_mod.WidgetState, m: model.Model, value: *f32) bool {
    var changed = false;
    if (!m.enabled) {
        if (heldBy(ui, id)) |g| changed = g.cancel(value);
        ui.letGo(id);
        return changed;
    }
    const at: draw.Rect = if (st.hit) |h| h.rect else .{};
    const rail: model.Rail = .inside(at.x, at.w, ui.theme.slider_thumb);
    while (ui.sliderInput(id)) |in| switch (in) {
        .key => |k| {
            const what: model.Key = switch (k.key) {
                .left, .down => .decrease,
                .right, .up => .increase,
                .home => .home,
                .end => .end,
                else => continue,
            };
            changed = model.key(m, value, what, if (k.repeat) .repeated else .pressed) or changed;
        },
        .drag => |d| switch (d.phase) {
            .grab => {
                ui.sliding = null;
                const p = model.Gesture.press(m, rail, value, d.x) orelse continue;
                ui.sliding = .{ .id = id, .gesture = p.gesture };
                changed = p.changed or changed;
            },
            .move => if (heldBy(ui, id)) |g| {
                changed = g.move(m, rail, value, d.x) or changed;
            },
            .release => if (heldBy(ui, id)) |g| {
                changed = g.release(m, rail, value, d.x) or changed;
                ui.sliding = null;
            },
            .cancel => if (heldBy(ui, id)) |g| {
                changed = g.cancel(value) or changed;
                ui.sliding = null;
            },
        },
    };
    return changed;
}

fn heldBy(ui: *Ui, id: id_mod.Id) ?*model.Gesture {
    const s = if (ui.sliding) |*s| s else return null;
    return if (s.id == id) &s.gesture else null;
}

/// The words of a slider.
const Parts = struct {
    label: []const u8 = "",
    label_w: f32 = 0,
    /// The value in words, and how wide they are.
    words: []const u8 = "",
    words_w: f32 = 0,
    /// The room kept for them.
    words_room: f32 = 0,
};

/// What a slider shows besides its words.
const Look = struct {
    /// Where the thumb is, 0 to 1.
    fraction: f32,
    enabled: bool,
    shown: feel_mod.Shown,
    ring: bool,
};

fn labelStyle(ui: *const Ui) text.Style {
    return .{ .face = ui.faces.body, .size = ui.theme.body.size };
}

fn widthOf(t: *const theme_mod.Theme, p: Parts, rail: f32) f32 {
    return besides(t, p.label_w) + rail + besides(t, p.words_room);
}

/// What words `w` wide take away from the rail.
fn besides(t: *const theme_mod.Theme, w: f32) f32 {
    return if (w > 0) w + t.label_gap else 0;
}

/// Where a slider's parts go in its box.
pub const Arranged = struct {
    /// The room its label has.
    label_room: f32,
    /// The rail, as high as the control: the thumb stays inside, and a press on it counts.
    rail: draw.Rect,
    /// The value is shown: there is room for it.
    words: bool,
};

/// Shares `rect` out: the rail gives way to half of `Theme.slider_width`, then the label (down to
/// `label_min`), then the rail again, and where not even the thumb would fit, the value goes.
pub fn arrange(t: *const theme_mod.Theme, rect: draw.Rect, label_w: f32, label_min: f32, words_room: f32) Arranged {
    const tail = besides(t, words_room);
    var room = label_w;
    var wide = rect.w - besides(t, room) - tail;
    const short = t.slider_width / 2 - wide;
    if (short > 0) {
        const cut = @min(short, @max(room - label_min, 0));
        room -= cut;
        wide += cut;
    }
    const words = words_room > 0 and wide >= t.slider_thumb;
    if (!words) wide += tail;
    if (wide < t.slider_thumb and room > 0) {
        wide += besides(t, room);
        room = 0;
    }
    return .{
        .label_room = room,
        .rail = .{ .x = rect.x + besides(t, room), .y = rect.y, .w = @max(wide, 0), .h = rect.h },
        .words = words,
    };
}

/// Draws a slider of a flexible region in the box it got: from here on input finds it there.
fn paintPlaced(ui: *Ui, rect: draw.Rect, sl: *const flex_mod.Slider) void {
    ui.raiseState(sl.state);
    show(ui, rect, sl.key, sl.state, .{
        .label = ui.region.bytesOf(sl.label),
        .label_w = sl.label_w,
        .words = ui.region.bytesOf(sl.words),
        .words_w = sl.words_w,
        .words_room = sl.words_room,
    }, .{ .fraction = sl.fraction, .enabled = sl.enabled, .shown = sl.shown, .ring = sl.ring });
}

/// Draws it in `rect`, and gives the state the rail's place.
fn show(ui: *Ui, rect: draw.Rect, key: u64, state: ?u32, p: Parts, l: Look) void {
    const dots = if (p.label.len == 0) 0 else @min(p.label_w, text.measure(ui.fonts, labelStyle(ui), text.ellipsis));
    const a = arrange(ui.theme, rect, p.label_w, dots, p.words_room);
    if (state) |i| {
        const st = &ui.states.items[i];
        st.rect = a.rail;
        ui.drawn(st);
    }
    ui.list.element(key) catch return ui.fail(error.OutOfMemory);
    paint(ui, rect, a, p, l) catch ui.fail(error.OutOfMemory);
}

fn paint(ui: *Ui, rect: draw.Rect, a: Arranged, p: Parts, l: Look) error{OutOfMemory}!void {
    const t = ui.theme;
    const style = labelStyle(ui);
    const color = if (l.enabled) t.text else t.disabled_text;
    const top = rect.y + (rect.h - ui.fonts.get(style.face).lineHeight(style.size)) / 2;
    if (a.label_room > 0)
        _ = try text.render.addMeasured(&ui.list, ui.fonts, style, rect.x, top, color, p.label, p.label_w, flex_mod.Region.most(p.label_w, a.label_room));
    if (a.words)
        _ = try text.render.addMeasured(&ui.list, ui.fonts, style, rect.right() - p.words_w, top, color, p.words, p.words_w, null);

    const show_most: f32 = if (l.enabled) 1 else t.disabled_fill;
    if (!(a.rail.w > 0 and a.rail.h > 0)) return;
    const d = @max(@min(t.slider_thumb, @min(a.rail.w, a.rail.h)), 0);
    const centre = model.Rail.inside(a.rail.x, a.rail.w, d).centre(l.fraction);
    const mid = rect.y + rect.h / 2;
    const h = @min(t.slider_rail, a.rail.h);
    const line: draw.Rect = .{ .x = a.rail.x, .y = mid - h / 2, .w = a.rail.w, .h = h };
    try ui.list.box(line, .{ .radius = h / 2, .exponent = draw.circle_exponent, .fill = t.track.border.fade(show_most) }, null);
    const full: draw.Rect = .{ .x = line.x, .y = line.y, .w = centre - line.x, .h = h };
    const accent = if (t.chosen_edge.isClear()) t.primary.fill else t.chosen_edge;
    if (d == 0) {
        // No thumb: the rail itself is filled up to the value, and ends there in a straight line.
        if (full.w > 0) {
            try ui.list.pushClip(full);
            try ui.list.box(line, .{ .radius = h / 2, .exponent = draw.circle_exponent, .fill = accent.fade(show_most) }, null);
            try ui.list.popClip();
        }
        if (l.ring) try ring_mod.paint(ui, line, h / 2, draw.circle_exponent);
        return;
    }
    try ui.list.box(full, .{ .radius = h / 2, .exponent = draw.circle_exponent, .fill = accent.fade(show_most) }, null);

    const ground = t.background.withAlpha(1);
    const thumb: draw.Rect = .{ .x = centre - d / 2, .y = mid - d / 2, .w = d, .h = d };
    const glow = @max(l.shown.hover * glow_hover, l.shown.press);
    if (glow > 0) {
        const halo = thumb.inset(-t.slider_glow * glow);
        try ui.list.box(halo, .{ .radius = halo.w / 2, .exponent = draw.circle_exponent, .fill = accent.fade(glow_ink * glow) }, null);
    }
    const shadow: ?draw.Shadow = if (l.enabled) t.knob_shadow else null;
    try ui.list.box(thumb, .{
        .radius = d / 2,
        .exponent = draw.circle_exponent,
        // Solid when it is faded too: the rail is behind it.
        .fill = ground.mix(.white, show_most),
        .border = .{ .width = t.border_width, .color = ground.mix(t.track.border.withAlpha(1), show_most) },
    }, shadow);
    if (l.ring) try ring_mod.paint(ui, thumb, d / 2, draw.circle_exponent);
}

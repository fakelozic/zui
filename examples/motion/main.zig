//! motion: three kinds of movement in one small window. A selection that slides and can change its
//! mind half way, a puck to drag and throw along a rail, and a card whose parts come in one after
//! the other. "Reduce motion" turns all of it off, also in the middle.
//!
//! `zig build examples` builds it into zig-out/bin/motion; run it inside a Wayland session.
//! `zig build motion-replay -- --script reversal --at 73 --png out.png --trace -` plays the same view
//! headless and shows any instant (replay.zig). docs/concepts/motion.md walks through it.

const std = @import("std");
const zui = @import("zui");

const draw = zui.draw;
const motion = zui.motion;
const ms = motion.ms;

/// std's per-thread signal stack is 256 KiB of resident memory by default; 128 KiB still prints
/// a whole stack trace (examples/hello says how this was measured).
pub const std_options: std.Options = .{ .signal_stack_size = 1 << 17 };

/// The window's size to start with.
pub const size: [2]u32 = .{ 560, 420 };

const Preset = struct {
    label: []const u8,
    spring: motion.Spring,
    icon: []const [2]f32,
};

/// The spring used to slide the selection, with a small gesture drawn beside its name.
pub const presets = [_]Preset{
    .{ .label = "Smooth", .spring = .smooth, .icon = &.{
        .{ 1, 15 }, .{ 4, 14.8 }, .{ 6, 14.2 }, .{ 8, 13 }, .{ 10, 10.7 }, .{ 12, 7.3 },
        .{ 14, 5 }, .{ 16, 3.8 }, .{ 18, 3.2 }, .{ 21, 3 },
    } },
    .{ .label = "Snappy", .spring = .snappy, .icon = &.{
        .{ 1, 14 }, .{ 6, 14 }, .{ 7.5, 13.5 }, .{ 9, 11 }, .{ 12, 2 }, .{ 15, 7 }, .{ 17, 6 }, .{ 21, 6 },
    } },
    .{ .label = "Bouncy", .spring = .bouncy, .icon = &.{
        .{ 1, 15 },    .{ 2, 9.5 },    .{ 3, 6 },     .{ 4, 4 },   .{ 5.5, 3 },   .{ 7, 4 },   .{ 8, 6 },     .{ 9, 9.5 }, .{ 10, 15 },
        .{ 11.5, 10 }, .{ 13.5, 8.5 }, .{ 15.5, 10 }, .{ 17, 15 }, .{ 18, 12.5 }, .{ 19, 12 }, .{ 20, 12.5 }, .{ 21, 15 },
    } },
};

/// Everything the window remembers. The tracks are the app's: zui keeps none of it.
pub const State = struct {
    /// The item chosen.
    item: usize = 0,
    /// Where the selection is, logical pixels from the first item.
    selection: motion.Track = .{ .tolerance = .pixels },
    /// Where the puck is, logical pixels from the rail's start.
    puck: motion.Track = .{ .spring = .smooth, .tolerance = .pixels },
    /// Where the puck was when it was taken hold of.
    held_from: f32 = 0,
    /// When the card was last played, or null: it has always been there.
    played: ?u64 = null,
};

/// Opens the window; returns when it is closed.
pub fn main(init: std.process.Init) !void {
    var state: State = .{};
    try zui.run(init, State, &state, .{
        .app_id = "io.github.fakelozic.motion",
        .title = "Motion",
        .size = size,
        .min_size = .{ 500, 420 },
        .view = view,
    });
}

const pad = 32;

/// Draws the window for where everything is at `ui.time()`.
pub fn view(ui: *zui.Ui, s: *State) void {
    ui.column(.{ .pad = pad });
    defer ui.end();
    selection(ui, s);
    space(ui, 18);
    rail(ui, s);
    space(ui, 28);
    card(ui, s);
    space(ui, 20);
    ui.row(.{ .gap = 8 });
    defer ui.end();
    if (ui.button("Play card", .{ .kind = .primary })) s.played = ui.eventTime();
    if (ui.button("Throw puck", .{})) throw(ui, s);
    if (ui.button(if (ui.motion) "Reduce motion" else "Allow motion", .{ .key = "motion" })) ui.setMotion(!ui.motion);
}

// ── the selection ────────────────────────────────────────────────────────────────────────────────

// shows: Ui.animate Track Spring.snappy Tolerance.pixels
// snippet: selection
/// Each choice demonstrates its spring on the way to the new position.
fn selection(ui: *zui.Ui, s: *State) void {
    const row = ui.place(@min(ui.available(), 496), 46);
    const inside = row.inset(5);
    const width = inside.w / presets.len;
    const chosen = s.item;
    s.selection.spring = presets[chosen].spring;
    const x = ui.animate(&s.selection, @as(f32, @floatFromInt(chosen)) * width);
    highlight(ui, row, inside, width, x);
    for (presets, 0..) |preset, i| {
        const left = inside.x + @as(f32, @floatFromInt(i)) * width;
        const slot: draw.Rect = .{ .x = left, .y = inside.y, .w = width, .h = inside.h };
        if (presetButton(ui, preset, slot, i == chosen)) s.item = i;
    }
}
// end-snippet

fn highlight(ui: *zui.Ui, row: draw.Rect, inside: draw.Rect, width: f32, x: f32) void {
    const t = ui.theme;
    box(ui, "trough", row, .{
        .radius = 16,
        .exponent = 2.6,
        .fill = t.background.mix(t.normal.fill, 0.65),
        .border = .{ .width = 1, .color = t.normal.border },
    }, null);
    // At either end an overshoot compresses the pill against the rim.
    const left = @max(0, x);
    const right = @min(inside.w, x + width);
    const pill: draw.Rect = .{ .x = inside.x + left, .y = inside.y, .w = @max(0, right - left), .h = inside.h };
    box(ui, "chosen", pill, .{
        .radius = 11,
        .exponent = 2.6,
        .fill = t.normal.fill.mix(t.focus, 0.16),
        .border = .{ .width = 1, .color = t.focus.withAlpha(0.38) },
    }, null);
}

/// Use the button's input and fades. Only the icon and type change on hover so there is
/// never a second selection behind the pointer.
fn presetButton(ui: *zui.Ui, p: Preset, slot: draw.Rect, selected: bool) bool {
    const id = zui.ui.id.of(ui.scopeId(), p.label);
    const st = ui.claim(id, .button, p.label) orelse return false;
    st.rect = slot;
    st.focusable = true;
    st.feel.update(ui.holds().on(id, true), .of(ui.theme, ui.motion), ui.time());
    const shown = st.feel.shown(ui.time());
    const clicked = ui.clicked(id);
    const t = ui.theme;
    const ink = if (selected) t.text else t.dim.mix(t.text, shown.hover);
    const accent = if (selected) t.focus else t.dim.mix(t.focus, shown.hover);
    const style: zui.text.Style = .{ .face = if (selected) ui.faces.heading else ui.faces.button, .size = 14 };
    const label_w = zui.text.measure(ui.fonts, style, p.label);
    const x = slot.x + (slot.w - label_w - 31) / 2;
    const cy = slot.y + slot.h / 2 + shown.press;
    element(ui, p.label);
    ui.list.path(.{ .x = x, .y = cy - 9, .w = 22, .h = 18 }, .{ 22, 18 }, &.{p.icon}, .{
        .stroke = accent,
        .stroke_width = 2,
    }) catch |e| ui.fail(e);
    const top = cy - ui.fonts.get(style.face).lineHeight(style.size) / 2;
    _ = zui.text.addText(&ui.list, ui.fonts, style, x + 31, top, ink, p.label, null) catch |e| ui.fail(e);
    if (ui.focus == id and ui.focus_visible and ui.window_focused) {
        ui.list.box(slot, .{
            .radius = 11,
            .exponent = 2.6,
            .border = .{ .width = t.focus_width, .color = t.focus },
        }, null) catch |e| ui.fail(e);
    }
    return clicked;
}

// ── the puck ─────────────────────────────────────────────────────────────────────────────────────

const puck = 36;
/// How far the puck can go.
pub const rail_length = 496 - puck;

// shows: Ui.handle Ui.dragged Ui.followWithin Ui.eventTime Track.fling Track.stop Track.jump Handle Drag
// snippet: drag
/// A puck on a rail: drag it, throw it, catch it.
fn rail(ui: *zui.Ui, s: *State) void {
    const at = ui.place(rail_length + puck, puck);
    box(ui, "rail", .{ .x = at.x, .y = at.y + puck / 2 - 2, .w = at.w, .h = 4 }, .{ .radius = 2, .fill = ui.theme.normal.border }, null);

    const knob = ui.handle("puck", .{ .x = at.x + s.puck.value(ui.time()), .y = at.y, .w = puck, .h = puck });
    while (ui.dragged(knob)) |d| switch (d.phase) {
        // Caught: it stops where it was at that moment.
        .grab => {
            s.puck.stop(ui.eventTime());
            s.held_from = s.puck.value(ui.eventTime());
        },
        .move => s.puck.jump(std.math.clamp(s.held_from + d.dx, 0, rail_length)) catch unreachable, // finite
        // Thrown with the hand's speed.
        .release => s.puck.fling(d.velocity[0], .{}, ui.eventTime()) catch unreachable, // finite
        // Taken away (Escape, or the compositor): back to where it was.
        .cancel => s.puck.to(s.held_from, ui.eventTime()) catch unreachable, // finite
    };
    // Slowing down, or past an end and on its way back.
    const x = ui.followWithin(&s.puck, 0, rail_length).value;
    box(ui, "puck", .{ .x = at.x + x, .y = at.y, .w = puck, .h = puck }, .{
        .radius = puck / 2,
        .exponent = 2,
        .fill = if (knob.held) ui.theme.primary.pressed else if (knob.hovered) ui.theme.primary.hover else ui.theme.primary.fill,
    }, .{ .dy = 3, .blur = 10, .color = .hexAlpha(0x000000, 0.4) });
}
// end-snippet

/// Throws the puck towards the end further away, hard enough to reach it.
fn throw(ui: *zui.Ui, s: *State) void {
    const left = s.puck.value(ui.eventTime()) < rail_length / 2;
    s.puck.fling(if (left) 1500 else -1500, .{}, ui.eventTime()) catch unreachable; // finite
}

// ── the card ─────────────────────────────────────────────────────────────────────────────────────

// shows: Part Part.overlap Part.after Part.stagger Curve.Custom Ui.progress
// snippet: timeline
/// The card rises, the title follows before it is there, then the bars grow one after the other.
pub const rise: motion.Part = .{ .length = ms(260) };
const title = rise.overlap(ms(120), ms(200));
const bar = title.overlap(ms(80), ms(300));
const bar_step = ms(45);
/// A second after the last bar, the star pops in. Until then nothing moves and nothing is drawn.
pub const star: motion.Part = .{ .start = bar.stagger(rain.len - 1, bar_step).end() + ms(1000), .length = ms(320), .curve = back };

/// How far a part has got: all the way, for a card that was never played.
fn progress(ui: *zui.Ui, part: motion.Part, played: ?u64) f32 {
    return if (played) |origin| ui.progress(part, origin) else 1;
}
// end-snippet

/// Goes a little too far, then comes back.
const back: motion.Curve = .{ .custom = .{ .value = backValue, .slope = backSlope } };

fn backValue(t: f64) f64 {
    const u = t - 1;
    return 1 + 2.7 * u * u * u + 1.7 * u * u;
}

fn backSlope(t: f64) f64 {
    const u = t - 1;
    return 8.1 * u * u + 3.4 * u;
}

const rain = [_]f32{ 0.35, 0.8, 0.55, 1, 0.25, 0.6, 0.45 };

/// Everything about the card that changes as it rises, from one value.
const Look = struct { lift: f32, fill: draw.Color, border: draw.Color };

fn card(ui: *zui.Ui, s: *State) void {
    const t = ui.theme;
    const in = progress(ui, rise, s.played);
    const look = motion.mix(
        Look{ .lift = 28, .fill = t.normal.fill.withAlpha(0), .border = t.normal.border.withAlpha(0) },
        Look{ .lift = 0, .fill = t.normal.fill, .border = t.normal.border },
        in,
    );
    const place = ui.place(496, 160);
    const r: draw.Rect = .{ .x = place.x, .y = place.y + look.lift, .w = place.w, .h = place.h };
    box(ui, "card", r, .{ .radius = 14, .fill = look.fill, .border = .{ .width = 1, .color = look.border } }, .{
        .dy = 2,
        .blur = 12,
        .color = .{ .r = 0, .g = 0, .b = 0, .a = 0.25 * in },
    });

    const shown = progress(ui, title, s.played);
    element(ui, "title");
    _ = zui.text.addText(&ui.list, ui.fonts, .{ .face = ui.faces.heading, .size = 17 }, r.x + 20 + (1 - shown) * 12, r.y + 18, t.text.fade(shown), "Rain this week", null) catch |e| ui.fail(e);

    for (rain, 0..) |amount, i| {
        const grown = progress(ui, bar.stagger(i, bar_step), s.played);
        const h = 84 * amount * grown;
        if (h < 1) continue;
        var key: [4]u8 = "bar0".*;
        key[3] += @intCast(i);
        box(ui, &key, .{ .x = r.x + 20 + @as(f32, @floatFromInt(i)) * 42, .y = r.y + 140 - h, .w = 30, .h = h }, .{ .radius = 5, .fill = t.focus }, null);
    }
    pop(ui, progress(ui, star, s.played), r.x + r.w - 72, r.y + 80);
}

// shows: Pose Pose.transform Transform.apply bounds mix
// snippet: transform
/// A star around (`x`, `y`) that turns and grows into place: `p` goes from 0 to 1, and past it.
fn pop(ui: *zui.Ui, p: f32, x: f32, y: f32) void {
    if (p <= 0) return;
    const hidden: motion.Pose = .{ .x = x, .y = y, .angle = -2.4, .scale_x = 0, .scale_y = 0 };
    const placed: motion.Pose = .{ .x = x, .y = y };
    const t = motion.mix(hidden, placed, p).transform();
    var points: [10][2]f32 = undefined;
    for (&points, 0..) |*point, i| {
        const angle = @as(f32, @floatFromInt(i)) * std.math.pi / 5.0;
        const out: f32 = if (i % 2 == 0) 34 else 15;
        point.* = t.apply(.{ @sin(angle) * out, -@cos(angle) * out });
    }
    // A path is drawn in a box, and the box is what is redrawn: the smallest around its points.
    const b = motion.bounds(&points);
    for (&points) |*point| point.* = .{ point[0] - b[0], point[1] - b[1] };
    element(ui, "star");
    ui.list.path(.{ .x = b[0], .y = b[1], .w = b[2], .h = b[3] }, .{ b[2], b[3] }, &.{&points}, .{ .fill = .hex(0xf2b63c) }) catch |e| ui.fail(e);
}
// end-snippet

// ── drawing ──────────────────────────────────────────────────────────────────────────────────────

/// Starts something drawn on its own: zui redraws where it was and where it is when it changes.
fn element(ui: *zui.Ui, name: []const u8) void {
    ui.list.element(zui.ui.id.of(ui.scopeId(), name)) catch |e| ui.fail(e);
}

fn box(ui: *zui.Ui, name: []const u8, rect: draw.Rect, style: draw.BoxStyle, shadow: ?draw.Shadow) void {
    element(ui, name);
    ui.list.box(rect, style, shadow) catch |e| ui.fail(e);
}

fn space(ui: *zui.Ui, height: f32) void {
    _ = ui.place(0, height);
}

test {
    _ = @import("tests.zig");
    _ = @import("replay.zig");
}

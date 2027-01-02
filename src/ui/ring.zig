//! The focus ring: around the control the keyboard is on, and never out of sight.
//!
//! With room around the control the ring lies outside it, past a small gap (`Theme.focus_width`,
//! `Theme.focus_gap`). Where the window or a clip would cut it off, that side moves inwards, over
//! the control's own edge if it must, and the gap goes with it as a line of the window's colour. The
//! two lines are at least 3:1 apart whatever the control is filled with, so the ring shows on a blue
//! button as it does on the window.

const std = @import("std");
const draw = @import("draw");
const Ui = @import("ui.zig").Ui;

/// Draws the ring of a control at `rect`, whose corners are `radius` and `exponent`. After everything else of it.
pub fn paint(ui: *Ui, rect: draw.Rect, radius: f32, exponent: f32) error{OutOfMemory}!void {
    const t = ui.theme;
    const out = t.focus_gap + t.focus_width;
    const whole = rect.inset(-out);
    const round = draw.corner.around(radius, out, exponent);
    const wanted = whole.snap(ui.info.scale);
    const seen = wanted.meet(ui.clipNow());
    if (!std.meta.eql(seen, wanted)) return withinSeen(ui, whole, seen, round, exponent, t.focus_gap, t.background);
    try ui.list.box(whole, .{ .radius = round, .exponent = exponent, .border = .{ .width = t.focus_width, .color = t.focus } }, null);
}

/// Draws a ring along the inside of `whole`, or of what the window and the clips let show of it, and a line of
/// `between` along its own inside, `gap` wide (a pixel at least): what the ring is told from.
pub fn within(ui: *Ui, whole: draw.Rect, radius: f32, exponent: f32, gap: f32, between: draw.Color) error{OutOfMemory}!void {
    try withinSeen(ui, whole, whole.snap(ui.info.scale).meet(ui.clipNow()), radius, exponent, gap, between);
}

fn withinSeen(ui: *Ui, whole: draw.Rect, seen: draw.DeviceRect, radius: f32, exponent: f32, gap: f32, between: draw.Color) error{OutOfMemory}!void {
    const t = ui.theme;
    const scale = ui.info.scale;
    if (seen.isEmpty()) return;
    // On whole pixels, so that the two lines touch at every scale.
    const at: draw.Rect = .fromCorners(scale.fromDevice(seen.x0), scale.fromDevice(seen.y0), scale.fromDevice(seen.x1), scale.fromDevice(seen.y1));
    const width = scale.line(t.focus_width) / scale.factor();
    const inner = at.inset(width);
    // As round as the ring is where the most cut side is now.
    const cut = @max(@max(at.x - whole.x, whole.right() - at.right()), @max(at.y - whole.y, whole.bottom() - at.bottom()));
    const round = draw.corner.inside(radius, cut, exponent);
    if (inner.w > 0 and inner.h > 0)
        try ui.list.box(inner, .{ .radius = draw.corner.inside(round, width, exponent), .exponent = exponent, .border = .{ .width = @max(gap, draw.Border.hairline), .color = between.withAlpha(1) } }, null);
    try ui.list.box(at, .{ .radius = round, .exponent = exponent, .border = .{ .width = width, .color = t.focus } }, null);
}

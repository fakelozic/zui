//! What the text field (text_field.zig) and the one with several lines (text_area.zig) have in common: how they look, what the keys,
//! the pointer and the clipboard do, and what the app is told. Where a letter is, is theirs.

const std = @import("std");
const draw = @import("draw");
const text = @import("text");
const Ui = @import("ui.zig").Ui;
const types = @import("types.zig");
const event = @import("event.zig");
const drag_mod = @import("drag.zig");
const theme_mod = @import("theme.zig");

const Id = @import("id.zig").Id;

/// The colours and corners of a text field.
pub const Look = struct {
    /// The words, and the caret.
    text: draw.Color = .transparent,
    /// The hint.
    hint: draw.Color = .transparent,
    /// Behind what is picked.
    picked: draw.Color = .transparent,
    /// The box. Transparent for none: the app draws its own.
    fill: draw.Color = .transparent,
    edge: draw.Border = .{},
    /// The edge while typing goes there.
    edge_on: draw.Border = .{},
    radius: f32 = 0,
    exponent: f32 = draw.g2_exponent,

    /// The theme's.
    pub fn of(t: *const theme_mod.Theme) Look {
        return .{
            .text = t.text,
            .hint = t.dim,
            .picked = t.primary.fill.withAlpha(picked_cover),
            .fill = t.normal.fill,
            .edge = .{ .width = t.border_width, .color = t.track.border },
            .edge_on = .{ .width = t.focus_width, .color = t.focus },
            .radius = t.radius,
            .exponent = t.exponent,
        };
    }
};

/// What the person did with it since the last build.
pub const Said = struct {
    /// The words are others now.
    changed: bool = false,
    /// Typing goes there.
    focused: bool = false,
    /// A key it has no use for: Enter, Escape, Up or Down. One at a time, in order with what is typed: what comes
    /// after it waits for the next build.
    key: ?event.KeyEvent = null,

    /// Enter was pressed, not held.
    pub fn entered(s: Said) bool {
        return s.pressed(.enter);
    }

    /// This key was pressed, not held.
    pub fn pressed(s: Said, key: event.Key) bool {
        const k = s.key orelse return false;
        return k.key == key and !k.repeat;
    }
};

/// What a key does to a line of text. True: it was for the line, also when nothing changed. False: it means
/// something to someone else (Enter, Escape, Up, Down, the clipboard's), or nothing.
pub fn edit(f: *text.Field, gpa: std.mem.Allocator, k: event.KeyEvent) bool {
    return editLine(f, gpa, k, text.direction(f.text()) == .rtl);
}

/// `edit` for a line that is known to run from the right, or not.
pub fn editLine(f: *text.Field, gpa: std.mem.Allocator, k: event.KeyEvent, turned: bool) bool {
    if (!k.down or k.mods.alt or k.mods.super) return false;
    const step: text.field.Step = if (k.mods.ctrl) .word else .letter;
    // Where the line runs from the right (`turned`), as Arabic does, what comes next is on the left.
    switch (k.key) {
        .left => f.move(if (turned) .on else .back, step, k.mods.shift),
        .right => f.move(if (turned) .back else .on, step, k.mods.shift),
        .home => f.move(.back, .all, k.mods.shift),
        .end => f.move(.on, .all, k.mods.shift),
        .backspace => f.erase(gpa, .back, step),
        .delete => f.erase(gpa, .on, step),
        .select_all => f.pickAll(),
        .undo => _ = f.undo(gpa),
        .redo => _ = f.redo(gpa),
        else => return false,
    }
    return true;
}

/// Logical pixels: one device pixel on a usual screen, two on a sharp one.
pub const caret_width: f32 = 1;

/// How fast the text comes along with a pointer held beyond an end: logical pixels a second for each one it is
/// beyond, and the least.
const pull: f32 = 10;
const pull_least: f32 = 60;

/// How much of the accent lies behind picked words: they are read through it.
const picked_cover = 0.45;
/// How much of that is left in a window that isn't in use.
pub const picked_away = 0.5;

/// What the pointer does in a field.
pub const Press = struct {
    held: bool = false,
    clicks: drag_mod.Clicks = .{},
    /// Where the pointer is now.
    now: [2]f32 = .{ 0, 0 },
    /// What two clicks or three picked.
    first: [2]usize = .{ 0, 0 },
    /// The last frame it pulled the text along; 0: it doesn't.
    pulled: u64 = 0,

    /// It went down. Gives how many clicks that are: 1 to 3.
    pub fn grab(p: *Press, d: *const drag_mod.Drag) u8 {
        p.* = .{ .held = true, .clicks = p.clicks.with(d), .now = .{ d.x, d.y } };
        return p.clicks.count;
    }

    /// Picks the piece that two clicks or three are on.
    pub fn take(p: *Press, f: *text.Field, piece: [2]usize) void {
        p.first = piece;
        f.place(piece[0], false);
        f.place(piece[1], true);
    }

    /// Picks from that piece to the one the pointer is on now, both whole.
    pub fn stretch(p: *const Press, f: *text.Field, piece: [2]usize) void {
        const back = piece[0] < p.first[0];
        f.place(if (back) p.first[1] else p.first[0], false);
        f.place(if (back) piece[0] else @max(piece[1], p.first[1]), true);
    }

    /// How far the text comes along in this frame, for a pointer `over` beyond it: nothing in the first one. Asks for the next.
    pub fn pullBy(p: *Press, ui: *Ui, over: f32) f32 {
        const now = ui.info.now;
        // After a frame that took long it goes on, and doesn't jump.
        const since = if (p.pulled == 0) 0 else @min(now -| p.pulled, 50 * std.time.ns_per_ms);
        p.pulled = now;
        ui.request(.frame);
        return std.math.copysign(@max(@abs(over) * pull, pull_least), over) * @as(f32, @floatFromInt(since)) / std.time.ns_per_s;
    }
};

/// A field that has its turn: what both keep in the same way.
pub const Turn = struct {
    ui: *Ui,
    id: Id,
    field: *text.Field,
    press: *Press,
    /// The person picked words that the middle button doesn't know of yet.
    fresh: *bool,
    /// Nothing is copied out of it.
    secret: bool = false,

    /// Takes all that came since the last build, in order, and gives the key that is the app's. `at` is the field's own side:
    ///
    /// - `drag(d)`, `pullAlong()`: the pointer.
    /// - `key(k)`: true if the key was for the words.
    /// - `aim(point)`: puts the caret there.
    /// - `wrote()`: the words were changed where the caret is.
    /// - `settle()`: the next thing that comes is for the words as they are now.
    pub fn serve(t: Turn, at: anytype) error{OutOfMemory}!?event.KeyEvent {
        const ui = t.ui;
        try at.settle();
        if (ui.takePasted(t.id)) |words| {
            t.field.paste(ui.gpa, words);
            if (t.secret) std.crypto.secureZero(u8, ui.clip.pasted.items);
            at.wrote();
            try at.settle();
        }
        const left: ?event.KeyEvent = while (ui.clip.wants == .nothing) {
            // One wish at a time, so that each finds the clipboard as the last one left it.
            switch (ui.fieldInput(t.id) orelse break null) {
                .drag => |d| {
                    at.drag(d);
                    // Once, when it is over.
                    if (d.phase == .release) t.fresh.* = true;
                    t.hand();
                },
                .typed => |typed| {
                    // Two clicks with something typed in between are two.
                    if (!t.press.held) t.press.clicks = .{};
                    switch (typed) {
                        .text => |words| {
                            t.field.put(ui.gpa, words);
                            at.wrote();
                        },
                        .key => |k| if (at.key(k)) {
                            if (k.mods.shift or k.key == .select_all) t.fresh.* = true;
                        } else if (!t.clipKey(k, at)) break k,
                    }
                },
            }
            try at.settle();
        } else null;
        t.hand();
        if (ui.middlePress(t.id)) |point| {
            t.press.* = .{ .now = point };
            at.aim(point);
            t.ask(.paste_picked);
        }
        at.pullAlong();
        return left;
    }

    /// Copy, cut and paste. False for any other key.
    fn clipKey(t: Turn, k: event.KeyEvent, at: anytype) bool {
        switch (k.key) {
            .copy, .cut => if (t.field.picked().len > 0 and !t.secret) {
                if (t.ui.clip.copy(t.ui.gpa, t.field.picked(), .copy) and k.key == .cut) {
                    t.field.put(t.ui.gpa, "");
                    at.wrote();
                }
            },
            .paste => t.ask(.paste),
            else => return false,
        }
        return true;
    }

    fn ask(t: Turn, what: @FieldType(@import("clip.zig").Clip, "wants")) void {
        t.ui.clip.wants = what;
        t.ui.clip.field = t.id;
    }

    /// Hands on what was picked, for the middle button: once the picking is over, so not while the button or Shift is held.
    /// Never a password.
    fn hand(t: Turn) void {
        const clip = &t.ui.clip;
        if (!t.fresh.* or t.press.held or clip.wants != .nothing) return;
        clip.later = t.ui.mods.shift;
        if (clip.later) return;
        t.fresh.* = false;
        const words = t.field.picked();
        if (words.len > 0 and clip.middle and !t.secret) _ = clip.copy(t.ui.gpa, words, .pick);
    }
};

/// How wide a field is that is placed at once.
pub fn widthIn(ui: *Ui, width: types.Size) f32 {
    const room = ui.available();
    const v = switch (width.rule) {
        .fit => @min(ui.theme.field_width, room),
        .grow => room,
        .fixed => |v| v,
        .percent => |part| part * room,
    };
    return @min(@max(v, width.min), width.max);
}

/// Draws the box a field's words stand in. `shows` fades one that is disabled.
pub fn box(list: *draw.List, rect: draw.Rect, l: *const Look, typing: bool, shows: f32) error{OutOfMemory}!void {
    var edge = if (typing) l.edge_on else l.edge;
    edge.color = edge.color.fade(shows);
    if (!l.fill.isClear() or edge.width > 0)
        try list.box(rect, .{ .radius = l.radius, .exponent = l.exponent, .fill = l.fill.fade(shows), .border = edge }, null);
}

/// Draws the caret at `x`, on whole device pixels.
pub fn caret(list: *draw.List, scale: draw.Scale, x: f32, top: f32, bottom: f32, color: draw.Color) error{OutOfMemory}!void {
    const at = scale.onPixel(x);
    try list.box(.fromCorners(at, scale.onPixel(top), at + scale.fromDevice(@trunc(scale.line(caret_width))), scale.onPixel(bottom)), .{ .fill = color }, null);
}

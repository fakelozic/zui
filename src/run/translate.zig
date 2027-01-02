//! What the seat says, in the words of `ui`: pointer frames, keys and focus become `ui.Event`s.

const std = @import("std");
const input = @import("input");
const ui = @import("ui");
const text = @import("text");

/// The most `ui.Event`s one input event becomes.
pub const max_events = 2 * input.pointer.max_frame_buttons + 5;

/// What one seat event means for the window `window` (a `wl_surface` id), as `ui.Event`s in
/// order, written into `out`. A pointer frame's buttons come at their own positions, before
/// the frame's last position; events for other surfaces give nothing.
pub fn translate(ev: input.Event, window: u32, out: *[max_events]ui.Event) []ui.Event {
    var n: usize = 0;
    switch (ev) {
        .pointer => |f| {
            if (f.target() != window) return out[0..0];
            if (f.left == window) {
                // A leave frame holds only the leave.
                if (f.cancelled) push(out, &n, .pointer_cancel);
                push(out, &n, .pointer_leave);
                return out[0..n];
            }
            for (f.buttons()) |b| {
                push(out, &n, .{ .pointer_move = .{ .x = b.x, .y = b.y } });
                const press: ui.event.Press = .{ .x = b.x, .y = b.y, .button = buttonOf(b.code) };
                push(out, &n, if (b.pressed) .{ .pointer_press = press } else .{ .pointer_release = press });
            }
            if (f.cancelled) push(out, &n, .pointer_cancel);
            if (f.entered or f.moved) push(out, &n, .{ .pointer_move = .{ .x = f.x, .y = f.y } });
            const s = &f.scroll;
            if (s.any()) push(out, &n, .{ .scroll = .{
                .dx = s.dx,
                .dy = s.dy,
                .notches = .{ @as(f32, @floatFromInt(s.steps120[0])) / 120, @as(f32, @floatFromInt(s.steps120[1])) / 120 },
                .lifted = s.stopped,
                .fingers = s.source == .finger,
            } });
        },
        .key => |k| {
            if (k.surface != window) return out[0..0];
            const key = keyOf(&k) orelse return out[0..0];
            push(out, &n, .{ .key = .{
                .key = key,
                .down = k.state != .released,
                .repeat = k.state == .repeated,
                .mods = modsOf(k.mods),
            } });
        },
        .focus => |f| if (f.surface == window) push(out, &n, .{ .window_focus = f.in }),
        .devices => |d| {
            if (d.pointer_left == window) {
                if (d.cancelled) push(out, &n, .pointer_cancel);
                push(out, &n, .pointer_leave);
            }
            if (d.keyboard_left == window) push(out, &n, .{ .window_focus = false });
        },
        .modifiers => |m| push(out, &n, .{ .modifiers = modsOf(m) }),
        .keymap => {},
    }
    return out[0..n];
}

fn modsOf(m: input.Mods) ui.event.Mods {
    return .{ .shift = m.shift, .ctrl = m.ctrl, .alt = m.alt, .super = m.super, .caps = m.caps_lock };
}

/// What `k` is to a widget. With a keysym it goes by that: Escape is where the person put it (a
/// swapped Caps Lock).
fn keyOf(k: *const input.KeyEvent) ?ui.event.Key {
    const sym = input.keys.keysym;
    if (k.sym != sym.none) switch (k.sym) {
        sym.tab, sym.left_tab => return .tab,
        sym.enter, sym.kp_enter => return .enter,
        sym.space, 0xff80 => return .space, // KP_Space
        sym.escape => return .escape,
        else => {},
    } else switch (k.key) {
        .tab => return .tab,
        .enter, .kp_enter => return .enter,
        .space => return .space,
        .escape => return .escape,
        else => {},
    }
    return shortcut(k) orelse editKey(k);
}

/// The shortcut `k` is for a text target: Ctrl with a letter as the person's layout has it, or the older keys
/// that every Linux desktop still knows.
fn shortcut(k: *const input.KeyEvent) ?ui.event.Key {
    const m = k.mods;
    if (m.alt or m.super or m.ctrl == m.shift and !(m.ctrl and k.isKey(.z))) return null;
    if (m.shift and !m.ctrl) return switch (k.key) {
        .insert => .paste,
        .delete => .cut,
        else => null,
    };
    if (k.key == .insert) return .copy;
    const Letter = struct { input.Key, ui.event.Key };
    for ([_]Letter{ .{ .a, .select_all }, .{ .c, .copy }, .{ .x, .cut }, .{ .v, .paste }, .{ .z, .undo }, .{ .y, .redo } }) |l| {
        if (k.isKey(l[0])) return if (m.shift) .redo else l[1];
    }
    return null;
}

/// The editing key `k` is for a text target. With a keysym it goes by that, so the keypad's 4 is
/// Left only with Num Lock off; by position, the keypad is digits.
fn editKey(k: *const input.KeyEvent) ?ui.event.Key {
    const sym = input.keys.keysym;
    if (k.sym != sym.none) return switch (k.sym) {
        sym.backspace => .backspace,
        sym.delete, 0xff9f => .delete, // KP_Delete
        sym.left, 0xff96 => .left, // KP_Left
        sym.right, 0xff98 => .right,
        sym.up, 0xff97 => .up,
        sym.down, 0xff99 => .down,
        sym.home, 0xff95 => .home,
        sym.end, 0xff9c => .end,
        sym.page_up, 0xff9a => .page_up,
        sym.page_down, 0xff9b => .page_down,
        else => null,
    };
    return switch (k.key) {
        .backspace => .backspace,
        .delete => .delete,
        .left => .left,
        .right => .right,
        .up => .up,
        .down => .down,
        .home => .home,
        .end => .end,
        .page_up => .page_up,
        .page_down => .page_down,
        else => null,
    };
}

/// Gives `field` a key, for an app that takes the seat's keys itself: letters, Backspace and Delete,
/// the arrows, Home and End, with Shift to select and Ctrl to go by words; Ctrl+A selects all, Ctrl+Z
/// takes back, Ctrl+Shift+Z and Ctrl+Y make again. True: the key was for the field (even when nothing
/// changed); draw it again. False: it means something to the app, as Enter, Escape, Up, Down and Ctrl+C do.
/// With `input.Options.compose`, letters come as commits instead: `field.put(gpa, commit.text())`.
pub fn fieldKey(field: *text.Field, gpa: std.mem.Allocator, k: *const input.KeyEvent) bool {
    const mods = k.mods;
    if (!k.down() or mods.alt or mods.super) return false;
    // Shift+Delete is only a shortcut for an app that is told of it: here it takes away, as Delete does.
    if (editKey(k) orelse shortcut(k)) |key| return ui.text_field.edit(field, gpa, .{ .key = key, .down = true, .mods = modsOf(mods) });
    if (mods.ctrl or k.text().len == 0) return false;
    field.put(gpa, k.text());
    return true;
}

fn push(out: *[max_events]ui.Event, n: *usize, e: ui.Event) void {
    if (n.* == out.len) return;
    out[n.*] = e;
    n.* += 1;
}

fn buttonOf(code: u32) ui.event.Button {
    const b = input.pointer.button;
    return switch (code) {
        b.left => .left,
        b.right => .right,
        b.middle => .middle,
        else => .other,
    };
}

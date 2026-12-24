//! The pointer: `wl_pointer` events grouped by `wl_pointer.frame` into one `Frame` each.
//!
//! **Frames.** From `wl_pointer` v5 the compositor ends each group of events that belong together
//! (a diagonal scroll's two axes, a click with a move) with `frame`, and a client must take them
//! as one. So events gather in a pending `Frame` and come out at `frame`. An older pointer has
//! no frames: each event comes out at once. If something can't join the pending frame without
//! losing what is there (a fifth button), the pending frame comes out first and the event starts
//! the next.
//!
//! **One owner per frame.** Every frame belongs to one surface, `Frame.target`. A compositor may
//! put a leave and an enter in one `wl_pointer.frame` (a press that opens a popup under the
//! pointer gives `leave(A), enter(P), frame`), and may put a release before them. Clients must
//! not rely on that grouping either way (`wayland.xml`, `wl_pointer.frame`), so zui splits it: an
//! enter or a leave first sends out a pending frame that has anything in it, and anything after
//! a leave in the same frame starts a new one. A leave frame is only the leave, an enter frame
//! is about the entered surface, and a release goes to the surface that had its press.
//!
//! **Positions** are surface-local, in logical pixels, as the surface sees them (`wl_fixed` to
//! `f32`). A frame's `x`, `y` are where the pointer is after it; each `Button` has where it was
//! pressed or released: "the location of the click is given by the last motion, warp or enter
//! event" (`wayland.xml`, `wl_pointer.button`), so a press then a move in one frame still
//! happened before the move. Hit-test a press at its own position (zui review 2026-12-11,
//! ZUI-09).
//!
//! **Drags.** While a button is held the compositor keeps sending pointer events to the surface
//! the press began on (its implicit grab), with positions that can lie outside it. `capture` is
//! that surface, so `Frame.target` keeps a drag going to it until the last button is released.
//! If the pointer leaves while a button is held (the compositor took the press for a window
//! move or resize, or a popup's grab), no release ever comes: the frame says `cancelled`, and a
//! drag must end there (lull's glass `release` on leave). A compositor can also swallow a release
//! without a leave (it took the press for a move or a resize, tape's `resizing_press`): the button
//! then looks held for ever. So a press of a button already held counts as a fresh press, and if
//! it is the only one held, the drag is captured again by the surface under the pointer.
//!
//! **Scrolling.** `axis` values sum into logical pixels. Wheel steps come in 120ths: from
//! `axis_value120` (v8) or `axis_discrete` × 120 (v5 to v7, never both). A frame with wheel steps
//! but no `axis` value (some compositors) scrolls 15 px a step, like the rest (tape). `axis_stop`
//! marks the end of a finger scroll (start kinetic scrolling there); `axis_relative_direction`
//! says natural scrolling is on, for a widget that should follow the hand.
//!
//! From lull's window (wheel summed until `frame`), tape's `onPointer` (value120, the 15 px
//! fallback, axis_source, the serials kept), lull's glass and ryos's Settings (left-button drags).

const std = @import("std");
const wl = @import("wl");

const p = wl.protocol;

/// Linux button codes (`linux/input-event-codes.h`), as `wl_pointer.button` carries them.
pub const button = struct {
    /// BTN_LEFT.
    pub const left: u32 = 0x110;
    /// BTN_RIGHT.
    pub const right: u32 = 0x111;
    /// BTN_MIDDLE.
    pub const middle: u32 = 0x112;
    /// BTN_SIDE: usually "back" on a mouse with side buttons.
    pub const side: u32 = 0x113;
    /// BTN_EXTRA: usually "forward".
    pub const extra: u32 = 0x114;
    /// BTN_FORWARD.
    pub const forward: u32 = 0x115;
    /// BTN_BACK.
    pub const back: u32 = 0x116;
};

/// The most button changes one `Frame` carries; more start a new frame.
pub const max_frame_buttons = 4;
/// The most buttons tracked as held at once.
pub const max_held = 8;
/// Logical pixels per wheel step when a compositor sends steps without an `axis` value.
pub const pixels_per_step: f32 = 15;

/// One button pressed or released.
pub const Button = struct {
    /// The Linux code (`button.left`...).
    code: u32,
    /// Pressed (true) or released.
    pressed: bool,
    /// The event's serial: a press's serial is what `xdg_toplevel.move`, popup grabs and
    /// clipboard requests want.
    serial: u32,
    /// Where it happened on the frame's surface (logical pixels): the position after the last
    /// motion, warp or enter before it, which can differ from the frame's `x`, `y`.
    x: f32 = 0,
    /// See `x`.
    y: f32 = 0,
};

/// How a scroll was made (`wl_pointer.axis_source`).
pub const Source = enum {
    /// A wheel's rotation, in steps.
    wheel,
    /// A finger on a touchpad: smooth, and ends with `Scroll.stopped`.
    finger,
    /// Continuous, but not a finger (scrolling by moving the mouse with a button held).
    continuous,
    /// A wheel tilted sideways.
    wheel_tilt,
};

/// The scrolling in one frame. Index 0 is horizontal, 1 vertical.
pub const Scroll = struct {
    /// Logical pixels; positive is right.
    dx: f32 = 0,
    /// Logical pixels; positive is down.
    dy: f32 = 0,
    /// Wheel steps in 120ths of a step ([horizontal, vertical]); 120 is one notch. Accumulate
    /// them for step-wise scrolling: a high-resolution wheel sends fractions.
    steps120: [2]i32 = .{ 0, 0 },
    /// What made it, when the compositor said.
    source: ?Source = null,
    /// A finger scroll ended on that axis (`axis_stop`): kinetic scrolling can start.
    stopped: [2]bool = .{ false, false },
    /// Natural scrolling: the content moves against the hand on that axis. A volume slider
    /// should follow the hand, so it flips the sign when this is set.
    inverted: [2]bool = .{ false, false },

    /// Anything scrolled or stopped.
    pub fn any(s: Scroll) bool {
        return s.dx != 0 or s.dy != 0 or s.steps120[0] != 0 or s.steps120[1] != 0 or s.stopped[0] or s.stopped[1];
    }
};

/// One frame of pointer events: what happened, and where the pointer is after it.
pub const Frame = struct {
    /// The surface the pointer is over after the frame (0: none of ours).
    surface: u32 = 0,
    /// Where on `surface`, in logical pixels.
    x: f32 = 0,
    /// See `x`.
    y: f32 = 0,
    /// The pointer entered `surface` in this frame.
    entered: bool = false,
    /// The enter's serial, when `entered`: `set_cursor` and `set_shape` want it.
    serial: u32 = 0,
    /// The surface it left in this frame (0: none). A leave frame holds only the leave: a move
    /// between surfaces is a leave frame, then an enter frame.
    left: u32 = 0,
    /// It moved (motion, or a v11 warp).
    moved: bool = false,
    buttons_buf: [max_frame_buttons]Button = undefined,
    button_count: u8 = 0,
    /// Scrolling.
    scroll: Scroll = .{},
    /// Buttons were held when the pointer left: no release will come, so a drag ends here.
    cancelled: bool = false,
    /// The surface the held buttons' presses began on (0: none held), during this frame: the
    /// release that ends a drag still carries it.
    capture: u32 = 0,
    /// The time of its last timed event, in ms (base undefined; only differences mean anything).
    time: u32 = 0,

    /// The buttons pressed and released, in order.
    pub fn buttons(f: *const Frame) []const Button {
        return f.buttons_buf[0..f.button_count];
    }

    /// The surface this frame is for, its one owner: the one a drag began on, else the one under
    /// the pointer, else the one it left. An entered frame's target is the entered `surface`; a
    /// release's is the surface that had the press.
    pub fn target(f: *const Frame) u32 {
        if (f.capture != 0) return f.capture;
        if (f.surface != 0) return f.surface;
        return f.left;
    }

    /// Button `code` was pressed in this frame.
    pub fn pressed(f: *const Frame, code: u32) bool {
        for (f.buttons()) |b| if (b.code == code and b.pressed) return true;
        return false;
    }

    /// Button `code` was released in this frame.
    pub fn released(f: *const Frame, code: u32) bool {
        for (f.buttons()) |b| if (b.code == code and !b.pressed) return true;
        return false;
    }

    fn empty(f: *const Frame) bool {
        return !f.entered and f.left == 0 and !f.moved and f.button_count == 0 and !f.scroll.any() and !f.cancelled;
    }
};

/// What `Pointer.take` made of one event.
pub const Outcome = struct {
    /// A finished frame, if one is ready.
    frame: ?Frame = null,
    /// The event was an enter: the cursor must be set now, with the enter's serial.
    entered: bool = false,
};

/// The pointer's state: where it is, what is held, and the frame being gathered.
pub const Pointer = struct {
    /// The `wl_pointer`, or 0 when the seat has none.
    id: u32 = 0,
    /// Its version (frames from 5, value120 from 8).
    version: u32 = 0,
    /// Its cursor-shape device, or 0.
    shape_device: u32 = 0,
    /// The surface the pointer is over (0: none of ours).
    surface: u32 = 0,
    /// Where on it.
    x: f32 = 0,
    /// See `x`.
    y: f32 = 0,
    /// The last enter's serial.
    enter_serial: u32 = 0,
    /// The last press's serial (for a move, a resize, a popup grab).
    press_serial: u32 = 0,
    held_buf: [max_held]u32 = undefined,
    held_len: u8 = 0,
    /// Which of the pending frame's buttons are releases of a held button (bit per index), so
    /// `lose` doesn't count a stray release, whose press nobody saw, as an ended drag.
    released_held: u8 = 0,
    /// The surface the held buttons' presses began on (0: none held).
    capture: u32 = 0,
    pending: Frame = .{},

    /// The buttons held now.
    pub fn held(ptr: *const Pointer) []const u32 {
        return ptr.held_buf[0..ptr.held_len];
    }

    /// Button `code` is held now.
    pub fn isHeld(ptr: *const Pointer, code: u32) bool {
        return std.mem.findScalar(u32, ptr.held(), code) != null;
    }

    /// Forgets everything but the ids: the pointer left, or the device went. True if buttons
    /// were held (a drag ended without its release).
    pub fn reset(ptr: *Pointer) bool {
        const was_held = ptr.held_len > 0;
        ptr.surface = 0;
        ptr.held_len = 0;
        ptr.capture = 0;
        ptr.pending = .{};
        ptr.released_held = 0;
        return was_held;
    }

    /// What the app must be told when the device goes (`Devices.pointer_left`, `cancelled`), with
    /// everything forgotten (`reset`). From v5 a leave or a release changes the state at once but
    /// comes out only at `frame`; a device that goes before it takes that frame with it, so its
    /// leave and its ended drag are folded in here (zui review 2026-12-09).
    pub fn lose(ptr: *Pointer) Lost {
        const f = &ptr.pending;
        var lost: Lost = .{
            .left = if (ptr.surface != 0) ptr.surface else f.left,
            .cancelled = ptr.held_len > 0 or f.cancelled,
        };
        // A release still pending whose press the app saw: the button was held, and its press
        // isn't earlier in this frame.
        for (f.buttons(), 0..) |b, i| {
            if (b.pressed or ptr.released_held & (@as(u8, 1) << @intCast(i)) == 0) continue;
            const pressed_here = for (f.buttons()[0..i]) |a| {
                if (a.pressed and a.code == b.code) break true;
            } else false;
            if (!pressed_here) lost.cancelled = true;
        }
        _ = ptr.reset();
        return lost;
    }

    /// What a pointer that went leaves behind: see `lose`.
    pub const Lost = struct {
        /// The surface it was over, or left in the frame it never finished (0: none).
        left: u32 = 0,
        /// Buttons were held, or released in that frame: a drag ends without its release.
        cancelled: bool = false,
    };

    /// Takes one `wl_pointer` event. Returns a frame when one is complete: at `frame` (v5+),
    /// at once for an older pointer, or early when this event can't join the pending one.
    pub fn take(ptr: *Pointer, event: p.wl_pointer.Event) Outcome {
        var out: Outcome = .{};
        const grouped = ptr.version >= 5;
        // Anything after a leave in the same frame isn't the left surface's: a new frame.
        switch (event) {
            .enter, .leave, .frame => {},
            else => if (ptr.pending.left != 0) {
                out.frame = ptr.flush();
            },
        }
        switch (event) {
            .enter => |e| {
                // A new owner: whatever is pending (a leave, a second enter) goes out first.
                out.frame = ptr.flush();
                const f = &ptr.pending;
                ptr.surface = e.surface;
                ptr.x = fixed(e.surface_x);
                ptr.y = fixed(e.surface_y);
                ptr.enter_serial = e.serial;
                // No leave came for a surface destroyed under the pointer: its drag is over too.
                if (ptr.held_len > 0) f.cancelled = true;
                ptr.held_len = 0;
                ptr.capture = 0;
                f.entered = true;
                f.serial = e.serial;
                out.entered = true;
            },
            .leave => |e| {
                // What is pending (an enter, motion, a release) belongs to the surface being left
                // and goes out first, so the leave frame is only the leave.
                out.frame = ptr.flush();
                const f = &ptr.pending;
                // The surface entered, as zui knows it; the event's, if none (a compositor that
                // sent no enter).
                f.left = if (ptr.surface != 0) ptr.surface else e.surface;
                f.capture = ptr.capture;
                if (ptr.held_len > 0) f.cancelled = true;
                ptr.surface = 0;
                ptr.held_len = 0;
                ptr.capture = 0;
            },
            .motion => |e| {
                ptr.x = fixed(e.surface_x);
                ptr.y = fixed(e.surface_y);
                ptr.pending.moved = true;
                ptr.pending.time = e.time;
            },
            .warp => |e| {
                ptr.x = fixed(e.surface_x);
                ptr.y = fixed(e.surface_y);
                ptr.pending.moved = true;
            },
            .button => |e| {
                if (ptr.pending.button_count == max_frame_buttons) out.frame = ptr.flush();
                const f = &ptr.pending;
                const down = e.state == p.wl_pointer.ButtonState.pressed;
                f.buttons_buf[f.button_count] = .{ .code = e.button, .pressed = down, .serial = e.serial, .x = ptr.x, .y = ptr.y };
                f.button_count += 1;
                f.time = e.time;
                if (down) {
                    ptr.press_serial = e.serial;
                    if (ptr.isHeld(e.button)) {
                        // Held already: its release was swallowed (a move or resize the
                        // compositor took). A fresh press; alone, it starts a fresh drag here.
                        if (ptr.held_len == 1) ptr.capture = ptr.surface;
                    } else if (ptr.held_len < max_held) {
                        if (ptr.held_len == 0) ptr.capture = ptr.surface;
                        ptr.held_buf[ptr.held_len] = e.button;
                        ptr.held_len += 1;
                    }
                    f.capture = ptr.capture;
                } else {
                    f.capture = ptr.capture;
                    if (std.mem.findScalar(u32, ptr.held(), e.button)) |i| {
                        ptr.released_held |= @as(u8, 1) << @intCast(f.button_count - 1);
                        ptr.held_buf[i] = ptr.held_buf[ptr.held_len - 1];
                        ptr.held_len -= 1;
                        if (ptr.held_len == 0) ptr.capture = 0;
                    }
                }
            },
            .axis => |e| {
                const v: f32 = fixed(e.value);
                const s = &ptr.pending.scroll;
                if (e.axis == p.wl_pointer.Axis.vertical_scroll) s.dy += v else if (e.axis == p.wl_pointer.Axis.horizontal_scroll) s.dx += v;
                ptr.pending.time = e.time;
            },
            .axis_source => |e| ptr.pending.scroll.source = switch (e.axis_source) {
                p.wl_pointer.AxisSource.wheel => .wheel,
                p.wl_pointer.AxisSource.finger => .finger,
                p.wl_pointer.AxisSource.continuous => .continuous,
                p.wl_pointer.AxisSource.wheel_tilt => .wheel_tilt,
                else => null,
            },
            .axis_stop => |e| if (axisIndex(e.axis)) |i| {
                ptr.pending.scroll.stopped[i] = true;
                ptr.pending.time = e.time;
            },
            // Never sent from v8, which has value120 instead; ignore one that comes anyway, so a
            // step isn't counted twice.
            .axis_discrete => |e| if (ptr.version < 8) if (axisIndex(e.axis)) |i| {
                ptr.pending.scroll.steps120[i] +|= e.discrete *| 120;
            },
            .axis_value120 => |e| if (axisIndex(e.axis)) |i| {
                ptr.pending.scroll.steps120[i] +|= e.value120;
            },
            .axis_relative_direction => |e| if (axisIndex(e.axis)) |i| {
                ptr.pending.scroll.inverted[i] = e.direction == p.wl_pointer.AxisRelativeDirection.inverted;
            },
            .frame => {
                if (out.frame == null) out.frame = ptr.flush();
                return out;
            },
        }
        // Without frames, every event stands alone. (Nothing was flushed early: the pending
        // frame is always empty before an event here, and every early flush needs something
        // pending.)
        if (!grouped and out.frame == null) out.frame = ptr.flush();
        return out;
    }

    /// The pending frame, finished, or null when nothing happened in it. Starts a new one.
    fn flush(ptr: *Pointer) ?Frame {
        var f = ptr.pending;
        ptr.pending = .{};
        ptr.released_held = 0;
        // Steps without a pixel value: 15 px a step (tape).
        if (f.scroll.dx == 0 and f.scroll.steps120[0] != 0) f.scroll.dx = @as(f32, @floatFromInt(f.scroll.steps120[0])) * pixels_per_step / 120;
        if (f.scroll.dy == 0 and f.scroll.steps120[1] != 0) f.scroll.dy = @as(f32, @floatFromInt(f.scroll.steps120[1])) * pixels_per_step / 120;
        if (f.empty()) return null;
        f.surface = ptr.surface;
        f.x = ptr.x;
        f.y = ptr.y;
        if (f.capture == 0) f.capture = ptr.capture;
        return f;
    }
};

fn fixed(v: wl.Fixed) f32 {
    return @floatCast(v.toFloat());
}

fn axisIndex(axis: u32) ?usize {
    return switch (axis) {
        p.wl_pointer.Axis.horizontal_scroll => 0,
        p.wl_pointer.Axis.vertical_scroll => 1,
        else => null,
    };
}

const testing = std.testing;

fn at(v: f64) wl.Fixed {
    return wl.Fixed.fromFloat(v);
}

test "events gather until frame, then come out as one" {
    var ptr: Pointer = .{ .id = 3, .version = 9 };
    try testing.expect(ptr.take(.{ .enter = .{ .serial = 5, .surface = 10, .surface_x = at(1.5), .surface_y = at(2) } }).entered);
    try testing.expect(ptr.take(.{ .motion = .{ .time = 1, .surface_x = at(4.25), .surface_y = at(8) } }).frame == null);
    const f = ptr.take(.{ .frame = .{} }).frame.?;
    try testing.expect(f.entered and f.moved);
    try testing.expectEqual(@as(u32, 10), f.surface);
    try testing.expectEqual(@as(u32, 5), f.serial);
    try testing.expectEqual(@as(f32, 4.25), f.x);
    try testing.expectEqual(@as(u32, 10), f.target());
    // An empty frame gives nothing.
    try testing.expect(ptr.take(.{ .frame = .{} }).frame == null);
}

test "a press then a move in one frame keeps where the press was" {
    var ptr: Pointer = .{ .id = 3, .version = 9 };
    _ = ptr.take(.{ .enter = .{ .serial = 1, .surface = 10, .surface_x = at(10), .surface_y = at(4) } });
    _ = ptr.take(.{ .frame = .{} });
    // wl_pointer.button: "The location of the click is given by the last motion, warp or enter
    // event" (zui review 2026-12-11, ZUI-09).
    _ = ptr.take(.{ .button = .{ .serial = 2, .time = 3, .button = button.left, .state = 1 } });
    _ = ptr.take(.{ .motion = .{ .time = 4, .surface_x = at(80), .surface_y = at(6) } });
    _ = ptr.take(.{ .button = .{ .serial = 3, .time = 5, .button = button.left, .state = 0 } });
    const f = ptr.take(.{ .frame = .{} }).frame.?;
    try testing.expectEqual(@as(f32, 80), f.x);
    try testing.expectEqual(@as(usize, 2), f.buttons().len);
    try testing.expectEqual(@as(f32, 10), f.buttons()[0].x);
    try testing.expectEqual(@as(f32, 4), f.buttons()[0].y);
    try testing.expectEqual(@as(f32, 80), f.buttons()[1].x);
}

test "a pointer older than v5 hands out each event alone" {
    var ptr: Pointer = .{ .id = 3, .version = 4 };
    const enter = ptr.take(.{ .enter = .{ .serial = 5, .surface = 10, .surface_x = at(1), .surface_y = at(1) } });
    try testing.expect(enter.entered and enter.frame.?.entered);
    const moved = ptr.take(.{ .motion = .{ .time = 2, .surface_x = at(3), .surface_y = at(4) } }).frame.?;
    try testing.expect(moved.moved and !moved.entered);
    try testing.expectEqual(@as(f32, 4), moved.y);
    const scrolled = ptr.take(.{ .axis = .{ .time = 3, .axis = 0, .value = at(10) } }).frame.?;
    try testing.expectEqual(@as(f32, 10), scrolled.scroll.dy);
}

test "a drag stays with the surface it began on until release, and a leave mid-drag cancels it" {
    var ptr: Pointer = .{ .id = 3, .version = 9 };
    _ = ptr.take(.{ .enter = .{ .serial = 1, .surface = 10, .surface_x = at(5), .surface_y = at(5) } });
    _ = ptr.take(.{ .frame = .{} });
    _ = ptr.take(.{ .button = .{ .serial = 2, .time = 3, .button = button.left, .state = 1 } });
    const press = ptr.take(.{ .frame = .{} }).frame.?;
    try testing.expect(press.pressed(button.left));
    try testing.expectEqual(@as(u32, 10), press.capture);
    try testing.expectEqual(@as(u32, 2), ptr.press_serial);
    try testing.expect(ptr.isHeld(button.left));
    // Out past the edge: still the drag's surface.
    _ = ptr.take(.{ .motion = .{ .time = 4, .surface_x = at(-30), .surface_y = at(900) } });
    const out = ptr.take(.{ .frame = .{} }).frame.?;
    try testing.expectEqual(@as(u32, 10), out.target());
    try testing.expectEqual(@as(f32, -30), out.x);
    _ = ptr.take(.{ .button = .{ .serial = 5, .time = 5, .button = button.left, .state = 0 } });
    const release = ptr.take(.{ .frame = .{} }).frame.?;
    try testing.expect(release.released(button.left));
    try testing.expectEqual(@as(u32, 10), release.capture); // the release still goes to it
    try testing.expectEqual(@as(u32, 0), ptr.capture);
    // A press, then a leave (the compositor took it for a move): cancelled, nothing held.
    _ = ptr.take(.{ .button = .{ .serial = 6, .time = 6, .button = button.left, .state = 1 } });
    _ = ptr.take(.{ .frame = .{} });
    _ = ptr.take(.{ .leave = .{ .serial = 7, .surface = 10 } });
    const left = ptr.take(.{ .frame = .{} }).frame.?;
    try testing.expect(left.cancelled);
    try testing.expectEqual(@as(u32, 10), left.left);
    try testing.expectEqual(@as(u32, 10), left.target());
    try testing.expectEqual(@as(u32, 0), left.surface);
    try testing.expectEqual(@as(usize, 0), ptr.held().len);
}

test "a leave and an enter in one frame come out as two frames, one owner each" {
    var ptr: Pointer = .{ .id = 3, .version = 9 };
    _ = ptr.take(.{ .enter = .{ .serial = 1, .surface = 10, .surface_x = at(0), .surface_y = at(0) } });
    _ = ptr.take(.{ .frame = .{} });
    try testing.expect(ptr.take(.{ .leave = .{ .serial = 2, .surface = 10 } }).frame == null);
    const left = ptr.take(.{ .enter = .{ .serial = 3, .surface = 11, .surface_x = at(7), .surface_y = at(8) } }).frame.?;
    try testing.expectEqual(@as(u32, 10), left.left);
    try testing.expect(!left.entered);
    try testing.expectEqual(@as(u32, 0), left.surface);
    try testing.expectEqual(@as(u32, 10), left.target());
    const entered = ptr.take(.{ .frame = .{} }).frame.?;
    try testing.expect(entered.entered);
    try testing.expectEqual(@as(u32, 0), entered.left);
    try testing.expectEqual(@as(u32, 11), entered.surface);
    try testing.expectEqual(@as(u32, 11), entered.target());
    // Enter then leave in one frame: the enter frame comes out early, the leave in the next.
    _ = ptr.take(.{ .leave = .{ .serial = 4, .surface = 11 } });
    _ = ptr.take(.{ .frame = .{} });
    _ = ptr.take(.{ .enter = .{ .serial = 5, .surface = 12, .surface_x = at(1), .surface_y = at(1) } });
    const early = ptr.take(.{ .leave = .{ .serial = 6, .surface = 12 } }).frame.?;
    try testing.expect(early.entered);
    try testing.expectEqual(@as(u32, 12), early.surface);
    const late = ptr.take(.{ .frame = .{} }).frame.?;
    try testing.expectEqual(@as(u32, 12), late.left);
    try testing.expectEqual(@as(u32, 0), late.surface);
    // Two enters without a leave: the first goes out on its own.
    _ = ptr.take(.{ .enter = .{ .serial = 7, .surface = 13, .surface_x = at(1), .surface_y = at(1) } });
    const first = ptr.take(.{ .enter = .{ .serial = 8, .surface = 14, .surface_x = at(1), .surface_y = at(1) } }).frame.?;
    try testing.expectEqual(@as(u32, 7), first.serial);
    // Motion after a leave in the same frame (a compositor that sends it) isn't the left
    // surface's: the leave frame stays only the leave.
    _ = ptr.take(.{ .frame = .{} });
    _ = ptr.take(.{ .leave = .{ .serial = 9, .surface = 14 } });
    const only_leave = ptr.take(.{ .motion = .{ .time = 1, .surface_x = at(2), .surface_y = at(2) } }).frame.?;
    try testing.expect(!only_leave.moved);
    const stray = ptr.take(.{ .frame = .{} }).frame.?;
    try testing.expect(stray.moved and stray.left == 0);
    try testing.expectEqual(@as(u32, 0), stray.target());
}

test "a press that opens a popup under the pointer: the popup's enter is the popup's (review A)" {
    var ptr: Pointer = .{ .id = 3, .version = 9 };
    _ = ptr.take(.{ .enter = .{ .serial = 1, .surface = 10, .surface_x = at(5), .surface_y = at(5) } });
    _ = ptr.take(.{ .frame = .{} });
    _ = ptr.take(.{ .button = .{ .serial = 2, .time = 1, .button = button.left, .state = 1 } });
    _ = ptr.take(.{ .frame = .{} });
    // Popup 20 maps under the pointer: leave A, enter P, one frame.
    _ = ptr.take(.{ .leave = .{ .serial = 3, .surface = 10 } });
    const left = ptr.take(.{ .enter = .{ .serial = 4, .surface = 20, .surface_x = at(1), .surface_y = at(1) } }).frame.?;
    try testing.expect(left.cancelled and !left.entered);
    try testing.expectEqual(@as(u32, 10), left.target());
    const popup = ptr.take(.{ .frame = .{} }).frame.?;
    try testing.expect(popup.entered and !popup.cancelled);
    try testing.expectEqual(@as(u32, 20), popup.target());
    try testing.expectEqual(@as(f32, 1), popup.x);
}

test "a surface that went under a held button sends no leave: the drag is over all the same" {
    var ptr: Pointer = .{ .id = 1, .version = 9 };
    _ = ptr.take(.{ .enter = .{ .serial = 1, .surface = 10, .surface_x = at(5), .surface_y = at(5) } });
    _ = ptr.take(.{ .frame = .{} });
    _ = ptr.take(.{ .button = .{ .serial = 2, .time = 1, .button = button.left, .state = 1 } });
    _ = ptr.take(.{ .frame = .{} });
    _ = ptr.take(.{ .enter = .{ .serial = 3, .surface = 20, .surface_x = at(1), .surface_y = at(1) } });
    const f = ptr.take(.{ .frame = .{} }).frame.?;
    try testing.expect(f.entered and f.cancelled);
    try testing.expectEqual(@as(u32, 20), f.target());
}

test "release, leave and enter in one frame: the release goes to the surface that had the press (review B)" {
    var ptr: Pointer = .{ .id = 3, .version = 9 };
    _ = ptr.take(.{ .enter = .{ .serial = 1, .surface = 10, .surface_x = at(5), .surface_y = at(5) } });
    _ = ptr.take(.{ .frame = .{} });
    _ = ptr.take(.{ .button = .{ .serial = 2, .time = 1, .button = button.left, .state = 1 } });
    _ = ptr.take(.{ .frame = .{} });
    _ = ptr.take(.{ .motion = .{ .time = 2, .surface_x = at(-50), .surface_y = at(5) } });
    _ = ptr.take(.{ .frame = .{} });
    // Released over B, another of the app's surfaces; the compositor moves focus in the same frame.
    _ = ptr.take(.{ .button = .{ .serial = 3, .time = 3, .button = button.left, .state = 0 } });
    const release = ptr.take(.{ .leave = .{ .serial = 4, .surface = 10 } }).frame.?;
    try testing.expect(release.released(button.left));
    try testing.expectEqual(@as(u32, 10), release.target());
    try testing.expectEqual(@as(u32, 10), release.surface); // still over A when it happened
    const left = ptr.take(.{ .enter = .{ .serial = 5, .surface = 11, .surface_x = at(1), .surface_y = at(1) } }).frame.?;
    try testing.expectEqual(@as(u32, 10), left.left);
    try testing.expect(!left.cancelled); // nothing was held any more
    const entered = ptr.take(.{ .frame = .{} }).frame.?;
    try testing.expectEqual(@as(u32, 11), entered.target());
    try testing.expectEqual(@as(usize, 0), entered.buttons().len);
}

test "a press of a button already held is a fresh press and recaptures the drag (review C)" {
    var ptr: Pointer = .{ .id = 3, .version = 9 };
    _ = ptr.take(.{ .enter = .{ .serial = 1, .surface = 10, .surface_x = at(5), .surface_y = at(5) } });
    _ = ptr.take(.{ .frame = .{} });
    _ = ptr.take(.{ .button = .{ .serial = 2, .time = 1, .button = button.left, .state = 1 } });
    _ = ptr.take(.{ .frame = .{} });
    // The compositor took the press for a resize and swallowed the release; no leave came. The
    // pointer later crosses into another surface (enter clears what is held) or stays: here it
    // stays, and the person clicks again.
    _ = ptr.take(.{ .button = .{ .serial = 9, .time = 9, .button = button.left, .state = 1 } });
    const again = ptr.take(.{ .frame = .{} }).frame.?;
    try testing.expect(again.pressed(button.left));
    try testing.expectEqual(@as(u32, 10), again.target());
    try testing.expectEqual(@as(u32, 9), ptr.press_serial);
    try testing.expectEqual(@as(usize, 1), ptr.held().len);
    // Its release ends it: nothing held, so a leave now cancels nothing.
    _ = ptr.take(.{ .button = .{ .serial = 10, .time = 10, .button = button.left, .state = 0 } });
    _ = ptr.take(.{ .frame = .{} });
    try testing.expectEqual(@as(usize, 0), ptr.held().len);
    _ = ptr.take(.{ .leave = .{ .serial = 11, .surface = 10 } });
    try testing.expect(!ptr.take(.{ .frame = .{} }).frame.?.cancelled);
    // A stuck button from a surface entered without its release: entering 12 clears what was
    // held, so presses there capture 12.
    _ = ptr.take(.{ .enter = .{ .serial = 12, .surface = 12, .surface_x = at(1), .surface_y = at(1) } });
    _ = ptr.take(.{ .button = .{ .serial = 13, .time = 13, .button = button.right, .state = 1 } });
    try testing.expectEqual(@as(u32, 12), ptr.take(.{ .frame = .{} }).frame.?.capture);
    // With another button held too, a repeated press is reported and nothing else changes.
    _ = ptr.take(.{ .button = .{ .serial = 14, .time = 14, .button = button.left, .state = 1 } });
    _ = ptr.take(.{ .button = .{ .serial = 15, .time = 15, .button = button.left, .state = 1 } });
    const twice = ptr.take(.{ .frame = .{} }).frame.?;
    try testing.expectEqual(@as(usize, 2), twice.buttons().len);
    try testing.expectEqual(@as(u32, 12), twice.capture);
    try testing.expectEqual(@as(usize, 2), ptr.held().len);
}

test "more buttons than a frame holds start the next frame; none is lost" {
    var ptr: Pointer = .{ .id = 3, .version = 9 };
    _ = ptr.take(.{ .enter = .{ .serial = 1, .surface = 10, .surface_x = at(0), .surface_y = at(0) } });
    _ = ptr.take(.{ .frame = .{} });
    var early: ?Frame = null;
    for (0..max_frame_buttons + 1) |i| {
        const o = ptr.take(.{ .button = .{ .serial = @intCast(i), .time = 0, .button = 0x110 + @as(u32, @intCast(i)), .state = 1 } });
        if (o.frame) |f| early = f;
    }
    try testing.expectEqual(@as(usize, max_frame_buttons), early.?.buttons().len);
    const rest = ptr.take(.{ .frame = .{} }).frame.?;
    try testing.expectEqual(@as(usize, 1), rest.buttons().len);
    try testing.expectEqual(@as(usize, max_frame_buttons + 1), ptr.held().len);
    // A release of a button pressed before the enter is reported, and changes nothing held.
    _ = ptr.take(.{ .button = .{ .serial = 9, .time = 0, .button = 0x1ff, .state = 0 } });
    try testing.expect(ptr.take(.{ .frame = .{} }).frame.?.released(0x1ff));
    try testing.expectEqual(@as(usize, max_frame_buttons + 1), ptr.held().len);
    try testing.expect(ptr.reset());
    try testing.expect(!ptr.reset());
}

test "scrolling: axes sum, steps come from value120 (v8) or discrete (v5-v7), never both" {
    var ptr: Pointer = .{ .id = 3, .version = 9 };
    _ = ptr.take(.{ .axis_source = .{ .axis_source = p.wl_pointer.AxisSource.wheel } });
    _ = ptr.take(.{ .axis_value120 = .{ .axis = 0, .value120 = 60 } });
    _ = ptr.take(.{ .axis = .{ .time = 1, .axis = 0, .value = at(7.5) } });
    _ = ptr.take(.{ .axis = .{ .time = 1, .axis = 1, .value = at(-3) } });
    _ = ptr.take(.{ .axis_relative_direction = .{ .axis = 1, .direction = 1 } });
    _ = ptr.take(.{ .axis_discrete = .{ .axis = 0, .discrete = 5 } }); // ignored at v8+
    _ = ptr.take(.{ .axis = .{ .time = 1, .axis = 7, .value = at(99) } }); // an unknown axis
    const f = ptr.take(.{ .frame = .{} }).frame.?;
    try testing.expectEqual(@as(f32, -3), f.scroll.dx);
    try testing.expectEqual(@as(f32, 7.5), f.scroll.dy);
    try testing.expectEqual([2]i32{ 0, 60 }, f.scroll.steps120);
    try testing.expectEqual(@as(?Source, .wheel), f.scroll.source);
    try testing.expectEqual([2]bool{ true, false }, f.scroll.inverted);

    var old: Pointer = .{ .id = 4, .version = 7 };
    _ = old.take(.{ .axis_discrete = .{ .axis = 0, .discrete = -2 } });
    _ = old.take(.{ .axis = .{ .time = 1, .axis = 0, .value = at(-30) } });
    const g = old.take(.{ .frame = .{} }).frame.?;
    try testing.expectEqual(@as(i32, -240), g.scroll.steps120[1]);
    try testing.expectEqual(@as(f32, -30), g.scroll.dy);
}

test "steps without an axis value scroll 15 px each; a finger's stop is kept" {
    var ptr: Pointer = .{ .id = 3, .version = 8 };
    _ = ptr.take(.{ .axis_value120 = .{ .axis = 0, .value120 = -240 } });
    _ = ptr.take(.{ .axis_value120 = .{ .axis = 1, .value120 = 120 } });
    const f = ptr.take(.{ .frame = .{} }).frame.?;
    try testing.expectEqual(@as(f32, -30), f.scroll.dy);
    try testing.expectEqual(@as(f32, 15), f.scroll.dx);
    _ = ptr.take(.{ .axis_source = .{ .axis_source = p.wl_pointer.AxisSource.finger } });
    _ = ptr.take(.{ .axis_stop = .{ .time = 9, .axis = 0 } });
    const stop = ptr.take(.{ .frame = .{} }).frame.?;
    try testing.expectEqual([2]bool{ false, true }, stop.scroll.stopped);
    try testing.expectEqual(@as(?Source, .finger), stop.scroll.source);
    try testing.expectEqual(@as(u32, 9), stop.time);
    // An unknown source alone is not news.
    _ = ptr.take(.{ .axis_source = .{ .axis_source = 77 } });
    try testing.expect(ptr.take(.{ .frame = .{} }).frame == null);
    // A v11 warp moves the pointer.
    _ = ptr.take(.{ .warp = .{ .surface_x = at(3), .surface_y = at(4) } });
    try testing.expect(ptr.take(.{ .frame = .{} }).frame.?.moved);
}

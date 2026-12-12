//! How a button feels, without drawing it: what the pointer and keyboard are doing to it
//! (`Reaction`) and how far its hover tint and its press show (`Feel`).
//!
//! `Ui.button` is built on these. They need no `Ui`, fonts or draw list, so an app that finds its
//! own hits and has its own renderer (tape draws with OpenGL over a video) can give its controls
//! the same behaviour and timing, and take their colours from `button.shade`:
//!
//! 1. keep a `Feel` per control, the id under the pointer and the id that was pressed;
//! 2. each frame, `feel.update(holds.on(id, enabled), timing, now)`, then draw with `feel.shown(now)`;
//! 3. draw again while `feel.moving(now)`. Once it stops, nothing asks for frames.

const std = @import("std");
const id_mod = @import("id.zig");
const anim_mod = @import("anim.zig");
const theme_mod = @import("theme.zig");

const Id = id_mod.Id;
const Anim = anim_mod.Anim;

/// What is being done to one control.
pub const Reaction = struct {
    /// The pointer is over it, and no other control holds the press.
    hovered: bool = false,
    /// It is held down: by the pointer while still over it, or by the keyboard.
    held: bool = false,
};

/// What holds the window's input: which control the pointer is over, which one it pressed, and
/// which one the keyboard (Space) holds down.
pub const Holds = struct {
    /// Under the pointer.
    hot: ?Id = null,
    /// Pressed by the pointer, until the release: it keeps the pointer to itself.
    active: ?Id = null,
    /// Held down by the keyboard.
    armed: ?Id = null,

    /// What that does to the control `id`. Dragged off, a held control shows at rest and nothing
    /// else lights up; dragged back on, it shows held again. A disabled one shows nothing.
    pub fn on(h: Holds, id: Id, enabled: bool) Reaction {
        if (!enabled) return .{};
        const over = h.hot == id;
        return .{
            .hovered = over and (h.active == null or h.active == id),
            .held = (over and h.active == id) or h.armed == id,
        };
    }
};

/// How long each change takes, in ns; 0 jumps.
pub const Timing = struct {
    /// The hover tint coming in.
    hover_in: u64,
    /// The hover tint going.
    hover_out: u64,
    /// A press letting go. The press itself always shows at once.
    release: u64,

    /// Every change at once: reduced motion.
    pub const still: Timing = .{ .hover_in = 0, .hover_out = 0, .release = 0 };

    /// A theme's times, or `still` without `motion`.
    pub fn of(t: *const theme_mod.Theme, motion: bool) Timing {
        return if (motion) .{ .hover_in = t.hover_in_ns, .hover_out = t.hover_out_ns, .release = t.release_ns } else still;
    }
};

/// How far a control's hover and press show, each 0 to 1.
pub const Shown = struct {
    /// The hover tint.
    hover: f32 = 0,
    /// The press.
    press: f32 = 0,
};

/// One control's hover and press between frames. A new one is at rest.
pub const Feel = struct {
    /// The hover tint: fades both ways.
    hover: Anim = .{},
    /// The press: shows on the next frame, fades only on release (a press that eases in reads
    /// as lag).
    press: Anim = .{},

    /// Heads for what `r` asks, from where it is at `now`. Call it every frame the control is
    /// built, with the frame's one clock reading.
    pub fn update(f: *Feel, r: Reaction, timing: Timing, now: u64) void {
        f.hover.set(if (r.hovered) 1 else 0, now, if (r.hovered) timing.hover_in else timing.hover_out);
        if (r.held) f.press.jump(1) else f.press.set(0, now, timing.release);
    }

    /// What to draw at `now`.
    pub fn shown(f: Feel, now: u64) Shown {
        return .{ .hover = f.hover.value(now), .press = f.press.value(now) };
    }

    /// Still fading at `now`: frames must keep coming.
    pub fn moving(f: Feel, now: u64) bool {
        return f.hover.moving(now) or f.press.moving(now);
    }

    /// Nothing shows and nothing is on its way at `now`: the same as a new one, so an app with
    /// many controls can drop it until it is touched again.
    pub fn resting(f: Feel, now: u64) bool {
        return f.hover.to == 0 and f.press.to == 0 and !f.moving(now);
    }
};

const ms = std.time.ns_per_ms;
const test_timing: Timing = .{ .hover_in = 90 * ms, .hover_out = 160 * ms, .release = 140 * ms };

test "only the control under the pointer reacts, and a press elsewhere keeps the pointer" {
    const t = std.testing;
    const a: Id = 1;
    const b: Id = 2;
    try t.expectEqual(Reaction{ .hovered = true }, (Holds{ .hot = a }).on(a, true));
    try t.expectEqual(Reaction{}, (Holds{ .hot = a }).on(b, true));
    try t.expectEqual(Reaction{ .hovered = true, .held = true }, (Holds{ .hot = a, .active = a }).on(a, true));
    // Dragged off `a` onto `b`: `a` at rest, `b` doesn't light up.
    try t.expectEqual(Reaction{}, (Holds{ .hot = b, .active = a }).on(a, true));
    try t.expectEqual(Reaction{}, (Holds{ .hot = b, .active = a }).on(b, true));
    // Space holds it wherever the pointer is.
    try t.expectEqual(Reaction{ .held = true }, (Holds{ .armed = a }).on(a, true));
    // Disabled: nothing, whatever is done to it.
    try t.expectEqual(Reaction{}, (Holds{ .hot = a, .active = a, .armed = a }).on(a, false));
}

test "a press shows at once, its release fades, then it is at rest" {
    const t = std.testing;
    var f: Feel = .{};
    try t.expect(f.resting(0));
    f.update(.{ .hovered = true, .held = true }, test_timing, 1000 * ms);
    try t.expectEqual(@as(f32, 1), f.shown(1000 * ms).press);
    try t.expectEqual(@as(f32, 0), f.shown(1000 * ms).hover);
    f.update(.{}, test_timing, 1200 * ms);
    const half = f.shown(1270 * ms);
    try t.expect(half.press > 0 and half.press < 1);
    try t.expect(f.moving(1270 * ms) and !f.resting(1270 * ms));
    // The slowest, the hover going, takes 160 ms.
    try t.expect(!f.moving(1360 * ms) and f.resting(1360 * ms));
    try t.expectEqual(Shown{}, f.shown(1360 * ms));
}

test "a control left hovered stops asking for frames but isn't at rest" {
    const t = std.testing;
    var f: Feel = .{};
    f.update(.{ .hovered = true }, test_timing, 0);
    try t.expect(f.moving(89 * ms));
    try t.expect(!f.moving(90 * ms) and !f.resting(90 * ms));
    try t.expectEqual(@as(f32, 1), f.shown(90 * ms).hover);
}

test "without motion every state jumps" {
    const t = std.testing;
    const still: Timing = .of(&theme_mod.Theme.dark, false);
    var f: Feel = .{};
    f.update(.{ .hovered = true, .held = true }, still, 5);
    try t.expectEqual(Shown{ .hover = 1, .press = 1 }, f.shown(5));
    f.update(.{}, still, 6);
    try t.expectEqual(Shown{}, f.shown(6));
    try t.expect(!f.moving(6) and f.resting(6));
    try t.expectEqual(theme_mod.Theme.dark.release_ns, Timing.of(&theme_mod.Theme.dark, true).release);
}

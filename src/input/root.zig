//! zui.input: the seat, the pointer, the keyboard (by position, or through libxkbcommon loaded
//! with `dlopen`), key repeat and cursor shapes.
//!
//! - `Seat`: one `wl_seat`. `init` binds it; `handle(m)` takes every Wayland message, ignores
//!   what isn't its own and returns at most one `Event`: a pointer frame, a key, the modifiers,
//!   keyboard focus, a new keymap, or a change of devices.
//! - `Frame`: one `wl_pointer.frame`'s events together: enter and leave, motion, buttons,
//!   scrolling, with positions in logical pixels and drags kept to the surface they began on.
//! - `Key`, `Mods`: keys by position and the modifiers, enough for shortcuts with no library.
//!   With libxkbcommon each key also has its keysym, its text and its Latin label in the
//!   person's layout, and shortcut letters match by label (`KeyEvent.is`).
//! - `Commit`: typed text, with dead keys and Compose, for an app that takes text
//!   (`Options.compose`, `Seat.takeCommit`). Off unless asked for.
//! - Key repeat: `Seat.deadline()` for the loop's `wakeAt`, `Seat.repeat(now)` for the repeats
//!   due.
//! - `Shape`: cursor shapes by name (`wp_cursor_shape_v1`).
//! - `Clipboard`: copying and pasting text and files (`wl_data_device`), never waiting.
//! - `testing.Compositor`: a scripted seat compositor for tests.
//!
//! **Where it sits.** Below `surface` (PLAN.md §4.1), importing only `os` and `wl`: it takes a
//! `*wl.Conn` and a `*const wl.Globals`, which `surface.Display` has (`&display.conn`,
//! `&display.globals`), so nothing here needs a surface. Surfaces will need input's results
//! (a press's serial for a window move or a popup's grab, the seat's id), not the other way
//! round, so the dependency must point this way. `draw` isn't needed: positions stay plain
//! `f32` logical pixels.
//!
//! Not here yet: input methods (`text-input-v3`), cursor images for
//! compositors without cursor shapes, more than one seat, touch, tablets. See docs/concepts/input.md.

const std = @import("std");

/// Keys by position, modifiers, keysyms.
pub const keys = @import("keys.zig");
/// The pointer: frames, buttons, scrolling, drags.
pub const pointer = @import("pointer.zig");
/// The keyboard: keymap, focus, held keys, modifiers.
pub const keyboard = @import("keyboard.zig");
/// The keymap file: checked and mapped.
pub const keymap = @import("keymap.zig");
/// libxkbcommon through `dlopen`.
pub const xkb = @import("xkb.zig");
/// Dead keys and Compose sequences, through libxkbcommon.
pub const compose = @import("compose.zig");
/// Typed text as commits, and the keys a sequence ate.
pub const typing = @import("typing.zig");
/// Key repeat timing.
pub const repeat = @import("repeat.zig");
/// Cursor shapes.
pub const cursor = @import("cursor.zig");
/// Copying and pasting.
pub const clipboard = @import("clipboard.zig");
/// The words picked last, for the middle button.
pub const picked = @import("picked.zig");
/// Bytes between two apps, without waiting.
pub const pipes = @import("pipes.zig");
/// The events the seat hands out.
pub const event = @import("event.zig");
/// The seat.
pub const seat = @import("seat.zig");
/// A scripted seat compositor for tests (on `wl.testing.Fake`).
pub const testing = @import("testing.zig");

/// One `wl_seat` with its pointer, keyboard and cursor.
pub const Seat = seat.Seat;
/// How a seat reads input.
pub const Options = seat.Options;
/// What `Seat.handle` tells the app.
pub const Event = event.Event;
/// One frame of pointer events.
pub const Frame = pointer.Frame;
/// The scrolling in a frame.
pub const Scroll = pointer.Scroll;
/// A button pressed or released.
pub const Button = pointer.Button;
/// A key pressed, repeated or released.
pub const KeyEvent = event.KeyEvent;
/// A key's state in a `KeyEvent`.
pub const KeyState = event.KeyState;
/// Typed text to insert (`Options.compose`).
pub const Commit = event.Commit;
/// Keyboard focus came or went.
pub const Focus = event.Focus;
/// The seat's devices after a change.
pub const Devices = event.Devices;
/// How keys are read: positional or xkb.
pub const Mode = event.Mode;
/// A key by position (an evdev code).
pub const Key = keys.Key;
/// The modifiers in force.
pub const Mods = keys.Mods;
/// The modifiers of a shortcut.
pub const Shortcut = keys.Shortcut;
/// An xkb keysym.
pub const Keysym = keys.Keysym;
/// A cursor shape.
pub const Shape = cursor.Shape;
/// The clipboard, through one seat.
pub const Clipboard = clipboard.Clipboard;

test {
    std.testing.refAllDecls(@This());
    // Every method too: refAllDecls(@This()) leaves methods of the types unanalysed.
    std.testing.refAllDecls(Seat);
    std.testing.refAllDecls(Frame);
    std.testing.refAllDecls(Scroll);
    std.testing.refAllDecls(KeyEvent);
    std.testing.refAllDecls(Mods);
    std.testing.refAllDecls(Key);
    std.testing.refAllDecls(Shape);
    std.testing.refAllDecls(pointer.Pointer);
    std.testing.refAllDecls(keyboard.Keyboard);
    std.testing.refAllDecls(keymap.Mapped);
    std.testing.refAllDecls(xkb.Xkb);
    std.testing.refAllDecls(compose.Compose);
    std.testing.refAllDecls(compose.Source);
    std.testing.refAllDecls(typing.Typing);
    std.testing.refAllDecls(repeat.Repeat);
    std.testing.refAllDecls(testing.Compositor);
    std.testing.refAllDecls(Clipboard);
    std.testing.refAllDecls(clipboard.Reading);
    std.testing.refAllDecls(picked.Picked);
    std.testing.refAllDecls(pipes.Out);
    _ = @import("tests.zig");
    _ = @import("typing_tests.zig");
    _ = @import("clipboard_tests.zig");
    _ = @import("fuzz.zig");
    _ = @import("docs_test.zig");
}

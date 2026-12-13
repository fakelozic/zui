//! What the input layer tells the app: one `Event` per Wayland message at most.

const std = @import("std");
const keys = @import("keys.zig");
const pointer = @import("pointer.zig");
const xkb = @import("xkb.zig");

/// How keys are read now.
pub const Mode = enum {
    /// By position only (`Key`): no keysyms, no text. No library, or no usable keymap yet.
    positional,
    /// Through libxkbcommon and the compositor's keymap: keysyms, text, the person's layout.
    xkb,
};

/// A key's state in a `KeyEvent`.
pub const KeyState = enum {
    /// Let go.
    released,
    /// Pressed.
    pressed,
    /// Held long enough to repeat: from zui's own repeat (`Seat.repeat`) or, on a v10 seat
    /// whose compositor repeats keys itself, from the compositor.
    repeated,
};

/// One key pressed, repeated or released.
pub const KeyEvent = struct {
    /// The key by position.
    key: keys.Key,
    /// Pressed, repeated or released.
    state: KeyState,
    /// What it means in the current layout (xkb mode); 0 in positional mode.
    sym: keys.Keysym = keys.keysym.none,
    /// The Latin keysym shortcuts know the key by (xkb mode): `sym` in lower case in a layout
    /// that writes Latin letters (`'z'` for the key marked Z on a German keyboard, whatever its
    /// position), else the key's Latin letter in another of the person's layouts (Russian with
    /// US: the key that types "я" is `'z'`). 0 when there is none (Russian alone, or positional
    /// mode): shortcuts then go by position. See `xkb.Xkb.label`.
    label: keys.Keysym = keys.keysym.none,
    text_buf: [xkb.max_text]u8 = undefined,
    text_len: u8 = 0,
    /// The modifiers in force.
    mods: keys.Mods = .{},
    /// The surface with keyboard focus (0: none).
    surface: u32 = 0,
    /// The key event's serial (for a repeat, its press's).
    serial: u32 = 0,
    /// Its time in ms (base undefined); 0 for zui's own repeats.
    time: u32 = 0,

    /// The text it types (xkb mode, pressed or repeated): printable UTF-8, or empty. Always empty
    /// with `Options.compose`: text then comes from `Seat.takeCommit` alone, so nothing can be typed
    /// twice.
    pub fn text(e: *const KeyEvent) []const u8 {
        return e.text_buf[0..e.text_len];
    }

    /// Pressed or repeated.
    pub fn down(e: *const KeyEvent) bool {
        return e.state != .released;
    }

    /// A shortcut: `key` going down (pressed or repeated) with exactly the modifiers `mods`
    /// (Caps Lock and Num Lock don't count). See `isKey` for which key is `key`.
    pub fn is(e: *const KeyEvent, key: keys.Key, mods: keys.Shortcut) bool {
        return e.down() and e.mods.only(mods) and e.isKey(key);
    }

    /// Whether this is `key` as shortcuts mean it. A letter (`.a` to `.z`) is the key labelled
    /// with it in the person's layout, as in GTK, Qt and Chromium: on a German keyboard `.z` is
    /// the key marked Z, where US has Y; with Russian and US layouts, Russian on, it is the key
    /// that types Z in the US layout. Without a Latin label (positional mode, a Russian-only
    /// keymap) a letter goes by position. Other keys (digits, punctuation, F-keys, arrows) go by
    /// position, except that a key labelled with a letter belongs to that letter: on French AZERTY
    /// the key where US has ";" types "m", so it is `.m`, never `.semicolon`.
    pub fn isKey(e: *const KeyEvent, key: keys.Key) bool {
        if (e.label == keys.keysym.none) return e.key == key;
        if (key.letter()) |l| return e.label == l;
        return e.key == key and !(e.label >= 'a' and e.label <= 'z');
    }
};

/// Text to insert where the person is typing (`Options.compose`, `Seat.takeCommit`): what a key
/// typed, or what several did together. It may come with no `KeyEvent` at all. It owns its bytes:
/// copy it, keep it, nothing else writes to it.
pub const Commit = struct {
    buf: [max]u8 = undefined,
    len: u8 = 0,
    /// The surface that had keyboard focus when it was typed (0: none).
    surface: u32 = 0,
    /// The serial of the press that typed it (the last one, for text of several).
    serial: u32 = 0,
    /// That press's time in ms (base undefined); 0 for zui's own repeats.
    time: u32 = 0,

    /// The longest text one commit holds, in bytes: the longest libxkbcommon gives for a sequence.
    pub const max = 255;

    /// The text: printable UTF-8, never empty.
    pub fn text(c: *const Commit) []const u8 {
        return c.buf[0..c.len];
    }
};

/// Keyboard focus came or went.
pub const Focus = struct {
    /// The surface.
    surface: u32,
    /// It came (true) or went. With it gone, held keys, the repeat and the modifiers are reset.
    in: bool,
    /// The event's serial.
    serial: u32,
};

/// What the seat has now, after a `capabilities` event.
pub const Devices = struct {
    /// A pointer (mouse, touchpad).
    pointer: bool = false,
    /// A keyboard.
    keyboard: bool = false,
    /// A touch screen (not handled yet).
    touch: bool = false,
    /// The pointer went while over this surface, or after leaving it in a frame that never
    /// finished (0: neither): treat it as a leave.
    pointer_left: u32 = 0,
    /// It went with buttons held, or with a release in that unfinished frame: a drag ends
    /// without its release.
    cancelled: bool = false,
    /// The keyboard went while this surface had focus (0: none had): treat it as focus lost.
    keyboard_left: u32 = 0,
};

/// What `Seat.handle` tells the app.
pub const Event = union(enum) {
    /// The seat's devices changed (a mouse or keyboard came or went).
    devices: Devices,
    /// One frame of pointer events.
    pointer: pointer.Frame,
    /// A key pressed, repeated or released.
    key: KeyEvent,
    /// The modifiers changed (they come after the key that changed them).
    modifiers: keys.Mods,
    /// Keyboard focus came or went.
    focus: Focus,
    /// A new keymap arrived; keys are now read this way (`Seat.keyboard.why` says why when
    /// positional).
    keymap: Mode,
};

test "a key event says what it types and whether it is a shortcut" {
    var e: KeyEvent = .{ .key = .s, .state = .pressed, .mods = .{ .ctrl = true } };
    try std.testing.expect(e.is(.s, .{ .ctrl = true }));
    try std.testing.expect(!e.is(.s, .{}));
    try std.testing.expect(!e.is(.a, .{ .ctrl = true }));
    e.state = .repeated;
    try std.testing.expect(e.down() and e.is(.s, .{ .ctrl = true }));
    e.state = .released;
    try std.testing.expect(!e.is(.s, .{ .ctrl = true }));
    @memcpy(e.text_buf[0..2], "é");
    e.text_len = 2;
    try std.testing.expectEqualStrings("é", e.text());
}

test "with a label, letters match by label, other keys by position unless labelled with a letter" {
    // German: the key where US has Y is labelled Z.
    var e: KeyEvent = .{ .key = .y, .state = .pressed, .mods = .{ .ctrl = true }, .sym = 'z', .label = 'z' };
    try std.testing.expect(e.is(.z, .{ .ctrl = true }));
    try std.testing.expect(!e.is(.y, .{ .ctrl = true }));
    // French: where US has ";" the key types "m".
    e = .{ .key = .semicolon, .state = .pressed, .sym = 'm', .label = 'm' };
    try std.testing.expect(e.is(.m, .{}) and !e.is(.semicolon, .{}));
    // French: where US has "1" the key types "&": still the digit 1 by position.
    e = .{ .key = .digit_1, .state = .pressed, .sym = '&', .label = '&' };
    try std.testing.expect(e.is(.digit_1, .{}));
    // A Latin key typing a non-Latin letter now (AltGr+A typing "ą"): no letter.
    e = .{ .key = .a, .state = .pressed, .sym = 0x1b1, .label = 0x1b1 };
    try std.testing.expect(!e.is(.a, .{}));
    // No label: by position.
    e = .{ .key = .z, .state = .pressed, .sym = 0x6d1 };
    try std.testing.expect(e.is(.z, .{}));
}

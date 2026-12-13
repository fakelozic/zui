//! Keys by position, modifiers, and the keysyms apps act on most.
//!
//! **Positional keys** need no library: a `Key` is the kernel's evdev code, named after the key
//! at that place on a US keyboard. So `.z` is the key left of X on any layout, even where it
//! types "y" (German) or "w" (French). That is enough for games and players, and for shortcuts
//! when there is no keymap (lull's way). Text needs a layout: see `xkb.zig`. With xkb, shortcuts
//! match letters by the key's label instead (`KeyEvent.is`).
//!
//! **Modifiers** arrive as bit masks over the keymap's modifiers. xkbcommon always puts the eight
//! real modifiers first, in a fixed order (Shift, Lock, Control, Mod1 to Mod5), and the standard
//! keymaps map Alt to Mod1 and Super to Mod4, so positional mode reads those bits (lull reads
//! Shift and Control this way on KWin). With xkb, the keymap is asked instead. Both modes follow
//! GTK: a modifier is in effect when it is held, latched or locked (xkbcommon's
//! `XKB_STATE_MODS_EFFECTIVE`), so a locked Shift (Shift Lock) or a StickyKeys-locked Ctrl counts
//! for shortcuts in both. Caps Lock and Num Lock are reported on their own and shortcuts ignore
//! them, as GTK's default accelerator mask (`gtk_accelerator_get_default_mod_mask`, and the mask
//! in `gdk_key_event_matches`) leaves out Lock and Num Lock.
//!
//! From lull's `keyOf` (codes, keypad digits) and ryos's `kbd.sym` (keysyms).

const std = @import("std");

/// A key by its position: the Linux evdev code (`linux/input-event-codes.h`), named after the
/// key in that place on a US keyboard. Codes without a name here are still valid keys.
pub const Key = enum(u32) {
    escape = 1,
    digit_1 = 2,
    digit_2 = 3,
    digit_3 = 4,
    digit_4 = 5,
    digit_5 = 6,
    digit_6 = 7,
    digit_7 = 8,
    digit_8 = 9,
    digit_9 = 10,
    digit_0 = 11,
    minus = 12,
    equal = 13,
    backspace = 14,
    tab = 15,
    q = 16,
    w = 17,
    e = 18,
    r = 19,
    t = 20,
    y = 21,
    u = 22,
    i = 23,
    o = 24,
    p = 25,
    left_bracket = 26,
    right_bracket = 27,
    enter = 28,
    left_ctrl = 29,
    a = 30,
    s = 31,
    d = 32,
    f = 33,
    g = 34,
    h = 35,
    j = 36,
    k = 37,
    l = 38,
    semicolon = 39,
    apostrophe = 40,
    grave = 41,
    left_shift = 42,
    backslash = 43,
    z = 44,
    x = 45,
    c = 46,
    v = 47,
    b = 48,
    n = 49,
    m = 50,
    comma = 51,
    dot = 52,
    slash = 53,
    right_shift = 54,
    kp_multiply = 55,
    left_alt = 56,
    space = 57,
    caps_lock = 58,
    f1 = 59,
    f2 = 60,
    f3 = 61,
    f4 = 62,
    f5 = 63,
    f6 = 64,
    f7 = 65,
    f8 = 66,
    f9 = 67,
    f10 = 68,
    num_lock = 69,
    scroll_lock = 70,
    kp_7 = 71,
    kp_8 = 72,
    kp_9 = 73,
    kp_minus = 74,
    kp_4 = 75,
    kp_5 = 76,
    kp_6 = 77,
    kp_plus = 78,
    kp_1 = 79,
    kp_2 = 80,
    kp_3 = 81,
    kp_0 = 82,
    kp_dot = 83,
    f11 = 87,
    f12 = 88,
    kp_enter = 96,
    right_ctrl = 97,
    kp_divide = 98,
    print = 99,
    /// AltGr on most European layouts.
    right_alt = 100,
    home = 102,
    up = 103,
    page_up = 104,
    left = 105,
    right = 106,
    end = 107,
    down = 108,
    page_down = 109,
    insert = 110,
    delete = 111,
    left_super = 125,
    right_super = 126,
    menu = 127,
    _,

    /// The key with evdev code `evdev` (what `wl_keyboard.key` carries).
    pub fn from(evdev: u32) Key {
        return @fromBackingInt(evdev);
    }

    /// Its evdev code.
    pub fn code(k: Key) u32 {
        return @backingInt(k);
    }

    /// Shift, Ctrl, Alt (AltGr too) or Super, left or right.
    pub fn isModifier(k: Key) bool {
        return switch (k) {
            .left_shift, .right_shift, .left_ctrl, .right_ctrl, .left_alt, .right_alt, .left_super, .right_super => true,
            else => false,
        };
    }

    /// Caps Lock, Num Lock or Scroll Lock.
    pub fn isLock(k: Key) bool {
        return k == .caps_lock or k == .num_lock or k == .scroll_lock;
    }

    /// Whether holding it repeats, in positional mode: every key but the modifiers and the
    /// locks, as in the standard xkb keymaps (with xkb, the keymap says).
    pub fn repeats(k: Key) bool {
        return !k.isModifier() and !k.isLock();
    }

    /// 0 to 9 for the digit keys of the top row and the keypad, else null. The top row's digits
    /// sit in the same places on most layouts, though some (French) need Shift to type them;
    /// the keypad's mean arrows with Num Lock off (see `Mods.num_lock`).
    pub fn digit(k: Key) ?u8 {
        return switch (k) {
            .digit_1, .digit_2, .digit_3, .digit_4, .digit_5, .digit_6, .digit_7, .digit_8, .digit_9 => @intCast(k.code() - 1),
            .digit_0, .kp_0 => 0,
            .kp_1 => 1,
            .kp_2 => 2,
            .kp_3 => 3,
            .kp_4 => 4,
            .kp_5 => 5,
            .kp_6 => 6,
            .kp_7 => 7,
            .kp_8 => 8,
            .kp_9 => 9,
            else => null,
        };
    }

    /// 'a' to 'z' for the letter keys, by where they sit on a US keyboard, else null.
    pub fn letter(k: Key) ?u8 {
        const name = std.enums.tagName(Key, k) orelse return null;
        if (name.len != 1 or name[0] < 'a' or name[0] > 'z') return null;
        return name[0];
    }
};

/// Bits of the eight real modifiers in a `wl_keyboard.modifiers` mask (xkbcommon always numbers
/// them first, in this order; virtual ones such as NumLock come later).
pub const mask = struct {
    /// Shift.
    pub const shift: u32 = 1 << 0;
    /// Lock: Caps Lock when it is locked.
    pub const lock: u32 = 1 << 1;
    /// Control.
    pub const control: u32 = 1 << 2;
    /// Mod1: Alt in the standard keymaps.
    pub const mod1: u32 = 1 << 3;
    /// Mod2: Num Lock in the standard keymaps, when locked.
    pub const mod2: u32 = 1 << 4;
    /// Mod4: Super in the standard keymaps.
    pub const mod4: u32 = 1 << 6;
};

/// The modifiers in force (held, latched or locked), the locks, and the raw masks the compositor
/// sent.
pub const Mods = struct {
    /// Shift is in effect: held, latched or locked.
    shift: bool = false,
    /// Ctrl is in effect: held, latched or locked.
    ctrl: bool = false,
    /// Alt is in effect: held, latched or locked.
    alt: bool = false,
    /// Super (the logo key) is in effect: held, latched or locked.
    super: bool = false,
    /// Caps Lock is in effect. It also reads true while the Caps Lock key is pressed to turn it
    /// off (the key holds Lock down until it is released).
    caps_lock: bool = false,
    /// Num Lock is in effect (true while the key that turns it off is pressed, as `caps_lock`).
    num_lock: bool = false,
    /// The masks as `wl_keyboard.modifiers` sent them.
    depressed: u32 = 0,
    /// See `depressed`.
    latched: u32 = 0,
    /// See `depressed`.
    locked: u32 = 0,
    /// The active layout (group), 0 for the first.
    group: u32 = 0,

    /// The modifiers a compositor's masks mean, read by the real-modifier bits (`mask`): what
    /// positional mode uses. In effect means held, latched or locked, as xkb's effective mask.
    pub fn fromMasks(depressed: u32, latched: u32, locked: u32, group: u32) Mods {
        const on = depressed | latched | locked;
        return .{
            .shift = on & mask.shift != 0,
            .ctrl = on & mask.control != 0,
            .alt = on & mask.mod1 != 0,
            .super = on & mask.mod4 != 0,
            .caps_lock = on & mask.lock != 0,
            .num_lock = on & mask.mod2 != 0,
            .depressed = depressed,
            .latched = latched,
            .locked = locked,
            .group = group,
        };
    }

    /// Exactly these of Shift, Ctrl, Alt and Super are on (Caps Lock and Num Lock don't count, as
    /// in GTK): what a shortcut wants, so Ctrl+S doesn't also fire for Ctrl+Shift+S.
    pub fn only(m: Mods, want: Shortcut) bool {
        return m.shift == want.shift and m.ctrl == want.ctrl and m.alt == want.alt and m.super == want.super;
    }

    /// A key pressed with these types its text: Ctrl, Alt and Super make it a shortcut instead. AltGr
    /// is none of them (it picks the third letter of a key), so "€" on a German keyboard types.
    pub fn types(m: Mods) bool {
        return !(m.ctrl or m.alt or m.super);
    }

    /// None of Shift, Ctrl, Alt and Super is on.
    pub fn none(m: Mods) bool {
        return m.only(.{});
    }

    /// The same modifiers and masks.
    pub fn eql(a: Mods, b: Mods) bool {
        return a.shift == b.shift and a.ctrl == b.ctrl and a.alt == b.alt and a.super == b.super and
            a.caps_lock == b.caps_lock and a.num_lock == b.num_lock and a.depressed == b.depressed and
            a.latched == b.latched and a.locked == b.locked and a.group == b.group;
    }
};

/// The modifiers of a shortcut, for `Mods.only` and `KeyEvent.is`.
pub const Shortcut = struct {
    /// Shift.
    shift: bool = false,
    /// Ctrl.
    ctrl: bool = false,
    /// Alt.
    alt: bool = false,
    /// Super.
    super: bool = false,
};

/// An xkb keysym: what a key means in the current layout (`xkbcommon-keysyms.h`). For letters
/// and other printable ASCII it is the character itself ('a' is 0x61, 'A' 0x41).
pub const Keysym = u32;

/// A Latin-1 keysym (0x20 to 0xff, the character itself), as Qt's `QXkbCommon::isLatin1`:
/// what shortcuts are matched by.
pub fn isLatin1(sym: Keysym) bool {
    return sym >= 0x20 and sym <= 0xff;
}

/// A Latin-1 keysym in lower case ('A' to 'a', 'À' to 'à'); any other keysym unchanged. The same
/// as xkbcommon's `xkb_keysym_to_lower` over Latin-1, for a library too old to have it.
pub fn lowerLatin1(sym: Keysym) Keysym {
    return switch (sym) {
        'A'...'Z', 0xc0...0xd6, 0xd8...0xde => sym + 0x20,
        else => sym,
    };
}

/// The keysyms apps act on most (`xkbcommon-keysyms.h`). 0 means none (positional mode).
pub const keysym = struct {
    /// No keysym.
    pub const none: Keysym = 0;
    /// Esc.
    pub const escape: Keysym = 0xff1b;
    /// Enter (Return).
    pub const enter: Keysym = 0xff0d;
    /// The keypad's Enter.
    pub const kp_enter: Keysym = 0xff8d;
    /// Backspace.
    pub const backspace: Keysym = 0xff08;
    /// Delete.
    pub const delete: Keysym = 0xffff;
    /// Tab.
    pub const tab: Keysym = 0xff09;
    /// Shift+Tab (ISO_Left_Tab).
    pub const left_tab: Keysym = 0xfe20;
    /// The arrows.
    pub const left: Keysym = 0xff51;
    /// See `left`.
    pub const up: Keysym = 0xff52;
    /// See `left`.
    pub const right: Keysym = 0xff53;
    /// See `left`.
    pub const down: Keysym = 0xff54;
    /// Home.
    pub const home: Keysym = 0xff50;
    /// End.
    pub const end: Keysym = 0xff57;
    /// Page Up (Prior).
    pub const page_up: Keysym = 0xff55;
    /// Page Down (Next).
    pub const page_down: Keysym = 0xff56;
    /// Space.
    pub const space: Keysym = 0x20;
};

test "a key is its evdev code, and codes without a name still round-trip" {
    try std.testing.expectEqual(Key.z, Key.from(44));
    try std.testing.expectEqual(@as(u32, 1), Key.escape.code());
    const unnamed = Key.from(0x2ff);
    try std.testing.expectEqual(@as(u32, 0x2ff), unnamed.code());
    try std.testing.expect(std.enums.tagName(Key, unnamed) == null);
    try std.testing.expect(unnamed.repeats());
}

test "modifiers and locks don't repeat; everything else does" {
    for ([_]Key{ .left_shift, .right_shift, .left_ctrl, .right_ctrl, .left_alt, .right_alt, .left_super, .right_super }) |k| {
        try std.testing.expect(k.isModifier());
        try std.testing.expect(!k.repeats());
    }
    for ([_]Key{ .caps_lock, .num_lock, .scroll_lock }) |k| {
        try std.testing.expect(k.isLock());
        try std.testing.expect(!k.repeats());
    }
    for ([_]Key{ .a, .backspace, .left, .enter, .space, .escape, .f5 }) |k| try std.testing.expect(k.repeats());
}

test "digits come from the top row and the keypad; letters by US position" {
    try std.testing.expectEqual(@as(?u8, 1), Key.digit_1.digit());
    try std.testing.expectEqual(@as(?u8, 9), Key.digit_9.digit());
    try std.testing.expectEqual(@as(?u8, 0), Key.digit_0.digit());
    try std.testing.expectEqual(@as(?u8, 7), Key.kp_7.digit());
    try std.testing.expectEqual(@as(?u8, 0), Key.kp_0.digit());
    try std.testing.expectEqual(@as(?u8, null), Key.a.digit());
    try std.testing.expectEqual(@as(?u8, 'q'), Key.q.letter());
    try std.testing.expectEqual(@as(?u8, 'z'), Key.z.letter());
    try std.testing.expectEqual(@as(?u8, null), Key.f1.letter());
    try std.testing.expectEqual(@as(?u8, null), Key.digit_1.letter());
    try std.testing.expectEqual(@as(?u8, null), Key.from(0x2ff).letter());
}

test "modifier masks read Shift, Ctrl, Alt, Super and the locks by their real bits" {
    const m = Mods.fromMasks(mask.shift | mask.mod4, mask.control, mask.lock | mask.mod2, 1);
    try std.testing.expect(m.shift and m.ctrl and m.super and !m.alt);
    try std.testing.expect(m.caps_lock and m.num_lock);
    try std.testing.expectEqual(@as(u32, 1), m.group);
    try std.testing.expect(m.only(.{ .shift = true, .ctrl = true, .super = true }));
    try std.testing.expect(!m.only(.{ .ctrl = true }));
    try std.testing.expect(!m.none());
    // A locked Shift (Shift Lock) or Ctrl (StickyKeys) is in effect, as in xkb mode
    // (XKB_STATE_MODS_EFFECTIVE) and GTK.
    try std.testing.expect(Mods.fromMasks(0, 0, mask.shift, 0).only(.{ .shift = true }));
    try std.testing.expect(Mods.fromMasks(0, mask.control, mask.control, 0).only(.{ .ctrl = true }));
    try std.testing.expect(Mods.fromMasks(mask.mod1, 0, 0, 0).only(.{ .alt = true }));
    // Caps Lock and Num Lock are reported, and shortcuts ignore them.
    const locks = Mods.fromMasks(mask.control, 0, mask.lock | mask.mod2, 0);
    try std.testing.expect(locks.caps_lock and locks.num_lock);
    try std.testing.expect(locks.only(.{ .ctrl = true }));
    // The Caps Lock key held down to turn it off: Lock is depressed, not locked.
    try std.testing.expect(Mods.fromMasks(mask.lock, 0, 0, 0).caps_lock);
    try std.testing.expect(m.eql(m));
    try std.testing.expect(!m.eql(.{}));
}

test "Latin-1 keysyms, and their lower case as xkbcommon gives it" {
    try std.testing.expect(isLatin1('a') and isLatin1(0xff) and isLatin1(' '));
    try std.testing.expect(!isLatin1(0x6d1) and !isLatin1(keysym.enter) and !isLatin1(0x1f));
    try std.testing.expectEqual(@as(Keysym, 'z'), lowerLatin1('Z'));
    try std.testing.expectEqual(@as(Keysym, 0xe0), lowerLatin1(0xc0)); // À
    try std.testing.expectEqual(@as(Keysym, 0xd7), lowerLatin1(0xd7)); // × has no case
    try std.testing.expectEqual(@as(Keysym, 0xdf), lowerLatin1(0xdf)); // ß
    try std.testing.expectEqual(@as(Keysym, ','), lowerLatin1(','));
    try std.testing.expectEqual(@as(Keysym, 0x6f1), lowerLatin1(0x6f1)); // not Latin-1: unchanged
}

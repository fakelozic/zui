//! libxkbcommon, loaded at run time with `dlopen` (`os.load.Library`): the compositor's keymap,
//! the modifier state, and per key its keysym, its text and whether it repeats. Nothing is linked
//! at build time and no header is needed: the few functions used are declared here.
//!
//! From tape's `XkbApi` (the `dlopen` loading, `xkb_keymap_key_repeats`, modifiers by name) and
//! ryos's `kbd.zig` (text from `xkb_state_key_get_utf8`, control characters left out). Changes:
//! the keymap is read with `xkb_keymap_new_from_buffer` and a length, so text without its NUL is
//! never read past its end; the context loads no include paths (a compositor's keymap is
//! complete, so nothing under /usr/share/X11/xkb is touched) and reads no environment; and
//! xkbcommon's own log is set to critical, so a broken keymap from the compositor doesn't
//! print to the app's stderr (zui says why in `Keyboard.why` instead).
//!
//! **Modifiers** are looked up once per keymap, by index. Alt, Super and Num Lock are virtual
//! modifiers ("Alt", "Super", "NumLock", xkbcommon's `XKB_VMOD_NAME_*`); libxkbcommon answers for
//! virtual ones only from 1.8.0 (its NEWS), so each is used when the library resolves it and the
//! real modifier it maps to in the standard keymaps ("Mod1", "Mod4", "Mod2") otherwise.
//!
//! **Labels.** A shortcut letter matches the key that types it, as in GTK and Qt (`label`): the
//! keysym in lower case when it is Latin-1, else a Latin-1 keysym of the same key in another
//! layout the person has (Qt's `QXkbCommon::lookupLatinKeysym`).
//!
//! **Optional symbols.** Everything in `Api` is in libxkbcommon 0.5.0 (2014), and the library is
//! refused without it. Newer functions go in `Extra`, loaded on their own, so a library too old
//! for them still gives keysyms and text: `xkb_keysym_to_lower` (0.8.0) has a Latin-1 stand-in.
//! Compose is another such library (compose.zig), so a missing compose function can't take keysyms
//! and text away.
//!
//! xkbcommon allocates its own memory for a keymap and its state, once per keymap; handling a
//! key allocates nothing.

const std = @import("std");
const os = @import("os");
const keys = @import("keys.zig");

/// The library's file name.
pub const soname = "libxkbcommon.so.0";

/// An xkb context (opaque).
pub const Context = opaque {};
/// A compiled keymap (opaque).
pub const Keymap = opaque {};
/// A keyboard state: modifiers and layout (opaque).
pub const State = opaque {};

/// The functions zui needs, by their C names (all there since libxkbcommon 0.5.0: its
/// `xkbcommon.map` lists them under `V_0.5.0`).
pub const Api = struct {
    xkb_context_new: *const fn (flags: c_int) callconv(.c) ?*Context,
    xkb_context_unref: *const fn (ctx: *Context) callconv(.c) void,
    xkb_context_set_log_level: *const fn (ctx: *Context, level: c_int) callconv(.c) void,
    xkb_keymap_new_from_buffer: *const fn (ctx: *Context, buffer: [*]const u8, length: usize, format: c_int, flags: c_int) callconv(.c) ?*Keymap,
    xkb_keymap_unref: *const fn (keymap: *Keymap) callconv(.c) void,
    xkb_keymap_key_repeats: *const fn (keymap: *Keymap, key: u32) callconv(.c) c_int,
    xkb_state_new: *const fn (keymap: *Keymap) callconv(.c) ?*State,
    xkb_state_unref: *const fn (state: *State) callconv(.c) void,
    xkb_state_update_mask: *const fn (state: *State, depressed: u32, latched: u32, locked: u32, depressed_layout: u32, latched_layout: u32, locked_layout: u32) callconv(.c) c_int,
    xkb_state_key_get_one_sym: *const fn (state: *State, key: u32) callconv(.c) u32,
    xkb_state_key_get_utf8: *const fn (state: *State, key: u32, buffer: [*]u8, size: usize) callconv(.c) c_int,
    xkb_state_mod_index_is_active: *const fn (state: *State, index: u32, kind: c_int) callconv(.c) c_int,
    xkb_keymap_mod_get_index: *const fn (keymap: *Keymap, name: [*:0]const u8) callconv(.c) u32,
    xkb_keymap_num_layouts: *const fn (keymap: *Keymap) callconv(.c) u32,
    xkb_keymap_num_layouts_for_key: *const fn (keymap: *Keymap, key: u32) callconv(.c) u32,
    xkb_keymap_key_get_syms_by_level: *const fn (keymap: *Keymap, key: u32, layout: u32, level: u32, syms: *?[*]const u32) callconv(.c) c_int,
    xkb_keymap_min_keycode: *const fn (keymap: *Keymap) callconv(.c) u32,
    xkb_keymap_max_keycode: *const fn (keymap: *Keymap) callconv(.c) u32,
    xkb_state_key_get_layout: *const fn (state: *State, key: u32) callconv(.c) u32,
    xkb_state_key_get_level: *const fn (state: *State, key: u32, layout: u32) callconv(.c) u32,
};

/// The library, loaded on first use; a failure is remembered (`Library.failure` says why).
pub const Library = os.load.Library(Api, soname);

/// Functions newer than 0.5.0, loaded on their own: without them xkb still works.
pub const Extra = struct {
    /// 0.8.0. Stand-in: `keys.lowerLatin1`.
    xkb_keysym_to_lower: *const fn (sym: u32) callconv(.c) u32,
};

/// `Extra`, loaded on first use, apart from `Library`.
pub const ExtraLibrary = os.load.Library(Extra, soname);

const context_no_default_includes = 1 << 0;
const context_no_environment_names = 1 << 1;
const keymap_format_text_v1 = 1;
const state_mods_effective = 1 << 3;
const log_level_critical = 10;
/// `XKB_MOD_INVALID`, `XKB_LAYOUT_INVALID`.
const invalid: u32 = 0xffff_ffff;
/// Evdev codes end at `KEY_MAX` (0x2ff); keycodes are 8 more. Keymaps that claim more keys are
/// walked only this far.
const last_keycode: u32 = 0x2ff + 8;

/// The most layouts a text_v1 keymap has (`XKB_MAX_GROUPS`).
pub const max_layouts = 4;

/// The longest text one key press gives that is kept (a key can type several characters).
pub const max_text = 16;

/// Loads libxkbcommon. Null when it can't, with the reason copied into `why` (empty otherwise),
/// ended by a 0 unless it fills `why`: read it with `std.mem.sliceTo(why, 0)`. The default
/// `Options.load_xkb`.
pub fn load(why: []u8) ?*const Api {
    const api = Library.get() catch {
        const said = Library.failure(why);
        if (said.len < why.len) why[said.len] = 0;
        return null;
    };
    if (why.len > 0) why[0] = 0;
    return api;
}

/// Why `load` would fail now, for a test that needs the library: null when it loads.
pub fn missing(buf: []u8) ?[]const u8 {
    if (load(buf) != null) return null;
    return std.mem.sliceTo(buf, 0);
}

/// What a keymap can fail with.
pub const Error = error{
    /// No context (out of memory in the library).
    NoContext,
    /// The library couldn't read the keymap text.
    BadKeymap,
    /// No state for the keymap (out of memory in the library).
    NoState,
};

/// The keymap's index of each modifier zui reports (`invalid`: the keymap has none).
pub const ModIndex = struct {
    /// "Shift".
    shift: u32 = invalid,
    /// "Control".
    ctrl: u32 = invalid,
    /// "Alt", or "Mod1".
    alt: u32 = invalid,
    /// "Super", or "Mod4".
    super: u32 = invalid,
    /// "Lock".
    caps_lock: u32 = invalid,
    /// "NumLock", or "Mod2".
    num_lock: u32 = invalid,
};

/// One keymap and its state, through the loaded library.
pub const Xkb = struct {
    /// The library's functions.
    api: *const Api,
    context: ?*Context = null,
    keymap: ?*Keymap = null,
    state: ?*State = null,
    /// `xkb_keysym_to_lower` when the library has it (null: `keys.lowerLatin1`).
    to_lower: ?*const fn (sym: u32) callconv(.c) u32 = null,
    /// `Extra` was looked for (tests set it, with `to_lower` null, to act as an old library).
    extra_tried: bool = false,
    /// The modifiers' indices in this keymap.
    mod_index: ModIndex = .{},
    /// Per layout, the Latin-1 keysyms (lower case) its keys give at their first level: Qt's
    /// check that a label found in a later layout isn't on another key of an earlier one.
    latin: [max_layouts]std.bit_set.Static(256) = @splat(.empty),

    /// Gives the keymap, the state and the context back.
    pub fn deinit(x: *Xkb) void {
        x.clear();
        if (x.context) |c| x.api.xkb_context_unref(c);
        x.context = null;
    }

    /// Drops the keymap and its state (the context stays, for the next keymap).
    pub fn clear(x: *Xkb) void {
        if (x.state) |s| x.api.xkb_state_unref(s);
        if (x.keymap) |k| x.api.xkb_keymap_unref(k);
        x.state = null;
        x.keymap = null;
    }

    /// True once a keymap is loaded.
    pub fn ready(x: *const Xkb) bool {
        return x.state != null;
    }

    /// Compiles `keymap_text` (an xkb_v1 keymap) and starts a fresh state for it. On failure the old
    /// keymap is dropped too: it described another layout.
    pub fn setKeymap(x: *Xkb, keymap_text: []const u8) Error!void {
        x.clear();
        if (!x.extra_tried) {
            x.extra_tried = true;
            x.to_lower = if (ExtraLibrary.get()) |e| e.xkb_keysym_to_lower else |_| null;
        }
        if (x.context == null) {
            const ctx = x.api.xkb_context_new(context_no_default_includes | context_no_environment_names) orelse return error.NoContext;
            x.api.xkb_context_set_log_level(ctx, log_level_critical);
            x.context = ctx;
        }
        const keymap = x.api.xkb_keymap_new_from_buffer(x.context.?, keymap_text.ptr, keymap_text.len, keymap_format_text_v1, 0) orelse return error.BadKeymap;
        const state = x.api.xkb_state_new(keymap) orelse {
            x.api.xkb_keymap_unref(keymap);
            return error.NoState;
        };
        x.keymap = keymap;
        x.state = state;
        x.findMods();
        x.findLatin();
    }

    /// Looks up the modifiers once, preferring the virtual names when the library resolves them.
    fn findMods(x: *Xkb) void {
        const a = x.api;
        const k = x.keymap.?;
        const s = x.state.?;
        // Every real modifier down: a virtual one the library resolves is active now.
        _ = a.xkb_state_update_mask(s, 0xff, 0, 0, 0, 0, 0);
        x.mod_index = .{
            .shift = a.xkb_keymap_mod_get_index(k, "Shift"),
            .ctrl = a.xkb_keymap_mod_get_index(k, "Control"),
            .alt = x.virtualOr("Alt", "Mod1"),
            .super = x.virtualOr("Super", "Mod4"),
            .caps_lock = a.xkb_keymap_mod_get_index(k, "Lock"),
            .num_lock = x.virtualOr("NumLock", "Mod2"),
        };
        _ = a.xkb_state_update_mask(s, 0, 0, 0, 0, 0, 0);
    }

    fn virtualOr(x: *const Xkb, virtual: [*:0]const u8, real: [*:0]const u8) u32 {
        const v = x.api.xkb_keymap_mod_get_index(x.keymap.?, virtual);
        if (v != invalid and x.api.xkb_state_mod_index_is_active(x.state.?, v, state_mods_effective) > 0) return v;
        return x.api.xkb_keymap_mod_get_index(x.keymap.?, real);
    }

    /// Fills `latin`: per layout, the Latin-1 keysyms at the first level of its keys.
    fn findLatin(x: *Xkb) void {
        const a = x.api;
        const k = x.keymap.?;
        x.latin = @splat(.empty);
        const layouts = @min(a.xkb_keymap_num_layouts(k), max_layouts);
        const lo = a.xkb_keymap_min_keycode(k);
        const hi = @min(a.xkb_keymap_max_keycode(k), last_keycode);
        for (0..layouts) |layout| {
            var code = lo;
            while (code <= hi) : (code += 1) {
                var syms: ?[*]const u32 = null;
                if (a.xkb_keymap_key_get_syms_by_level(k, code, @intCast(layout), 0, &syms) != 1) continue;
                const first = x.lower(syms.?[0]);
                if (keys.isLatin1(first)) x.latin[layout].set(first);
            }
        }
    }

    /// `keysym` in lower case (xkbcommon's rules when the library has them).
    pub fn lower(x: *const Xkb, keysym: keys.Keysym) keys.Keysym {
        if (x.to_lower) |f| return f(keysym);
        return keys.lowerLatin1(keysym);
    }

    /// Takes a `wl_keyboard.modifiers`: the group is the locked layout, as libwayland clients pass it.
    pub fn updateMask(x: *Xkb, depressed: u32, latched: u32, locked: u32, group: u32) void {
        if (x.state) |s| _ = x.api.xkb_state_update_mask(s, depressed, latched, locked, 0, 0, group);
    }

    /// The modifiers in force now: effective (held, latched or locked), as `keys.Mods` says. The
    /// masks given are only copied into the result; the state must already have them
    /// (`updateMask`).
    pub fn mods(x: *const Xkb, depressed: u32, latched: u32, locked: u32, group: u32) keys.Mods {
        var out: keys.Mods = .{ .depressed = depressed, .latched = latched, .locked = locked, .group = group };
        const s = x.state orelse return keys.Mods.fromMasks(depressed, latched, locked, group);
        const i = x.mod_index;
        out.shift = x.active(s, i.shift);
        out.ctrl = x.active(s, i.ctrl);
        out.alt = x.active(s, i.alt);
        out.super = x.active(s, i.super);
        out.caps_lock = x.active(s, i.caps_lock);
        out.num_lock = x.active(s, i.num_lock);
        return out;
    }

    fn active(x: *const Xkb, s: *State, index: u32) bool {
        if (index == invalid) return false;
        return x.api.xkb_state_mod_index_is_active(s, index, state_mods_effective) > 0;
    }

    /// The keysym of evdev key `code` in the current state (0 without a keymap).
    pub fn sym(x: *const Xkb, code: u32) keys.Keysym {
        const s = x.state orelse return keys.keysym.none;
        return x.api.xkb_state_key_get_one_sym(s, code +% 8);
    }

    /// What key `code` types now, as UTF-8 in `buf`: empty for a key that types nothing printable
    /// (Enter's "\r", Esc, Ctrl+letter's control characters, a C1 control) or more than `buf`
    /// holds.
    pub fn text(x: *const Xkb, code: u32, buf: *[max_text]u8) []const u8 {
        var scratch: [max_text + 1]u8 = undefined;
        const got = x.textInto(code, &scratch);
        @memcpy(buf[0..got.len], got);
        return buf[0..got.len];
    }

    /// `text` into a buffer of any size, one byte of which the library needs for its NUL.
    pub fn textInto(x: *const Xkb, code: u32, buf: []u8) []const u8 {
        const s = x.state orelse return buf[0..0];
        const n = x.api.xkb_state_key_get_utf8(s, code +% 8, buf.ptr, buf.len);
        if (n <= 0 or n >= buf.len) return buf[0..0];
        const got = buf[0..@intCast(n)];
        return if (printable(got)) got else buf[0..0];
    }

    /// The Latin keysym shortcuts know key `code` by now, given its keysym `keysym` (see
    /// `KeyEvent.label`), in lower case. 0: go by the key's position.
    ///
    /// A layout that writes Latin letters is taken at its word: `.q` is its Q key, and a key that
    /// types something else there (AltGr+L typing "ł", Neo's arrows on letter keys) is no letter,
    /// whatever other layouts have on it. In a layout without them (Russian, Greek, Hebrew) a key
    /// is the Latin letter it has in the person's first other layout, also when it types
    /// punctuation (Greek has ";" on the Q key). So is a key typing a letter outside Latin-1 in a
    /// Latin layout (Esperanto's "ŝ", where Q is elsewhere).
    ///
    /// A letter that the current layout or one before has on another key isn't taken: with
    /// "us(dvorak),ru,us" and Russian on, the third layout's Q key isn't Q, Dvorak's is; and
    /// Turkish "ı" is never I, which has its own key. (The check on the layouts before is from
    /// Qt's `lookupLatinKeysym`.)
    pub fn label(x: *const Xkb, code: u32, keysym: keys.Keysym) keys.Keysym {
        const s = x.state orelse return keys.keysym.none;
        const own = x.lower(keysym);
        if (isLetter(own)) return own;
        const k = x.keymap.?;
        const a = x.api;
        const key = code +% 8;
        const current = a.xkb_state_key_get_layout(s, key);
        if (current == invalid or current >= max_layouts) return if (keys.isLatin1(own)) own else keys.keysym.none;
        // Enter, Esc, arrows, the keypad: themselves, on whatever key they are.
        if (own >= 0xff00 and own <= 0xffff) return own;
        if (x.writesLatin(current) and (keys.isLatin1(own) or keys.isLatin1(x.baseOf(key, current)))) return own;

        const layouts = @min(a.xkb_keymap_num_layouts_for_key(k, key), max_layouts);
        search: for (0..layouts) |layout_index| {
            const layout: u32 = @intCast(layout_index);
            if (layout == current) continue;
            const level = a.xkb_state_key_get_level(s, key, layout);
            var syms: ?[*]const u32 = null;
            if (a.xkb_keymap_key_get_syms_by_level(k, key, layout, level, &syms) != 1) continue;
            const latin = x.lower(syms.?[0]);
            if (!keys.isLatin1(latin)) continue;
            // Punctuation gives way to a letter only.
            if (keys.isLatin1(own) and !isLetter(latin)) continue;
            if (isLetter(latin) and x.latin[current].isSet(latin)) break;
            for (x.latin[0..layout_index]) |earlier| if (earlier.isSet(latin)) break :search;
            return latin;
        }
        const position = keys.Key.from(code).letter() orelse
            return if (keys.isLatin1(own)) own else keys.keysym.none;
        return if (x.latin[current].isSet(position)) own else keys.keysym.none;
    }

    fn isLetter(keysym: keys.Keysym) bool {
        return keysym >= 'a' and keysym <= 'z';
    }

    /// Whether `layout` has Latin letters on its keys. Every layout in xkeyboard-config 2.48 has
    /// 18 or more of them, or at most one (three Indian ones).
    fn writesLatin(x: *const Xkb, layout: u32) bool {
        var letters: usize = 0;
        for ('a'..'z' + 1) |letter| letters += @intFromBool(x.latin[layout].isSet(letter));
        return letters >= 10;
    }

    /// What keycode `key` gives in `layout` with nothing held, in lower case.
    fn baseOf(x: *const Xkb, key: u32, layout: u32) keys.Keysym {
        var base: ?[*]const u32 = null;
        if (x.api.xkb_keymap_key_get_syms_by_level(x.keymap.?, key, layout, 0, &base) < 1) return keys.keysym.none;
        return x.lower(base.?[0]);
    }

    /// Whether holding key `code` repeats, as the keymap says.
    pub fn repeats(x: *const Xkb, code: u32) bool {
        const k = x.keymap orelse return false;
        return x.api.xkb_keymap_key_repeats(k, code +% 8) != 0;
    }
};

/// Text an app can insert: valid UTF-8 with no C0 or C1 control character and no DEL.
pub fn printable(bytes: []const u8) bool {
    const view = std.unicode.Utf8View.init(bytes) catch return false;
    var it = view.iterator();
    while (it.nextCodepoint()) |c| {
        if (c < 0x20 or (c >= 0x7f and c <= 0x9f)) return false;
    }
    return true;
}

test "text with C0 or C1 controls, DEL or bad UTF-8 isn't printable" {
    try std.testing.expect(printable("a") and printable("é") and printable("ß€") and printable("\u{a0}"));
    try std.testing.expect(!printable("\x19")); // Ctrl+Y
    try std.testing.expect(!printable("\x7f"));
    try std.testing.expect(!printable("\u{85}")); // NEL, C2 85: passed a byte filter (review G)
    try std.testing.expect(!printable("\u{9f}"));
    try std.testing.expect(!printable("a\u{80}"));
    try std.testing.expect(!printable("\xff"));
    try std.testing.expect(!printable("\xc2")); // cut short
}

test "the library loads, or says plainly why not" {
    var buf: [256]u8 = undefined;
    if (load(&buf)) |api| {
        try std.testing.expectEqual(@as(u8, 0), buf[0]);
        var x: Xkb = .{ .api = api };
        defer x.deinit();
        // Garbage text is refused without a crash and without a word on stderr.
        try std.testing.expectError(error.BadKeymap, x.setKeymap("xkb_keymap {"));
        try std.testing.expect(!x.ready());
        try std.testing.expectEqual(keys.keysym.none, x.sym(30));
        var t: [max_text]u8 = undefined;
        try std.testing.expectEqual(@as(usize, 0), x.text(30, &t).len);
        try std.testing.expect(!x.repeats(30));
        try std.testing.expectEqual(keys.keysym.none, x.label(30, 'a'));
    } else {
        try std.testing.expect(std.mem.startsWith(u8, std.mem.sliceTo(&buf, 0), soname));
    }
}

test "a library that isn't there gives the loader's words" {
    const Missing = os.load.Library(Api, "libzui-no-such-xkbcommon.so.0");
    try std.testing.expectError(error.LibraryUnavailable, Missing.get());
    var buf: [256]u8 = undefined;
    try std.testing.expect(std.mem.startsWith(u8, Missing.failure(&buf), "libzui-no-such-xkbcommon.so.0 ("));
}

test "a missing newer function leaves xkb working: Extra loads apart from Api" {
    var buf: [256]u8 = undefined;
    _ = load(&buf) orelse return error.SkipZigTest; // no libxkbcommon: nothing to show
    // A library without one of Extra's functions fails on its own...
    const Newer = os.load.Library(struct { xkb_zui_no_such_function: *const fn () callconv(.c) void }, soname);
    try std.testing.expectError(error.LibraryUnavailable, Newer.get());
    // ...and Api, loaded apart, still works.
    _ = try Library.get();
}

test "the Latin-1 stand-in lowers keysyms exactly as xkb_keysym_to_lower" {
    const extra = ExtraLibrary.get() catch return error.SkipZigTest;
    var sym: keys.Keysym = 0x20;
    while (sym <= 0xff) : (sym += 1) {
        try std.testing.expectEqual(extra.xkb_keysym_to_lower(sym), keys.lowerLatin1(sym));
    }
}

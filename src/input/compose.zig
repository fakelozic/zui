//! Dead keys and Compose sequences: ´ then e typing "é", Compose o c typing "©", and whatever a
//! person's own `~/.XCompose` adds, through libxkbcommon's compose functions.
//!
//! They are loaded apart from `xkb.Api` (`os.load.Library` of their own symbols), so a library
//! without them still gives keysyms and text. `Seat` uses this when `Options.compose` is set; an
//! app with its own keyboard code (tape's) can use `Compose` alone: give `press` each key press,
//! never a repeat or a release, and follow what it says.
//!
//! **The table.** libxkbcommon finds it from the locale: the person's own file (`$XCOMPOSEFILE`,
//! `$XDG_CONFIG_HOME/XCompose`, `~/.config/XCompose`, `~/.XCompose`), else the system's for that
//! locale. It reads those variables, and `$XLOCALEDIR`, from the process's environment itself;
//! the locale is zui's to give (`Source`). Loading the standard table takes about 1.4 ms and
//! 140 KiB, once (measured 2026-12-13, libxkbcommon 1.13.1, i5-12400F).
//!
//! **What breaks a sequence off** swallows the key that did, as in libX11: after ´, Backspace takes
//! back only the accent. A shortcut (Ctrl, Alt or Super held) isn't part of a sequence: it forgets
//! the accent and works as always, as in Ghostty.

const std = @import("std");
const os = @import("os");
const keys = @import("keys.zig");
const xkb = @import("xkb.zig");

/// A table of sequences (opaque).
pub const Table = opaque {};
/// How far into a sequence a keyboard is (opaque).
pub const State = opaque {};

/// The functions zui needs, by their C names (all in libxkbcommon since 0.5.0).
pub const Api = struct {
    xkb_compose_table_new_from_locale: *const fn (ctx: *xkb.Context, locale: [*:0]const u8, flags: c_int) callconv(.c) ?*Table,
    xkb_compose_table_new_from_buffer: *const fn (ctx: *xkb.Context, buffer: [*]const u8, length: usize, locale: [*:0]const u8, format: c_int, flags: c_int) callconv(.c) ?*Table,
    xkb_compose_table_unref: *const fn (table: *Table) callconv(.c) void,
    xkb_compose_state_new: *const fn (table: *Table, flags: c_int) callconv(.c) ?*State,
    xkb_compose_state_unref: *const fn (state: *State) callconv(.c) void,
    xkb_compose_state_feed: *const fn (state: *State, sym: u32) callconv(.c) c_int,
    xkb_compose_state_reset: *const fn (state: *State) callconv(.c) void,
    xkb_compose_state_get_status: *const fn (state: *State) callconv(.c) c_int,
    xkb_compose_state_get_utf8: *const fn (state: *State, buffer: [*]u8, size: usize) callconv(.c) c_int,
};

/// The functions, loaded on first use; a failure is remembered.
pub const Library = os.load.Library(Api, xkb.soname);

const format_text_v1 = 1;
const feed_ignored = 0;
const status_composing = 1;
const status_composed = 2;
const status_cancelled = 3;

/// Loads the compose functions. Null when it can't, with the reason in `why` as `xkb.load` gives it.
pub fn load(why: []u8) ?*const Api {
    const api = Library.get() catch {
        const said = Library.failure(why);
        if (said.len < why.len) why[said.len] = 0;
        return null;
    };
    if (why.len > 0) why[0] = 0;
    return api;
}

/// Where the sequences come from: the person's locale, usually. Holds its own copy of the name.
pub const Source = struct {
    locale_buf: [63:0]u8 = @splat(0),
    locale_len: u8 = 0,
    /// The sequences themselves, in the Compose file's format, in place of the person's: for tests.
    /// Borrowed, for as long as the seat.
    table: ?[]const u8 = null,
    /// Loads the functions. Tests replace it; apps leave it.
    load_api: *const fn (why: []u8) ?*const Api = load,

    /// The person's locale, as `setlocale` would find it: the first of `LC_ALL`, `LC_CTYPE` and
    /// `LANG` that is set and not empty, else "C".
    pub fn of(environ: os.Environ) Source {
        for ([_][]const u8{ "LC_ALL", "LC_CTYPE", "LANG" }) |name| {
            const value = environ.get(name) orelse continue;
            if (value.len > 0) return named(value);
        }
        return named("C");
    }

    /// A locale by name ("de_DE.UTF-8"). One too long to be real counts as "C".
    pub fn named(name: []const u8) Source {
        var s: Source = .{};
        const kept = if (name.len > 0 and name.len <= s.locale_buf.len) name else "C";
        @memcpy(s.locale_buf[0..kept.len], kept);
        s.locale_len = @intCast(kept.len);
        return s;
    }

    /// Sequences written out, such as `<Multi_key> <a> <b> : "ab"`, one a line, each line ending
    /// with a newline: libxkbcommon refuses a last line without one (1.13.1), so `Compose.init`
    /// refuses such a table rather than lose that sequence without a word.
    pub fn text(table: []const u8) Source {
        var s = named("C");
        s.table = table;
        return s;
    }

    /// The locale's name.
    pub fn locale(s: *const Source) [:0]const u8 {
        return s.locale_buf[0..s.locale_len :0];
    }
};

/// What one key press means.
pub const Result = union(enum) {
    /// No part of a sequence: the key is itself.
    plain,
    /// It begins or continues a sequence: it types nothing yet, and isn't a key to act on.
    composing,
    /// It broke a sequence off, and did nothing else.
    cancelled,
    /// It ended a sequence, which gives this text in place of the key's own. Empty when the table
    /// gives something that can't be inserted (a control character).
    composed: []const u8,
};

/// One keyboard's place in a table of sequences.
pub const Compose = struct {
    api: *const Api,
    table: *Table,
    state: *State,
    /// A sequence has begun and not ended.
    going: bool = false,

    /// Reads the table, for the locale in `source` or else for "C".
    pub fn init(api: *const Api, ctx: *xkb.Context, source: *const Source) error{ NoTable, NoState, NoNewline }!Compose {
        const table = (if (source.table) |t| table: {
            if (t.len > 0 and t[t.len - 1] != '\n') return error.NoNewline;
            break :table api.xkb_compose_table_new_from_buffer(ctx, t.ptr, t.len, source.locale(), format_text_v1, 0);
        } else
            // A locale the system doesn't know has no table (seen with 1.13.1); C's has the same
            // dead keys.
            api.xkb_compose_table_new_from_locale(ctx, source.locale(), 0) orelse
                api.xkb_compose_table_new_from_locale(ctx, "C", 0)) orelse return error.NoTable;
        errdefer api.xkb_compose_table_unref(table);
        const state = api.xkb_compose_state_new(table, 0) orelse return error.NoState;
        return .{ .api = api, .table = table, .state = state };
    }

    /// Gives the table back.
    pub fn deinit(c: *Compose) void {
        c.api.xkb_compose_state_unref(c.state);
        c.api.xkb_compose_table_unref(c.table);
        c.* = undefined;
    }

    /// Forgets the sequence begun, if any: focus went, the layout changed.
    pub fn reset(c: *Compose) void {
        c.api.xkb_compose_state_reset(c.state);
        c.going = false;
    }

    /// Takes a key press: its keysym and the modifiers in force. `buf` is where a `composed` text
    /// goes: 256 bytes hold any the library gives (it skips longer ones in the table).
    pub fn press(c: *Compose, sym: keys.Keysym, mods: keys.Mods, buf: []u8) Result {
        if (!mods.types() or sym == keys.keysym.none) {
            c.reset();
            return .plain;
        }
        // Shift and the like, in the middle of a sequence or not, change nothing.
        if (c.api.xkb_compose_state_feed(c.state, sym) == feed_ignored) return .plain;
        switch (c.api.xkb_compose_state_get_status(c.state)) {
            status_composing => {
                c.going = true;
                return .composing;
            },
            status_composed => {
                const n = c.api.xkb_compose_state_get_utf8(c.state, buf.ptr, buf.len);
                c.reset();
                if (n <= 0 or n >= buf.len) return .{ .composed = "" };
                const out = buf[0..@intCast(n)];
                return .{ .composed = if (xkb.printable(out)) out else "" };
            },
            status_cancelled => {
                c.reset();
                return .cancelled;
            },
            else => return .plain,
        }
    }

    /// What a held key's repeat composes: the text of a sequence that is this key alone
    /// (`<KP_Separator> : "."`), or null. A repeat is never a step of a longer sequence: a dead key
    /// held down would finish itself.
    pub fn repeated(c: *Compose, sym: keys.Keysym, mods: keys.Mods, buf: []u8) ?[]const u8 {
        if (c.going) return null;
        const r = c.press(sym, mods, buf);
        c.reset();
        return if (r == .composed) r.composed else null;
    }
};

const testing = std.testing;

/// A library context and `source`'s table, or a skip that says why.
fn composeOrSkip(source: *const Source) !struct { xkb: *const xkb.Api, ctx: *xkb.Context, compose: Compose } {
    var why: [256]u8 = undefined;
    const api = xkb.load(&why) orelse {
        std.debug.print("skipped: a compose test needs libxkbcommon ({s})\n", .{std.mem.sliceTo(&why, 0)});
        return error.SkipZigTest;
    };
    const ctx = api.xkb_context_new(3) orelse return error.NoContext;
    errdefer api.xkb_context_unref(ctx);
    api.xkb_context_set_log_level(ctx, 10);
    return .{ .xkb = api, .ctx = ctx, .compose = try .init(load(&why).?, ctx, source) };
}

test "the locale is the first of LC_ALL, LC_CTYPE and LANG that says something" {
    const block = struct {
        fn of(comptime vars: []const [*:0]const u8) Source {
            const list = comptime blk: {
                var l: [vars.len:null]?[*:0]const u8 = undefined;
                for (vars, &l) |v, *x| x.* = v;
                break :blk l;
            };
            return .of(.{ .block = &list });
        }
    };
    try testing.expectEqualStrings("C", block.of(&.{}).locale());
    try testing.expectEqualStrings("de_DE.UTF-8", block.of(&.{"LANG=de_DE.UTF-8"}).locale());
    try testing.expectEqualStrings("fr_FR", block.of(&.{ "LANG=de_DE.UTF-8", "LC_CTYPE=fr_FR" }).locale());
    try testing.expectEqualStrings("pl_PL", block.of(&.{ "LANG=de_DE.UTF-8", "LC_CTYPE=fr_FR", "LC_ALL=pl_PL" }).locale());
    try testing.expectEqualStrings("de_DE", block.of(&.{ "LC_ALL=", "LANG=de_DE" }).locale());
    try testing.expectEqualStrings("C", Source.named("a-locale-name-that-is-longer-than-any-the-system-could-have-for-real").locale());
    try testing.expectEqualStrings("C", Source.named("").locale());
}

test "sequences: composed, continued past Shift, broken off, forgotten by a shortcut" {
    const source: Source = .text(
        \\<dead_acute> <e> : "é"
        \\<dead_acute> <E> : "É"
        \\<dead_acute> <dead_acute> : "´"
        \\<Multi_key> <b> : BackSpace
        \\<KP_Separator> : "."
        \\
    );
    var t = try composeOrSkip(&source);
    defer t.xkb.xkb_context_unref(t.ctx);
    const c = &t.compose;
    defer c.deinit();
    var buf: [256]u8 = undefined;
    const acute = 0xfe51;
    const shift = 0xffe1;
    try testing.expect(c.press('e', .{}, &buf) == .plain);
    try testing.expect(c.press(acute, .{}, &buf) == .composing and c.going);
    try testing.expect(c.press(shift, .{}, &buf) == .plain and c.going);
    try testing.expectEqualStrings("É", c.press('E', .{ .shift = true }, &buf).composed);
    try testing.expect(!c.going);
    // Nothing has ´ with f: both are gone, and the next key is itself.
    _ = c.press(acute, .{}, &buf);
    try testing.expect(c.press('f', .{}, &buf) == .cancelled);
    try testing.expect(c.press('e', .{}, &buf) == .plain);
    // Ctrl+C in the middle is Ctrl+C, and the accent is forgotten. So is it with Alt and Super.
    for ([_]keys.Mods{ .{ .ctrl = true }, .{ .alt = true }, .{ .super = true } }) |mods| {
        _ = c.press(acute, .{}, &buf);
        try testing.expect(c.press('e', mods, &buf) == .plain);
        try testing.expect(c.press('e', .{}, &buf) == .plain);
    }
    // A result that isn't text is no text, but the keys were still taken.
    _ = c.press(0xff20, .{}, &buf);
    try testing.expectEqualStrings("", c.press('b', .{}, &buf).composed);
    // A repeat composes only what the key does alone, and leaves no sequence behind.
    try testing.expectEqualStrings(".", c.repeated(0xffac, .{}, &buf).?);
    try testing.expect(c.repeated(acute, .{}, &buf) == null and !c.going);
    try testing.expect(c.press('e', .{}, &buf) == .plain);
}

test "the longest text the library keeps fits; a longer one isn't in the table" {
    inline for (.{ 255, 256 }) |n| {
        const line = "<Multi_key> <a> : \"" ++ @as([n]u8, @splat('x')) ++ "\"\n";
        const source: Source = .text(line);
        var t = try composeOrSkip(&source);
        defer t.xkb.xkb_context_unref(t.ctx);
        defer t.compose.deinit();
        var buf: [256]u8 = undefined;
        const first = t.compose.press(0xff20, .{}, &buf);
        if (n == 255) {
            try testing.expect(first == .composing);
            try testing.expectEqual(@as(usize, 255), t.compose.press('a', .{}, &buf).composed.len);
        } else try testing.expect(first == .plain);
    }
}

test "a table whose last line has no newline is refused, not cut short" {
    const source: Source = .text("<dead_acute> <e> : \"é\"\n<KP_Separator> : \".\"");
    try testing.expectError(error.NoNewline, composeOrSkip(&source));
}

test "a locale nobody has still gets a table" {
    const source: Source = .named("no_SUCH.locale");
    var t = composeOrSkip(&source) catch |err| switch (err) {
        error.NoTable => {
            std.debug.print("skipped: this machine has no Compose files (/usr/share/X11/locale)\n", .{});
            return error.SkipZigTest;
        },
        else => return err,
    };
    defer t.xkb.xkb_context_unref(t.ctx);
    t.compose.deinit();
}

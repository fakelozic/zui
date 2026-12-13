//! Typed text as commits (`Options.compose`): what each key press types, with dead keys and
//! Compose, kept until the app takes it (`Seat.takeCommit`), and which keys a sequence ate.
//!
//! **One key, one meaning.** A press is either a key (a `KeyEvent`, and a commit when it types
//! something) or part of a sequence. A sequence's keys give no `KeyEvent` at all, not for the
//! press, a repeat or the release: otherwise the Escape that drops an accent would also close the
//! dialog, and the Space that ends "´ Space" would also press a button. They still count as held
//! (`Keyboard.isHeld`).
//!
//! **Repeats.** The key that ended a sequence then repeats as itself: é, then eee. The keys that
//! began it or broke it off type nothing while held, so no repeat is even timed.

const std = @import("std");
const keys = @import("keys.zig");
const xkb = @import("xkb.zig");
const compose = @import("compose.zig");
const event = @import("event.zig");

/// Evdev codes end at `KEY_MAX` (0x2ff). A key past it is never part of a sequence.
const Codes = std.bit_set.Static(0x300);

/// Where a commit comes from: what a `KeyEvent` would say of the press.
pub const Press = struct {
    /// The key's evdev code.
    code: u32,
    /// The modifiers in force.
    mods: keys.Mods,
    /// The surface with keyboard focus.
    surface: u32,
    /// The press's serial.
    serial: u32,
    /// Its time in ms, or 0.
    time: u32,
};

/// The typing of one keyboard.
pub const Typing = struct {
    /// Where the sequences come from.
    source: compose.Source,
    /// The sequences, once a keymap has come; null without them (plain keys still type).
    sequences: ?compose.Compose = null,
    /// Looked for: a failure isn't repeated with each keymap.
    tried: bool = false,
    /// Keys held that a sequence ate.
    eaten: Codes = .empty,
    /// Those of them that began, continued or broke off a sequence: no text from their repeats.
    silent: Codes = .empty,
    /// The text not taken yet.
    waiting: ?event.Commit = null,
    why_buf: [192]u8 = undefined,
    why_len: u8 = 0,

    /// What a press turned out to be.
    pub const Kind = enum {
        /// A key to tell the app about.
        key,
        /// The end of a sequence: its text is the commit, and the key is nothing else.
        composed,
        /// Part of a sequence, or what broke it off: nothing to tell.
        silent,
    };

    /// Loads the sequences with the keymap's context, the first time there is one.
    pub fn start(t: *Typing, ctx: *xkb.Context) void {
        if (t.tried) return;
        t.tried = true;
        t.why_len = 0;
        const api = t.source.load_api(&t.why_buf) orelse {
            t.why_len = @intCast(std.mem.sliceTo(&t.why_buf, 0).len);
            return;
        };
        t.sequences = compose.Compose.init(api, ctx, &t.source) catch |err| {
            const words = std.fmt.bufPrint(&t.why_buf, "{s} (locale {s})", .{ switch (err) {
                error.NoTable => "no Compose file",
                error.NoState => "libxkbcommon ran out of memory",
                error.NoNewline => "the Compose text's last line has no newline",
            }, t.source.locale() }) catch &t.why_buf;
            t.why_len = @intCast(words.len);
            return;
        };
    }

    /// Why there are no sequences, if they were looked for and not found; empty otherwise.
    pub fn why(t: *const Typing) []const u8 {
        return t.why_buf[0..t.why_len];
    }

    /// Gives the table back; the next `start` loads it again.
    pub fn stop(t: *Typing) void {
        if (t.sequences) |*c| c.deinit();
        t.sequences = null;
        t.tried = false;
        t.forget();
    }

    /// Breaks off the sequence begun, if any. The keys it ate stay eaten until they come up.
    pub fn breakOff(t: *Typing) void {
        if (t.sequences) |*c| c.reset();
    }

    /// Focus came or went: no sequence, and no key of one, goes on. Text already typed stays, with
    /// the surface it was typed into.
    pub fn forget(t: *Typing) void {
        t.breakOff();
        t.eaten = .empty;
        t.silent = .empty;
    }

    /// Takes a key press, read through `x`.
    pub fn press(t: *Typing, x: *const xkb.Xkb, p: Press) Kind {
        _ = t.released(p.code);
        var buf: [event.Commit.max + 1]u8 = undefined;
        if (p.code < Codes.bit_length) if (t.sequences) |*c| switch (c.press(x.sym(p.code), p.mods, &buf)) {
            .plain => {},
            .composing, .cancelled => {
                t.eaten.set(p.code);
                t.silent.set(p.code);
                return .silent;
            },
            .composed => |words| {
                t.eaten.set(p.code);
                t.commit(words, p);
                return .composed;
            },
        };
        if (p.mods.types()) t.commit(x.textInto(p.code, &buf), p);
        return .key;
    }

    /// Takes a held key's repeat. False: a sequence ate the key, so there is no `KeyEvent`.
    pub fn repeat(t: *Typing, x: *const xkb.Xkb, p: Press) bool {
        const ate = p.code < Codes.bit_length and t.eaten.isSet(p.code);
        if (ate and t.silent.isSet(p.code)) return false;
        const going = if (t.sequences) |*c| c.going else false;
        if (p.mods.types() and !going) {
            var buf: [event.Commit.max + 1]u8 = undefined;
            const alone = if (t.sequences) |*c| c.repeated(x.sym(p.code), p.mods, &buf) else null;
            t.commit(alone orelse x.textInto(p.code, &buf), p);
        }
        return !ate;
    }

    /// Key `code` came up. True: a sequence had eaten it, so its release isn't told either.
    pub fn released(t: *Typing, code: u32) bool {
        if (code >= Codes.bit_length or !t.eaten.isSet(code)) return false;
        t.eaten.unset(code);
        t.silent.unset(code);
        return true;
    }

    /// The text typed since the last call.
    pub fn take(t: *Typing) ?event.Commit {
        defer t.waiting = null;
        return t.waiting;
    }

    fn commit(t: *Typing, words: []const u8, p: Press) void {
        // Without focus there is nobody to type to (keys still come; text for nobody can't).
        if (words.len == 0 or p.surface == 0) return;
        // Not taken in time: it goes on in the same commit, so an app that asks once for several
        // messages misses nothing.
        if (t.waiting) |*w| if (w.surface == p.surface and w.len + words.len <= event.Commit.max) {
            @memcpy(w.buf[w.len..][0..words.len], words);
            w.len += @intCast(words.len);
            w.serial = p.serial;
            w.time = p.time;
            return;
        };
        t.waiting = .{ .len = @intCast(words.len), .surface = p.surface, .serial = p.serial, .time = p.time };
        @memcpy(t.waiting.?.buf[0..words.len], words);
    }
};

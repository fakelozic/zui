//! The keyboard: keymap, focus, held keys, modifiers and repeat, read by position or through
//! libxkbcommon.
//!
//! **Two modes.** Positional needs no library: keys are `Key`s by position, modifiers come from
//! the real-modifier bits, there are no keysyms and no text. That is enough for shortcuts. With
//! libxkbcommon (loaded with `dlopen` when the seat starts, if `Options.xkb`) and an xkb_v1
//! keymap from the compositor, each key also has its keysym and its text in the person's
//! layout, and the keymap says which keys repeat. If the library is missing, or the keymap is
//! absent or broken, keys stay positional and `why` says so. A later good keymap switches back.
//!
//! **Focus.** `enter` brings the keys already held: they are kept as held (so a shortcut's
//! modifier key pressed before focus counts) but are not turned into presses, as the protocol
//! asks. `leave` resets the keyboard's whole logical state: held keys, the repeat, the modifiers.
//!
//! **Typed text.** Without `Options.compose` a key's text is in its `KeyEvent`, and dead keys type
//! nothing. With it, text comes as commits (`takeCommit`, typing.zig) and a sequence's keys aren't
//! told as keys.
//!
//! **The keymap's descriptor** is closed on every path, right after it is read.
//!
//! From ryos's `kbd.zig` (keymap, state, text, repeat clamps), tape's keyboard handler (format
//! check, repeat stopped by a new keymap and by rate 0, modifiers by name) and lull's (positional
//! keys, modifiers by mask, everything dropped on leave).

const std = @import("std");
const os = @import("os");
const wl = @import("wl");
const keys = @import("keys.zig");
const keymap = @import("keymap.zig");
const xkb = @import("xkb.zig");
const compose = @import("compose.zig");
const typing_mod = @import("typing.zig");
const repeat_mod = @import("repeat.zig");
const event = @import("event.zig");

const p = wl.protocol;

/// The most keys tracked as held at once (a full rollover keyboard can hold more; the rest are
/// still reported, just not remembered).
pub const max_held = 16;

/// The keyboard's state.
pub const Keyboard = struct {
    /// The `wl_keyboard`, or 0 when the seat has none.
    id: u32 = 0,
    /// Its version (repeat_info from 4, "repeated" keys from 10).
    version: u32 = 0,
    /// The surface with keyboard focus (0: none).
    focus: u32 = 0,
    /// The serial of the focus's enter.
    focus_serial: u32 = 0,
    held_buf: [max_held]u32 = undefined,
    held_len: u8 = 0,
    /// The modifiers in force.
    mods: keys.Mods = .{},
    /// The repeat timer.
    repeat: repeat_mod.Repeat = .{},
    /// libxkbcommon and the keymap, when the library is loaded; null for positional only.
    xkb: ?xkb.Xkb = null,
    /// Typed text as commits, with dead keys and Compose; null: text is in the key events.
    typing: ?typing_mod.Typing = null,
    why_buf: [192]u8 = undefined,
    why_len: u8 = 0,
    /// Read a keymap only once a surface has focus (`Options.keymap`).
    on_focus: bool = false,
    /// The keymap that waits for focus.
    waiting: ?Waiting = null,

    const Waiting = struct { format: u32, fd: os.sys.fd_t, size: u32 };

    /// How keys are read now.
    pub fn mode(k: *const Keyboard) event.Mode {
        if (k.xkb) |*x| if (x.ready()) return .xkb;
        return .positional;
    }

    /// Why keys are positional (empty in xkb mode): the library is missing, xkb is off, or
    /// the keymap is absent or broken.
    pub fn why(k: *const Keyboard) []const u8 {
        if (k.mode() == .xkb) return "";
        return k.why_buf[0..k.why_len];
    }

    /// Why dead keys and Compose sequences don't work (empty when they do): they are off, there is
    /// no keymap, libxkbcommon lacks the functions, or there is no Compose file.
    pub fn composeWhy(k: *const Keyboard) []const u8 {
        const t = if (k.typing) |*t| t else return "compose is off (Options.compose)";
        if (t.sequences != null) return if (k.mode() == .xkb) "" else k.why();
        if (t.tried) return t.why();
        return if (k.mode() == .xkb) "no keymap has come since useCompose: call it before the first one" else k.why();
    }

    /// The text typed since the last call, or null (always null without `useCompose`).
    pub fn takeCommit(k: *Keyboard) ?event.Commit {
        return if (k.typing) |*t| t.take() else null;
    }

    /// The keys held now (evdev codes), including those already held when focus came.
    pub fn held(k: *const Keyboard) []const u32 {
        return k.held_buf[0..k.held_len];
    }

    /// Key `key` is held now.
    pub fn isHeld(k: *const Keyboard, key: keys.Key) bool {
        return std.mem.findScalar(u32, k.held(), key.code()) != null;
    }

    /// When the held key next repeats (monotonic ns), or null.
    pub fn deadline(k: *const Keyboard) ?u64 {
        return k.repeat.deadline();
    }

    /// Gives the keymap and the library's state back.
    pub fn deinit(k: *Keyboard) void {
        k.dropWaiting();
        if (k.typing) |*t| t.stop();
        if (k.xkb) |*x| x.deinit();
        k.xkb = null;
    }

    fn dropWaiting(k: *Keyboard) void {
        if (k.waiting) |w| os.sys.close(w.fd);
        k.waiting = null;
    }

    /// Reads the keymap that waited for focus.
    fn readWaiting(k: *Keyboard) void {
        const w = k.waiting orelse return;
        defer k.dropWaiting();
        k.loadKeymap(w.format, w.fd, w.size);
        k.setMods(k.mods.depressed, k.mods.latched, k.mods.locked, k.mods.group);
    }

    /// Text comes as commits from now on, with the sequences of `source`; null: in the key events
    /// again, without sequences. The table is read with the next keymap. Needs `useXkb`.
    pub fn useCompose(k: *Keyboard, source: ?compose.Source) void {
        if (k.typing) |*t| t.stop();
        k.typing = if (source) |s| .{ .source = s } else null;
    }

    /// Uses `api` for keymaps from now on (null: positional only, with `reason` as the why).
    pub fn useXkb(k: *Keyboard, api: ?*const xkb.Api, reason: []const u8) void {
        if (k.typing) |*t| t.stop();
        if (k.xkb) |*x| x.deinit();
        k.xkb = if (api) |a| .{ .api = a } else null;
        k.say("{s}", .{reason});
    }

    fn say(k: *Keyboard, comptime fmt: []const u8, args: anytype) void {
        const text = std.fmt.bufPrint(&k.why_buf, fmt, args) catch k.why_buf[0..];
        k.why_len = @intCast(text.len);
    }

    /// The device went (or the seat lost its keyboard): forget the keymap, focus and keys.
    /// Returns the surface that had focus (0: none).
    pub fn lose(k: *Keyboard) u32 {
        const had = k.focus;
        k.dropWaiting();
        k.resetFocus();
        if (k.xkb) |*x| {
            x.clear();
            // Whatever was said about the last keymap is old news now.
            k.say("no keymap yet (the keyboard went)", .{});
        }
        k.id = 0;
        k.version = 0;
        k.repeat = .{};
        return had;
    }

    fn resetFocus(k: *Keyboard) void {
        k.focus = 0;
        k.held_len = 0;
        k.repeat.stop();
        if (k.typing) |*t| t.forget();
        k.setMods(0, 0, 0, 0);
    }

    fn setMods(k: *Keyboard, depressed: u32, latched: u32, locked: u32, group: u32) void {
        if (k.xkb) |*x| if (x.ready()) {
            x.updateMask(depressed, latched, locked, group);
            k.mods = x.mods(depressed, latched, locked, group);
            return;
        };
        k.mods = keys.Mods.fromMasks(depressed, latched, locked, group);
    }

    /// Takes one `wl_keyboard` event at time `now` (monotonic ns). Owns the keymap's
    /// descriptor and closes it.
    pub fn take(k: *Keyboard, e: p.wl_keyboard.Event, now: u64) ?event.Event {
        switch (e) {
            .keymap => |m| {
                const fd: os.sys.fd_t = @backingInt(m.fd);
                k.dropWaiting();
                if (k.on_focus and k.focus == 0) {
                    // No key can come before focus does.
                    k.waiting = .{ .format = m.format, .fd = fd, .size = m.size };
                    return null;
                }
                defer os.sys.close(fd);
                // A held key's code may mean another key in the new map (tape).
                k.repeat.stop();
                // So may the rest of a sequence. Its keys still come up unseen.
                if (k.typing) |*t| t.breakOff();
                k.loadKeymap(m.format, fd, m.size);
                // The new state starts from the modifiers already in force.
                k.setMods(k.mods.depressed, k.mods.latched, k.mods.locked, k.mods.group);
                return .{ .keymap = k.mode() };
            },
            .enter => |m| {
                k.readWaiting();
                k.resetFocus();
                k.focus = m.surface;
                k.focus_serial = m.serial;
                var i: usize = 0;
                while (i + 4 <= m.keys.bytes.len and k.held_len < max_held) : (i += 4) {
                    k.hold(std.mem.readInt(u32, m.keys.bytes[i..][0..4], .little));
                }
                return .{ .focus = .{ .surface = m.surface, .in = true, .serial = m.serial } };
            },
            .leave => |m| {
                const surface = if (m.surface != 0) m.surface else k.focus;
                k.resetFocus();
                return .{ .focus = .{ .surface = surface, .in = false, .serial = m.serial } };
            },
            .key => |m| {
                const state: event.KeyState = switch (m.state) {
                    p.wl_keyboard.KeyState.released => .released,
                    p.wl_keyboard.KeyState.pressed => .pressed,
                    p.wl_keyboard.KeyState.repeated => .repeated,
                    else => return null,
                };
                switch (state) {
                    .pressed => {
                        k.hold(m.key);
                        const kind = k.typed(m.key, m.serial, m.time);
                        // A dead key held down types nothing, so there is nothing to wake for. A
                        // key held before it stops too: its letters would land in the sequence.
                        if (kind == .silent) {
                            k.repeat.stop();
                            return null;
                        }
                        // A key that doesn't repeat (Shift) leaves a held key repeating, as X does.
                        if (k.repeats(m.key)) k.repeat.start(m.key, m.serial, now);
                        if (kind == .composed) return null;
                    },
                    .repeated => {
                        // The compositor repeats (v10): never repeat it a second time here.
                        k.repeat.compositorRepeats();
                        if (!k.typedAgain(m.key, m.serial, m.time)) return null;
                    },
                    .released => {
                        k.unhold(m.key);
                        k.repeat.released(m.key);
                        if (k.typing) |*t| if (t.released(m.key)) return null;
                    },
                }
                return .{ .key = k.keyEvent(m.key, state, m.serial, m.time) };
            },
            .modifiers => |m| {
                const before = k.mods;
                k.setMods(m.mods_depressed, m.mods_latched, m.mods_locked, m.group);
                // Another layout: its first letter starts afresh, it doesn't vanish with the accent.
                if (before.group != k.mods.group) if (k.typing) |*t| t.breakOff();
                if (before.eql(k.mods)) return null;
                return .{ .modifiers = k.mods };
            },
            .repeat_info => |m| {
                k.repeat.setInfo(m.rate, m.delay);
                return null;
            },
        }
    }

    /// The held key's repeat, if one is due at `now`. With `useCompose`, look at `takeCommit` also
    /// when this is null: the key that ended a sequence repeats as text alone.
    pub fn repeatDue(k: *Keyboard, now: u64) ?event.KeyEvent {
        const code = k.repeat.due(now) orelse return null;
        if (!k.typedAgain(code, k.repeat.serial, 0)) return null;
        return k.keyEvent(code, .repeated, k.repeat.serial, 0);
    }

    fn pressOf(k: *const Keyboard, code: u32, serial: u32, time: u32) typing_mod.Press {
        return .{ .code = code, .mods = k.mods, .surface = k.focus, .serial = serial, .time = time };
    }

    /// What the press of `code` is, its text committed. Without `useCompose` or a keymap, a key.
    fn typed(k: *Keyboard, code: u32, serial: u32, time: u32) typing_mod.Typing.Kind {
        const t = if (k.typing) |*t| t else return .key;
        const x = if (k.xkb) |*x| x else return .key;
        return if (x.ready()) t.press(x, k.pressOf(code, serial, time)) else .key;
    }

    /// The same for a repeat: whether there is a key event for it.
    fn typedAgain(k: *Keyboard, code: u32, serial: u32, time: u32) bool {
        const t = if (k.typing) |*t| t else return true;
        const x = if (k.xkb) |*x| x else return true;
        return t.repeat(x, k.pressOf(code, serial, time));
    }

    fn loadKeymap(k: *Keyboard, format: u32, fd: os.sys.fd_t, size: u32) void {
        // Positional only (no library, or xkb off): the file isn't read, and `why` keeps
        // saying why there is no library.
        const x = if (k.xkb) |*x| x else return;
        x.clear();
        var mapped = keymap.Mapped.map(format, fd, size) catch |err| {
            return switch (err) {
                error.MapFailed => k.say("{s} ({s})", .{ keymap.describe(err), @tagName(os.sys.last) }),
                error.UnknownFormat => k.say("{s} ({d})", .{ keymap.describe(err), format }),
                error.TooBig, error.Short => k.say("{s} ({d} bytes)", .{ keymap.describe(err), size }),
                else => k.say("{s}", .{keymap.describe(err)}),
            };
        };
        defer mapped.unmap();
        x.setKeymap(mapped.text) catch |err| switch (err) {
            error.BadKeymap => k.say("libxkbcommon couldn't read the keymap", .{}),
            error.NoContext, error.NoState => k.say("libxkbcommon ran out of memory", .{}),
        };
        if (k.typing) |*t| if (x.ready()) t.start(x.context.?);
    }

    fn repeats(k: *const Keyboard, code: u32) bool {
        if (k.xkb) |*x| if (x.ready()) return x.repeats(code);
        return keys.Key.from(code).repeats();
    }

    fn hold(k: *Keyboard, code: u32) void {
        if (std.mem.findScalar(u32, k.held(), code) != null) return;
        if (k.held_len == max_held) return;
        k.held_buf[k.held_len] = code;
        k.held_len += 1;
    }

    fn unhold(k: *Keyboard, code: u32) void {
        const i = std.mem.findScalar(u32, k.held(), code) orelse return;
        k.held_buf[i] = k.held_buf[k.held_len - 1];
        k.held_len -= 1;
    }

    fn keyEvent(k: *const Keyboard, code: u32, state: event.KeyState, serial: u32, time: u32) event.KeyEvent {
        var out: event.KeyEvent = .{ .key = .from(code), .state = state, .mods = k.mods, .surface = k.focus, .serial = serial, .time = time };
        if (k.xkb) |*x| if (x.ready()) {
            // Read again for each repeat: a Shift pressed meanwhile turns "a" into "A" (ryos).
            out.sym = x.sym(code);
            out.label = x.label(code, out.sym);
            if (state != .released and k.typing == null) out.text_len = @intCast(x.text(code, &out.text_buf).len);
        };
        return out;
    }
};

const testing = std.testing;

fn keyArray(codes: []const u32, buf: []u8) wl.Array {
    for (codes, 0..) |c, i| std.mem.writeInt(u32, buf[i * 4 ..][0..4], c, .little);
    return .{ .bytes = buf[0 .. codes.len * 4] };
}

test "positional: keys, modifiers by mask, focus with keys held, all reset on leave" {
    var k: Keyboard = .{ .id = 4, .version = 9 };
    k.useXkb(null, "xkb is off");
    try testing.expectEqual(event.Mode.positional, k.mode());
    try testing.expectEqualStrings("xkb is off", k.why());
    var buf: [8]u8 = undefined;
    const focus = k.take(.{ .enter = .{ .serial = 2, .surface = 10, .keys = keyArray(&.{ 29, 30 }, &buf) } }, 0).?.focus;
    try testing.expect(focus.in);
    try testing.expectEqual(@as(u32, 10), k.focus);
    try testing.expect(k.isHeld(.left_ctrl) and k.isHeld(.a));
    try testing.expectEqual(@as(?u64, null), k.deadline()); // keys held at enter don't repeat
    const mods = k.take(.{ .modifiers = .{ .serial = 3, .mods_depressed = keys.mask.control, .mods_latched = 0, .mods_locked = 0, .group = 0 } }, 0).?.modifiers;
    try testing.expect(mods.ctrl and !mods.shift);
    // The same modifiers again: nothing new.
    try testing.expect(k.take(.{ .modifiers = .{ .serial = 4, .mods_depressed = keys.mask.control, .mods_latched = 0, .mods_locked = 0, .group = 0 } }, 0) == null);
    const s = k.take(.{ .key = .{ .serial = 5, .time = 77, .key = keys.Key.s.code(), .state = 1 } }, 1000).?.key;
    try testing.expect(s.is(.s, .{ .ctrl = true }));
    try testing.expectEqual(@as(u32, 0), s.sym);
    try testing.expectEqual(@as(usize, 0), s.text().len);
    try testing.expectEqual(@as(u32, 10), s.surface);
    try testing.expectEqual(@as(u32, 77), s.time);
    try testing.expectEqual(@as(?u64, 1000 + 600 * std.time.ns_per_ms), k.deadline());
    const left = k.take(.{ .leave = .{ .serial = 6, .surface = 10 } }, 0).?.focus;
    try testing.expect(!left.in);
    try testing.expectEqual(@as(u32, 0), k.focus);
    try testing.expectEqual(@as(usize, 0), k.held().len);
    try testing.expect(k.mods.none());
    try testing.expectEqual(@as(?u64, null), k.deadline());
}

test "a held key repeats at the rate given, and stops on release or another key" {
    var k: Keyboard = .{ .id = 4, .version = 9 };
    _ = k.take(.{ .repeat_info = .{ .rate = 10, .delay = 300 } }, 0);
    const ms = std.time.ns_per_ms;
    _ = k.take(.{ .key = .{ .serial = 1, .time = 0, .key = keys.Key.left.code(), .state = 1 } }, 0);
    try testing.expect(k.repeatDue(299 * ms) == null);
    const r = k.repeatDue(300 * ms).?;
    try testing.expectEqual(keys.Key.left, r.key);
    try testing.expectEqual(event.KeyState.repeated, r.state);
    try testing.expectEqual(@as(u32, 1), r.serial);
    try testing.expectEqual(@as(?u64, 400 * ms), k.deadline());
    // Shift doesn't repeat, so it leaves Left repeating.
    _ = k.take(.{ .key = .{ .serial = 2, .time = 0, .key = keys.Key.left_shift.code(), .state = 1 } }, 350 * ms);
    try testing.expectEqual(@as(?u64, 400 * ms), k.deadline());
    // Another repeating key takes over.
    _ = k.take(.{ .key = .{ .serial = 3, .time = 0, .key = keys.Key.right.code(), .state = 1 } }, 360 * ms);
    try testing.expectEqual(@as(?u64, 660 * ms), k.deadline());
    // Releasing Left now changes nothing; releasing Right stops it.
    _ = k.take(.{ .key = .{ .serial = 4, .time = 0, .key = keys.Key.left.code(), .state = 0 } }, 370 * ms);
    try testing.expect(k.deadline() != null);
    const up = k.take(.{ .key = .{ .serial = 5, .time = 0, .key = keys.Key.right.code(), .state = 0 } }, 380 * ms).?.key;
    try testing.expectEqual(event.KeyState.released, up.state);
    try testing.expectEqual(@as(?u64, null), k.deadline());
    // An unknown key state is ignored.
    try testing.expect(k.take(.{ .key = .{ .serial = 6, .time = 0, .key = 30, .state = 9 } }, 0) == null);
}

test "a compositor that repeats itself (v10) is passed on, never doubled" {
    var k: Keyboard = .{ .id = 4, .version = 10 };
    _ = k.take(.{ .repeat_info = .{ .rate = 0, .delay = 0 } }, 0);
    _ = k.take(.{ .key = .{ .serial = 1, .time = 0, .key = 30, .state = 1 } }, 0);
    try testing.expectEqual(@as(?u64, null), k.deadline());
    const again = k.take(.{ .key = .{ .serial = 2, .time = 5, .key = 30, .state = 2 } }, 0).?.key;
    try testing.expectEqual(event.KeyState.repeated, again.state);
    try testing.expect(k.isHeld(.a));
    try testing.expect(k.repeat.by_compositor);
    // A compositor that sends "repeated" despite a non-zero rate: client repeat stops at once.
    _ = k.take(.{ .repeat_info = .{ .rate = 25, .delay = 100 } }, 0);
    _ = k.take(.{ .key = .{ .serial = 3, .time = 0, .key = 31, .state = 1 } }, 0);
    try testing.expect(k.deadline() != null);
    _ = k.take(.{ .key = .{ .serial = 4, .time = 0, .key = 31, .state = 2 } }, 0);
    try testing.expectEqual(@as(?u64, null), k.deadline());
}

test "a keymap in positional-only mode is not read, and its descriptor is closed" {
    var k: Keyboard = .{ .id = 4, .version = 9 };
    k.useXkb(null, "xkb is off");
    const fd = try keymap.memfdWith("anything\x00");
    const mode = k.take(.{ .keymap = .{ .format = 0, .fd = @fromBackingInt(fd), .size = 9 } }, 0).?.keymap;
    try testing.expectEqual(event.Mode.positional, mode);
    try testing.expectEqualStrings("xkb is off", k.why());
    // The descriptor was closed: it is no longer valid.
    try testing.expectError(error.Failed, os.sys.fstat(fd));
    try testing.expectEqual(std.os.linux.E.BADF, os.sys.last);
    // An xkb keymap: still not read, and the reason stays.
    const fd2 = try keymap.memfdWith("anything\x00");
    _ = k.take(.{ .keymap = .{ .format = 1, .fd = @fromBackingInt(fd2), .size = 9 } }, 0);
    try testing.expectEqualStrings("xkb is off", k.why());
    try testing.expectError(error.Failed, os.sys.fstat(fd2));
}

test "losing the keyboard forgets focus, keys and repeat" {
    var k: Keyboard = .{ .id = 4, .version = 9 };
    var buf: [4]u8 = undefined;
    _ = k.take(.{ .enter = .{ .serial = 2, .surface = 10, .keys = keyArray(&.{30}, &buf) } }, 0);
    _ = k.take(.{ .key = .{ .serial = 3, .time = 0, .key = 31, .state = 1 } }, 0);
    try testing.expectEqual(@as(u32, 10), k.lose());
    try testing.expectEqual(@as(u32, 0), k.id);
    try testing.expectEqual(@as(usize, 0), k.held().len);
    try testing.expectEqual(@as(?u64, null), k.deadline());
    try testing.expectEqual(@as(u32, 0), k.lose());
    // More keys at enter than are tracked: the first ones are kept, nothing breaks.
    var many: [4 * (max_held + 4)]u8 = undefined;
    var codes: [max_held + 4]u32 = undefined;
    for (&codes, 0..) |*c, i| c.* = @intCast(i + 1);
    _ = k.take(.{ .enter = .{ .serial = 5, .surface = 11, .keys = keyArray(&codes, &many) } }, 0);
    try testing.expectEqual(@as(usize, max_held), k.held().len);
    // A half key at the end of the array is ignored.
    _ = k.take(.{ .enter = .{ .serial = 6, .surface = 12, .keys = .{ .bytes = many[0..6] } } }, 0);
    try testing.expectEqual(@as(usize, 1), k.held().len);
}

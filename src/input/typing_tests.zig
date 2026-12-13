//! Typed text as commits, with dead keys and Compose (`Options.compose`): the research's
//! regression sequence (zig-ui-research/ghostty-90c6085/input) against real keymaps from the
//! system's xkb data and a small table of sequences, so a person's own `~/.XCompose` can't change
//! the results. One test reads the system's table for a locale.

const std = @import("std");
const os = @import("os");
const wl = @import("wl");
const root = @import("root.zig");

const p = wl.protocol;
const testing = std.testing;
const Keyboard = root.keyboard.Keyboard;
const Key = root.Key;
const ms = std.time.ns_per_ms;
const mask = root.keys.mask;
/// Mod5: AltGr (ISO_Level3_Shift) in the standard keymaps.
const mod5: u32 = 1 << 7;
const surface: u32 = 10;

/// The sequences these tests use: what the system's tables have for them, and one long one.
const table =
    \\<dead_acute> <e> : "é"
    \\<dead_acute> <E> : "É"
    \\<dead_acute> <space> : "'"
    \\<dead_acute> <dead_acute> : "´"
    \\<Multi_key> <o> <c> : "©"
    \\<Multi_key> <m> : "someone@example.org, at length"
    \\<KP_Separator> : "."
    \\
;

fn noCompose(why: []u8) ?*const root.compose.Api {
    const words = "libxkbcommon.so.0 (xkb_compose_state_new is missing, in this test)";
    @memcpy(why[0..words.len], words);
    why[words.len] = 0;
    return null;
}

/// A keyboard with focus on `surface`, reading `names`' keymap, with commits from `source`.
fn board(names: root.testing.RuleNames, source: ?root.compose.Source) !Keyboard {
    const gpa = testing.allocator;
    const api = try root.testing.xkbOrSkip();
    const text = try root.testing.keymapNamesOrSkip(gpa, names);
    defer gpa.free(text);
    var k: Keyboard = .{ .id = 4, .version = 9 };
    k.useXkb(api, "no keymap yet");
    k.useCompose(source);
    errdefer k.deinit();
    try keymap(&k, text);
    _ = k.take(.{ .repeat_info = .{ .rate = 25, .delay = 600 } }, 0);
    _ = k.take(.{ .enter = .{ .serial = 1, .surface = surface, .keys = .{ .bytes = &.{} } } }, 0);
    return k;
}

fn keymap(k: *Keyboard, text: []const u8) !void {
    const fd = try root.keymap.memfdWith(text);
    try testing.expectEqual(root.Mode.xkb, k.take(.{ .keymap = .{ .format = 1, .fd = @fromBackingInt(fd), .size = @intCast(text.len) } }, 0).?.keymap);
}

fn intl() root.testing.RuleNames {
    return .{ .layout = "us", .variant = "intl" };
}

/// Evdev codes by US position.
const code = struct {
    const apostrophe = 40; // dead acute in us(intl)
    const e = 18;
    const q = 16;
    const c = 46;
    const a = 30;
    const f = 33;
    const m = 50;
    const o = 24;
    const space = 57;
    const backspace = 14;
    const enter = 28;
    const right_alt = 100;
};

fn press(k: *Keyboard, c: u32) ?root.Event {
    return k.take(.{ .key = .{ .serial = 7, .time = 5, .key = c, .state = 1 } }, 0);
}

fn release(k: *Keyboard, c: u32) ?root.Event {
    return k.take(.{ .key = .{ .serial = 8, .time = 6, .key = c, .state = 0 } }, 0);
}

/// Presses and releases `c`: whether the press was told, and what was typed.
fn tap(k: *Keyboard, c: u32) struct { told: bool, text: ?root.Commit } {
    const told = press(k, c) != null;
    const up = release(k, c);
    // A key that was told comes up told; one a sequence ate comes up unseen.
    std.debug.assert((up != null) == told);
    return .{ .told = told, .text = k.takeCommit() };
}

fn mods(k: *Keyboard, depressed: u32, group: u32) void {
    _ = k.take(.{ .modifiers = .{ .serial = 2, .mods_depressed = depressed, .mods_latched = 0, .mods_locked = 0, .group = group } }, 0);
}

fn typed(r: anytype) []const u8 {
    return if (r.text) |*c| c.text() else "";
}

test "1. ´ then e: nothing for the dead key, then é alone, and neither key is told" {
    var k = try board(intl(), .text(table));
    defer k.deinit();
    try testing.expectEqualStrings("", k.composeWhy());
    const acute = tap(&k, code.apostrophe);
    try testing.expect(!acute.told and acute.text == null);
    const e = tap(&k, code.e);
    try testing.expect(!e.told);
    try testing.expectEqualStrings("é", typed(e));
    try testing.expectEqual(surface, e.text.?.surface);
    try testing.expectEqual(@as(u32, 7), e.text.?.serial);
    // Both still counted as held while down.
    _ = press(&k, code.apostrophe);
    try testing.expect(k.isHeld(.apostrophe));
    _ = release(&k, code.apostrophe);
    try testing.expect(!k.isHeld(.apostrophe));
}

test "2. a dead key held past the repeat delay types nothing, and wakes nobody" {
    var k = try board(intl(), .text(table));
    defer k.deinit();
    try testing.expect(press(&k, code.apostrophe) == null);
    try testing.expectEqual(@as(?u64, null), k.deadline());
    try testing.expect(k.repeatDue(601 * ms) == null and k.takeCommit() == null);
    // The compositor's own repeat (v10) of it: nothing either.
    try testing.expect(k.take(.{ .key = .{ .serial = 9, .time = 7, .key = code.apostrophe, .state = 2 } }, 0) == null);
    try testing.expect(k.takeCommit() == null);
    try testing.expect(release(&k, code.apostrophe) == null);
    try testing.expectEqualStrings("é", typed(tap(&k, code.e)));
}

test "3. ´, Shift, e: É, and Shift is told as ever" {
    var k = try board(intl(), .text(table));
    defer k.deinit();
    _ = tap(&k, code.apostrophe);
    try testing.expect(press(&k, Key.left_shift.code()) != null);
    mods(&k, mask.shift, 0);
    try testing.expectEqualStrings("É", typed(tap(&k, code.e)));
    try testing.expect(release(&k, Key.left_shift.code()) != null);
}

test "4. German AltGr+E and AltGr+Q type € and @; the key events say what they are, with no text" {
    var k = try board(.{ .layout = "de" }, .text(table));
    defer k.deinit();
    const altgr = mod5;
    mods(&k, altgr, 0);
    for ([_]struct { u32, []const u8 }{ .{ code.e, "€" }, .{ code.q, "@" } }) |case| {
        const ev = press(&k, case[0]).?.key;
        try testing.expect(!ev.mods.alt); // AltGr isn't Alt
        try testing.expectEqualStrings("", ev.text());
        try testing.expectEqualStrings(case[1], k.takeCommit().?.text());
        _ = release(&k, case[0]);
    }
    mods(&k, 0, 0);
    try testing.expectEqualStrings("ä", typed(tap(&k, code.apostrophe)));
}

test "5. ´ then Ctrl+C: the shortcut is told, types nothing, and the accent is forgotten" {
    var k = try board(intl(), .text(table));
    defer k.deinit();
    _ = tap(&k, code.apostrophe);
    mods(&k, mask.control, 0);
    const ev = press(&k, code.c).?.key;
    try testing.expect(ev.is(.c, .{ .ctrl = true }));
    try testing.expect(k.takeCommit() == null);
    _ = release(&k, code.c);
    mods(&k, 0, 0);
    try testing.expectEqualStrings("e", typed(tap(&k, code.e)));
    // Alt and Super type nothing either.
    for ([_]u32{ mask.mod1, mask.mod4 }) |m| {
        mods(&k, m, 0);
        const r = tap(&k, code.f);
        try testing.expect(r.told and r.text == null);
    }
}

test "6. ´ then Backspace: Backspace takes back only the accent, and isn't told" {
    var k = try board(intl(), .text(table));
    defer k.deinit();
    _ = tap(&k, code.apostrophe);
    const back = tap(&k, code.backspace);
    try testing.expect(!back.told and back.text == null);
    try testing.expectEqualStrings("e", typed(tap(&k, code.e)));
    // Without a sequence, Backspace is a key, and types nothing.
    const plain = tap(&k, code.backspace);
    try testing.expect(plain.told and plain.text == null);
}

test "7. focus going and coming back forgets the accent" {
    var k = try board(intl(), .text(table));
    defer k.deinit();
    _ = tap(&k, code.apostrophe);
    _ = k.take(.{ .leave = .{ .serial = 3, .surface = surface } }, 0);
    _ = k.take(.{ .enter = .{ .serial = 4, .surface = surface, .keys = .{ .bytes = &.{} } } }, 0);
    try testing.expectEqualStrings("e", typed(tap(&k, code.e)));
}

test "8. a new keymap or another layout forgets the accent, and the next letter isn't lost" {
    const gpa = testing.allocator;
    var k = try board(.{ .layout = "us,ru", .variant = "intl," }, .text(table));
    defer k.deinit();
    _ = tap(&k, code.apostrophe);
    const text = try root.testing.keymapNamesOrSkip(gpa, intl());
    defer gpa.free(text);
    try keymap(&k, text);
    try testing.expectEqualStrings("e", typed(tap(&k, code.e)));
    // A key held down when the keymap came still comes up unseen.
    _ = press(&k, code.apostrophe);
    try keymap(&k, text);
    try testing.expect(release(&k, code.apostrophe) == null);
    // The same with a switch to the second layout (Russian): "е", not nothing.
    var two = try board(.{ .layout = "us,ru", .variant = "intl," }, .text(table));
    defer two.deinit();
    _ = tap(&two, code.apostrophe);
    mods(&two, 0, 1);
    try testing.expectEqualStrings("у", typed(tap(&two, code.e)));
}

test "9. without libxkbcommon's compose functions, keys type as before and composeWhy says why" {
    var source: root.compose.Source = .text(table);
    source.load_api = noCompose;
    var k = try board(intl(), source);
    defer k.deinit();
    try testing.expectEqualStrings("libxkbcommon.so.0 (xkb_compose_state_new is missing, in this test)", k.composeWhy());
    try testing.expectEqualStrings("", k.why());
    // The dead key is a key that types nothing; e is e.
    const acute = tap(&k, code.apostrophe);
    try testing.expect(acute.told and acute.text == null);
    try testing.expectEqualStrings("e", typed(tap(&k, code.e)));
}

test "plain keys: a key event with no text, and the text as a commit, typed and repeated" {
    var k = try board(.{ .layout = "us" }, .text(table));
    defer k.deinit();
    const ev = press(&k, code.a).?.key;
    try testing.expectEqual(@as(u32, 'a'), ev.sym);
    try testing.expectEqualStrings("", ev.text());
    try testing.expectEqualStrings("a", k.takeCommit().?.text());
    try testing.expect(k.takeCommit() == null); // given once
    const again = k.repeatDue(600 * ms).?;
    try testing.expectEqual(root.KeyState.repeated, again.state);
    try testing.expectEqual(@as(u32, 0), k.takeCommit().?.time);
    _ = release(&k, code.a);
    // Enter, Tab and the like are keys only.
    const enter = tap(&k, code.enter);
    try testing.expect(enter.told and enter.text == null);
    // Text not taken goes on in the same commit, and holds more than a key event's 16 bytes.
    for (0..40) |_| {
        _ = press(&k, code.a);
        _ = release(&k, code.a);
    }
    const many = k.takeCommit().?;
    try testing.expectEqual(@as(usize, 40), many.text().len);
    // For another surface, what waited is replaced: focus moved on.
    _ = press(&k, code.a);
    _ = release(&k, code.a);
    _ = k.take(.{ .leave = .{ .serial = 3, .surface = surface } }, 0);
    _ = k.take(.{ .enter = .{ .serial = 4, .surface = surface + 1, .keys = .{ .bytes = &.{} } } }, 0);
    _ = press(&k, code.f);
    _ = release(&k, code.f);
    const moved = k.takeCommit().?;
    try testing.expectEqualStrings("f", moved.text());
    try testing.expectEqual(surface + 1, moved.surface);
}

test "the key that ends a sequence repeats as itself, as text alone; a one-key sequence repeats its text" {
    var k = try board(intl(), .text(table));
    defer k.deinit();
    _ = tap(&k, code.apostrophe);
    try testing.expect(press(&k, code.e) == null);
    try testing.expectEqualStrings("é", k.takeCommit().?.text());
    try testing.expect(k.deadline() != null);
    try testing.expect(k.repeatDue(600 * ms) == null);
    try testing.expectEqualStrings("e", k.takeCommit().?.text());
    try testing.expect(k.take(.{ .key = .{ .serial = 9, .time = 7, .key = code.e, .state = 2 } }, 0) == null);
    try testing.expectEqualStrings("e", k.takeCommit().?.text());
    try testing.expect(release(&k, code.e) == null);
    try testing.expectEqual(@as(?u64, null), k.deadline());
}

test "Compose, a long result owned by its commit, and the sequence's keys never told" {
    var k = try board(.{ .layout = "us", .options = "compose:ralt" }, .text(table));
    defer k.deinit();
    for ([_]u32{ code.right_alt, code.o }) |c| try testing.expect(!tap(&k, c).told);
    try testing.expectEqualStrings("©", typed(tap(&k, code.c)));
    _ = tap(&k, code.right_alt);
    const long = tap(&k, code.m).text.?;
    try testing.expectEqualStrings("someone@example.org, at length", long.text());
    // Space ends "´ Space" and so is no key: it can't press a button too.
    var intl_board = try board(intl(), .text(table));
    defer intl_board.deinit();
    _ = tap(&intl_board, code.apostrophe);
    const space = tap(&intl_board, code.space);
    try testing.expect(!space.told);
    try testing.expectEqualStrings("'", typed(space));
}

test "off by default: text stays in the key events, nothing is committed or loaded" {
    var k = try board(intl(), null);
    defer k.deinit();
    try testing.expectEqualStrings("compose is off (Options.compose)", k.composeWhy());
    try testing.expectEqualStrings("a", press(&k, code.a).?.key.text());
    try testing.expect(k.takeCommit() == null);
    try testing.expect(k.typing == null);
}

test "without a keymap there are no commits: positional keys type nothing" {
    var k: Keyboard = .{ .id = 4, .version = 9 };
    defer k.deinit();
    k.useXkb(null, "xkb is off");
    k.useCompose(.text(table));
    try testing.expectEqualStrings("xkb is off", k.composeWhy());
    _ = k.take(.{ .enter = .{ .serial = 1, .surface = surface, .keys = .{ .bytes = &.{} } } }, 0);
    try testing.expect(press(&k, code.a) != null);
    try testing.expect(k.takeCommit() == null);
}

test "the system's table for a locale composes the usual dead keys" {
    // Reads the person's own Compose file too, if they have one: that is what apps get.
    var k = try board(intl(), .named("en_US.UTF-8"));
    defer k.deinit();
    if (k.typing.?.sequences == null) {
        std.debug.print("skipped: no Compose table here ({s})\n", .{k.composeWhy()});
        return error.SkipZigTest;
    }
    _ = tap(&k, code.apostrophe);
    try testing.expectEqualStrings("é", typed(tap(&k, code.e)));
}

test "the seat hands out commits through the scripted compositor, joined while not taken" {
    const gpa = testing.allocator;
    const us = try root.testing.keymapNamesOrSkip(gpa, intl());
    defer gpa.free(us);
    var h: root.testing.Harness = .{ .comp = .{ .keymap = .{ .bytes = us } } };
    defer h.finish() catch {};
    try h.start(.{ .compose = .text(table) });
    const s = try h.surface();
    try h.send(root.testing.Compositor.keyboardEvents, .{&[_]p.wl_keyboard.Event{
        .{ .enter = .{ .serial = 1, .surface = s, .keys = .{ .bytes = &.{} } } },
        .{ .key = .{ .serial = 2, .time = 0, .key = Key.c.code(), .state = 1 } },
        .{ .key = .{ .serial = 3, .time = 0, .key = Key.c.code(), .state = 0 } },
        .{ .key = .{ .serial = 4, .time = 0, .key = code.apostrophe, .state = 1 } },
        .{ .key = .{ .serial = 5, .time = 0, .key = code.apostrophe, .state = 0 } },
        .{ .key = .{ .serial = 6, .time = 0, .key = code.e, .state = 1 } },
        .{ .key = .{ .serial = 7, .time = 0, .key = code.e, .state = 0 } },
    }});
    const events = try h.pump(0);
    var keys_told: usize = 0;
    for (events) |e| if (e == .key) {
        keys_told += 1;
        try testing.expectEqual(Key.c, e.key.key);
    };
    try testing.expectEqual(@as(usize, 2), keys_told);
    const got = h.seat.takeCommit().?;
    try testing.expectEqualStrings("cé", got.text());
    try testing.expectEqual(s, got.surface);
    try testing.expect(h.seat.takeCommit() == null);
    try testing.expectEqualStrings("", h.seat.keyboard.composeWhy());
}

test "with no surface focused, keys are told and type nothing" {
    var k = try board(.{ .layout = "us" }, .text(table));
    defer k.deinit();
    _ = k.take(.{ .leave = .{ .serial = 3, .surface = surface } }, 0);
    const r = tap(&k, code.a);
    try testing.expect(r.told and r.text == null);
}

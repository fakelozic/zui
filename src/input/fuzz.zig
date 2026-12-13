//! Fuzz test: the scripted compositor sends the seat random seat, pointer and keyboard events
//! (well-formed ones with edge values, keymaps that are damaged, short, of any format or size,
//! and malformed messages of any shape), while the app side handles them at random times, asks
//! for repeats and sets cursors. Nothing may crash, every error must be the wire's
//! `BadMessage`, the seat's state must stay within its bounds, and no descriptor may leak. Every
//! pointer frame must have one owner (`Owners`), and the compositor must see no cursor request
//! with a serial no enter had. With `Options.compose`, every commit must be printable UTF-8 of
//! at most `Commit.max` bytes for a surface the keyboard entered, and no key event may carry text.
//! `zig build test -Dfuzz-rounds=N` runs more rounds.

const std = @import("std");
const os = @import("os");
const wl = @import("wl");
const root = @import("root.zig");

const p = wl.protocol;
const Compositor = root.testing.Compositor;
const Rng = os.fuzz.Rng;

/// On the compositor's thread: up to 12 random events to the seat's current objects.
fn burst(comp: *Compositor, seed: u64, keymap_text: []const u8, surfaces: []const u32) anyerror!void {
    var rng: Rng = .init(seed);
    var name_buf: [80]u8 = undefined;
    var keys_buf: [40]u8 = undefined;
    for (0..1 + rng.below(12)) |_| {
        const surface = if (rng.chance(80)) rng.pick(u32, surfaces) else rng.edgy(u32);
        switch (rng.below(10)) {
            0 => if (comp.seat != 0) {
                if (rng.chance(70)) {
                    try comp.setCapabilities(if (rng.chance(80)) @intCast(rng.below(8)) else rng.edgy(u32));
                } else {
                    const words = [_][]const u8{ "seat0", "", "a very long seat name that is longer than sixty-four bytes, surely", "\xff\xfe" };
                    try comp.fake.post(p.wl_seat, comp.seat, .{ .name = .{ .name = rng.text(&name_buf, &words) } });
                }
            },
            1, 2, 3 => if (comp.pointer != 0) try comp.postPointer(pointerEvent(&rng, surface)),
            4, 5, 6 => if (comp.keyboard != 0) {
                const n = rng.below(keys_buf.len + 1);
                rng.random().bytes(keys_buf[0..n]);
                try comp.postKeyboard(keyboardEvent(&rng, surface, keys_buf[0..n]));
            },
            7 => if (comp.keyboard != 0) {
                var spec: root.testing.KeymapSpec = .{};
                spec.format = rng.pick(u32, &.{ 0, 1, 1, 1, 2, rng.edgy(u32) });
                // A real keymap, damaged or not, or random bytes.
                var bytes = keymap_text;
                var damaged: [512]u8 = undefined;
                if (keymap_text.len == 0 or rng.chance(30)) {
                    const n = rng.below(damaged.len);
                    rng.random().bytes(damaged[0..n]);
                    bytes = damaged[0..n];
                } else if (rng.chance(30)) {
                    // A real keymap cut short: the parser meets an unfinished keymap.
                    bytes = keymap_text[0..rng.below(keymap_text.len)];
                }
                spec.bytes = bytes;
                spec.size = switch (rng.below(5)) {
                    0 => null,
                    1 => 0,
                    2 => @intCast(bytes.len + 1 + rng.below(3 * 4096)),
                    3 => rng.edgy(u32),
                    else => @intCast(rng.below(bytes.len + 2)),
                };
                spec.write_only = rng.chance(5);
                try comp.sendKeymap(spec);
            },
            else => {
                // Malformed: any opcode but the keymap's (a message that names an fd it lacks
                // stalls the connection itself, which the wire layer's own tests cover).
                const Target = struct { id: u32, opcodes: u16, skip: ?u16 };
                const targets = [_]Target{
                    .{ .id = comp.seat, .opcodes = 3, .skip = null },
                    .{ .id = comp.pointer, .opcodes = 13, .skip = null },
                    .{ .id = comp.keyboard, .opcodes = 7, .skip = 0 },
                };
                const t = rng.pick(Target, &targets);
                if (t.id == 0) continue;
                const opcode: u16 = @intCast(rng.below(t.opcodes));
                if (t.skip == opcode) continue;
                var words: [4]u32 = undefined;
                for (&words) |*w| w.* = rng.edgy(u32);
                try comp.raw(t.id, opcode, words[0..rng.below(5)]);
            },
        }
    }
}

fn fixed(rng: *Rng) wl.Fixed {
    return @fromBackingInt(rng.edgy(i32));
}

fn pointerEvent(rng: *Rng, surface: u32) p.wl_pointer.Event {
    return switch (rng.below(12)) {
        0 => .{ .enter = .{ .serial = rng.edgy(u32), .surface = surface, .surface_x = fixed(rng), .surface_y = fixed(rng) } },
        1 => .{ .leave = .{ .serial = rng.edgy(u32), .surface = surface } },
        2 => .{ .motion = .{ .time = rng.edgy(u32), .surface_x = fixed(rng), .surface_y = fixed(rng) } },
        3 => .{ .button = .{ .serial = rng.edgy(u32), .time = rng.edgy(u32), .button = if (rng.chance(70)) 0x110 + @as(u32, @intCast(rng.below(12))) else rng.edgy(u32), .state = if (rng.chance(80)) @intCast(rng.below(2)) else rng.edgy(u32) } },
        4 => .{ .axis = .{ .time = rng.edgy(u32), .axis = @intCast(rng.below(3)), .value = fixed(rng) } },
        5, 6 => .{ .frame = .{} },
        7 => .{ .axis_source = .{ .axis_source = if (rng.chance(80)) @intCast(rng.below(5)) else rng.edgy(u32) } },
        8 => .{ .axis_stop = .{ .time = rng.edgy(u32), .axis = rng.edgy(u32) } },
        9 => .{ .axis_discrete = .{ .axis = @intCast(rng.below(3)), .discrete = rng.edgy(i32) } },
        10 => .{ .axis_value120 = .{ .axis = @intCast(rng.below(3)), .value120 = rng.edgy(i32) } },
        else => if (rng.boolean())
            .{ .axis_relative_direction = .{ .axis = @intCast(rng.below(3)), .direction = rng.edgy(u32) } }
        else
            .{ .warp = .{ .surface_x = fixed(rng), .surface_y = fixed(rng) } },
    };
}

fn keyboardEvent(rng: *Rng, surface: u32, keys: []const u8) p.wl_keyboard.Event {
    return switch (rng.below(6)) {
        0 => .{ .enter = .{ .serial = rng.edgy(u32), .surface = surface, .keys = .{ .bytes = keys } } },
        1 => .{ .leave = .{ .serial = rng.edgy(u32), .surface = surface } },
        2, 3 => .{ .key = .{
            .serial = rng.edgy(u32),
            .time = rng.edgy(u32),
            .key = if (rng.chance(80)) @intCast(rng.below(130)) else rng.edgy(u32),
            .state = if (rng.chance(85)) @intCast(rng.below(3)) else rng.edgy(u32),
        } },
        4 => .{ .modifiers = .{ .serial = rng.edgy(u32), .mods_depressed = rng.edgy(u32), .mods_latched = rng.edgy(u32), .mods_locked = rng.edgy(u32), .group = rng.edgy(u32) } },
        else => .{ .repeat_info = .{ .rate = rng.edgy(i32), .delay = rng.edgy(i32) } },
    };
}

fn checkState(seat: *const root.Seat) !void {
    const t = std.testing;
    try t.expect(seat.pointer.held().len <= root.pointer.max_held);
    try t.expect(seat.pointer.pending.button_count <= root.pointer.max_frame_buttons);
    try t.expect(seat.keyboard.held().len <= root.keyboard.max_held);
    try t.expect(seat.name().len <= 64);
    if (seat.pointer.id == 0) {
        try t.expectEqual(@as(u32, 0), seat.pointer.surface);
        try t.expectEqual(@as(u32, 0), seat.pointer.shape_device);
    }
    if (seat.keyboard.id == 0) try t.expectEqual(@as(?u64, null), seat.deadline());
    // A drag is captured by the surface under the pointer, which only an enter or a leave
    // changes, and both let go of what is held.
    const want_capture = if (seat.pointer.held().len == 0) 0 else seat.pointer.surface;
    try t.expectEqual(want_capture, seat.pointer.capture);
    if (seat.keyboard.repeat.rate == 0 or seat.keyboard.repeat.by_compositor) try t.expectEqual(@as(?u64, null), seat.deadline());
    if (seat.keyMode() == .xkb) try t.expectEqualStrings("", seat.keyboard.why());
}

/// What the app sees of the pointer, from the frames alone: the invariant that every frame has
/// one owner. An entered frame is about the entered surface; a leave frame is only the leave; a
/// release of a button the app saw pressed goes to the surface its press went to.
const Owners = struct {
    held: [16]u32 = undefined,
    held_len: usize = 0,
    /// The target of the press that started the drag.
    drag: u32 = 0,

    fn check(o: *Owners, f: *const root.Frame) !void {
        const t = std.testing;
        if (f.entered) {
            try t.expectEqual(f.surface, f.target());
            try t.expectEqual(@as(u32, 0), f.left);
            o.held_len = 0;
        }
        if (f.left != 0) {
            try t.expect(!f.entered and f.surface == 0 and !f.moved and f.buttons().len == 0 and !f.scroll.any());
            try t.expectEqual(f.left, f.target());
            o.held_len = 0;
            return;
        }
        for (f.buttons()) |b| {
            const i = std.mem.findScalar(u32, o.held[0..o.held_len], b.code);
            if (b.pressed) {
                if (i == null and o.held_len < o.held.len) {
                    if (o.held_len == 0) o.drag = f.target();
                    o.held[o.held_len] = b.code;
                    o.held_len += 1;
                } else if (i != null and o.held_len == 1) o.drag = f.target();
            } else if (i) |at| {
                try t.expectEqual(o.drag, f.target());
                o.held[at] = o.held[o.held_len - 1];
                o.held_len -= 1;
            }
        }
    }

    /// The pointer went (a `devices` event): nothing is held.
    fn reset(o: *Owners) void {
        o.held_len = 0;
    }
};

/// What one run turns on.
const Mode = enum { positional, xkb, compose };

/// Sequences for the compose mode: dead keys of us(intl), Compose on the right Alt, one long result
/// and one that isn't text.
const sequences =
    \\<dead_acute> <e> : "é"
    \\<dead_acute> <space> : "'"
    \\<dead_grave> <a> : "à"
    \\<dead_diaeresis> <u> : "ü"
    \\<Multi_key> <o> <c> : "©"
    \\<Multi_key> <l> : "a result longer than any key event's sixteen bytes of text"
    \\<Multi_key> <b> : BackSpace
    \\<KP_Separator> : "."
    \\
;

/// The commit waiting, if any: well-formed, and for the surface that has focus (checked after
/// every message, so focus hasn't moved since).
fn checkCommit(seat: *root.Seat) !void {
    const t = std.testing;
    const c = seat.takeCommit() orelse return;
    try t.expect(c.text().len > 0 and c.text().len <= root.Commit.max);
    try t.expect(root.xkb.printable(c.text()));
    try t.expect(c.surface != 0);
    try t.expectEqual(seat.keyboard.focus, c.surface);
}

fn run(mode: Mode, seed: u64) !void {
    const xkb_on = mode != .positional;
    const gpa = std.testing.allocator;
    const names: root.testing.RuleNames = if (mode == .compose)
        .{ .layout = "us", .variant = "intl", .options = "compose:ralt" }
    else
        .{};
    const text: []u8 = root.testing.serializedKeymapNames(gpa, names) catch try gpa.dupe(u8, "");
    defer gpa.free(text);
    const fds_before = try countFds();
    {
        var h: root.testing.Harness = .{ .comp = .{ .seat_version = if (xkb_on) 11 else 7 } };
        defer h.finish() catch {};
        try h.start(.{ .xkb = xkb_on, .compose = if (mode == .compose) .text(sequences) else null });
        var surfaces: [3]u32 = undefined;
        for (&surfaces) |*s| s.* = try h.surface();
        var rng: Rng = .init(seed);
        var now: u64 = 0;
        var owners: Owners = .{};
        for (0..os.fuzz.rounds) |round| {
            try h.send(burst, .{ seed +% round *% 0x9e3779b97f4a7c15, text, &surfaces });
            // Handle what came, answering what the seat asks (a new keyboard's keymap).
            for (0..4) |_| {
                try h.comp.sync(&h.conn);
                while (true) {
                    const m = h.conn.next() catch |err| switch (err) {
                        error.BadMessage => continue,
                        else => return err,
                    } orelse break;
                    now +|= rng.below(50 * std.time.ns_per_ms);
                    const got = h.seat.handleAt(m, now) catch |err| switch (err) {
                        error.BadMessage => null,
                        else => return err,
                    };
                    if (got) |e| switch (e) {
                        .pointer => |*f| try owners.check(f),
                        .devices => |d| if (!d.pointer) owners.reset(),
                        .key => |*k| if (mode == .compose) try std.testing.expectEqualStrings("", k.text()),
                        else => {},
                    };
                    try checkCommit(&h.seat);
                    try checkState(&h.seat);
                }
                if (h.conn.out_len == 0) break;
            }
            if (rng.chance(30)) {
                now +|= rng.below(2 * std.time.ns_per_s);
                var repeats: usize = 0;
                while (h.seat.repeat(now)) |e| {
                    try std.testing.expectEqual(root.KeyState.repeated, e.key.state);
                    if (mode == .compose) try std.testing.expectEqualStrings("", e.key.text());
                    try checkCommit(&h.seat);
                    repeats += 1;
                    try std.testing.expect(repeats == 1); // never a burst
                }
            }
            if (rng.chance(10)) _ = try h.seat.setCursor(@fromBackingInt(@as(u32, @intCast(rng.below(37)))));
            try checkState(&h.seat);
        }
        // The rounds really churned: devices came and went, keymaps of every kind arrived.
        if (os.fuzz.rounds >= 100) {
            try std.testing.expect(h.comp.pointers_made > 2 and h.comp.keyboards_made > 2);
            try std.testing.expect(h.comp.keymaps_sent > 10);
        }
        try h.comp.sync(&h.conn);
        for (0..@min(h.comp.problem_count, h.comp.problems.len)) |i| std.debug.print("problem: {s}\n", .{h.comp.problem(i)});
        try std.testing.expectEqual(@as(usize, 0), h.comp.problem_count);
    }
    try std.testing.expectEqual(fds_before, try countFds());
}

fn countFds() !usize {
    const dir = try os.sys.open("/proc/self/fd", .{ .DIRECTORY = true, .CLOEXEC = true }, 0);
    defer os.sys.close(dir);
    var buf: [4096]u8 align(8) = undefined;
    var n: usize = 0;
    while (true) {
        const got = try os.sys.check(std.os.linux.getdents64(dir, &buf, buf.len));
        if (got == 0) break;
        var at: usize = 0;
        while (at < got) : (at += std.mem.readInt(u16, buf[at + 16 ..][0..2], .little)) n += 1;
    }
    return n;
}

test "fuzz: random seat, pointer and keyboard messages, positional keys on a v7 seat" {
    try run(.positional, 0x5eed_1);
}

test "fuzz: random seat, pointer and keyboard messages, with libxkbcommon on a v11 seat" {
    try run(.xkb, 0x5eed_2);
}

test "fuzz: the same with dead keys and Compose on, us(intl) and Compose on the right Alt" {
    try run(.compose, 0x5eed_3);
}

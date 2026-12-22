//! The input layer's tests against the scripted seat compositor (testing.zig): binding, devices
//! coming and going mid-session, pointer frames at v4, v5, v7 and v8 and later, drags, cursor
//! shapes on enter, the keyboard by position and through libxkbcommon (present, absent, and with
//! broken keymaps), modifiers, repeat at exact times, focus loss, and a compositor that repeats
//! keys itself.

const std = @import("std");
const os = @import("os");
const wl = @import("wl");
const root = @import("root.zig");

const p = wl.protocol;
const testing = std.testing;
const Harness = root.testing.Harness;
const Compositor = root.testing.Compositor;
const Event = root.Event;
const Key = root.Key;
const ms = std.time.ns_per_ms;
const caps = p.wl_seat.Capability;

fn at(v: f64) wl.Fixed {
    return wl.Fixed.fromFloat(v);
}

fn only(events: []const Event) !Event {
    try testing.expectEqual(@as(usize, 1), events.len);
    return events[0];
}

fn keyArray(codes: []const u32, buf: []u8) wl.Array {
    for (codes, 0..) |c, i| std.mem.writeInt(u32, buf[i * 4 ..][0..4], c, .little);
    return .{ .bytes = buf[0 .. codes.len * 4] };
}

fn openFds() !usize {
    const dir = try os.sys.open("/proc/self/fd", .{ .DIRECTORY = true, .CLOEXEC = true }, 0);
    defer os.sys.close(dir);
    var buf: [4096]u8 align(8) = undefined;
    var n: usize = 0;
    while (true) {
        const got = try os.sys.check(std.os.linux.getdents64(dir, &buf, buf.len));
        if (got == 0) break;
        var at_byte: usize = 0;
        while (at_byte < got) {
            const reclen = std.mem.readInt(u16, buf[at_byte + 16 ..][0..2], .little);
            n += 1;
            at_byte += reclen;
        }
    }
    return n - 3; // ".", "..", and the directory's own fd
}

fn noXkb(why: []u8) ?*const root.xkb.Api {
    const words = "libxkbcommon.so.0 (not found, in this test)";
    @memcpy(why[0..words.len], words);
    why[words.len] = 0;
    return null;
}

test "the seat is bound, its devices got, its name read and a cursor device made" {
    var h: Harness = .{};
    defer h.finish() catch {};
    try h.start(.{ .xkb = false });
    try testing.expect(h.seat.id != 0);
    try testing.expectEqual(root.seat.max_version, h.seat.version);
    try testing.expectEqualStrings("seat0", h.seat.name());
    try testing.expect(h.seat.pointer.id != 0 and h.seat.keyboard.id != 0);
    try testing.expectEqual(h.comp.pointer, h.seat.pointer.id);
    try testing.expectEqual(h.comp.keyboard, h.seat.keyboard.id);
    try testing.expectEqual(h.comp.shape_device, h.seat.pointer.shape_device);
    try testing.expectEqual(@as(u32, 1), h.comp.shape_devices_made);
    // No keymap sent (no_keymap) and xkb off: positional, and the reason is xkb being off.
    try testing.expectEqual(root.Mode.positional, h.seat.keyMode());
    try testing.expectEqualStrings("xkb is off (Options.xkb)", h.seat.keyboard.why());
    // deinit lets everything go, in requests the compositor sees.
    h.seat.deinit();
    h.seat_ready = false;
    try h.comp.sync(&h.conn);
    try testing.expectEqual(@as(u32, 1), h.comp.pointers_released);
    try testing.expectEqual(@as(u32, 1), h.comp.keyboards_released);
    try testing.expectEqual(@as(u32, 1), h.comp.shape_devices_destroyed);
    try testing.expect(h.comp.shape_manager_destroyed);
    try testing.expect(h.comp.seat_released);
    try h.finish();
}

test "the first pump says which devices the seat has" {
    var h: Harness = .{ .comp = .{ .capabilities = caps.pointer | caps.touch } };
    defer h.finish() catch {};
    h.conn = try h.comp.start();
    h.started = true;
    try h.globals.listen(&h.conn);
    var collect: Harness.Collect = .{ .globals = &h.globals };
    try h.conn.roundtrip(&collect);
    try h.seat.init(&h.conn, &h.globals, .{ .xkb = false });
    h.seat_ready = true;
    const devices = (try only(try h.pump(0))).devices;
    try testing.expect(devices.pointer and devices.touch and !devices.keyboard);
    try testing.expectEqual(@as(u32, 0), devices.pointer_left);
    try testing.expectEqual(@as(u32, 0), h.seat.keyboard.id);
}

test "no seat offered: the seat stays empty" {
    var h: Harness = .{ .comp = .{ .no_seat = true, .shape_version = 0 } };
    defer h.finish() catch {};
    try h.start(.{ .xkb = false });
    try testing.expectEqual(@as(u32, 0), h.seat.id);
    try testing.expectEqual(@as(u32, 0), h.seat.shape_manager);
    try testing.expectEqual(@as(u32, 0), h.comp.pointers_made);
}

test "pointer events are grouped by frame, and the cursor is set on every enter" {
    var h: Harness = .{};
    defer h.finish() catch {};
    try h.start(.{ .xkb = false, .cursor = .pointer });
    const s = try h.surface();
    try h.send(Compositor.pointerEvents, .{&[_]p.wl_pointer.Event{
        .{ .enter = .{ .serial = 41, .surface = s, .surface_x = at(10.5), .surface_y = at(20) } },
        .{ .motion = .{ .time = 5, .surface_x = at(11), .surface_y = at(21.25) } },
    }});
    // Nothing until the frame.
    try testing.expectEqual(@as(usize, 0), (try h.pump(0)).len);
    try h.send(Compositor.pointerEvents, .{&[_]p.wl_pointer.Event{.{ .frame = .{} }}});
    const f = (try only(try h.pump(0))).pointer;
    try testing.expect(f.entered and f.moved);
    try testing.expectEqual(s, f.surface);
    try testing.expectEqual(@as(f32, 21.25), f.y);
    // The shape went out on enter with the enter's serial.
    try testing.expectEqual(@as(usize, 1), h.comp.shapesSet().len);
    try testing.expectEqual(root.cursor.Shape.pointer, @as(root.Shape, @fromBackingInt(h.comp.shapes[0].shape)));
    try testing.expectEqual(@as(u32, 41), h.comp.shapes[0].serial);
    // The app changes it; the same shape again sends nothing.
    _ = try h.seat.setCursor(.text);
    _ = try h.seat.setCursor(.text);
    _ = try h.pump(0);
    try testing.expectEqual(@as(usize, 2), h.comp.shapesSet().len);
    try testing.expectEqual(@as(u32, @backingInt(root.Shape.text)), h.comp.shapes[1].shape);
    try testing.expectEqual(@as(u32, 41), h.comp.shapes[1].serial);
    // Hidden: wl_pointer.set_cursor with no surface.
    _ = try h.seat.setCursor(.hidden);
    _ = try h.pump(0);
    try testing.expectEqual(@as(u32, 1), h.comp.hidden);
    try testing.expectEqual(@as(u32, 41), h.comp.hidden_serial);
    // Leave, enter again: the wanted shape (hidden) is set again with the new serial.
    try h.send(Compositor.pointerEvents, .{&[_]p.wl_pointer.Event{
        .{ .leave = .{ .serial = 50, .surface = s } },
        .{ .frame = .{} },
        .{ .enter = .{ .serial = 51, .surface = s, .surface_x = at(1), .surface_y = at(1) } },
        .{ .frame = .{} },
    }});
    const two = try h.pump(0);
    try testing.expectEqual(@as(usize, 2), two.len);
    try testing.expectEqual(s, two[0].pointer.left);
    try testing.expect(two[1].pointer.entered);
    try testing.expectEqual(@as(u32, 2), h.comp.hidden);
    try testing.expectEqual(@as(u32, 51), h.comp.hidden_serial);
}

test "a v4 seat hands out each pointer event alone" {
    var h: Harness = .{ .comp = .{ .seat_version = 4 } };
    defer h.finish() catch {};
    try h.start(.{ .xkb = false });
    try testing.expectEqual(@as(u32, 4), h.seat.pointer.version);
    const s = try h.surface();
    try h.send(Compositor.pointerEvents, .{&[_]p.wl_pointer.Event{
        .{ .enter = .{ .serial = 1, .surface = s, .surface_x = at(1), .surface_y = at(2) } },
        .{ .motion = .{ .time = 1, .surface_x = at(3), .surface_y = at(4) } },
        .{ .button = .{ .serial = 2, .time = 2, .button = root.pointer.button.left, .state = 1 } },
        .{ .axis = .{ .time = 3, .axis = 0, .value = at(12) } },
    }});
    const events = try h.pump(0);
    try testing.expectEqual(@as(usize, 4), events.len);
    try testing.expect(events[0].pointer.entered);
    try testing.expect(events[1].pointer.moved);
    try testing.expect(events[2].pointer.pressed(root.pointer.button.left));
    try testing.expectEqual(@as(f32, 12), events[3].pointer.scroll.dy);
}

test "wheel steps: discrete before v8, value120 from v8, and a diagonal scroll in one frame" {
    inline for (.{ 7, 8 }) |version| {
        var h: Harness = .{ .comp = .{ .seat_version = version } };
        defer h.finish() catch {};
        try h.start(.{ .xkb = false });
        const s = try h.surface();
        const steps: p.wl_pointer.Event = if (version < 8)
            .{ .axis_discrete = .{ .axis = 0, .discrete = 1 } }
        else
            .{ .axis_value120 = .{ .axis = 0, .value120 = 120 } };
        try h.send(Compositor.pointerEvents, .{&[_]p.wl_pointer.Event{
            .{ .enter = .{ .serial = 1, .surface = s, .surface_x = at(1), .surface_y = at(2) } },
            .{ .frame = .{} },
            .{ .axis_source = .{ .axis_source = p.wl_pointer.AxisSource.wheel } },
            steps,
            .{ .axis = .{ .time = 3, .axis = 0, .value = at(15) } },
            .{ .axis = .{ .time = 3, .axis = 1, .value = at(-4) } },
            .{ .frame = .{} },
        }});
        const events = try h.pump(0);
        try testing.expectEqual(@as(usize, 2), events.len);
        const sc = events[1].pointer.scroll;
        try testing.expectEqual(@as(f32, 15), sc.dy);
        try testing.expectEqual(@as(f32, -4), sc.dx);
        try testing.expectEqual([2]i32{ 0, 120 }, sc.steps120);
        try testing.expectEqual(@as(?root.pointer.Source, .wheel), sc.source);
    }
}

test "a drag keeps its surface until release; a mid-drag leave cancels it" {
    var h: Harness = .{};
    defer h.finish() catch {};
    try h.start(.{ .xkb = false });
    const a = try h.surface();
    const L = root.pointer.button.left;
    try h.send(Compositor.pointerEvents, .{&[_]p.wl_pointer.Event{
        .{ .enter = .{ .serial = 1, .surface = a, .surface_x = at(5), .surface_y = at(5) } },
        .{ .frame = .{} },
        .{ .button = .{ .serial = 2, .time = 1, .button = L, .state = 1 } },
        .{ .frame = .{} },
        .{ .motion = .{ .time = 2, .surface_x = at(-40), .surface_y = at(5) } },
        .{ .frame = .{} },
        .{ .button = .{ .serial = 3, .time = 3, .button = L, .state = 0 } },
        .{ .frame = .{} },
    }});
    const events = try h.pump(0);
    try testing.expectEqual(@as(usize, 4), events.len);
    try testing.expectEqual(a, events[2].pointer.target());
    try testing.expectEqual(@as(f32, -40), events[2].pointer.x);
    try testing.expect(events[3].pointer.released(L));
    try testing.expectEqual(a, events[3].pointer.capture);
    try testing.expectEqual(@as(u32, 2), h.seat.pointer.press_serial);
    // Pressed, then the compositor takes it (a window move): leave with the button held.
    try h.send(Compositor.pointerEvents, .{&[_]p.wl_pointer.Event{
        .{ .button = .{ .serial = 4, .time = 4, .button = L, .state = 1 } },
        .{ .frame = .{} },
        .{ .leave = .{ .serial = 5, .surface = a } },
        .{ .frame = .{} },
    }});
    const moved = try h.pump(0);
    try testing.expect(moved[1].pointer.cancelled);
    try testing.expectEqual(a, moved[1].pointer.target());
    try testing.expect(!h.seat.pointer.isHeld(L));
}

test "devices vanish and come back mid-session: released, told, got afresh" {
    var h: Harness = .{};
    defer h.finish() catch {};
    try h.start(.{ .xkb = false });
    const s = try h.surface();
    var buf: [4]u8 = undefined;
    try h.send(Compositor.pointerEvents, .{&[_]p.wl_pointer.Event{
        .{ .enter = .{ .serial = 1, .surface = s, .surface_x = at(5), .surface_y = at(5) } },
        .{ .button = .{ .serial = 2, .time = 1, .button = root.pointer.button.left, .state = 1 } },
        .{ .frame = .{} },
    }});
    try h.send(Compositor.keyboardEvents, .{&[_]p.wl_keyboard.Event{
        .{ .enter = .{ .serial = 3, .surface = s, .keys = keyArray(&.{30}, &buf) } },
        .{ .key = .{ .serial = 4, .time = 1, .key = 31, .state = 1 } },
    }});
    _ = try h.pump(0);
    try testing.expect(h.seat.deadline() != null);
    // Both unplugged at once: one event says what was lost.
    try h.send(Compositor.setCapabilities, .{0});
    const gone = (try only(try h.pump(0))).devices;
    try testing.expect(!gone.pointer and !gone.keyboard);
    try testing.expectEqual(s, gone.pointer_left);
    try testing.expect(gone.cancelled);
    try testing.expectEqual(s, gone.keyboard_left);
    try testing.expectEqual(@as(u32, 0), h.seat.pointer.id);
    try testing.expectEqual(@as(?u64, null), h.seat.deadline());
    try testing.expectEqual(@as(u32, 1), h.comp.pointers_released);
    try testing.expectEqual(@as(u32, 1), h.comp.keyboards_released);
    try testing.expectEqual(@as(u32, 1), h.comp.shape_devices_destroyed);
    // Back again: new objects, a new cursor device, a new keymap.
    try h.send(Compositor.setCapabilities, .{caps.pointer | caps.keyboard});
    const again = try h.pump(0);
    try testing.expectEqual(@as(usize, 2), again.len);
    const back = again[0].devices;
    try testing.expect(back.pointer and back.keyboard);
    try testing.expectEqual(root.Mode.positional, again[1].keymap); // the new keyboard's keymap
    try testing.expectEqual(@as(u32, 2), h.comp.pointers_made);
    try testing.expectEqual(@as(u32, 2), h.comp.keyboards_made);
    try testing.expectEqual(@as(u32, 2), h.comp.shape_devices_made);
    try testing.expect(h.seat.pointer.id != 0);
    // Only the keyboard goes: no pointer news.
    try h.send(Compositor.setCapabilities, .{caps.pointer});
    const kb_gone = (try only(try h.pump(0))).devices;
    try testing.expectEqual(@as(u32, 0), kb_gone.pointer_left);
    try testing.expectEqual(@as(u32, 0), kb_gone.keyboard_left);
    try testing.expectEqual(@as(u32, 2), h.comp.keyboards_released);
}

test "a pointer that goes before its frame ends still reports the leave and the ended drag in it" {
    var h: Harness = .{};
    defer h.finish() catch {};
    try h.start(.{ .xkb = false });
    const s = try h.surface();
    const L = root.pointer.button.left;
    // A leave whose frame never comes: v5+ holds it until `frame`, but the device goes first.
    try h.send(Compositor.pointerEvents, .{&[_]p.wl_pointer.Event{
        .{ .enter = .{ .serial = 1, .surface = s, .surface_x = at(5), .surface_y = at(5) } },
        .{ .frame = .{} },
        .{ .button = .{ .serial = 2, .time = 1, .button = L, .state = 1 } },
        .{ .frame = .{} },
        .{ .leave = .{ .serial = 3, .surface = s } },
    }});
    try h.send(Compositor.setCapabilities, .{caps.keyboard});
    var events = try h.pump(0);
    var gone = events[events.len - 1].devices;
    try testing.expect(!gone.pointer);
    try testing.expectEqual(s, gone.pointer_left);
    try testing.expect(gone.cancelled);

    // A release whose frame never comes: the app saw the press, so its drag must end here.
    try h.send(Compositor.setCapabilities, .{caps.pointer | caps.keyboard});
    _ = try h.pump(0);
    try h.send(Compositor.pointerEvents, .{&[_]p.wl_pointer.Event{
        .{ .enter = .{ .serial = 4, .surface = s, .surface_x = at(5), .surface_y = at(5) } },
        .{ .button = .{ .serial = 5, .time = 2, .button = L, .state = 1 } },
        .{ .frame = .{} },
        .{ .button = .{ .serial = 6, .time = 3, .button = L, .state = 0 } },
    }});
    try h.send(Compositor.setCapabilities, .{caps.keyboard});
    events = try h.pump(0);
    gone = events[events.len - 1].devices;
    try testing.expectEqual(s, gone.pointer_left);
    try testing.expect(gone.cancelled);

    // A press and its release both still pending: the app saw neither, so no drag ends.
    try h.send(Compositor.setCapabilities, .{caps.pointer | caps.keyboard});
    _ = try h.pump(0);
    try h.send(Compositor.pointerEvents, .{&[_]p.wl_pointer.Event{
        .{ .enter = .{ .serial = 7, .surface = s, .surface_x = at(5), .surface_y = at(5) } },
        .{ .frame = .{} },
        .{ .button = .{ .serial = 8, .time = 4, .button = L, .state = 1 } },
        .{ .button = .{ .serial = 9, .time = 5, .button = L, .state = 0 } },
    }});
    try h.send(Compositor.setCapabilities, .{caps.keyboard});
    events = try h.pump(0);
    gone = events[events.len - 1].devices;
    try testing.expectEqual(s, gone.pointer_left);
    try testing.expect(!gone.cancelled);

    // A stray release (its press went to the compositor, or nowhere): nothing was held, so no
    // drag ends either (review of the fixes, 2026-12-09).
    try h.send(Compositor.setCapabilities, .{caps.pointer | caps.keyboard});
    _ = try h.pump(0);
    try h.send(Compositor.pointerEvents, .{&[_]p.wl_pointer.Event{
        .{ .enter = .{ .serial = 10, .surface = s, .surface_x = at(5), .surface_y = at(5) } },
        .{ .frame = .{} },
        .{ .button = .{ .serial = 11, .time = 6, .button = L, .state = 0 } },
    }});
    try h.send(Compositor.setCapabilities, .{caps.keyboard});
    events = try h.pump(0);
    gone = events[events.len - 1].devices;
    try testing.expectEqual(s, gone.pointer_left);
    try testing.expect(!gone.cancelled);
}

test "a seat older than v3 can't release its devices: they are dropped on this side" {
    var h: Harness = .{ .comp = .{ .seat_version = 2 } };
    defer h.finish() catch {};
    try h.start(.{ .xkb = false });
    try testing.expectEqual(@as(u32, 2), h.seat.keyboard.version);
    try h.send(Compositor.setCapabilities, .{0});
    _ = try h.pump(0);
    try testing.expectEqual(@as(u32, 0), h.comp.pointers_released);
    try testing.expectEqual(@as(u32, 0), h.comp.keyboards_released);
    // Events still sent to the dropped pointer are ignored.
    try h.comp.send(&h.conn, struct {
        fn go(comp: *Compositor, id: u32) anyerror!void {
            try comp.fake.post(p.wl_pointer, id, .{ .motion = .{ .time = 1, .surface_x = at(1), .surface_y = at(1) } });
        }
    }.go, .{h.comp.pointer});
    try testing.expectEqual(@as(usize, 0), (try h.pump(0)).len);
    // A keyboard older than v4 gets no repeat_info: the defaults hold.
    try testing.expectEqual(root.repeat.default_rate, h.seat.keyboard.repeat.rate);
}

test "without the cursor-shape protocol nothing is sent, not even a hide that couldn't be undone (review D)" {
    var h: Harness = .{ .comp = .{ .shape_version = 0 } };
    defer h.finish() catch {};
    // Even a hidden cursor asked for on entry stays the compositor's.
    try h.start(.{ .xkb = false, .cursor = .hidden });
    try testing.expect(!h.seat.canShapeCursor());
    try testing.expectEqual(@as(u32, 0), h.seat.pointer.shape_device);
    const s = try h.surface();
    try h.send(Compositor.pointerEvents, .{&[_]p.wl_pointer.Event{
        .{ .enter = .{ .serial = 9, .surface = s, .surface_x = at(1), .surface_y = at(1) } },
        .{ .frame = .{} },
    }});
    _ = try h.pump(0);
    try testing.expect(!try h.seat.setCursor(.text));
    try testing.expect(!try h.seat.setCursor(.hidden));
    _ = try h.pump(0);
    try testing.expect(!try h.seat.setCursor(.default));
    _ = try h.pump(0);
    try testing.expectEqual(@as(usize, 0), h.comp.shapesSet().len);
    try testing.expectEqual(@as(u32, 0), h.comp.hidden);
    try testing.expectEqual(@as(?root.Shape, null), h.seat.shown);
}

test "with the cursor-shape protocol a hidden cursor comes back with the next shape" {
    var h: Harness = .{};
    defer h.finish() catch {};
    try h.start(.{ .xkb = false });
    try testing.expect(h.seat.canShapeCursor());
    const s = try h.surface();
    try h.send(Compositor.pointerEvents, .{&[_]p.wl_pointer.Event{
        .{ .enter = .{ .serial = 9, .surface = s, .surface_x = at(1), .surface_y = at(1) } },
        .{ .frame = .{} },
    }});
    _ = try h.pump(0);
    try testing.expect(try h.seat.setCursor(.hidden));
    try testing.expect(try h.seat.setCursor(.text));
    _ = try h.pump(0);
    try testing.expectEqual(@as(u32, 1), h.comp.hidden);
    const set = h.comp.shapesSet();
    try testing.expectEqual(@as(u32, @backingInt(root.Shape.text)), set[set.len - 1].shape);
    try testing.expectEqual(@as(usize, 0), h.comp.problem_count);
}

test "a v1 cursor-shape device gets the default for a shape it doesn't know" {
    var h: Harness = .{ .comp = .{ .shape_version = 1 } };
    defer h.finish() catch {};
    try h.start(.{ .xkb = false, .cursor = .all_resize });
    const s = try h.surface();
    try h.send(Compositor.pointerEvents, .{&[_]p.wl_pointer.Event{
        .{ .enter = .{ .serial = 9, .surface = s, .surface_x = at(1), .surface_y = at(1) } },
        .{ .frame = .{} },
    }});
    _ = try h.pump(0);
    try testing.expectEqual(@as(u32, @backingInt(root.Shape.default)), h.comp.shapes[0].shape);
}

test "positional keys: enter with keys held, modifiers, a shortcut, repeat at exact times, leave" {
    var h: Harness = .{ .comp = .{ .repeat_info = .{ 20, 400 } } };
    defer h.finish() catch {};
    try h.start(.{ .xkb = false });
    const s = try h.surface();
    var buf: [4]u8 = undefined;
    try h.send(Compositor.keyboardEvents, .{&[_]p.wl_keyboard.Event{
        .{ .enter = .{ .serial = 3, .surface = s, .keys = keyArray(&.{Key.left_ctrl.code()}, &buf) } },
        .{ .modifiers = .{ .serial = 4, .mods_depressed = root.keys.mask.control, .mods_latched = 0, .mods_locked = 0, .group = 0 } },
    }});
    const in = try h.pump(0);
    try testing.expectEqual(@as(usize, 2), in.len);
    try testing.expect(in[0].focus.in);
    try testing.expect(in[1].modifiers.ctrl);
    try testing.expect(h.seat.keyboard.isHeld(.left_ctrl));
    try h.send(Compositor.keyboardEvents, .{&[_]p.wl_keyboard.Event{
        .{ .key = .{ .serial = 5, .time = 10, .key = Key.z.code(), .state = 1 } },
    }});
    const z = (try only(try h.pump(1000 * ms))).key;
    try testing.expect(z.is(.z, .{ .ctrl = true }));
    try testing.expectEqual(s, z.surface);
    try testing.expectEqual(@as(?u64, 1400 * ms), h.seat.deadline());
    try testing.expect(h.seat.repeat(1399 * ms) == null);
    const r1 = h.seat.repeat(1400 * ms).?.key;
    try testing.expectEqual(root.KeyState.repeated, r1.state);
    try testing.expect(r1.is(.z, .{ .ctrl = true }));
    try testing.expectEqual(@as(?u64, 1450 * ms), h.seat.deadline());
    try testing.expect(h.seat.repeat(1449 * ms) == null);
    try testing.expect(h.seat.repeat(1450 * ms) != null);
    // Focus lost: no more repeats, nothing held, modifiers reset.
    try h.send(Compositor.keyboardEvents, .{&[_]p.wl_keyboard.Event{.{ .leave = .{ .serial = 6, .surface = s } }}});
    const out = (try only(try h.pump(1460 * ms))).focus;
    try testing.expect(!out.in);
    try testing.expectEqual(@as(?u64, null), h.seat.deadline());
    try testing.expect(h.seat.repeat(9999 * ms) == null);
    try testing.expect(h.seat.keyboard.mods.none());
}

test "repeat_info with rate 0 turns repeat off; a v10 compositor's own repeats pass through once" {
    var h: Harness = .{ .comp = .{ .seat_version = 10, .repeat_info = .{ 0, 0 } } };
    defer h.finish() catch {};
    try h.start(.{ .xkb = false });
    const s = try h.surface();
    try h.send(Compositor.keyboardEvents, .{&[_]p.wl_keyboard.Event{
        .{ .enter = .{ .serial = 1, .surface = s, .keys = .{ .bytes = &.{} } } },
        .{ .key = .{ .serial = 2, .time = 0, .key = 30, .state = 1 } },
        .{ .key = .{ .serial = 3, .time = 30, .key = 30, .state = 2 } },
        .{ .key = .{ .serial = 4, .time = 60, .key = 30, .state = 2 } },
        .{ .key = .{ .serial = 5, .time = 90, .key = 30, .state = 0 } },
    }});
    const events = try h.pump(0);
    try testing.expectEqual(@as(usize, 5), events.len);
    try testing.expectEqual(root.KeyState.repeated, events[2].key.state);
    try testing.expectEqual(root.KeyState.repeated, events[3].key.state);
    try testing.expectEqual(root.KeyState.released, events[4].key.state);
    try testing.expectEqual(@as(?u64, null), h.seat.deadline());
    try testing.expect(h.seat.repeat(std.math.maxInt(u64)) == null);
}

test "libxkbcommon missing: keys stay positional and the seat says why" {
    var h: Harness = .{};
    defer h.finish() catch {};
    try h.start(.{ .load_xkb = noXkb });
    try testing.expectEqual(root.Mode.positional, h.seat.keyMode());
    try testing.expectEqualStrings("libxkbcommon.so.0 (not found, in this test)", h.seat.keyboard.why());
}

test "xkb: keysyms and text in the person's layout, modifiers by name, keymap repeat rules" {
    const gpa = testing.allocator;
    const de = try root.testing.keymapOrSkip(gpa, "de");
    defer gpa.free(de);
    var h: Harness = .{ .comp = .{ .keymap = .{ .bytes = de } } };
    defer h.finish() catch {};
    try h.start(.{});
    try testing.expectEqual(root.Mode.xkb, h.seat.keyMode());
    try testing.expectEqualStrings("", h.seat.keyboard.why());
    const s = try h.surface();
    try h.send(Compositor.keyboardEvents, .{&[_]p.wl_keyboard.Event{
        .{ .enter = .{ .serial = 1, .surface = s, .keys = .{ .bytes = &.{} } } },
        // German layout: the key where US has Z types "y".
        .{ .key = .{ .serial = 2, .time = 0, .key = Key.z.code(), .state = 1 } },
        .{ .key = .{ .serial = 3, .time = 0, .key = Key.z.code(), .state = 0 } },
        .{ .modifiers = .{ .serial = 4, .mods_depressed = root.keys.mask.shift, .mods_latched = 0, .mods_locked = 0, .group = 0 } },
        .{ .key = .{ .serial = 5, .time = 0, .key = Key.z.code(), .state = 1 } },
        .{ .key = .{ .serial = 6, .time = 0, .key = Key.z.code(), .state = 0 } },
        .{ .modifiers = .{ .serial = 7, .mods_depressed = root.keys.mask.control, .mods_latched = 0, .mods_locked = 0, .group = 0 } },
        .{ .key = .{ .serial = 8, .time = 0, .key = Key.z.code(), .state = 1 } },
    }});
    const ev = try h.pump(1000 * ms);
    try testing.expectEqual(@as(usize, 8), ev.len);
    const y = ev[1].key;
    try testing.expectEqual(Key.z, y.key);
    try testing.expectEqual(@as(u32, 'y'), y.sym);
    try testing.expectEqualStrings("y", y.text());
    try testing.expectEqual(@as(usize, 0), ev[2].key.text().len); // releases type nothing
    try testing.expect(ev[3].modifiers.shift);
    try testing.expectEqual(@as(u32, 'Y'), ev[4].key.sym);
    try testing.expectEqualStrings("Y", ev[4].key.text());
    try testing.expect(ev[6].modifiers.ctrl and !ev[6].modifiers.shift);
    // Ctrl+key: the keysym stays, the text (a control character) doesn't.
    const ctrl = ev[7].key;
    try testing.expectEqual(@as(u32, 'y'), ctrl.sym);
    try testing.expectEqual(@as(usize, 0), ctrl.text().len);
    // A shortcut letter is the key marked with it: this key types "y", so it is Ctrl+Y.
    try testing.expect(ctrl.is(.y, .{ .ctrl = true }));
    try testing.expect(!ctrl.is(.z, .{ .ctrl = true }));
    // The keymap says letters repeat and Shift doesn't.
    try testing.expect(h.seat.deadline() != null);
    try h.send(Compositor.keyboardEvents, .{&[_]p.wl_keyboard.Event{
        .{ .key = .{ .serial = 9, .time = 0, .key = Key.z.code(), .state = 0 } },
        .{ .modifiers = .{ .serial = 10, .mods_depressed = 0, .mods_latched = 0, .mods_locked = 0, .group = 0 } },
        .{ .key = .{ .serial = 11, .time = 0, .key = Key.left_shift.code(), .state = 1 } },
    }});
    _ = try h.pump(2000 * ms);
    try testing.expectEqual(@as(?u64, null), h.seat.deadline());
}

test "xkb: a repeat is read again, so Shift pressed meanwhile changes it" {
    const gpa = testing.allocator;
    const us = try root.testing.keymapOrSkip(gpa, "us");
    defer gpa.free(us);
    var h: Harness = .{ .comp = .{ .keymap = .{ .bytes = us }, .repeat_info = .{ 10, 200 } } };
    defer h.finish() catch {};
    try h.start(.{});
    const s = try h.surface();
    try h.send(Compositor.keyboardEvents, .{&[_]p.wl_keyboard.Event{
        .{ .enter = .{ .serial = 1, .surface = s, .keys = .{ .bytes = &.{} } } },
        .{ .key = .{ .serial = 2, .time = 0, .key = Key.a.code(), .state = 1 } },
    }});
    _ = try h.pump(0);
    try testing.expectEqualStrings("a", h.seat.repeat(200 * ms).?.key.text());
    try h.send(Compositor.keyboardEvents, .{&[_]p.wl_keyboard.Event{
        .{ .key = .{ .serial = 3, .time = 0, .key = Key.left_shift.code(), .state = 1 } },
        .{ .modifiers = .{ .serial = 4, .mods_depressed = root.keys.mask.shift, .mods_latched = 0, .mods_locked = 0, .group = 0 } },
    }});
    _ = try h.pump(250 * ms);
    // Shift doesn't repeat, so "a" goes on repeating, now as "A".
    try testing.expectEqualStrings("A", h.seat.repeat(300 * ms).?.key.text());
    // A new keymap (a layout switch) stops the repeat: the held code may mean another key now.
    try h.send(Compositor.sendKeymap, .{root.testing.KeymapSpec{ .bytes = us }});
    const switched = try h.pump(310 * ms);
    try testing.expectEqual(root.Mode.xkb, (try only(switched)).keymap);
    try testing.expectEqual(@as(?u64, null), h.seat.deadline());
    // The new state kept the modifiers in force.
    try testing.expect(h.seat.keyboard.mods.shift);
}

test "broken keymaps fall back to positional, say why, and close their descriptors" {
    const gpa = testing.allocator;
    const us = try root.testing.keymapOrSkip(gpa, "us");
    defer gpa.free(us);
    var h: Harness = .{ .comp = .{ .keymap = .{ .bytes = us } } };
    defer h.finish() catch {};
    try h.start(.{});
    try testing.expectEqual(root.Mode.xkb, h.seat.keyMode());
    const Case = struct { spec: ?root.testing.KeymapSpec, why: []const u8 };
    const cases = [_]Case{
        .{ .spec = null, .why = "the compositor sent no keymap" },
        .{ .spec = .{ .format = 7, .bytes = us }, .why = "the keymap's format is unknown (7)" },
        .{ .spec = .{ .bytes = us, .size = @intCast(us.len + 3 * 4096) }, .why = "the keymap file is shorter than its size" },
        .{ .spec = .{ .bytes = us, .write_only = true }, .why = "the keymap couldn't be mapped (ACCES)" },
        .{ .spec = .{ .bytes = "xkb_keymap { this is not a keymap" }, .why = "libxkbcommon couldn't read the keymap" },
        .{ .spec = .{ .bytes = us, .size = 0 }, .why = "the keymap is empty" },
    };
    // Settle the fd count once (the first pump opens nothing more after this).
    _ = try h.pump(0);
    const before = try openFds();
    for (cases) |case| {
        try h.send(Compositor.sendKeymap, .{case.spec});
        const mode = (try only(try h.pump(0))).keymap;
        try testing.expectEqual(root.Mode.positional, mode);
        try testing.expect(std.mem.startsWith(u8, h.seat.keyboard.why(), case.why));
        try testing.expectEqual(before, try openFds());
        // Keys still work, by position.
        try h.send(Compositor.keyboardEvents, .{&[_]p.wl_keyboard.Event{.{ .key = .{ .serial = 1, .time = 0, .key = Key.a.code(), .state = 1 } }}});
        const k = (try only(try h.pump(0))).key;
        try testing.expectEqual(Key.a, k.key);
        try testing.expectEqual(@as(u32, 0), k.sym);
        try h.send(Compositor.keyboardEvents, .{&[_]p.wl_keyboard.Event{.{ .key = .{ .serial = 2, .time = 0, .key = Key.a.code(), .state = 0 } }}});
        _ = try h.pump(0);
    }
    // A good keymap again: back to xkb.
    try h.send(Compositor.sendKeymap, .{root.testing.KeymapSpec{ .bytes = us }});
    try testing.expectEqual(root.Mode.xkb, (try only(try h.pump(0))).keymap);
    try testing.expectEqual(before, try openFds());
}

test "a press that opens a popup: leave and enter in one frame come out as two frames, one owner each (review A)" {
    var h: Harness = .{};
    defer h.finish() catch {};
    try h.start(.{ .xkb = false, .cursor = .pointer });
    const a = try h.surface();
    const popup = try h.surface();
    const L = root.pointer.button.left;
    try h.send(Compositor.pointerEvents, .{&[_]p.wl_pointer.Event{
        .{ .enter = .{ .serial = 1, .surface = a, .surface_x = at(5), .surface_y = at(5) } },
        .{ .frame = .{} },
        .{ .button = .{ .serial = 2, .time = 1, .button = L, .state = 1 } },
        .{ .frame = .{} },
    }});
    _ = try h.pump(0);
    // The popup maps under the pointer: leave(A), enter(P), one frame.
    try h.send(Compositor.movePointer, .{root.testing.Move{ .from = a, .to = popup, .serial = 10, .x = 3, .y = 4 }});
    const ev = try h.pump(0);
    try testing.expectEqual(@as(usize, 2), ev.len);
    const left = ev[0].pointer;
    try testing.expect(left.cancelled and !left.entered);
    try testing.expectEqual(a, left.target());
    const entered = ev[1].pointer;
    try testing.expect(entered.entered and !entered.cancelled);
    try testing.expectEqual(popup, entered.target());
    try testing.expectEqual(@as(f32, 3), entered.x);
    // The popup got the cursor with its own enter's serial.
    const set = h.comp.shapesSet();
    try testing.expectEqual(@as(u32, 11), set[set.len - 1].serial);
}

test "release, leave and enter in one frame: the release is the pressed surface's (review B)" {
    var h: Harness = .{};
    defer h.finish() catch {};
    try h.start(.{ .xkb = false });
    const a = try h.surface();
    const b = try h.surface();
    const L = root.pointer.button.left;
    try h.send(Compositor.pointerEvents, .{&[_]p.wl_pointer.Event{
        .{ .enter = .{ .serial = 1, .surface = a, .surface_x = at(5), .surface_y = at(5) } },
        .{ .frame = .{} },
        .{ .button = .{ .serial = 2, .time = 1, .button = L, .state = 1 } },
        .{ .frame = .{} },
        .{ .motion = .{ .time = 2, .surface_x = at(-50), .surface_y = at(5) } },
        .{ .frame = .{} },
    }});
    _ = try h.pump(0);
    try h.send(Compositor.movePointer, .{root.testing.Move{ .from = a, .to = b, .serial = 20, .release = L }});
    const ev = try h.pump(0);
    try testing.expectEqual(@as(usize, 3), ev.len);
    try testing.expect(ev[0].pointer.released(L));
    try testing.expectEqual(a, ev[0].pointer.target());
    try testing.expectEqual(a, ev[1].pointer.left);
    try testing.expect(!ev[1].pointer.cancelled);
    try testing.expectEqual(b, ev[2].pointer.target());
    try testing.expectEqual(@as(usize, 0), ev[2].pointer.buttons().len);
    // Ungrouped, the same: a frame each.
    try h.send(Compositor.movePointer, .{root.testing.Move{ .from = b, .to = a, .serial = 30, .grouped = false }});
    const apart = try h.pump(0);
    try testing.expectEqual(@as(usize, 2), apart.len);
    try testing.expectEqual(a, apart[1].pointer.target());
}

test "lastSerial is the latest key or button press's serial" {
    var h: Harness = .{};
    defer h.finish() catch {};
    try h.start(.{ .xkb = false });
    const s = try h.surface();
    try testing.expectEqual(@as(u32, 0), h.seat.lastSerial());
    try h.send(Compositor.pointerEvents, .{&[_]p.wl_pointer.Event{
        .{ .enter = .{ .serial = 1, .surface = s, .surface_x = at(5), .surface_y = at(5) } },
        .{ .button = .{ .serial = 5, .time = 1, .button = root.pointer.button.right, .state = 1 } },
    }});
    _ = try h.pump(0); // no frame yet: the serial is known at once
    try testing.expectEqual(@as(u32, 5), h.seat.lastSerial());
    try h.send(Compositor.pointerEvents, .{&[_]p.wl_pointer.Event{
        .{ .button = .{ .serial = 6, .time = 2, .button = root.pointer.button.right, .state = 0 } },
        .{ .frame = .{} },
    }});
    _ = try h.pump(0);
    try testing.expectEqual(@as(u32, 5), h.seat.lastSerial()); // a release isn't a press
    try h.send(Compositor.keyboardEvents, .{&[_]p.wl_keyboard.Event{
        .{ .enter = .{ .serial = 7, .surface = s, .keys = .{ .bytes = &.{} } } },
        .{ .key = .{ .serial = 8, .time = 0, .key = Key.c.code(), .state = 1 } },
        .{ .key = .{ .serial = 9, .time = 0, .key = Key.c.code(), .state = 2 } }, // a v10 repeat
        .{ .key = .{ .serial = 10, .time = 0, .key = Key.c.code(), .state = 0 } },
    }});
    _ = try h.pump(0);
    try testing.expectEqual(@as(u32, 8), h.seat.lastSerial());
}

test "every keyboard enter is followed by its modifiers: Ctrl held at focus counts" {
    var h: Harness = .{ .comp = .{ .enter_mods = .{ root.keys.mask.control, 0, 0, 0 } } };
    defer h.finish() catch {};
    try h.start(.{ .xkb = false });
    const s = try h.surface();
    var buf: [4]u8 = undefined;
    try h.send(Compositor.keyboardEvents, .{&[_]p.wl_keyboard.Event{
        .{ .enter = .{ .serial = 3, .surface = s, .keys = keyArray(&.{Key.left_ctrl.code()}, &buf) } },
        .{ .key = .{ .serial = 4, .time = 0, .key = Key.q.code(), .state = 1 } },
    }});
    const ev = try h.pump(0);
    try testing.expectEqual(@as(usize, 3), ev.len);
    try testing.expect(ev[1].modifiers.ctrl);
    try testing.expect(ev[2].key.is(.q, .{ .ctrl = true }));
}

test "the compositor flags a cursor request whose serial no enter had, and counts stale ones" {
    var h: Harness = .{ .strict = false };
    defer h.finish() catch {};
    try h.start(.{ .xkb = false });
    const s = try h.surface();
    try h.send(Compositor.pointerEvents, .{&[_]p.wl_pointer.Event{
        .{ .enter = .{ .serial = 1, .surface = s, .surface_x = at(5), .surface_y = at(5) } },
        .{ .frame = .{} },
        .{ .leave = .{ .serial = 2, .surface = s } },
        .{ .frame = .{} },
        .{ .enter = .{ .serial = 3, .surface = s, .surface_x = at(5), .surface_y = at(5) } },
        .{ .frame = .{} },
    }});
    _ = try h.pump(0);
    try testing.expectEqual(@as(usize, 0), h.comp.problem_count);
    // The seat set the cursor on the first enter after the compositor had sent the second: a
    // stale serial, which happens with real compositors too.
    const stale = h.comp.stale_cursor_serials;
    try testing.expect(stale >= 1);
    // An older enter's serial: ignored by a real compositor, counted here.
    try p.wp_cursor_shape_device_v1.set_shape(&h.conn, h.seat.pointer.shape_device, 1, 1);
    // A serial no enter had: a bug in the client.
    try p.wp_cursor_shape_device_v1.set_shape(&h.conn, h.seat.pointer.shape_device, 777, 1);
    try p.wl_pointer.set_cursor(&h.conn, h.seat.pointer.id, 778, 0, 0, 0);
    _ = try h.pump(0);
    try testing.expectEqual(stale + 1, h.comp.stale_cursor_serials);
    try testing.expectEqual(@as(usize, 2), h.comp.problem_count);
    try testing.expectEqualStrings("wp_cursor_shape_device_v1.set_shape with serial 777, which no pointer enter had", h.comp.problem(0));
    try testing.expect(std.mem.startsWith(u8, h.comp.problem(1), "wl_pointer.set_cursor with serial 778"));
}

test "a seat older than v3 gets new devices on every replug, and stops before the ids run out" {
    var h: Harness = .{ .comp = .{ .seat_version = 2 } };
    defer h.finish() catch {};
    try h.start(.{ .xkb = false });
    var cycles: usize = 0;
    var last: root.Devices = .{};
    while (cycles < 300) : (cycles += 1) {
        try h.send(Compositor.setCapabilities, .{0});
        _ = try h.pump(0);
        try h.send(Compositor.setCapabilities, .{caps.pointer | caps.keyboard});
        const back = try h.pump(0);
        last = back[0].devices;
    }
    // New objects, never the old ones (the protocol says not to rely on them), until only the
    // reserve of ids is left: then the devices are reported absent, and nothing failed.
    try testing.expect(h.seat.out_of_ids);
    try testing.expect(!last.pointer and !last.keyboard);
    try testing.expectEqual(@as(u32, 0), h.seat.pointer.id);
    try testing.expect(h.comp.pointers_made > 150 and h.comp.pointers_made < 300);
    try testing.expectEqual(@as(u32, 0), h.comp.pointers_released); // v2 has no release
    // The app still has ids for everything else.
    _ = try h.surface();
    _ = try h.pump(0);

    // From v3 the devices are released, their ids come back, and replugs go on for ever.
    var v3: Harness = .{ .comp = .{ .seat_version = 3 } };
    defer v3.finish() catch {};
    try v3.start(.{ .xkb = false });
    for (0..300) |_| {
        try v3.send(Compositor.setCapabilities, .{0});
        _ = try v3.pump(0);
        try v3.send(Compositor.setCapabilities, .{caps.pointer | caps.keyboard});
        _ = try v3.pump(0);
    }
    try testing.expect(!v3.seat.out_of_ids and v3.seat.pointer.id != 0 and v3.seat.keyboard.id != 0);
    try testing.expectEqual(@as(u32, 301), v3.comp.pointers_made);
}

/// A keyboard reading keys through libxkbcommon with `keymap_text` (no compositor).
fn xkbKeyboard(api: *const root.xkb.Api, keymap_text: []const u8, old_library: bool) !root.keyboard.Keyboard {
    var k: root.keyboard.Keyboard = .{ .id = 4, .version = 9 };
    k.useXkb(api, "no keymap yet");
    // An old library: no xkb_keysym_to_lower (Extra isn't looked for).
    if (old_library) k.xkb.?.extra_tried = true;
    const fd = try root.keymap.memfdWith(keymap_text);
    _ = k.take(.{ .keymap = .{ .format = 1, .fd = @fromBackingInt(fd), .size = @intCast(keymap_text.len) } }, 0);
    try testing.expectEqual(root.Mode.xkb, k.mode());
    return k;
}

fn setMods(k: *root.keyboard.Keyboard, depressed: u32, latched: u32, locked: u32, group: u32) void {
    _ = k.take(.{ .modifiers = .{ .serial = 1, .mods_depressed = depressed, .mods_latched = latched, .mods_locked = locked, .group = group } }, 0);
}

/// Presses and releases `key`; returns the press.
fn tap(k: *root.keyboard.Keyboard, key: Key) root.KeyEvent {
    const e = k.take(.{ .key = .{ .serial = 1, .time = 0, .key = key.code(), .state = 1 } }, 0).?.key;
    _ = k.take(.{ .key = .{ .serial = 2, .time = 0, .key = key.code(), .state = 0 } }, 0);
    return e;
}

test "positional and xkb agree on locked modifiers; Caps Lock and Num Lock don't spoil shortcuts (review E)" {
    const gpa = testing.allocator;
    const us = try root.testing.keymapOrSkip(gpa, "us");
    defer gpa.free(us);
    const api = try root.testing.xkbOrSkip();
    var x = try xkbKeyboard(api, us, false);
    defer x.deinit();
    var pos: root.keyboard.Keyboard = .{ .id = 4, .version = 9 };
    pos.useXkb(null, "xkb is off");
    const m = root.keys.mask;
    for ([_]*root.keyboard.Keyboard{ &x, &pos }) |k| {
        // Ctrl held, Shift locked (Shift Lock): Ctrl+Shift+S, not Ctrl+S.
        setMods(k, m.control, 0, m.shift, 0);
        var e = tap(k, .s);
        try testing.expect(e.mods.shift and e.mods.ctrl);
        try testing.expect(e.is(.s, .{ .ctrl = true, .shift = true }));
        try testing.expect(!e.is(.s, .{ .ctrl = true }));
        // StickyKeys: Ctrl latched, then locked.
        setMods(k, 0, m.control, 0, 0);
        try testing.expect(tap(k, .s).is(.s, .{ .ctrl = true }));
        setMods(k, 0, 0, m.control, 0);
        try testing.expect(tap(k, .s).is(.s, .{ .ctrl = true }));
        // Caps Lock and Num Lock on: reported, ignored by shortcuts.
        setMods(k, m.control, 0, m.lock | m.mod2, 0);
        e = tap(k, .s);
        try testing.expect(e.mods.caps_lock and e.mods.num_lock and !e.mods.shift);
        try testing.expect(e.is(.s, .{ .ctrl = true }));
        // The press of Caps Lock that turns it off: Lock still held down.
        setMods(k, m.lock, 0, m.lock, 0);
        try testing.expect(k.mods.caps_lock);
        setMods(k, 0, 0, 0, 0);
        try testing.expect(!k.mods.caps_lock);
    }
    // xkb: Caps Lock types capitals, and the letter still matches.
    setMods(&x, 0, 0, m.lock, 0);
    const caps_a = tap(&x, .a);
    try testing.expectEqual(@as(u32, 'A'), caps_a.sym);
    try testing.expect(caps_a.is(.a, .{}));
}

test "xkb shortcuts: a letter is the key marked with it (de, fr, pl), a Latin key in another layout (us,ru), else its position (ru)" {
    const gpa = testing.allocator;
    const api = try root.testing.xkbOrSkip();
    inline for (.{ false, true }) |old_library| {
        {
            const de = try root.testing.keymapOrSkip(gpa, "de");
            defer gpa.free(de);
            var k = try xkbKeyboard(api, de, old_library);
            defer k.deinit();
            setMods(&k, root.keys.mask.control, 0, 0, 0);
            // German: Z where US has Y, and the other way round.
            const z = tap(&k, .y);
            try testing.expectEqual(@as(u32, 'z'), z.label);
            try testing.expect(z.is(.z, .{ .ctrl = true }) and !z.is(.y, .{ .ctrl = true }));
            try testing.expect(tap(&k, .z).is(.y, .{ .ctrl = true }));
            // With Shift the keysym is "Z"; the label is still "z".
            setMods(&k, root.keys.mask.control | root.keys.mask.shift, 0, 0, 0);
            const big = tap(&k, .y);
            try testing.expectEqual(@as(u32, 'Z'), big.sym);
            try testing.expect(big.is(.z, .{ .ctrl = true, .shift = true }));
            // Digits and Enter by position.
            try testing.expect(tap(&k, .digit_1).is(.digit_1, .{ .ctrl = true, .shift = true }));
            setMods(&k, 0, 0, 0, 0);
            try testing.expect(tap(&k, .enter).is(.enter, .{}));
            // ö (Latin-1) where US has ";": a letter of its own, so not `.semicolon`... and not
            // an a-z letter either, so `.semicolon` by position still holds.
            const oe = tap(&k, .semicolon);
            try testing.expectEqual(@as(u32, 0xf6), oe.label);
            try testing.expect(oe.is(.semicolon, .{}));
        }
        {
            const fr = try root.testing.keymapOrSkip(gpa, "fr");
            defer gpa.free(fr);
            var k = try xkbKeyboard(api, fr, old_library);
            defer k.deinit();
            // AZERTY: A where US has Q; M where US has ";", which is then never `.semicolon`;
            // "&" where US has 1, still the digit 1 by position.
            try testing.expect(tap(&k, .q).is(.a, .{}));
            const m = tap(&k, .semicolon);
            try testing.expect(m.is(.m, .{}) and !m.is(.semicolon, .{}));
            try testing.expect(!tap(&k, .m).is(.m, .{}));
            try testing.expect(tap(&k, .digit_1).is(.digit_1, .{}));
        }
        {
            const us_ru = try root.testing.keymapNamesOrSkip(gpa, .{ .layout = "us,ru" });
            defer gpa.free(us_ru);
            var k = try xkbKeyboard(api, us_ru, old_library);
            defer k.deinit();
            // Russian on (group 1): the key that types "я" is Z, from the US layout.
            setMods(&k, root.keys.mask.control, 0, 0, 1);
            const ya = tap(&k, .z);
            try testing.expectEqual(@as(u32, 0x6d1), ya.sym); // Cyrillic_ya
            try testing.expectEqual(@as(u32, 'z'), ya.label);
            try testing.expect(ya.is(.z, .{ .ctrl = true }));
            try testing.expect(!tap(&k, .x).is(.z, .{ .ctrl = true }));
            setMods(&k, root.keys.mask.control | root.keys.mask.shift, 0, 0, 1);
            try testing.expect(tap(&k, .z).is(.z, .{ .ctrl = true, .shift = true }));
            // US on: the keysym itself.
            setMods(&k, root.keys.mask.control, 0, 0, 0);
            try testing.expectEqual(@as(u32, 'z'), tap(&k, .z).sym);
        }
        {
            const pl = try root.testing.keymapOrSkip(gpa, "pl");
            defer gpa.free(pl);
            var k = try xkbKeyboard(api, pl, old_library);
            defer k.deinit();
            // AltGr (Mod5 in the standard keymaps) + A types "ą": not A, as in GTK and Qt, and
            // not A by position either.
            setMods(&k, 1 << 7, 0, 0, 0);
            const ogonek = tap(&k, .a);
            try testing.expectEqual(@as(u32, 0x1b1), ogonek.sym); // aogonek
            try testing.expectEqualStrings("ą", ogonek.text());
            try testing.expect(!ogonek.is(.a, .{}));
            setMods(&k, 0, 0, 0, 0);
            try testing.expect(tap(&k, .a).is(.a, .{}));
        }
        {
            const ru = try root.testing.keymapOrSkip(gpa, "ru");
            defer gpa.free(ru);
            var k = try xkbKeyboard(api, ru, old_library);
            defer k.deinit();
            // Russian alone: no Latin label anywhere, so letters go by position.
            setMods(&k, root.keys.mask.control, 0, 0, 0);
            const ya = tap(&k, .z);
            try testing.expectEqual(@as(u32, 0), ya.label);
            try testing.expect(ya.is(.z, .{ .ctrl = true }) and !ya.is(.x, .{ .ctrl = true }));
        }
    }
}

test "xkb shortcuts: what a key means in layouts that mix, lack or repeat Latin letters" {
    const gpa = testing.allocator;
    const api = try root.testing.xkbOrSkip();
    const m = root.keys.mask;
    const alt_gr: u32 = 1 << 7; // Mod5
    const Case = struct {
        layout: [:0]const u8,
        group: u32,
        held: u32 = m.control,
        /// The key pressed, by position.
        key: Key,
        sym: u32,
        /// The only letter it is for shortcuts.
        is: ?Key,
    };
    for ([_]Case{
        // Greek and Hebrew have punctuation on letter keys: still the letter, from US or by position.
        .{ .layout = "us,gr", .group = 1, .key = .q, .sym = ';', .is = .q },
        .{ .layout = "gr", .group = 0, .key = .q, .sym = ';', .is = .q },
        .{ .layout = "us,il", .group = 1, .key = .q, .sym = '/', .is = .q },
        .{ .layout = "us,il", .group = 1, .key = .w, .sym = '\'', .is = .w },
        .{ .layout = "il", .group = 0, .key = .w, .sym = '\'', .is = .w },
        // A digit and Space stay what they are.
        .{ .layout = "us,gr", .group = 1, .key = .digit_1, .sym = '1', .is = null },
        .{ .layout = "us,ru", .group = 1, .key = .space, .sym = ' ', .is = null },
        // AltGr+L types "ł" with a US layout too, not L.
        .{ .layout = "us,pl", .group = 1, .held = alt_gr, .key = .l, .sym = 0x1b3, .is = null },
        .{ .layout = "pl", .group = 0, .held = alt_gr, .key = .l, .sym = 0x1b3, .is = null },
        // Turkish "ı" is where US has I; I is another key.
        .{ .layout = "tr", .group = 0, .key = .i, .sym = 0x2b9, .is = null },
        .{ .layout = "us,tr", .group = 1, .key = .i, .sym = 0x2b9, .is = null },
        .{ .layout = "us,tr", .group = 1, .key = .apostrophe, .sym = 'i', .is = .i },
        // Esperanto has no Q: the key where US has it.
        .{ .layout = "epo", .group = 0, .key = .q, .sym = 0x2fe, .is = .q },
        .{ .layout = "us,epo", .group = 1, .key = .q, .sym = 0x2fe, .is = .q },
    }) |c| {
        const text = try root.testing.keymapNamesOrSkip(gpa, .{ .layout = c.layout });
        defer gpa.free(text);
        inline for (.{ false, true }) |old_library| {
            var k = try xkbKeyboard(api, text, old_library);
            defer k.deinit();
            setMods(&k, c.held, 0, 0, c.group);
            const e = tap(&k, c.key);
            errdefer std.debug.print("{s} group {d}, the {t} key: sym 0x{x}, label 0x{x}\n", .{ c.layout, c.group, c.key, e.sym, e.label });
            try testing.expectEqual(c.sym, e.sym);
            for ('a'..'z' + 1) |l| {
                const letter = std.meta.stringToEnum(Key, &.{@as(u8, @intCast(l))}).?;
                try testing.expectEqual(c.is == letter, e.isKey(letter));
            }
        }
    }
    // Neo's arrow layer is on letter keys: arrows and Esc, with US before it too.
    const neo = try root.testing.keymapNamesOrSkip(gpa, .{ .layout = "us,de", .variant = ",neo" });
    defer gpa.free(neo);
    var k = try xkbKeyboard(api, neo, false);
    defer k.deinit();
    const layer_4 = for (0..8) |bit| {
        setMods(&k, @as(u32, 1) << @intCast(bit), 0, 0, 1);
        if (tap(&k, .f).sym == root.keys.keysym.right) break true;
    } else false;
    try testing.expect(layer_4);
    const right = tap(&k, .f);
    try testing.expectEqual(root.keys.keysym.right, right.label);
    try testing.expect(!right.isKey(.f));
}

/// A self-contained keymap: three layouts on two keys (evdev 30 and 31, US A and S), and a key
/// (evdev 32, US D) that types U+0085, a C1 control. Evdev 33 (US F) is an arrow in the second.
const handmade_keymap =
    \\xkb_keymap {
    \\  xkb_keycodes { minimum = 8; maximum = 255; <K1> = 38; <K2> = 39; <K3> = 40; <K4> = 41; };
    \\  xkb_types { };
    \\  xkb_compat { };
    \\  xkb_symbols {
    \\    key <K1> { symbols[Group1] = [ x ], symbols[Group2] = [ Cyrillic_ef ], symbols[Group3] = [ q ] };
    \\    key <K2> { symbols[Group1] = [ Greek_alpha ], symbols[Group2] = [ Cyrillic_a ], symbols[Group3] = [ x ] };
    \\    key <K3> { [ U0085 ] };
    \\    key <K4> { symbols[Group1] = [ f ], symbols[Group2] = [ Right ] };
    \\  };
    \\};
;

test "xkb: a Latin label from a later layout is refused when an earlier layout has it on another key (Qt's rule)" {
    const api = try root.testing.xkbOrSkip();
    var k = try xkbKeyboard(api, handmade_keymap, false);
    defer k.deinit();
    setMods(&k, root.keys.mask.control, 0, 0, 1); // the second layout, Cyrillic, on
    // K1 is X in the first layout.
    const k1 = tap(&k, .a);
    try testing.expectEqual(@as(u32, 'x'), k1.label);
    try testing.expect(k1.is(.x, .{ .ctrl = true }));
    // K2 is X only in the third layout, and the first has X on K1: not X, so by position.
    const k2 = tap(&k, .s);
    try testing.expectEqual(@as(u32, 0), k2.label);
    try testing.expect(!k2.is(.x, .{ .ctrl = true }) and k2.is(.s, .{ .ctrl = true }));
    // K4 is an arrow in this layout, F in the first: an arrow.
    const k4 = tap(&k, .f);
    try testing.expectEqual(root.keys.keysym.right, k4.label);
    try testing.expect(!k4.is(.f, .{ .ctrl = true }));
}

test "xkb: a key that types a C1 control types no text (review G)" {
    const api = try root.testing.xkbOrSkip();
    var k = try xkbKeyboard(api, handmade_keymap, false);
    defer k.deinit();
    const nel = tap(&k, .d);
    try testing.expectEqual(@as(u32, 0x1000085), nel.sym);
    try testing.expectEqualStrings("", nel.text());
    try testing.expectEqualStrings("x", tap(&k, .a).text());
}

test "a lost keyboard says so in why(), not an old keymap's error" {
    const api = try root.testing.xkbOrSkip();
    var k: root.keyboard.Keyboard = .{ .id = 4, .version = 9 };
    defer k.deinit();
    k.useXkb(api, "no keymap yet");
    const empty = try root.keymap.memfdWith("\x00");
    _ = k.take(.{ .keymap = .{ .format = 1, .fd = @fromBackingInt(empty), .size = 1 } }, 0);
    try testing.expectEqualStrings("the keymap is empty", k.why());
    const good = try root.keymap.memfdWith(handmade_keymap);
    _ = k.take(.{ .keymap = .{ .format = 1, .fd = @fromBackingInt(good), .size = handmade_keymap.len } }, 0);
    try testing.expectEqualStrings("", k.why());
    _ = k.lose();
    try testing.expectEqual(root.Mode.positional, k.mode());
    try testing.expectEqualStrings("no keymap yet (the keyboard went)", k.why());
}

test "a keymap that waits for focus is read just before it, and one with focus at once" {
    const api = try root.testing.xkbOrSkip();
    const before = try openFds();
    var k: root.keyboard.Keyboard = .{ .id = 4, .version = 9, .on_focus = true };
    k.useXkb(api, "no keymap yet");
    const give = struct {
        fn f(kb: *root.keyboard.Keyboard) !?root.Event {
            const fd = try root.keymap.memfdWith(handmade_keymap);
            return kb.take(.{ .keymap = .{ .format = 1, .fd = @fromBackingInt(fd), .size = handmade_keymap.len } }, 0);
        }
    }.f;
    const enter: p.wl_keyboard.Event = .{ .enter = .{ .serial = 1, .surface = 7, .keys = .{ .bytes = "" } } };
    // Two before any focus: the first is let go unread.
    try testing.expect(try give(&k) == null);
    try testing.expect(try give(&k) == null);
    try testing.expectEqual(before + 1, try openFds());
    try testing.expectEqual(root.Mode.positional, k.mode());
    try testing.expect(k.take(enter, 0).?.focus.in);
    try testing.expectEqual(root.Mode.xkb, k.mode());
    try testing.expectEqual(before, try openFds());
    // The same keys as from a keymap read at once.
    var now = try xkbKeyboard(api, handmade_keymap, false);
    defer now.deinit();
    for ([_]Key{ .a, .z, .enter }) |key| {
        const want = tap(&now, key);
        const got = tap(&k, key);
        try testing.expectEqual(want.sym, got.sym);
        try testing.expectEqualStrings(want.text_buf[0..want.text_len], got.text_buf[0..got.text_len]);
    }
    // The person switches layouts while they are here.
    try testing.expectEqual(root.Mode.xkb, (try give(&k)).?.keymap);
    try testing.expectEqual(before, try openFds());
    // One that never comes to be read isn't left open.
    _ = k.take(.{ .leave = .{ .serial = 2, .surface = 7 } }, 0);
    try testing.expect(try give(&k) == null);
    _ = k.lose();
    try testing.expectEqual(before, try openFds());
    try testing.expect(try give(&k) == null);
    k.deinit();
    try testing.expectEqual(before, try openFds());
}

var real_is_active: ?*const fn (state: *root.xkb.State, index: u32, kind: c_int) callconv(.c) c_int = null;

/// xkb_state_mod_index_is_active as libxkbcommon before 1.8.0 answers it: never for a virtual
/// modifier (indices from 8).
fn isActiveBefore18(state: *root.xkb.State, index: u32, kind: c_int) callconv(.c) c_int {
    if (index >= 8) return 0;
    return real_is_active.?(state, index, kind);
}

test "xkb modifiers: by index, the virtual names when the library resolves them, Mod1, Mod4 and Mod2 when it doesn't" {
    const gpa = testing.allocator;
    const us = try root.testing.keymapOrSkip(gpa, "us");
    defer gpa.free(us);
    const api = try root.testing.xkbOrSkip();
    var old = api.*;
    real_is_active = api.xkb_state_mod_index_is_active;
    old.xkb_state_mod_index_is_active = isActiveBefore18;
    const m = root.keys.mask;
    for ([_]*const root.xkb.Api{ api, &old }, [_]bool{ true, false }) |a, resolves| {
        var x: root.xkb.Xkb = .{ .api = a };
        defer x.deinit();
        try x.setKeymap(us);
        const k = x.keymap.?;
        const i = x.mod_index;
        if (resolves) {
            try testing.expectEqual(a.xkb_keymap_mod_get_index(k, "Alt"), i.alt);
            try testing.expectEqual(a.xkb_keymap_mod_get_index(k, "Super"), i.super);
            try testing.expectEqual(a.xkb_keymap_mod_get_index(k, "NumLock"), i.num_lock);
        } else {
            try testing.expectEqual(@as(u32, 3), i.alt); // Mod1
            try testing.expectEqual(@as(u32, 6), i.super); // Mod4
            try testing.expectEqual(@as(u32, 4), i.num_lock); // Mod2
        }
        // Either way the modifiers read right, and the probe left the state clean.
        try testing.expect(x.mods(0, 0, 0, 0).none());
        x.updateMask(m.mod1 | m.mod4, 0, m.mod2, 0);
        const on = x.mods(m.mod1 | m.mod4, 0, m.mod2, 0);
        try testing.expect(on.alt and on.super and on.num_lock and !on.shift and !on.caps_lock);
    }
}

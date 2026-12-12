//! `zui.run`'s tests: seat events turned into UI events, and the counter run on the scripted
//! compositor (drawn, idle once drawn, rebuilt on a resize).

const std = @import("std");
const wl = @import("wl");
const surface = @import("surface");
const input = @import("input");
const ui = @import("ui");
const run = @import("root.zig");
const testing = std.testing;

const Compositor = surface.testing.Compositor;

const window: u32 = 7;

fn translated(ev: input.Event) []const ui.Event {
    const S = struct {
        var buf: [run.max_events]ui.Event = undefined;
    };
    return run.translate(ev, window, &S.buf);
}

test "a pointer frame's buttons come at their own positions, then the last position" {
    var f: input.Frame = .{ .surface = window, .x = 50, .y = 60, .moved = true };
    f.buttons_buf[0] = .{ .code = input.pointer.button.left, .pressed = true, .serial = 1, .x = 10, .y = 20 };
    f.buttons_buf[1] = .{ .code = input.pointer.button.left, .pressed = false, .serial = 2, .x = 30, .y = 40 };
    f.button_count = 2;
    const got = translated(.{ .pointer = f });
    try testing.expectEqual(@as(usize, 5), got.len);
    try testing.expectEqual(ui.Event{ .pointer_move = .{ .x = 10, .y = 20 } }, got[0]);
    try testing.expectEqual(ui.Event{ .pointer_press = .{ .x = 10, .y = 20 } }, got[1]);
    try testing.expectEqual(ui.Event{ .pointer_move = .{ .x = 30, .y = 40 } }, got[2]);
    try testing.expectEqual(ui.Event{ .pointer_release = .{ .x = 30, .y = 40 } }, got[3]);
    try testing.expectEqual(ui.Event{ .pointer_move = .{ .x = 50, .y = 60 } }, got[4]);
}

test "a drag's release outside the window still comes; other surfaces' frames don't" {
    var f: input.Frame = .{ .surface = window, .x = -20, .y = 300, .moved = true, .capture = window };
    f.buttons_buf[0] = .{ .code = input.pointer.button.left, .pressed = false, .serial = 3, .x = -20, .y = 300 };
    f.button_count = 1;
    const got = translated(.{ .pointer = f });
    try testing.expectEqual(ui.Event{ .pointer_release = .{ .x = -20, .y = 300 } }, got[1]);
    try testing.expectEqual(@as(usize, 0), translated(.{ .pointer = .{ .surface = 99, .moved = true } }).len);
}

test "a leave with buttons held cancels the press, then leaves" {
    const got = translated(.{ .pointer = .{ .left = window, .cancelled = true } });
    try testing.expectEqual(@as(usize, 2), got.len);
    try testing.expectEqual(ui.Event.pointer_cancel, got[0]);
    try testing.expectEqual(ui.Event.pointer_leave, got[1]);
    const right = blk: {
        var f: input.Frame = .{ .surface = window, .x = 1, .y = 1 };
        f.buttons_buf[0] = .{ .code = input.pointer.button.right, .pressed = true, .serial = 1, .x = 1, .y = 1 };
        f.button_count = 1;
        break :blk translated(.{ .pointer = f });
    };
    try testing.expectEqual(ui.event.Button.right, right[1].pointer_press.button);
}

test "keys by position: Tab, both Enters, Space, Escape; others and other windows give nothing" {
    const tab = translated(.{ .key = .{ .key = .tab, .state = .pressed, .mods = .{ .shift = true }, .surface = window } });
    try testing.expectEqual(ui.event.Key.tab, tab[0].key.key);
    try testing.expect(tab[0].key.down and tab[0].key.mods.shift and !tab[0].key.repeat);
    try testing.expectEqual(ui.event.Key.enter, translated(.{ .key = .{ .key = .kp_enter, .state = .pressed, .surface = window } })[0].key.key);
    const held = translated(.{ .key = .{ .key = .space, .state = .repeated, .surface = window } })[0].key;
    try testing.expect(held.down and held.repeat);
    const up = translated(.{ .key = .{ .key = .escape, .state = .released, .surface = window } })[0].key;
    try testing.expect(!up.down and up.key == .escape);
    try testing.expectEqual(@as(usize, 0), translated(.{ .key = .{ .key = .a, .state = .pressed, .surface = window } }).len);
    try testing.expectEqual(@as(usize, 0), translated(.{ .key = .{ .key = .tab, .state = .pressed, .surface = 99 } }).len);
}

test "keyboard focus and lost devices" {
    try testing.expectEqual(ui.Event{ .window_focus = false }, translated(.{ .focus = .{ .surface = window, .in = false, .serial = 1 } })[0]);
    const gone = translated(.{ .devices = .{ .pointer_left = window, .cancelled = true, .keyboard_left = window } });
    try testing.expectEqual(@as(usize, 3), gone.len);
    try testing.expectEqual(ui.Event.pointer_cancel, gone[0]);
    try testing.expectEqual(ui.Event{ .window_focus = false }, gone[2]);
}

/// The counter of PLAN.md §4.2.
const Counter = struct { count: u32 = 0 };

fn counterView(u: *ui.Ui, s: *Counter) void {
    u.column(.{ .pad = 16, .gap = 10 });
    defer u.end();
    u.heading("Counter");
    u.label("Count: {d}", .{s.count});
    if (u.button("Add one", .{ .kind = .primary })) s.count += 1;
}

test "the counter runs on the scripted compositor and draws its button" {
    const gpa = testing.allocator;
    var comp: Compositor = .{ .close_after_frames = 1, .watchdog_ns = 10 * std.time.ns_per_s };
    var display: surface.Display = undefined;
    const conn = try comp.start();
    display.initConn(conn) catch |err| {
        comp.join() catch {};
        return err;
    };
    var state: Counter = .{};
    var r: run.Runner(Counter) = undefined;
    {
        errdefer {
            display.deinit();
            comp.join() catch {};
        }
        try r.init(gpa, &display, &state, .{ .title = "Counter", .size = .{ 240, 140 }, .view = counterView }, &ui.Theme.dark);
        defer r.deinit();
        var loop = surface.Loop.init(&display.conn);
        try loop.run(&r);
        try testing.expect(r.closing);
        try comp.sync(&display.conn);
        const id = r.window.surface.id;
        const t = ui.Theme.dark;
        try testing.expectEqual(@as(?u32, t.background.pixel()), comp.pixel(id, 2, 2));
        const b = r.ui.find(.button, "Add one") orelse return error.NoButton;
        // The button's fill, beside its label.
        try testing.expectEqual(@as(?u32, t.primary.fill.pixel()), comp.pixel(id, @intFromFloat(b.rect.x + 6), @intFromFloat(b.rect.y + b.rect.h / 2)));
        try testing.expectEqual(@as(u64, 1), r.presents);
    }
    display.deinit();
    try comp.join();
    try testing.expectEqual(@as(usize, 0), comp.problem_count);
}

test "once drawn, the counter is idle; a resize builds and draws it again" {
    const gpa = testing.allocator;
    var comp: Compositor = .{ .watchdog_ns = 10 * std.time.ns_per_s };
    var display: surface.Display = undefined;
    const conn = try comp.start();
    display.initConn(conn) catch |err| {
        comp.join() catch {};
        return err;
    };
    var state: Counter = .{};
    var r: run.Runner(Counter) = undefined;
    {
        errdefer {
            display.deinit();
            comp.join() catch {};
        }
        try r.init(gpa, &display, &state, .{ .size = .{ 240, 140 }, .view = counterView }, &ui.Theme.light);
        defer r.deinit();
        var loop = surface.Loop.init(&display.conn);
        var pass: usize = 0;
        while (pass < 6) : (pass += 1) {
            try comp.sync(&display.conn);
            try loop.dispatch(&r);
            try r.update(&loop);
        }
        try testing.expectEqual(@as(u64, 1), r.presents);
        const builds = r.builds;
        // Deadlines last one wait (`Loop.wait` clears them); this test never waits.
        loop.deadline = null;
        try r.update(&loop);
        // Idle: no build wanted, no frame wanted, no deadline: the loop would sleep with no
        // timeout.
        try testing.expect(!r.ui.needsFrame());
        try testing.expect(!r.window.wantsFrame());
        try testing.expect(loop.deadline == null);
        try testing.expectEqual(@as(u32, 0), r.window.surface.frame_callback);

        try comp.send(&display.conn, Compositor.configureToplevel, .{ r.window.surface.id, 320, 200 });
        pass = 0;
        while (pass < 6) : (pass += 1) {
            try comp.sync(&display.conn);
            try loop.dispatch(&r);
            try r.update(&loop);
        }
        try testing.expect(r.builds > builds);
        try testing.expectEqual(@as(u64, 2), r.presents);
        try testing.expectEqual(@as(?[2]i32, .{ 320, 200 }), comp.bufferSize(r.window.surface.id));
        loop.deadline = null;
        try r.update(&loop);
        try testing.expect(loop.deadline == null and !r.ui.needsFrame());
    }
    display.deinit();
    try comp.join();
    try testing.expectEqual(@as(usize, 0), comp.problem_count);
    _ = wl;
}

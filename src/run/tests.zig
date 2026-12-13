//! `zui.run`'s tests: seat events turned into UI events, and the counter run on the scripted
//! compositor (drawn, idle once drawn, rebuilt on a resize).

const std = @import("std");
const wl = @import("wl");
const surface = @import("surface");
const input = @import("input");
const motion = @import("motion");
const os = @import("os");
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

test "the counter settles after a resize and drains a burst of clicks before sleeping" {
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

        // No fades to wake the runner again. The label precedes the button, so
        // even the last click must get a follow-up build before this present.
        r.ui.setMotion(false);
        const b = (r.ui.find(.button, "Add one") orelse return error.NoButton).rect;
        for (0..ui.ui.max_pending) |_| {
            _ = r.ui.input(.{ .pointer_press = .{ .x = b.x + 4, .y = b.y + 4 } });
            _ = r.ui.input(.{ .pointer_release = .{ .x = b.x + 4, .y = b.y + 4 } });
        }
        try r.update(&loop);
        try testing.expectEqual(@as(u32, ui.ui.max_pending), state.count);
        try testing.expectEqual(@as(u64, 3), r.presents);
        try testing.expect(!r.ui.needsFrame() and r.ui.deadline() == null);
    }
    display.deinit();
    try comp.join();
    try testing.expectEqual(@as(usize, 0), comp.problem_count);
    _ = wl;
}

test "an event's own time is used when it reads as just now on our clock, else its arrival" {
    const ms = std.time.ns_per_ms;
    const now: u64 = 5_000_000 * ms + 123;
    const at = struct {
        fn pointer(time: u32, t: u64) u64 {
            return run.stamp(.{ .pointer = .{ .surface = window, .time = time } }, t);
        }
    };
    try testing.expectEqual(4_999_993 * ms, at.pointer(4_999_993, now));
    try testing.expectEqual(5_000_000 * ms, at.pointer(5_000_000, now)); // this very ms
    try testing.expectEqual(4_999_750 * ms, at.pointer(4_999_750, now)); // the oldest believed
    try testing.expectEqual(now, at.pointer(4_999_749, now));
    try testing.expectEqual(now, at.pointer(5_000_001, now)); // ahead of us: another clock
    try testing.expectEqual(now, at.pointer(77, now));
    try testing.expectEqual(now, at.pointer(0, now)); // no time at all
    try testing.expectEqual(@as(u64, 100 * ms), at.pointer(0xffff_fff0, 100 * ms)); // before we began
    // The compositor's 32 bits of ms wrap after 49.7 days; ours don't.
    const wrapped: u64 = (@as(u64, 1) << 32) + 5;
    try testing.expectEqual((wrapped - 15) * ms, at.pointer(0xffff_fff6, wrapped * ms));
    try testing.expectEqual(4_999_993 * ms, run.stamp(.{ .key = .{ .key = .tab, .state = .pressed, .time = 4_999_993 } }, now));
    try testing.expectEqual(now, run.stamp(.{ .focus = .{ .surface = window, .in = true, .serial = 1 } }, now));
}

/// A bar that slides to `to`, and a second, later look at `wait_until`.
const Slide = struct {
    x: motion.Track = .{ .spring = .{ .duration = motion.ms(60) }, .tolerance = .pixels },
    to: f32 = 0,
    wait_until: ?u64 = null,
    /// The frame time of the last build, and of the first one at or after `wait_until`.
    seen: u64 = 0,
    woke: ?u64 = null,

    fn view(u: *ui.Ui, s: *Slide) void {
        const x = u.animate(&s.x, s.to);
        const r = u.place(10, 10);
        u.list.element(1) catch |e| return u.fail(e);
        u.list.box(.{ .x = r.x + x, .y = r.y, .w = 10, .h = 10 }, .{ .fill = .white }, null) catch |e| u.fail(e);
        s.seen = u.time();
        const at = s.wait_until orelse return;
        if (s.seen < at) u.request(.{ .at = at }) else if (s.woke == null) s.woke = s.seen;
    }
};

/// A `Slide` in a window on a scripted compositor.
const Live = struct {
    comp: Compositor,
    display: surface.Display = undefined,
    state: Slide = .{},
    r: run.Runner(Slide) = undefined,
    loop: surface.Loop = undefined,

    fn start(l: *Live, comp: Compositor) !void {
        return l.startWith(comp, .{ .size = .{ 200, 60 }, .view = Slide.view });
    }

    fn startWith(l: *Live, comp: Compositor, options: run.Options(Slide)) !void {
        l.* = .{ .comp = comp };
        const conn = try l.comp.start();
        errdefer l.comp.join() catch {};
        try l.display.initConn(conn);
        errdefer l.display.deinit();
        try l.r.init(testing.allocator, &l.display, &l.state, options, &ui.Theme.dark);
        l.loop = .init(&l.display.conn);
    }

    fn stop(l: *Live) void {
        l.r.deinit();
        l.display.deinit();
        l.comp.join() catch {};
    }

    /// Everything sent both ways, then the app's turn, `n` times, never sleeping.
    fn turn(l: *Live, n: usize) !void {
        for (0..n) |_| {
            try l.comp.sync(&l.display.conn);
            try l.loop.dispatch(&l.r);
            l.loop.deadline = null;
            try l.r.update(&l.loop);
        }
    }
};

test "motion waits for the compositor: nothing is built while a frame callback is out" {
    var l: Live = undefined;
    try l.start(.{ .frames = .held, .watchdog_ns = 10 * std.time.ns_per_s });
    defer l.stop();
    try l.turn(6);
    const id = l.r.window.surface.id;
    try testing.expectEqual(@as(u64, 1), l.r.presents);
    const builds = l.r.builds;
    // The app's state changes and something waits for a time that passes; no callback comes.
    l.state.to = 150;
    l.state.wait_until = os.sys.monoNs();
    l.r.ui.needs = true;
    for (0..20) |_| {
        try l.turn(1);
        // Never a deadline that has passed: the loop would spin on it.
        if (l.loop.deadline) |d| try testing.expect(d > os.sys.monoNs());
    }
    try testing.expectEqual(builds, l.r.builds);
    // One callback, one frame.
    try l.comp.send(&l.display.conn, Compositor.sendFrames, .{id});
    try l.turn(8);
    try testing.expectEqual(builds + 1, l.r.builds);
    try testing.expectEqual(@as(u64, 2), l.r.presents);
    try testing.expect(l.r.ui.animating);
    // The next callback comes after it has long come to rest: the settled frame is still shown.
    os.sys.sleepNs(120 * std.time.ns_per_ms);
    try l.comp.send(&l.display.conn, Compositor.sendFrames, .{id});
    try l.turn(4);
    try testing.expectEqual(@as(u64, 3), l.r.presents);
    try testing.expectEqual(@as(?u32, 0xffffffff), l.comp.pixel(id, 155, 5));
    // And that is the end of it.
    try l.comp.send(&l.display.conn, Compositor.sendFrames, .{id});
    const done = l.r.builds;
    try l.turn(6);
    try testing.expectEqual(done, l.r.builds);
    try testing.expectEqual(@as(u64, 3), l.r.presents);
    try testing.expect(l.loop.deadline == null and !l.r.ui.needsFrame() and !l.r.window.wantsFrame());
}

/// Gives every toplevel configure from now on the state `state`, or none (on the fake's thread).
fn setState(comp: *Compositor, state: ?u32) anyerror!void {
    comp.states[0] = state orelse 0;
    comp.state_count = @intFromBool(state != null);
}

test "a suspended window builds nothing, gives its spare buffer back, and catches up in one build" {
    const suspended = wl.protocol.xdg_toplevel.State.suspended;
    var l: Live = undefined;
    const after = 30 * std.time.ns_per_ms;
    try l.startWith(.{ .watchdog_ns = 10 * std.time.ns_per_s }, .{ .size = .{ 201, 61 }, .view = Slide.view, .reclaim_hidden_ns = after });
    defer l.stop();
    try l.turn(6);
    const s = &l.r.window.surface;
    // Both buffers drawn: a change after the first frame.
    l.state.to = 20;
    l.r.ui.needs = true;
    for (0..200) |_| {
        try l.turn(1);
        if (!l.r.ui.needsFrame() and s.frame_callback == 0) break;
        os.sys.sleepNs(2 * std.time.ns_per_ms);
    }
    try testing.expect(s.pool.reclaimable() and l.loop.deadline == null);

    try l.comp.send(&l.display.conn, setState, .{suspended});
    try l.comp.send(&l.display.conn, Compositor.configureToplevel, .{ s.id, 0, 0 });
    try l.turn(1);
    const builds = l.r.builds;
    const presents = l.r.presents;
    // Something moves and something waits for a time that passes, while nobody can see it.
    l.state.to = 150;
    l.state.wait_until = os.sys.monoNs();
    l.r.ui.needs = true;
    // The real loop: one sleep until the spare goes, then one without a timeout.
    const due = s.hidden_since.? + after;
    try testing.expectEqual(@as(?u64, due), l.loop.deadline);
    var passes: u32 = 0;
    while (l.loop.deadline != null) : (passes += 1) {
        try l.loop.wait();
        try l.loop.dispatch(&l.r);
        try l.r.update(&l.loop);
    }
    try testing.expect(os.sys.monoNs() >= due and passes <= 2);
    try testing.expect(!s.pool.reclaimable());
    try testing.expectEqual(builds, l.r.builds);

    // Shown again: one build and one frame, at the time it is now, with no stale pixel.
    try l.comp.send(&l.display.conn, setState, .{@as(?u32, null)});
    try l.comp.send(&l.display.conn, Compositor.configureToplevel, .{ s.id, 0, 0 });
    try l.turn(1);
    try testing.expectEqual(builds + 1, l.r.builds);
    try testing.expectEqual(presents + 1, l.r.presents);
    try testing.expect(l.state.woke != null);
    for (0..200) |_| {
        try l.turn(1);
        if (!l.r.ui.needsFrame() and s.frame_callback == 0) break;
        os.sys.sleepNs(2 * std.time.ns_per_ms);
    }
    const background: ?u32 = ui.Theme.dark.background.pixel();
    try l.comp.sync(&l.display.conn);
    for (0..61) |y| for (0..201) |x| {
        const inside = x >= 150 and x < 160 and y < 10;
        try testing.expectEqual(if (inside) 0xffffffff else background, l.comp.pixel(s.id, x, y));
    };
}

test "a paced resize builds once per frame callback, at the last size" {
    var l: Live = undefined;
    try l.startWith(.{ .frames = .held, .watchdog_ns = 10 * std.time.ns_per_s }, .{ .size = .{ 200, 60 }, .view = Slide.view, .pace_resize = true });
    defer l.stop();
    try l.turn(6);
    const id = l.r.window.surface.id;
    const builds = l.r.builds;
    try l.comp.send(&l.display.conn, setState, .{wl.protocol.xdg_toplevel.State.resizing});
    for ([_]i32{ 210, 220, 230 }) |w| {
        try l.comp.send(&l.display.conn, Compositor.configureToplevel, .{ id, w, 70 });
        try l.turn(1);
        // Nothing but the unseen rule to wake for.
        try testing.expectEqual(l.r.window.surface.deadline(), l.loop.deadline);
        try testing.expect(l.loop.deadline.? > os.sys.monoNs());
    }
    try testing.expectEqual(builds, l.r.builds);
    try l.comp.send(&l.display.conn, Compositor.sendFrames, .{id});
    try l.turn(1);
    try testing.expectEqual(builds + 1, l.r.builds);
    try testing.expectEqual(@as(u64, 2), l.r.presents);
    try l.comp.sync(&l.display.conn);
    try testing.expectEqual(@as(?[2]i32, .{ 230, 70 }), l.comp.bufferSize(id));
    // The end of the resize isn't paced.
    try l.comp.send(&l.display.conn, setState, .{@as(?u32, null)});
    try l.comp.send(&l.display.conn, Compositor.configureToplevel, .{ id, 240, 70 });
    try l.turn(1);
    try testing.expectEqual(@as(u64, 3), l.r.presents);
}

test "a view that waits for a time sleeps until then, and is built once for it" {
    var l: Live = undefined;
    try l.start(.{ .watchdog_ns = 10 * std.time.ns_per_s });
    defer l.stop();
    try l.turn(6);
    const builds = l.r.builds;
    const presents = l.r.presents;
    const at = os.sys.monoNs() + 60 * std.time.ns_per_ms;
    l.state.wait_until = at;
    l.r.ui.needs = true;
    while (l.state.woke == null) {
        try l.loop.dispatch(&l.r);
        try l.r.update(&l.loop);
        if (l.state.woke == null) try l.loop.wait();
    }
    try testing.expect(l.state.woke.? >= at);
    // One build to ask, one when it came: no polling in between, and no frame where nothing changed.
    try testing.expectEqual(builds + 2, l.r.builds);
    try testing.expectEqual(presents, l.r.presents);
    try l.turn(1);
    try testing.expect(l.loop.deadline == null);
}

test "editing keys for text targets: by keysym when there is one, so the keypad follows Num Lock" {
    const k = struct {
        fn of(key: input.Key, sym: input.keys.Keysym) []const ui.Event {
            return translated(.{ .key = .{ .key = key, .sym = sym, .state = .pressed, .surface = window } });
        }
    };
    const sym = input.keys.keysym;
    // By position (no keymap).
    const pairs = [_]struct { input.Key, ui.event.Key }{
        .{ .backspace, .backspace }, .{ .delete, .delete }, .{ .left, .left }, .{ .right, .right },
        .{ .up, .up },               .{ .down, .down },     .{ .home, .home }, .{ .end, .end },
    };
    for (pairs) |p| try testing.expectEqual(p[1], k.of(p[0], sym.none)[0].key.key);
    // By keysym: the keypad's 4 with Num Lock off is Left; on, it is "4", text and no key.
    try testing.expectEqual(ui.event.Key.left, k.of(.kp_4, 0xff96)[0].key.key);
    try testing.expectEqual(ui.event.Key.delete, k.of(.kp_dot, 0xff9f)[0].key.key);
    try testing.expectEqual(@as(usize, 0), k.of(.kp_4, '4').len);
    try testing.expectEqual(ui.event.Key.home, k.of(.home, sym.home)[0].key.key);
    // Neo's arrows on letter keys go by what they are.
    try testing.expectEqual(ui.event.Key.left, k.of(.s, sym.left)[0].key.key);
    try testing.expectEqual(@as(usize, 0), k.of(.left, 'h').len);
    try testing.expectEqual(@as(usize, 0), translated(.{ .key = .{ .key = .backspace, .state = .pressed, .surface = 99 } }).len);
}

test "a commit's time is stamped like an event's" {
    const ms = std.time.ns_per_ms;
    const now: u64 = 5_000_000 * ms + 123;
    try testing.expectEqual(4_999_993 * ms, run.stampMs(4_999_993, now));
    try testing.expectEqual(now, run.stampMs(0, now));
    try testing.expectEqual(now, run.stampMs(77, now));
}

/// A field that keeps what was typed into it.
const Note = struct {
    buf: [600]u8 = undefined,
    len: usize = 0,

    fn view(u: *ui.Ui, s: *Note) void {
        u.column(.{ .pad = 8 });
        defer u.end();
        const t = u.textTarget("note", u.place(150, 24));
        while (u.typed(t)) |x| switch (x) {
            .text => |w| {
                @memcpy(s.buf[s.len..][0..w.len], w);
                s.len += w.len;
            },
            .key => |key| if (key.key == .backspace and s.len > 0) {
                s.len -= 1;
            },
        };
    }
};

fn commit(surface_id: u32, words: []const u8) input.Commit {
    var c: input.Commit = .{ .len = @intCast(words.len), .surface = surface_id, .serial = 1, .time = 0 };
    @memcpy(c.buf[0..words.len], words);
    return c;
}

test "with .text, the seat's commits for the window reach the focused text target, others' are dropped" {
    const gpa = testing.allocator;
    var comp: Compositor = .{ .watchdog_ns = 10 * std.time.ns_per_s };
    var display: surface.Display = undefined;
    const conn = try comp.start();
    display.initConn(conn) catch |err| {
        comp.join() catch {};
        return err;
    };
    var state: Note = .{};
    var r: run.Runner(Note) = undefined;
    {
        errdefer {
            display.deinit();
            comp.join() catch {};
        }
        try r.init(gpa, &display, &state, .{ .size = .{ 200, 60 }, .view = Note.view, .text = true, .compose = .text("<Multi_key> <e> : \"é\"\n") }, &ui.Theme.dark);
        defer r.deinit();
        // The seat reads the layout and commits text; this compositor offers no seat, so the
        // test hands the keyboard its commits.
        try testing.expect(r.seat.keyboard.typing != null);
        var loop = surface.Loop.init(&display.conn);
        const pump = struct {
            fn turns(rr: *run.Runner(Note), c: *Compositor, l: *surface.Loop, n: usize) !void {
                for (0..n) |_| {
                    try c.sync(&rr.display.conn);
                    try l.dispatch(rr);
                    l.deadline = null;
                    try rr.update(l);
                }
            }
        }.turns;
        try pump(&r, &comp, &loop, 6);
        const field = (r.ui.find(.text, "note") orelse return error.NoField).center();
        // Not focused yet: text is refused.
        const typing = &r.seat.keyboard.typing.?;
        typing.waiting = commit(r.window.surface.id, "lost");
        try pump(&r, &comp, &loop, 2);
        try testing.expect(typing.waiting == null);
        try testing.expectEqual(@as(usize, 0), state.len);
        _ = r.ui.input(.{ .pointer_press = .{ .x = field[0], .y = field[1] } });
        _ = r.ui.input(.{ .pointer_release = .{ .x = field[0], .y = field[1] } });
        try pump(&r, &comp, &loop, 2);
        // The longest commit, owned, for this window; then one for another surface.
        var long: [input.Commit.max]u8 = @splat('z');
        long[0] = 'h';
        typing.waiting = commit(r.window.surface.id, &long);
        try pump(&r, &comp, &loop, 4);
        try testing.expectEqual(@as(usize, input.Commit.max), state.len);
        try testing.expectEqual(@as(u8, 'h'), state.buf[0]);
        typing.waiting = commit(r.window.surface.id + 100, "elsewhere");
        try pump(&r, &comp, &loop, 4);
        try testing.expect(typing.waiting == null);
        try testing.expectEqual(@as(usize, input.Commit.max), state.len);
    }
    display.deinit();
    try comp.join();
    try testing.expectEqual(@as(usize, 0), comp.problem_count);
}

test "without .text the seat stays positional: no libxkbcommon, no commits" {
    const gpa = testing.allocator;
    var comp: Compositor = .{ .watchdog_ns = 10 * std.time.ns_per_s };
    var display: surface.Display = undefined;
    const conn = try comp.start();
    display.initConn(conn) catch |err| {
        comp.join() catch {};
        return err;
    };
    var state: Note = .{};
    var r: run.Runner(Note) = undefined;
    {
        errdefer {
            display.deinit();
            comp.join() catch {};
        }
        try r.init(gpa, &display, &state, .{ .size = .{ 200, 60 }, .view = Note.view }, &ui.Theme.dark);
        defer r.deinit();
        try testing.expect(r.seat.keyboard.typing == null and r.seat.keyboard.xkb == null);
        try testing.expectEqualStrings("xkb is off (Options.xkb)", r.seat.keyboard.why());
    }
    display.deinit();
    try comp.join();
}

//! `zui.run`'s tests: seat events turned into UI events, and the counter run on the scripted
//! compositor (drawn, idle once drawn, rebuilt on a resize).

const std = @import("std");
const wl = @import("wl");
const surface = @import("surface");
const input = @import("input");
const motion = @import("motion");
const os = @import("os");
const ui = @import("ui");
const text = @import("text");
const run = @import("root.zig");
const testing = std.testing;

const Compositor = surface.testing.Compositor;

const window: u32 = 7;

/// `count` turns of the loop against the scripted compositor: a roundtrip, the dispatch, and an
/// update with the deadline cleared, so no turn waits.
fn runTurns(runner: anytype, comp: *Compositor, loop: *surface.Loop, count: usize) !void {
    for (0..count) |_| {
        try comp.sync(&runner.display.conn);
        try loop.dispatch(runner);
        loop.deadline = null;
        try runner.update(loop);
    }
}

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

test "the wheel and the touchpad come after the pointer's place, both ways in one" {
    var f: input.Frame = .{ .surface = window, .x = 5, .y = 6, .moved = true };
    f.scroll = .{ .dx = 2, .dy = 22.5, .steps120 = .{ 0, 180 }, .stopped = .{ true, false } };
    const got = translated(.{ .pointer = f });
    try testing.expectEqual(@as(usize, 2), got.len);
    try testing.expectEqual(ui.Event{ .pointer_move = .{ .x = 5, .y = 6 } }, got[0]);
    try testing.expectEqual(ui.Event{ .scroll = .{ .dx = 2, .dy = 22.5, .notches = .{ 0, 1.5 }, .lifted = .{ true, false } } }, got[1]);
    // Only fingers promise to say when they are lifted.
    for ([_]?input.pointer.Source{ .finger, .continuous, .wheel, null }) |source| {
        f.scroll.source = source;
        try testing.expectEqual(source == .finger, translated(.{ .pointer = f })[1].scroll.fingers);
    }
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
        try testing.expectEqual(@as(?u32, t.primary.fill.pixel()), comp.pixel(id, @trunc(b.rect.x + 6), @trunc(b.rect.y + b.rect.h / 2)));
        try testing.expectEqual(@as(u64, 1), r.presents);
    }
    display.deinit();
    try comp.join();
    try testing.expectEqual(@as(usize, 0), comp.problem_count);
}

/// A page with something on it that isn't saved.
const Unsaved = struct { saved: bool = false, asked: u32 = 0, asking: bool = false, told: u32 = 0 };

fn mayClose(s: *Unsaved) bool {
    s.asked += 1;
    s.asking = !s.saved;
    return s.saved;
}

fn unsavedView(u: *ui.Ui, s: *Unsaved) void {
    u.label("{s}", .{if (s.asking) "Not saved" else "Words"});
    if (!s.asking) return;
    // As a person would, after reading it.
    s.told += 1;
    s.saved = true;
    u.askWindow(.close);
}

test "a window with something unsaved stays open when it is to close, says so, and closes when the view asks again" {
    const gpa = testing.allocator;
    var comp: Compositor = .{ .close_after_frames = 1, .watchdog_ns = 10 * std.time.ns_per_s };
    var display: surface.Display = undefined;
    const conn = try comp.start();
    display.initConn(conn) catch |err| {
        comp.join() catch {};
        return err;
    };
    var state: Unsaved = .{};
    {
        errdefer {
            display.deinit();
            comp.join() catch {};
        }
        try run.runOn(gpa, &display, Unsaved, &state, .{ .size = .{ 240, 140 }, .view = unsavedView, .may_close = mayClose }, &ui.Theme.dark);
    }
    display.deinit();
    try comp.join();
    try testing.expectEqual(Unsaved{ .saved = true, .asked = 2, .asking = false, .told = 1 }, state);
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
        for (0..ui.types.max_pending) |_| {
            _ = r.ui.input(.{ .pointer_press = .{ .x = b.x + 4, .y = b.y + 4 } });
            _ = r.ui.input(.{ .pointer_release = .{ .x = b.x + 4, .y = b.y + 4 } });
        }
        try r.update(&loop);
        try testing.expectEqual(@as(u32, ui.types.max_pending), state.count);
        try testing.expectEqual(@as(u64, 3), r.presents);
        try testing.expect(!r.ui.needsFrame() and r.ui.deadline() == null);
    }
    display.deinit();
    try comp.join();
    try testing.expectEqual(@as(usize, 0), comp.problem_count);
    _ = wl;
}

/// A flexible region beside what is placed at once: a fixed button and a paragraph that wraps.
const Applied = struct { count: u32 = 0 };

fn appliedView(u: *ui.Ui, s: *Applied) void {
    u.column(.{ .pad = 12, .gap = 8 });
    defer u.end();
    u.heading("Display");
    {
        u.flex(.{ .dir = .row, .w = .grow, .gap = 8 });
        defer u.end();
        if (u.button("Apply", .{ .kind = .primary })) s.count += 1;
        u.paragraph("Applies the new scale to every window, and keeps it after a restart.", .{});
    }
    u.label("Applied {d} times", .{s.count});
}

fn appliedLabelY(u: *const ui.Ui) !f32 {
    for (u.list.commands.items) |*cmd| switch (cmd.*) {
        .text => |*line| if (std.mem.startsWith(u8, u.list.textOf(line), "Applied ")) return line.bounds.y,
        else => {},
    };
    return error.NoLabel;
}

test "a flexible region runs on the scripted compositor: drawn, reflowed by a resize, clicked, then idle" {
    const gpa = testing.allocator;
    var comp: Compositor = .{ .watchdog_ns = 10 * std.time.ns_per_s };
    var display: surface.Display = undefined;
    const conn = try comp.start();
    display.initConn(conn) catch |err| {
        comp.join() catch {};
        return err;
    };
    var state: Applied = .{};
    var r: run.Runner(Applied) = undefined;
    {
        errdefer {
            display.deinit();
            comp.join() catch {};
        }
        try r.init(gpa, &display, &state, .{ .size = .{ 480, 200 }, .view = appliedView }, &ui.Theme.dark);
        defer r.deinit();
        var loop = surface.Loop.init(&display.conn);
        const t = ui.Theme.dark;
        const id = r.window.surface.id;
        var pass: usize = 0;
        while (pass < 6) : (pass += 1) {
            try comp.sync(&display.conn);
            try loop.dispatch(&r);
            try r.update(&loop);
        }
        try testing.expectEqual(@as(u64, 1), r.presents);
        try comp.sync(&display.conn);
        const wide = (r.ui.find(.button, "Apply") orelse return error.NoButton).rect;
        const wide_label_y = try appliedLabelY(&r.ui);
        try testing.expectEqual(@as(?u32, t.primary.fill.pixel()), comp.pixel(id, @trunc(wide.x + 6), @trunc(wide.y + wide.h / 2)));

        // Narrower: the paragraph wraps onto more lines; the button keeps its place and width.
        try comp.send(&display.conn, Compositor.configureToplevel, .{ id, 220, 200 });
        pass = 0;
        while (pass < 6) : (pass += 1) {
            try comp.sync(&display.conn);
            try loop.dispatch(&r);
            try r.update(&loop);
        }
        try testing.expectEqual(@as(u64, 2), r.presents);
        try testing.expectEqual(@as(?[2]i32, .{ 220, 200 }), comp.bufferSize(id));
        const narrow = (r.ui.find(.button, "Apply") orelse return error.NoButton).rect;
        try testing.expectEqual(wide, narrow);
        try testing.expect(try appliedLabelY(&r.ui) > wide_label_y);
        try testing.expectEqual(@as(?u32, t.primary.fill.pixel()), comp.pixel(id, @trunc(narrow.x + 6), @trunc(narrow.y + narrow.h / 2)));

        // Three clicks before one presentation: each its own build, all shown in that one frame.
        r.ui.setMotion(false);
        for (0..3) |_| {
            _ = r.ui.input(.{ .pointer_press = .{ .x = narrow.x + 4, .y = narrow.y + 4 } });
            _ = r.ui.input(.{ .pointer_release = .{ .x = narrow.x + 4, .y = narrow.y + 4 } });
        }
        try r.update(&loop);
        try testing.expectEqual(@as(u32, 3), state.count);
        try testing.expectEqual(@as(u64, 3), r.presents);
        loop.deadline = null;
        try r.update(&loop);
        try testing.expect(!r.ui.needsFrame() and r.ui.deadline() == null);
    }
    display.deinit();
    try comp.join();
    try testing.expectEqual(@as(usize, 0), comp.problem_count);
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

test "a theme the view changes is the one the window is cleared to, and then nothing is drawn" {
    const Themed = struct {
        theme: ui.Theme = .dark,
        fn view(u: *ui.Ui, s: *@This()) void {
            u.setTheme(&s.theme);
            u.column(.{ .pad = 8 });
            u.end();
        }
    };
    var comp: Compositor = .{ .watchdog_ns = 10 * std.time.ns_per_s };
    var display: surface.Display = undefined;
    display.initConn(try comp.start()) catch |err| {
        comp.join() catch {};
        return err;
    };
    var state: Themed = .{};
    {
        errdefer {
            display.deinit();
            comp.join() catch {};
        }
        var r: run.Runner(Themed) = undefined;
        try r.init(testing.allocator, &display, &state, .{ .size = .{ 40, 30 }, .view = Themed.view }, .of(.{ .light = true }));
        defer r.deinit();
        var loop = surface.Loop.init(&display.conn);
        try runTurns(&r, &comp, &loop, 8);
        const id = r.window.surface.id;
        for ([_]u24{ 0x1b1e24, 0x402010, 0x104020 }) |rgb| {
            state.theme.background = .hex(rgb);
            r.ui.invalidate();
            try runTurns(&r, &comp, &loop, 6);
            for ([_]usize{ 0, 39 }) |x| try testing.expectEqual(@as(?u32, state.theme.background.pixel()), comp.pixel(id, x, 29));
            const presents = r.presents;
            try runTurns(&r, &comp, &loop, 4);
            try testing.expectEqual(presents, r.presents);
        }
        // `run`'s window is opaque: a theme for glass is the plain one there, not a darker one.
        for ([_]bool{ true, false }) |bright| {
            state.theme = ui.Theme.of(.{ .light = bright, .glass = true }).*;
            r.ui.invalidate();
            try runTurns(&r, &comp, &loop, 6);
            try testing.expectEqual(@as(?u32, ui.Theme.of(.{ .light = bright }).background.pixel()), comp.pixel(id, 0, 29));
        }
    }
    display.deinit();
    try comp.join();
}

test "a window whose last large picture took too long is painted with a helper, and small changes never are" {
    const Wide = struct {
        fn view(u: *ui.Ui, _: *@This()) void {
            u.column(.{ .pad = 8 });
            defer u.end();
            u.label("Hafen, Möwe", .{});
            _ = u.button("A button", .{});
        }
    };
    var comp: Compositor = .{ .watchdog_ns = 20 * std.time.ns_per_s };
    var display: surface.Display = undefined;
    display.initConn(try comp.start()) catch |err| {
        comp.join() catch {};
        return err;
    };
    var state: Wide = .{};
    {
        errdefer {
            display.deinit();
            comp.join() catch {};
        }
        var r: run.Runner(Wide) = undefined;
        try r.init(testing.allocator, &display, &state, .{ .size = .{ 1000, 700 }, .view = Wide.view }, &ui.Theme.dark);
        defer r.deinit();
        var loop = surface.Loop.init(&display.conn);
        try runTurns(&r, &comp, &loop, 8);
        try testing.expect(r.sharing.last > 0);
        const id = r.window.surface.id;
        // As if one had been late, or none: a debug build on a busy computer may have been.
        for ([_]u8{ 1, 2 }) |n| {
            r.crew.deinit();
            r.crew.cores = 4;
            r.sharing = .{ .count = n, .last = os.sys.monoNs() };
            const presents = r.presents;
            r.window.surface.damageAll();
            while (r.presents == presents) try runTurns(&r, &comp, &loop, 1);
            try testing.expectEqual(n > 1, r.crew.hands[0].thread != null);
            try comp.sync(&display.conn);
            try testing.expectEqual(@as(?u32, ui.Theme.dark.background.pixel()), comp.pixel(id, 990, 690));
        }
        // The button lights up and goes out again. The first time the other buffer still catches up on the whole window.
        for ([_]f32{ 45, 400 }) |y| {
            r.crew.deinit();
            _ = r.ui.input(.{ .pointer_move = .{ .x = 30, .y = y } });
            const presents = r.presents;
            while (r.presents == presents) try runTurns(&r, &comp, &loop, 1);
            try testing.expectEqual(y == 45, r.crew.hands[0].thread != null);
        }
    }
    display.deinit();
    try comp.join();
}

test "the window looks as the desktop does while it is open, but for what is settled" {
    const Follow = @import("dbus").look.Follow;
    const dir = try os.private_file.testing_dir.make("zui-run-look");
    defer os.private_file.testing_dir.removeTree(dir.slice()) catch {};
    const path = try os.sys.Path.join(&.{ dir.slice(), "kdeglobals" });
    const light_still = "[Colors:Window]\nBackgroundNormal=239,240,241\n[KDE]\nAnimationDurationFactor=0\n";
    for ([_]run.Wish{ .{}, .{ .light = false, .strong = true }, .{ .motion = true }, .{ .own = true } }) |wish| {
        try os.private_file.replace(path.slice(), "");
        var desk: Follow = .in(dir, false);
        defer desk.deinit();
        var l: Live = undefined;
        try l.start(.{ .watchdog_ns = 10 * std.time.ns_per_s });
        defer l.stop();
        l.r.follow(&desk, wish);
        try testing.expect(l.r.ui.motion);
        try testing.expectEqual(ui.Theme.of(.{ .strong = wish.strong orelse false }), l.r.ui.theme);
        try l.turn(3);
        const builds = l.r.builds;
        try os.private_file.replace(path.slice(), light_still);
        l.loop.wakeAt(0);
        try l.loop.wait();
        try l.turn(1);
        const light = !wish.own and wish.light == null;
        try testing.expectEqual(ui.Theme.of(.{ .light = light, .strong = wish.strong orelse false }), l.r.ui.theme);
        try testing.expectEqual(wish.motion orelse false, l.r.ui.motion);
        try testing.expectEqual(light or wish.motion == null, l.r.builds > builds);
    }
}

test "what the environment settles, and when the desktop isn't asked at all" {
    const block = [_:null]?[*:0]const u8{ "ZUI_THEME=dark", "ZUI_CONTRAST=more" };
    try testing.expectEqual(run.Wish{ .light = false, .strong = true }, run.Wish.of(.{ .block = &block }, false, null));
    var all: run.Wish = .of(.{ .block = &block }, false, true);
    // The middle button is left to ask for, unless the app says or has no text fields.
    try testing.expect(!all.whole());
    all.middle_paste = false;
    try testing.expect(all.whole());
    const none = [_:null]?[*:0]const u8{"ZUI_THEME=blue"};
    const wish: run.Wish = .of(.{ .block = &none }, false, null);
    try testing.expectEqual(run.Wish{}, wish);
    try testing.expect(!wish.whole());
    for ([_]?bool{ null, false }) |moves| {
        var own: run.Wish = .of(.{ .block = &none }, true, moves);
        own.middle_paste = true;
        try testing.expectEqual(moves != null, own.whole());
    }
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

test "a suspended window answers a new size with the view at that size" {
    const suspended = wl.protocol.xdg_toplevel.State.suspended;
    var l: Live = undefined;
    try l.startWith(.{ .watchdog_ns = 10 * std.time.ns_per_s }, .{ .size = .{ 201, 61 }, .view = Slide.view });
    defer l.stop();
    try l.turn(6);
    const s = &l.r.window.surface;
    try l.comp.send(&l.display.conn, setState, .{suspended});
    try l.comp.send(&l.display.conn, Compositor.configureToplevel, .{ s.id, 301, 91 });
    try l.turn(2);
    // zui review 2026-12-24, IS-2: the frame it answers with was the old size's.
    try testing.expectEqual([3]u32{ 301, 91, 120 }, l.r.built);
    try testing.expect(!s.must_commit);
    // The answer given, it builds no more.
    const builds = l.r.builds;
    l.r.ui.needs = true;
    try l.turn(3);
    try testing.expectEqual(builds, l.r.builds);
}

test "a resize builds once per frame callback, at the last size" {
    var l: Live = undefined;
    try l.startWith(.{ .frames = .held, .watchdog_ns = 10 * std.time.ns_per_s }, .{ .size = .{ 200, 60 }, .view = Slide.view });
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

test "Tab, Enter, Space and Escape go by what the key types, so a swapped Caps Lock works" {
    const k = struct {
        fn of(key: input.Key, sym: input.keys.Keysym) []const ui.Event {
            return translated(.{ .key = .{ .key = key, .sym = sym, .state = .pressed, .surface = window } });
        }
    };
    const sym = input.keys.keysym;
    // xkb's caps:swapescape: Escape is where Caps Lock was, and Caps Lock where Escape was.
    try testing.expectEqual(ui.event.Key.escape, k.of(.caps_lock, sym.escape)[0].key.key);
    try testing.expectEqual(@as(usize, 0), k.of(.escape, 0xffe5).len);
    // Shift+Tab types a keysym of its own.
    try testing.expectEqual(ui.event.Key.tab, k.of(.tab, sym.left_tab)[0].key.key);
    try testing.expectEqual(ui.event.Key.tab, k.of(.tab, sym.tab)[0].key.key);
    try testing.expectEqual(ui.event.Key.enter, k.of(.enter, sym.enter)[0].key.key);
    try testing.expectEqual(ui.event.Key.enter, k.of(.kp_enter, sym.kp_enter)[0].key.key);
    try testing.expectEqual(ui.event.Key.space, k.of(.space, sym.space)[0].key.key);
    // By position without a keymap.
    try testing.expectEqual(ui.event.Key.escape, k.of(.escape, sym.none)[0].key.key);
    try testing.expectEqual(ui.event.Key.space, k.of(.space, sym.none)[0].key.key);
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
        try runTurns(&r, &comp, &loop, 6);
        const field = (r.ui.find(.text, "note") orelse return error.NoField).center();
        // Not focused yet: text is refused.
        const typing = &r.seat.keyboard.typing.?;
        typing.waiting = commit(r.window.surface.id, "lost");
        try runTurns(&r, &comp, &loop, 2);
        try testing.expect(typing.waiting == null);
        try testing.expectEqual(@as(usize, 0), state.len);
        _ = r.ui.input(.{ .pointer_press = .{ .x = field[0], .y = field[1] } });
        _ = r.ui.input(.{ .pointer_release = .{ .x = field[0], .y = field[1] } });
        try runTurns(&r, &comp, &loop, 2);
        // The longest commit, owned, for this window; then one for another surface.
        var long: [input.Commit.max]u8 = @splat('z');
        long[0] = 'h';
        typing.waiting = commit(r.window.surface.id, &long);
        try runTurns(&r, &comp, &loop, 4);
        try testing.expectEqual(@as(usize, input.Commit.max), state.len);
        try testing.expectEqual(@as(u8, 'h'), state.buf[0]);
        typing.waiting = commit(r.window.surface.id + 100, "elsewhere");
        try runTurns(&r, &comp, &loop, 4);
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

/// A toggle and the panel position, for keys that come from the seat.
const Panel = struct { blur: bool = false, panel: usize = 1, changes: u32 = 0, flips: u32 = 0 };

const panel_sides = [_]ui.Choice{ .{ .label = "Left" }, .{ .label = "Bottom" }, .{ .label = "Right" }, .{ .label = "Top", .enabled = false } };

fn panelView(u: *ui.Ui, s: *Panel) void {
    u.column(.{ .pad = 12, .gap = 8 });
    defer u.end();
    if (u.toggle("Blur behind", &s.blur)) s.flips += 1;
    if (u.segmented("Panel position", &s.panel, &panel_sides, .{})) s.changes += 1;
}

/// The seat of `zui.run` without `.text` (keys by position, no libxkbcommon), its events turned
/// into UI events by `run.translate` and given to a headless UI, as `Runner.feed` does.
const SeatKeys = struct {
    seat: input.testing.Harness = .{},
    h: ui.testing.Harness = undefined,
    surface: u32 = 0,
    serial: u32 = 10,
    /// The seat's clock, ms.
    ms: u32 = 1000,

    fn start(k: *SeatKeys) !void {
        try k.seat.start(.{ .xkb = false, .compose = null });
        errdefer k.seat.finish() catch {};
        try testing.expect(k.seat.seat.keyboard.xkb == null);
        k.surface = try k.seat.surface();
        try k.h.init(testing.allocator, .{ .size = .{ 420, 140 }, .motion = false });
    }

    fn finish(k: *SeatKeys) void {
        k.h.deinit();
        k.seat.finish() catch {};
    }

    /// Hands what the seat said to the UI, through `translate`; returns how many UI events.
    fn pump(k: *SeatKeys) !usize {
        var n: usize = 0;
        for (try k.seat.pump(@as(u64, k.ms) * std.time.ns_per_ms)) |ev| n += k.feed(ev);
        return n;
    }

    fn feed(k: *SeatKeys, ev: input.Event) usize {
        var buf: [run.max_events]ui.Event = undefined;
        const events = run.translate(ev, k.surface, &buf);
        for (events) |e| _ = k.h.ui.inputAt(e, k.h.now);
        return events.len;
    }

    fn post(k: *SeatKeys, events: []const wl.protocol.wl_keyboard.Event) !void {
        try k.seat.send(input.testing.Compositor.keyboardEvents, .{events});
    }

    /// A key pressed (`down`) or released, by position.
    fn key(k: *SeatKeys, which: input.Key, down: bool) !usize {
        k.serial += 1;
        k.ms += 5;
        try k.post(&.{.{ .key = .{ .serial = k.serial, .time = k.ms, .key = which.code(), .state = @intFromBool(down) } }});
        return k.pump();
    }

    fn tap(k: *SeatKeys, which: input.Key) !void {
        try testing.expectEqual(@as(usize, 1), try k.key(which, true));
        try testing.expectEqual(@as(usize, 1), try k.key(which, false));
    }

    fn mods(k: *SeatKeys, depressed: u32) !void {
        k.serial += 1;
        try k.post(&.{.{ .modifiers = .{ .serial = k.serial, .mods_depressed = depressed, .mods_latched = 0, .mods_locked = 0, .group = 0 } }});
        _ = try k.pump();
    }

    fn settle(k: *SeatKeys, s: *Panel) !void {
        _ = try k.h.settle(panelView, s);
    }

    fn focused(k: *SeatKeys) ?ui.Id {
        return if (k.h.ui.focused()) |f| f.id else null;
    }
};

test "seat keys with typing off pick and flip through translate: Tab, Space, arrows with repeats, Home, End, Escape, focus loss" {
    var k: SeatKeys = .{};
    try k.start();
    defer k.finish();
    var s: Panel = .{};
    try k.settle(&s);
    // Keyboard focus comes to the window.
    try k.post(&.{.{ .enter = .{ .serial = 1, .surface = k.surface, .keys = .{ .bytes = &.{} } } }});
    _ = try k.pump();
    // A letter is no key for widgets: nothing reaches the UI.
    try testing.expectEqual(@as(usize, 0), try k.key(.a, true));
    try testing.expectEqual(@as(usize, 0), try k.key(.a, false));

    // Tab to the toggle; Space flips it on release.
    try k.tap(.tab);
    try k.settle(&s);
    try testing.expectEqual(k.h.ui.find(.toggle, "Blur behind").?.id, k.focused().?);
    _ = try k.key(.space, true);
    try k.settle(&s);
    try testing.expect(!s.blur and k.h.ui.find(.toggle, "Blur behind").?.pressed);
    _ = try k.key(.space, false);
    try k.settle(&s);
    try testing.expect(s.blur);
    // Space then Escape: let go, no flip.
    _ = try k.key(.space, true);
    try k.tap(.escape);
    _ = try k.key(.space, false);
    try k.settle(&s);
    try testing.expectEqual(@as(u32, 1), s.flips);

    // Tab into the segmented control at its stop; Right picks "Right" and moves focus with it.
    try k.tap(.tab);
    try k.settle(&s);
    try testing.expectEqual(k.h.ui.findChoice("Panel position", "Bottom").?.id, k.focused().?);
    try k.tap(.right);
    try k.settle(&s);
    try testing.expectEqual(@as(usize, 2), s.panel);
    // Left held: the seat repeats it (after 600 ms, then every 40 ms) down to "Left", and stops.
    _ = try k.key(.left, true);
    const pressed_at = @as(u64, k.ms) * std.time.ns_per_ms;
    var repeats: usize = 0;
    var now = pressed_at;
    while (repeats < 4) {
        now += std.time.ns_per_ms;
        if (now > pressed_at + 2 * std.time.ns_per_s) return error.NoRepeat;
        if (k.seat.seat.repeat(now)) |ev| {
            try testing.expect(ev.key.state == .repeated);
            try testing.expectEqual(@as(usize, 1), k.feed(ev));
            repeats += 1;
        }
    }
    try testing.expect(now - pressed_at >= 600 * std.time.ns_per_ms);
    _ = try k.key(.left, false);
    try k.settle(&s);
    try testing.expectEqual(@as(usize, 0), s.panel);
    try testing.expectEqual(@as(u32, 3), s.changes);
    try testing.expectEqual(k.h.ui.findChoice("Panel position", "Left").?.id, k.focused().?);
    // End skips the disabled "Top"; Home goes back.
    try k.tap(.end);
    try k.settle(&s);
    try testing.expectEqual(@as(usize, 2), s.panel);
    try k.tap(.home);
    try k.settle(&s);
    try testing.expectEqual(@as(usize, 0), s.panel);
    // Shift+Tab leaves the group for the toggle.
    try k.mods(input.keys.mask.shift);
    try k.tap(.tab);
    try k.mods(0);
    try testing.expectEqual(k.h.ui.find(.toggle, "Blur behind").?.id, k.focused().?);
    // Space held when the window loses keyboard focus: nothing flips, and no release is needed.
    _ = try k.key(.space, true);
    k.serial += 1;
    try k.post(&.{.{ .leave = .{ .serial = k.serial, .surface = k.surface } }});
    _ = try k.pump();
    try k.settle(&s);
    try testing.expect(!k.h.ui.window_focused);
    k.serial += 1;
    try k.post(&.{.{ .enter = .{ .serial = k.serial, .surface = k.surface, .keys = .{ .bytes = &.{} } } }});
    _ = try k.pump();
    try k.settle(&s);
    try testing.expectEqual(@as(u32, 1), s.flips);
    try testing.expectEqual(@as(u32, 5), s.changes);
    try testing.expect(!k.h.ui.needsFrame() and k.h.ui.deadline() == null);
}

test "a toggle and a segmented control run on the scripted compositor: drawn, picked and flipped, then idle" {
    const gpa = testing.allocator;
    var comp: Compositor = .{ .watchdog_ns = 10 * std.time.ns_per_s };
    var display: surface.Display = undefined;
    const conn = try comp.start();
    display.initConn(conn) catch |err| {
        comp.join() catch {};
        return err;
    };
    var state: Panel = .{};
    var r: run.Runner(Panel) = undefined;
    {
        errdefer {
            display.deinit();
            comp.join() catch {};
        }
        try r.init(gpa, &display, &state, .{ .size = .{ 420, 140 }, .view = panelView, .motion = false }, &ui.Theme.dark);
        defer r.deinit();
        var loop = surface.Loop.init(&display.conn);
        const t = ui.Theme.dark;
        const id = r.window.surface.id;
        try runTurns(&r, &comp, &loop, 6);
        try comp.sync(&display.conn);
        const bottom = r.ui.findChoice("Panel position", "Bottom") orelse return error.NoChoice;
        // The picked choice is the accent, beside its label; the off switch is the track.
        try testing.expectEqual(@as(?u32, t.primary.fill.pixel()), comp.pixel(id, @trunc(bottom.rect.x + 6), @trunc(bottom.rect.y + bottom.rect.h / 2)));
        const blur = r.ui.find(.toggle, "Blur behind") orelse return error.NoToggle;
        const sw = ui.toggle.switchRect(&t, blur.rect);
        try testing.expectEqual(@as(?u32, t.track.fill.pixel()), comp.pixel(id, @trunc(sw.right() - 6), @trunc(sw.y + sw.h / 2)));
        // A click on "Right" and one on the switch before one presentation.
        const right = (r.ui.findChoice("Panel position", "Right") orelse return error.NoChoice).center();
        for ([_][2]f32{ right, blur.center() }) |p| {
            _ = r.ui.input(.{ .pointer_press = .{ .x = p[0], .y = p[1] } });
            _ = r.ui.input(.{ .pointer_release = .{ .x = p[0], .y = p[1] } });
        }
        const presents = r.presents;
        try runTurns(&r, &comp, &loop, 4);
        try testing.expectEqual(@as(usize, 2), state.panel);
        try testing.expect(state.blur);
        try testing.expectEqual(presents + 1, r.presents);
        try comp.sync(&display.conn);
        const now_right = r.ui.findChoice("Panel position", "Right") orelse return error.NoChoice;
        try testing.expectEqual(@as(?u32, t.primary.fill.pixel()), comp.pixel(id, @trunc(now_right.rect.x + 6), @trunc(now_right.rect.y + now_right.rect.h / 2)));
        // On, with the pointer still over it: the accent's hover colour.
        try testing.expectEqual(@as(?u32, t.primary.hover.pixel()), comp.pixel(id, @trunc(sw.x + 6), @trunc(sw.y + sw.h / 2)));
        // Idle: nothing to build, no frame, no deadline.
        try r.update(&loop);
        try testing.expect(!r.ui.needsFrame() and loop.deadline == null and !r.window.wantsFrame());
    }
    display.deinit();
    try comp.join();
    try testing.expectEqual(@as(usize, 0), comp.problem_count);
}

/// One field, for what `zui.run` does for it.
const Line = struct {
    name: ui.TextField = .{},
    fn view(u: *ui.Ui, s: *@This()) void {
        _ = u.textField("Name", &s.name, .{ .autofocus = true });
    }
};

test "the shortcuts of a text field go by the letters of the person's layout, and the older keys work too" {
    const says = struct {
        fn it(key: input.Key, label: u8, mods: input.Mods) ?ui.event.Key {
            const got = translated(.{ .key = .{ .key = key, .label = label, .sym = label, .state = .pressed, .surface = window, .mods = mods } });
            return if (got.len == 0) null else got[0].key.key;
        }
    }.it;
    const ctrl: input.Mods = .{ .ctrl = true };
    const shift: input.Mods = .{ .shift = true };
    const both: input.Mods = .{ .ctrl = true, .shift = true };
    const K = ui.event.Key;
    for ([_]input.Key{ .a, .c, .x, .v, .z, .y }, "acxvzy", [_]K{ .select_all, .copy, .cut, .paste, .undo, .redo }) |key, label, want| {
        try testing.expectEqual(want, says(key, label, ctrl).?);
        // Without a letter by position, and nothing else than Ctrl.
        try testing.expectEqual(want, says(key, 0, ctrl).?);
        for ([_]input.Mods{ .{}, shift, .{ .ctrl = true, .alt = true }, .{ .super = true } }) |mods| try testing.expectEqual(null, says(key, label, mods));
    }
    // A German keyboard has Z where the US one has Y.
    try testing.expectEqual(K.undo, says(.y, 'z', ctrl).?);
    try testing.expectEqual(K.redo, says(.y, 'z', both).?);
    try testing.expectEqual(K.redo, says(.z, 'y', ctrl).?);
    try testing.expectEqual(null, says(.c, 'c', both));
    try testing.expectEqual(K.copy, says(.insert, 0, ctrl).?);
    try testing.expectEqual(K.paste, says(.insert, 0, shift).?);
    try testing.expectEqual(K.cut, says(.delete, 0, shift).?);
    try testing.expectEqual(K.delete, says(.delete, 0, ctrl).?);
    try testing.expectEqual(null, says(.insert, 0, .{}));
    try testing.expectEqual(ui.Event{ .modifiers = .{ .shift = true } }, translated(.{ .modifiers = shift })[0]);
    try testing.expectEqual(ui.Event{ .modifiers = .{ .caps = true } }, translated(.{ .modifiers = .{ .caps_lock = true } })[0]);
    // An app that takes the keys itself still has Delete with Shift, and the clipboard is its own.
    var f: text.Field = .{};
    defer f.deinit(testing.allocator);
    f.put(testing.allocator, "ab");
    f.move(.back, .all, false);
    try testing.expect(run.fieldKey(&f, testing.allocator, &.{ .key = .delete, .state = .pressed, .mods = shift }));
    try testing.expectEqualStrings("b", f.text());
    for ([_]input.Mods{ ctrl, shift }) |mods| try testing.expect(!run.fieldKey(&f, testing.allocator, &.{ .key = .insert, .state = .pressed, .mods = mods }));
}

test "a text field's clipboard: another app's text comes when it is ready, and ours goes out" {
    const gpa = testing.allocator;
    const sys = os.sys;
    var k: input.testing.Harness = .{};
    try k.start(.{ .xkb = false });
    var done = false;
    errdefer if (!done) k.finish() catch {};
    var h: ui.testing.Harness = undefined;
    try h.init(gpa, .{ .size = .{ 240, 60 } });
    defer h.deinit();
    var s: Line = .{};
    defer s.name.deinit(gpa);
    {
        var c: run.FieldClipboard = .{ .it = try .init(gpa, &k.conn, &k.globals, k.seat.id) };
        defer c.deinit();
        var loop = surface.Loop.init(&k.conn);
        const pump = struct {
            fn all(b: *input.testing.Harness, clip: *run.FieldClipboard) !void {
                for (0..2) |_| {
                    try b.comp.sync(&b.conn);
                    while (try b.conn.next()) |m| try clip.handle(m);
                }
            }
            /// A build as `zui.run` makes one: the harness's own clipboard stays out of it.
            fn build(t: *ui.testing.Harness, line: *Line, clip: *run.FieldClipboard) !void {
                for (0..4) |_| {
                    t.ui.beginFrame(.{ .size = t.size, .now = t.now });
                    Line.view(&t.ui, line);
                    _ = try t.ui.endFrame();
                    clip.serve(&t.ui, 5);
                }
            }
        };
        try pump.build(&h, &s, &c);
        try c.update(&h.ui, &loop, 1);
        try testing.expect(c.slot != null);

        // Nothing there: nothing happens, and nothing is waited for.
        h.tap(.paste, .{ .ctrl = true });
        try pump.build(&h, &s, &c);
        try c.wait(&loop);
        try testing.expect(c.reading == null and loop.deadline == null);

        try k.send(input.testing.Compositor.offerSelection, .{@as([]const []const u8, &.{"text/plain;charset=utf-8"})});
        try pump.all(&k, &c);
        h.tap(.paste, .{ .ctrl = true });
        try pump.build(&h, &s, &c);
        try c.wait(&loop);
        // The loop waits for the other app, and typing goes on meanwhile.
        try testing.expect(c.reading_slot != null and loop.deadline != null);
        try pump.all(&k, &c);
        const other = k.comp.takeAsked() orelse return error.NothingAsked;
        _ = h.typeText("a");
        try c.update(&h.ui, &loop, os.sys.monoNs());
        try pump.build(&h, &s, &c);
        try testing.expectEqualStrings("a", s.name.text());
        _ = try sys.write(other, "bc\nd");
        try c.update(&h.ui, &loop, os.sys.monoNs());
        try testing.expect(c.reading != null);
        sys.close(other);
        try c.update(&h.ui, &loop, os.sys.monoNs());
        try pump.build(&h, &s, &c);
        try testing.expectEqualStrings("abc d", s.name.text());
        try testing.expect(c.reading == null and c.reading_slot == null);

        // What it copies is its own at once, without a pipe.
        h.tap(.select_all, .{ .ctrl = true });
        h.tap(.copy, .{ .ctrl = true });
        try pump.build(&h, &s, &c);
        try pump.all(&k, &c);
        h.tap(.end, .{});
        h.tap(.paste, .{ .ctrl = true });
        try pump.build(&h, &s, &c);
        try pump.build(&h, &s, &c);
        try testing.expectEqualStrings("abc dabc d", s.name.text());

        // What is picked goes out when it is over, and the middle button brings it, over the desktop like another app's.
        try h.setPicked("not this one");
        const handed = k.comp.picked_count;
        h.tap(.select_all, .{ .ctrl = true });
        try pump.build(&h, &s, &c);
        try pump.all(&k, &c);
        try testing.expectEqual(handed + 1, k.comp.picked_count);
        const field = (try h.textTarget("Name")).rect;
        h.middleClick(field.right() - 12, field.y + 10);
        try pump.build(&h, &s, &c);
        try testing.expect(c.reading != null);
        try pump.all(&k, &c);
        try c.update(&h.ui, &loop, os.sys.monoNs());
        try pump.build(&h, &s, &c);
        try testing.expectEqualStrings("abc dabc dabc dabc d", s.name.text());
        h.tap(.undo, .{ .ctrl = true });
        try pump.build(&h, &s, &c);

        // An app that never answers is given up.
        try k.send(input.testing.Compositor.offerSelection, .{@as([]const []const u8, &.{"text/plain"})});
        try pump.all(&k, &c);
        h.tap(.paste, .{ .ctrl = true });
        try pump.build(&h, &s, &c);
        try pump.all(&k, &c);
        const silent = k.comp.takeAsked() orelse return error.NothingAsked;
        defer sys.close(silent);
        try c.update(&h.ui, &loop, os.sys.monoNs() + input.clipboard.patience_ns);
        try testing.expect(c.reading == null);
        try testing.expectEqualStrings("abc dabc d", s.name.text());
    }
    done = true;
    try k.finish();
}

const Listed = struct {
    got: u32 = 0,
    count: u32 = 0,

    const more = [_]ui.MenuItem{ .{ .words = "Name", .id = 11 }, .{ .words = "Size", .id = 12 } };
    const items = [_]ui.MenuItem{ .{ .words = "Open", .id = 1 }, .line, .{ .words = "Sort by", .items = &more }, .{ .words = "Delete", .id = 2 } };

    fn view(u: *ui.Ui, s: *Listed) void {
        u.row(.{ .pad = 16, .gap = 10 });
        defer u.end();
        if (u.menuButton("File", &items, .{})) |id| s.got = id;
        if (u.button("Count", .{})) s.count += 1;
        u.tip("Adds one");
        if (u.contextMenu("page", .{ .x = 0, .y = 100, .w = 240, .h = 60 }, &items)) |id| s.got = 100 + id;
    }
};

fn pointed(surface_id: u32, p: [2]f32, press: ?bool, code: u32) input.Event {
    var f: input.Frame = .{ .surface = surface_id, .x = p[0], .y = p[1], .moved = true };
    if (press) |down| {
        f.buttons_buf[0] = .{ .code = code, .pressed = down, .serial = 1, .x = p[0], .y = p[1] };
        f.button_count = 1;
        f.capture = surface_id;
    }
    return .{ .pointer = f };
}

test "a menu has windows of its own: opened, picked from, closed by a press outside, and nothing stays" {
    for ([_]ui.theme.Menu.Join{ .joined, .apart }) |join| try menuWindows(join);
}

fn menuWindows(join: ui.theme.Menu.Join) !void {
    const gpa = testing.allocator;
    const left = input.pointer.button.left;
    const right = input.pointer.button.right;
    var comp: Compositor = .{ .watchdog_ns = 20 * std.time.ns_per_s };
    var display: surface.Display = undefined;
    const conn = try comp.start();
    display.initConn(conn) catch |err| {
        comp.join() catch {};
        return err;
    };
    var state: Listed = .{};
    var r: run.Runner(Listed) = undefined;
    {
        errdefer {
            display.deinit();
            comp.join() catch {};
        }
        var theme: ui.Theme = .dark;
        theme.menu.join = join;
        try r.init(gpa, &display, &state, .{ .size = .{ 240, 160 }, .view = Listed.view, .motion = false }, &theme);
        defer r.deinit();
        var loop = surface.Loop.init(&display.conn);
        const win = r.window.surface.id;
        try runTurns(&r, &comp, &loop, 6);
        const b = r.ui.find(.button, "File").?;
        r.feed(pointed(win, b.center(), true, left));
        try runTurns(&r, &comp, &loop, 6);
        const first = r.popups.sheets[0].?;
        const id = first.popup.surface.id;
        try testing.expectEqual([2]i32{ @trunc(b.rect.x), @trunc(b.rect.bottom() + 4) }, first.popup.at);
        try testing.expect(first.drawn);
        try testing.expectEqual(@as(?u32, ui.Theme.dark.menu.colors.fill.pixel()), comp.pixel(id, @intCast(first.popup.margin.left + 60), @intCast(first.popup.margin.top + 3)));
        // Open and still, it asks for nothing.
        loop.deadline = null;
        try r.update(&loop);
        try testing.expect(loop.deadline == null and !first.popup.wantsFrame() and !r.ui.needsFrame());

        // Its own menu, by the pointer: after a moment, and beside it.
        r.feed(pointed(win, b.center(), false, left));
        const corner: [2]f32 = .{ @floatFromInt(first.popup.margin.left), @floatFromInt(first.popup.margin.top) };
        r.feed(pointed(id, .{ corner[0] + 30, corner[1] + 15 }, null, 0));
        r.feed(pointed(id, .{ corner[0] + 30, corner[1] + 50 }, null, 0));
        try testing.expectEqual(@as(?usize, 2), r.popups.menu.?.levels[0].lit);
        r.popups.menu.?.update(os.sys.monoNs() + std.time.ns_per_s);
        try runTurns(&r, &comp, &loop, 6);
        const second = r.popups.sheets[1].?;
        try testing.expect(second.drawn);
        // Over the first one's edge, where the lit row ends.
        const pad: u32 = @trunc(r.ui.theme.menu.pad);
        try testing.expectEqual(@as(i32, @intCast(first.popup.window[0] - pad)), second.popup.at[0]);
        const y: usize = @intCast(first.popup.margin.top + 5 + 26 + 5 + 2 + 12);
        const edge: usize = @intCast(first.popup.margin.left + first.popup.window[0] - pad);
        const on_row = comp.pixel(id, first.popup.margin.left + pad + 5, y);
        const over_edge = comp.pixel(id, edge + 1, y);
        const fill = @as(?u32, ui.Theme.dark.menu.colors.fill.pixel());
        const border = @as(?u32, ui.Theme.dark.menu.colors.border.pixel());
        // Where the first one's edge is, in the second's window, level with the row.
        const meets = comp.pixel(second.popup.surface.id, second.popup.margin.left + pad - 1, second.popup.margin.top + 20);
        switch (join) {
            // One shape: no line between them.
            .joined => try testing.expect(over_edge == fill and meets == fill),
            // The row reaches over to the other's own edge.
            .apart => {
                try testing.expect(on_row == over_edge and over_edge != fill);
                try testing.expectEqual(border, comp.pixel(second.popup.surface.id, second.popup.margin.left, second.popup.margin.top + 20));
            },
        }
        const l = r.popups.menu.?.levels[1].box.?;
        try testing.expectEqual(r.popups.menu.?.levels[0].box.?.y + @as(f32, @floatFromInt(second.popup.at[1])), l.y);
        // Nothing of it reaches the window, not the keyboard's leave either.
        r.feed(.{ .focus = .{ .surface = win, .in = false, .serial = 1 } });
        try testing.expect(r.ui.window_focused and r.ui.pointer == null);
        const inside: [2]f32 = .{ corner[0] + 20, corner[1] + 15 + 26 };
        r.feed(pointed(second.popup.surface.id, inside, true, left));
        r.feed(pointed(second.popup.surface.id, inside, false, left));
        try runTurns(&r, &comp, &loop, 6);
        try testing.expectEqual(12, state.got);
        try testing.expect(!r.popups.isOpen() and r.popups.sheets[0] == null and r.popups.sheets[1] == null);
        try testing.expect(r.ui.window_focused);

        // A press outside closes it and does nothing else; the right button opens another where it is.
        state.got = 0;
        const c = r.ui.find(.button, "Count").?.center();
        r.feed(pointed(win, b.center(), true, left));
        try runTurns(&r, &comp, &loop, 6);
        try testing.expect(r.popups.sheets[0].?.drawn);
        for ([_]bool{ true, false }) |down| r.feed(pointed(win, c, down, left));
        try runTurns(&r, &comp, &loop, 4);
        try testing.expect(!r.popups.isOpen() and state.count == 0 and state.got == 0);
        for ([_][2]f32{ .{ 50, 120 }, .{ 40, 110 } }) |p| {
            for ([_]bool{ true, false }) |down| r.feed(pointed(win, p, down, right));
            try runTurns(&r, &comp, &loop, 6);
            try testing.expectEqual([2]i32{ @trunc(p[0]), @trunc(p[1]) }, r.popups.sheets[0].?.popup.at);
        }
        // Keys go to it, whichever window has them.
        for ([_]input.Key{ .end, .enter }) |k| r.feed(.{ .key = .{ .key = k, .state = .pressed, .surface = win } });
        try runTurns(&r, &comp, &loop, 4);
        try testing.expectEqual(102, state.got);

        // The compositor closes one: the click was in another app, and the keyboard is there now.
        r.feed(pointed(win, b.center(), true, left));
        try runTurns(&r, &comp, &loop, 6);
        r.feed(.{ .focus = .{ .surface = win, .in = false, .serial = 1 } });
        try comp.send(&display.conn, Compositor.closePopup, .{r.popups.sheets[0].?.popup.surface.id});
        try runTurns(&r, &comp, &loop, 4);
        try testing.expect(!r.popups.isOpen() and !r.ui.window_focused);
    }
    display.deinit();
    try comp.join();
    for (0..comp.problem_count) |i| std.debug.print("compositor: {s}\n", .{comp.problem(i)});
    try testing.expectEqual(@as(usize, 0), comp.problem_count);
}

test "a row's menu stays while it goes back into the row, and then its window is gone" {
    const gpa = testing.allocator;
    var comp: Compositor = .{ .watchdog_ns = 20 * std.time.ns_per_s };
    var display: surface.Display = undefined;
    const conn = try comp.start();
    display.initConn(conn) catch |err| {
        comp.join() catch {};
        return err;
    };
    var state: Listed = .{};
    var r: run.Runner(Listed) = undefined;
    {
        errdefer {
            display.deinit();
            comp.join() catch {};
        }
        var theme: ui.Theme = .dark;
        theme.menu.open_ns = std.time.ns_per_ms;
        try r.init(gpa, &display, &state, .{ .size = .{ 240, 160 }, .view = Listed.view }, &theme);
        defer r.deinit();
        var loop = surface.Loop.init(&display.conn);
        const win = r.window.surface.id;
        try runTurns(&r, &comp, &loop, 6);
        r.feed(pointed(win, r.ui.find(.button, "File").?.center(), true, input.pointer.button.left));
        try runTurns(&r, &comp, &loop, 10);
        const press = struct {
            fn key(q: *run.Runner(Listed), k: input.Key, on: u32) void {
                q.feed(.{ .key = .{ .key = k, .state = .pressed, .surface = on } });
            }
        }.key;
        for ([_]input.Key{ .down, .down, .right }) |k| press(&r, k, win);
        try runTurns(&r, &comp, &loop, 10);
        try testing.expect(r.popups.sheets[1].?.drawn and r.popups.menu.?.levels[1].grown == 1);

        theme.menu.close_ns = 60 * std.time.ns_per_s;
        press(&r, .left, win);
        try runTurns(&r, &comp, &loop, 6);
        const going = r.popups.menu.?.leaving.?.grown;
        try testing.expect(r.popups.menu.?.len == 1 and r.popups.sheets[1] != null and going < 1 and going > 0.9);
        theme.menu.close_ns = 1;
        try runTurns(&r, &comp, &loop, 6);
        try testing.expect(r.popups.menu.?.leaving == null and r.popups.sheets[1] == null and r.popups.sheets[0] != null);
        // And the menu asks for nothing more.
        const one = r.popups.sheets[0].?;
        try testing.expect(!one.ui.needsFrame() and one.ui.deadline() == null and r.popups.menu.?.deadline() == null);
    }
    display.deinit();
    try comp.join();
    for (0..comp.problem_count) |i| std.debug.print("compositor: {s}\n", .{comp.problem(i)});
    try testing.expectEqual(@as(usize, 0), comp.problem_count);
}

test "a tip comes in a window of its own below its button, and goes when the pointer does" {
    var comp: Compositor = .{ .watchdog_ns = 20 * std.time.ns_per_s };
    var display: surface.Display = undefined;
    const conn = try comp.start();
    display.initConn(conn) catch |err| {
        comp.join() catch {};
        return err;
    };
    var state: Listed = .{};
    var r: run.Runner(Listed) = undefined;
    {
        errdefer {
            display.deinit();
            comp.join() catch {};
        }
        try r.init(testing.allocator, &display, &state, .{ .size = .{ 240, 160 }, .view = Listed.view, .motion = false }, &ui.Theme.dark);
        defer r.deinit();
        var loop = surface.Loop.init(&display.conn);
        const win = r.window.surface.id;
        try runTurns(&r, &comp, &loop, 6);
        const b = r.ui.find(.button, "Count").?;
        r.feed(pointed(win, b.center(), null, 0));
        try runTurns(&r, &comp, &loop, 3);
        try testing.expect(r.popups.tip == null);
        r.ui.menus.tip.due = 1; // half a second later
        r.ui.refresh();
        try runTurns(&r, &comp, &loop, 6);
        const t = r.popups.tip.?;
        try testing.expect(t.drawn);
        try testing.expectEqual(@as(i32, @trunc(b.rect.bottom())) + 6, t.popup.at[1]);
        r.feed(pointed(win, .{ 230, 5 }, null, 0));
        try runTurns(&r, &comp, &loop, 3);
        try testing.expect(r.popups.tip == null);
    }
    display.deinit();
    try comp.join();
    for (0..comp.problem_count) |i| std.debug.print("compositor: {s}\n", .{comp.problem(i)});
    try testing.expectEqual(@as(usize, 0), comp.problem_count);
}

const Saver = struct {
    got: u32 = 0,
    closed: u32 = 0,
    failed: u32 = 0,
    path: [32]u8 = @splat(0),

    fn view(u: *ui.Ui, s: *Saver) void {
        u.column(.{ .pad = 16 });
        defer u.end();
        if (u.button("Save", .{})) u.chooseFiles("save", .{ .what = .save, .name = "a.png", .types = &.{.{ .name = "Pictures", .endings = &.{"png"} }} });
        if (u.chosenIn("save")) |c| switch (c) {
            .files => |files| {
                s.got += 1;
                @memcpy(s.path[0..files[0].len], files[0]);
            },
            .none => s.closed += 1,
            .failed => s.failed += 1,
        };
    }
};

test "the desktop's file window: asked for in front of this one, answered while the app goes on, and nothing stays open" {
    const gpa = testing.allocator;
    const linux = std.os.linux;
    const sys = os.sys;
    const dbus = @import("dbus");
    const State = struct {
        var fake: dbus.testing.FakeBus = .{};
    };
    const fake = &State.fake;
    fake.* = .{};

    // A session bus to connect to.
    const testing_dir = os.private_file.testing_dir;
    const dir = try testing_dir.make("zui-files");
    defer testing_dir.removeTree(dir.slice()) catch {};
    const socket_path = try sys.Path.join(&.{ dir.slice(), "bus" });
    const ear: sys.fd_t = @intCast(try sys.check(linux.socket(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.CLOEXEC, 0)));
    defer sys.close(ear);
    const address = try dbus.conn.Address.path(socket_path.slice());
    _ = try sys.check(linux.bind(ear, @ptrCast(&address.sockaddr), address.len));
    _ = try sys.check(linux.listen(ear, 4));
    var value: [512]u8 = undefined;
    const entry = try std.mem.printSentinel(&value, "DBUS_SESSION_BUS_ADDRESS=unix:path={s}", .{socket_path.slice()}, 0);
    const block = [_:null]?[*:0]const u8{entry.ptr};

    var comp: Compositor = .{ .watchdog_ns = 10 * std.time.ns_per_s };
    var display: surface.Display = undefined;
    const conn = try comp.start();
    display.initConn(conn) catch |err| {
        comp.join() catch {};
        return err;
    };
    var state: Saver = .{};
    var r: run.Runner(Saver) = undefined;
    {
        errdefer {
            display.deinit();
            comp.join() catch {};
        }
        try r.init(gpa, &display, &state, .{ .size = .{ 240, 140 }, .view = Saver.view }, &ui.Theme.dark);
        defer r.deinit();
        r.ui.setMotion(false);
        var loop = surface.Loop.init(&display.conn);
        const click = struct {
            fn on(q: *run.Runner(Saver), c: *Compositor, l: *surface.Loop) !void {
                const b = (q.ui.find(.button, "Save") orelse return error.NoButton).rect;
                _ = q.ui.input(.{ .pointer_press = .{ .x = b.x + 4, .y = b.y + 4 } });
                _ = q.ui.input(.{ .pointer_release = .{ .x = b.x + 4, .y = b.y + 4 } });
                try runTurns(q, c, l, 4);
            }
        }.on;
        try runTurns(&r, &comp, &loop, 4);
        try testing.expectEqual(0, comp.exports);

        // Without an environment there is no desktop to ask.
        try click(&r, &comp, &loop);
        try testing.expectEqual(1, state.failed);
        r.files.env = .{ .block = &block };

        for (0..2) |round| {
            try click(&r, &comp, &loop);
            const c = r.files.open orelse return error.NotOpen;
            try testing.expect(r.files.slot != null and r.ui.choosing());
            fake.* = .{};
            fake.fd = @intCast(try sys.check(linux.accept4(ear, null, null, linux.SOCK.CLOEXEC)));
            defer sys.close(fake.fd);
            try fake.handshake(&c.conn);
            const turn = struct {
                fn turn(q: *run.Runner(Saver), cp: *Compositor, l: *surface.Loop) !void {
                    l.wakeAt(sys.monoNs() + 20 * std.time.ns_per_ms);
                    try l.wait();
                    try runTurns(q, cp, l, 1);
                }
            }.turn;
            // The fake's own handshake has read what the loop would have woken for.
            try testing.expectEqual(null, c.step());
            const call = try fake.receiveOther();
            try testing.expect(call.is(dbus.choose.interface, "SaveFile"));
            var body = call.body();
            var name: [48]u8 = undefined;
            try testing.expectEqualStrings(try std.mem.print(&name, "wayland:window-{d}", .{r.window.surface.id}), try body.string());

            var path: [256]u8 = undefined;
            const at = path[0..c.path_len];
            @memcpy(at, c.path_buf[0..c.path_len]);
            var w = fake.signal(dbus.bus.bus_name, dbus.bus.bus_path, dbus.bus.bus_name, "NameOwnerChanged", "sss");
            w.string(dbus.portal.portal_name);
            w.string("");
            w.string(":1.20");
            fake.send(&w);
            w = fake.replyFrom(":1.20", &call, "o");
            w.path(at);
            fake.send(&w);
            w = fake.signal(":1.20", at, dbus.choose.request_interface, "Response", "ua{sv}");
            w.uint32(@intCast(round));
            const all = w.beginArray(8);
            w.entry("uris", "as", @as([]const []const u8, &.{"file:///tmp/a%20b.png"}));
            w.endArray(all);
            fake.send(&w);
            try turn(&r, &comp, &loop);
            try testing.expect(r.files.open == null and r.files.slot == null and !r.ui.choosing());
            for (loop.sources) |s| try testing.expect(s.fd < 0);
        }
        try testing.expect(state.got == 1 and state.closed == 1 and state.failed == 1);
        try testing.expectEqualStrings("/tmp/a b.png", std.mem.sliceTo(&state.path, 0));
        // The window was named once, and the loop sleeps again.
        try testing.expectEqual(1, comp.exports);
        loop.deadline = null;
        try r.update(&loop);
        try testing.expect(loop.deadline == null and !r.ui.needsFrame());

        // Closed with the file window open: everything goes.
        try click(&r, &comp, &loop);
        try testing.expect(r.files.open != null);
    }
    display.deinit();
    try comp.join();
    try testing.expectEqual(@as(usize, 0), comp.problem_count);
}

const Barred = struct {
    text: text.Field = .{},
    fn bar(u: *ui.Ui) void {
        const w = u.window();
        if (w.framed or w.fullscreen) return;
        const r = u.place(u.available(), ui.WindowButtons.bar);
        u.windowGrip("grip", r);
        if (u.windowButtons(.{ .width = r.w, .can_hide = w.can_minimize, .layout = w.buttons }, .{ .ink = .white, .lit = .white, .plate = .white, .maximized = w.maximized })) |which| u.askWindow(switch (which) {
            .minimize => .minimize,
            .maximize => .maximize,
            .close => .close,
        });
    }
    fn view(u: *ui.Ui, s: *@This()) void {
        _ = s;
        _ = u.place(20, 20);
    }
};

test "a window with a bar of its own: round, moved, resized at its edges, maximized, and closed" {
    const gpa = testing.allocator;
    const left = input.pointer.button.left;
    const right = input.pointer.button.right;
    const Edge = wl.protocol.xdg_toplevel.ResizeEdge;
    var comp: Compositor = .{ .watchdog_ns = 20 * std.time.ns_per_s, .decoration_mode = wl.protocol.zxdg_toplevel_decoration_v1.Mode.client_side };
    var display: surface.Display = undefined;
    const conn = try comp.start();
    display.initConn(conn) catch |err| {
        comp.join() catch {};
        return err;
    };
    var state: Barred = .{};
    {
        errdefer {
            display.deinit();
            comp.join() catch {};
        }
        var r: run.Runner(Barred) = undefined;
        try r.init(gpa, &display, &state, .{ .size = .{ 300, 120 }, .min_size = .{ 200, 80 }, .bar = Barred.bar, .view = Barred.view, .motion = false }, .of(.{ .glass = true }));
        defer r.deinit();
        var loop = surface.Loop.init(&display.conn);
        const win = r.window.surface.id;
        try runTurns(&r, &comp, &loop, 6);
        // The bar comes on top of what the view wanted.
        try testing.expectEqual([2]i32{ 300, 156 }, comp.bufferSize(win).?);
        try testing.expectEqual([2]i32{ 200, 116 }, comp.surface(win).?.min_size);
        // Its corners are cut, the rest is opaque, and the compositor knows.
        try testing.expectEqual(@as(?u32, 0), comp.pixel(win, 0, 0));
        try testing.expectEqual(@as(?u32, 0), comp.pixel(win, 299, 155));
        try testing.expectEqual(@as(?u32, 0xff), comp.pixel(win, 150, 100).? >> 24);
        const solid = comp.surface(win).?.opaque_area;
        try testing.expect(solid < 300 * 156 and solid > 300 * 156 - 300);

        // An edge: the window is resized, and nothing in it hears of the press.
        r.feed(pointed(win, .{ 298, 80 }, null, 0));
        try testing.expectEqual(Edge.right, r.edge);
        r.feed(pointed(win, .{ 298, 80 }, true, left));
        r.feed(pointed(win, .{ 1, 1 }, true, left));
        try testing.expect(r.ui.active == null);
        try runTurns(&r, &comp, &loop, 1);
        try testing.expectEqual(input.Shape.forEdge(Edge.right).?, r.pointer);
        r.feed(pointed(win, .{ 150, 80 }, null, 0));
        try runTurns(&r, &comp, &loop, 1);
        try testing.expectEqual(.default, r.pointer);
        // The bar.
        r.seat.pointer.press_serial = 77;
        r.feed(pointed(win, .{ 100, 18 }, true, left));
        r.feed(pointed(win, .{ 120, 18 }, null, 0));
        try runTurns(&r, &comp, &loop, 2);
        r.feed(pointed(win, .{ 120, 18 }, false, left));
        r.feed(pointed(win, .{ 60, 20 }, true, right));
        try runTurns(&r, &comp, &loop, 2);
        for ([_]f32{ 260, 220 }) |x| {
            r.feed(pointed(win, .{ x, 18 }, true, left));
            r.feed(pointed(win, .{ x, 18 }, false, left));
            try runTurns(&r, &comp, &loop, 2);
        }
        // As large as the screen: no corners, no edges, and its button goes back.
        comp.states[0] = wl.protocol.xdg_toplevel.State.maximized;
        comp.state_count = 1;
        try comp.send(&display.conn, Compositor.configureToplevel, .{ win, 400, 300 });
        try runTurns(&r, &comp, &loop, 4);
        try testing.expect(r.ui.window().maximized and comp.pixel(win, 0, 0).? >> 24 == 0xff);
        try testing.expectEqual(@as(i64, 400 * 300), comp.surface(win).?.opaque_area);
        r.feed(pointed(win, .{ 350, 1 }, true, left));
        r.feed(pointed(win, .{ 350, 1 }, false, left));
        try runTurns(&r, &comp, &loop, 2);
        const want = [_]surface.testing.ToplevelAsk{ .{ .resize = .{ 1, Edge.right } }, .{ .resize = .{ 1, Edge.top_left } }, .{ .move = 77 }, .{ .menu = .{ 60, 20 } }, .maximize, .minimize, .restore };
        try testing.expectEqualSlices(surface.testing.ToplevelAsk, &want, comp.asks[0..comp.ask_count]);

        // At rest it costs nothing.
        const builds = r.builds;
        const presents = r.presents;
        try runTurns(&r, &comp, &loop, 5);
        try testing.expect(builds == r.builds and presents == r.presents and !r.ui.needsFrame());
        // The corner of the screen closes it, in that very turn.
        r.feed(pointed(win, .{ 399, 0 }, true, left));
        r.feed(pointed(win, .{ 399, 0 }, false, left));
        loop.stopped = false;
        try r.update(&loop);
        try testing.expect(r.closing and loop.stopped);
    }
    display.deinit();
    try comp.join();
}

test "a desktop that draws the frame whatever is asked gets no second bar, and .desktop asks it to" {
    for ([_]?run.Frame{ null, .desktop }, [_][2]i32{ .{ 300, 156 }, .{ 300, 120 } }) |frame, size| for ([_]bool{ true, false }) |draws| {
        const Mode = wl.protocol.zxdg_toplevel_decoration_v1.Mode;
        var comp: Compositor = .{ .watchdog_ns = 20 * std.time.ns_per_s, .decoration_mode = if (draws) Mode.server_side else Mode.client_side };
        var display: surface.Display = undefined;
        const conn = try comp.start();
        display.initConn(conn) catch |err| {
            comp.join() catch {};
            return err;
        };
        var state: Barred = .{};
        {
            errdefer {
                display.deinit();
                comp.join() catch {};
            }
            var r: run.Runner(Barred) = undefined;
            try r.init(testing.allocator, &display, &state, .{ .size = .{ 300, 120 }, .bar = Barred.bar, .frame = frame, .view = Barred.view }, &ui.Theme.dark);
            defer r.deinit();
            var loop = surface.Loop.init(&display.conn);
            try runTurns(&r, &comp, &loop, 6);
            const win = r.window.surface.id;
            try testing.expectEqual(size, comp.bufferSize(win).?);
            try testing.expectEqual(draws, r.ui.window().framed);
            try testing.expectEqual(!draws, r.ui.find(.handle, "grip") != null);
            try testing.expectEqual(draws, comp.pixel(win, 0, 0).? >> 24 == 0xff);
        }
        display.deinit();
        try comp.join();
    };
}

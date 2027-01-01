//! A window the card paints, with everything but the card itself: the real painter with paper in the card's place, the real line to
//! it, and the scripted compositor, which takes the painter's files as pictures.

const std = @import("std");
const os = @import("os");
const wl = @import("wl");
const draw = @import("draw");
const surface = @import("surface");
const ui = @import("ui");
const gpu = @import("gpu");
const run = @import("root.zig");
const testing = std.testing;
const gpa = testing.allocator;
const sys = os.sys;

const Compositor = surface.testing.Compositor;
const Painter = gpu.Painter(gpu.testing.Paper);

/// A page of one box, with a picture under it if that is wanted.
const Look = struct {
    color: draw.Color = .hex(0x3060c0),
    at: [2]f32 = .{ 20, 10 },
    photo: ?draw.Image = null,

    fn view(u: *ui.Ui, s: *Look) void {
        const r = u.place(10, 10);
        u.list.element(1) catch |e| return u.fail(e);
        if (s.photo) |p| u.list.image(.{ .rect = .{ .x = r.x, .y = r.y, .w = @floatFromInt(p.width), .h = @floatFromInt(p.height) }, .image = p }) catch |e| return u.fail(e);
        u.list.element(2) catch |e| return u.fail(e);
        u.list.box(.{ .x = s.at[0], .y = s.at[1], .w = 10, .h = 10 }, .{ .fill = s.color }, null) catch |e| u.fail(e);
    }
};

const ground = ui.Theme.dark.background.pixel();

const Stage = struct {
    comp: Compositor,
    display: surface.Display = undefined,
    state: Look = .{},
    r: run.Runner(Look) = undefined,
    loop: surface.Loop = undefined,
    paper: gpu.testing.Paper = .{},
    /// Null: nobody is there.
    painter: ?Painter = null,
    folder: testing.TmpDir,
    path: sys.Path,

    fn open(comp: Compositor, options: run.Options(Look), painter: bool) !*Stage {
        const s = try gpa.create(Stage);
        errdefer gpa.destroy(s);
        s.* = .{ .comp = comp, .folder = testing.tmpDir(.{}), .path = undefined };
        errdefer s.folder.cleanup();
        s.comp.watchdog_ns = 20 * std.time.ns_per_s;
        var buf: [4096]u8 = undefined;
        s.path = try .join(&.{ try sys.pathOf(s.folder.dir.handle, &buf), "/door" });
        if (painter) try s.hire();
        errdefer if (painter) s.fire();
        const conn = try s.comp.start();
        errdefer s.comp.join() catch {};
        try s.display.initConn(conn);
        errdefer s.display.deinit();
        try s.r.init(gpa, &s.display, &s.state, options, &ui.Theme.dark);
        errdefer s.r.deinit();
        try s.r.paintWith(&run.card.way, s.path.slice());
        s.loop = .init(&s.display.conn);
        return s;
    }

    /// `open`, the processor's first pictures are up, and the card's are ready for the next one.
    fn start(comp: Compositor, options: run.Options(Look)) !*Stage {
        const s = try open(comp, options, true);
        try s.settle();
        try s.change(0x3060c1);
        try testing.expect(!s.byCard());
        return s;
    }

    fn close(s: *Stage) !void {
        s.r.deinit();
        try s.comp.sync(&s.display.conn);
        s.display.deinit();
        try s.comp.join();
        for (0..@min(s.comp.problem_count, 8)) |i| std.debug.print("{s}\n", .{s.comp.problem(i)});
        try testing.expectEqual(0, s.comp.problem_count);
        if (s.painter != null) s.fire();
        try testing.expectEqual(0, s.paper.sheets);
        try testing.expectEqual(0, s.paper.guests);
        s.folder.cleanup();
        gpa.destroy(s);
    }

    /// A painter takes its place at the door.
    fn hire(s: *Stage) !void {
        s.painter = try .init(gpa, &s.paper, try gpu.testing.listen(s.path.slice()));
        s.painter.?.rest_window_ns = 0;
        s.painter.?.rest_refused_ns = 0;
    }

    /// It ends, and everything on the card with it.
    fn fire(s: *Stage) void {
        const door = s.painter.?.door;
        s.painter.?.deinit();
        sys.close(door);
        s.painter = null;
        var buf: [4096]u8 = undefined;
        const z = std.fmt.bufPrintSentinel(&buf, "{s}", .{s.path.slice()}, 0) catch unreachable;
        sys.unlink(z) catch {};
    }

    /// The compositor, the app and the painter, each once.
    fn turn(s: *Stage) !void {
        try s.appTurn();
        if (s.painter) |*p| try p.turn(0);
    }

    fn appTurn(s: *Stage) !void {
        s.comp.sync(&s.display.conn) catch |err| {
            std.debug.print("the compositor stopped: {any}\n", .{s.comp.fake.failure});
            return err;
        };
        try s.loop.dispatch(&s.r);
        s.loop.deadline = null;
        try s.r.update(&s.loop);
    }

    /// Until the painter has a picture to paint, which nobody does here.
    fn untilLent(s: *Stage) !void {
        for (0..3000) |_| {
            if (s.r.window.surface.lent) return;
            try s.appTurn();
            sys.sleepNs(100 * std.time.ns_per_us);
        }
        return error.NeverLent;
    }

    /// Until nothing is left to do.
    fn settle(s: *Stage) !void {
        var still: usize = 0;
        for (0..3000) |_| {
            try s.turn();
            const busy = s.r.ui.needsFrame() or s.r.window.wantsFrame() or s.r.window.surface.lent or s.r.window.surface.frame_callback != 0 or s.loop.deadline != null;
            still = if (busy) 0 else still + 1;
            if (still == 4) return s.comp.sync(&s.display.conn);
            if (busy) sys.sleepNs(100 * std.time.ns_per_us);
        }
        const w = &s.r.window;
        std.debug.print("size {any}, wants {}, lent {}, callback {}, deadline {?d}, now {d}, needs {}, own buffers {d}, presents {d}, frames {d}\n", .{ w.size(), w.wantsFrame(), w.surface.lent, w.surface.frame_callback, s.loop.deadline, sys.monoNs(), s.r.ui.needsFrame(), w.surface.pool.count, s.r.presents, s.paper.frames });
        return error.NeverStill;
    }

    fn change(s: *Stage, color: u24) !void {
        s.state.color = .hex(color);
        s.r.ui.refresh();
        try s.settle();
    }

    fn id(s: *const Stage) u32 {
        return s.r.window.surface.id;
    }

    /// What is on the screen is what the page says.
    fn check(s: *Stage) !void {
        const size = s.r.window.size();
        const x: usize = @intFromFloat(s.state.at[0]);
        const y: usize = @intFromFloat(s.state.at[1]);
        try testing.expectEqual(@as(?u32, s.state.color.pixel()), s.comp.pixel(s.id(), x + 4, y + 4));
        for ([_][2]usize{ .{ x + 11, y + 4 }, .{ x + 4, y + 11 }, .{ 0, 0 }, .{ size[0] - 1, size[1] - 1 } }) |at| {
            try testing.expectEqual(@as(?u32, ground), s.comp.pixel(s.id(), at[0], at[1]));
        }
        const on = s.comp.surface(s.id()).?;
        try testing.expectEqual([2]i32{ @intCast(size[0]), @intCast(size[1]) }, on.destination);
        // All of the buffer, or the corner of it that is the window.
        const shown: [2]i32 = if (on.source[2] > 0) .{ @divExact(on.source[2], 256), @divExact(on.source[3], 256) } else s.comp.bufferSize(s.id()).?;
        try testing.expectEqual([2]i32{ @intCast(size[0]), @intCast(size[1]) }, shown);
    }

    /// The window's own memory is gone: what it shows is the card's.
    fn byCard(s: *const Stage) bool {
        return s.r.window.surface.pool.count == 0;
    }

    fn resize(s: *Stage, width: i32, height: i32) !void {
        try s.comp.send(&s.display.conn, Compositor.configureToplevel, .{ s.id(), width, height });
    }
};

const plain: run.Options(Look) = .{ .size = .{ 200, 60 }, .view = Look.view };

test "the processor paints until the card is ready, the card all that follow, and then everything sleeps" {
    const s = try Stage.open(.{ .card = .{} }, plain, true);
    try s.settle();
    // The card has done nothing for a window in which nothing changes.
    try testing.expectEqual(1, s.r.presents);
    try testing.expectEqual(0, s.paper.sheets);
    try s.check();
    // Nobody waits for the card's pictures: the one that asks for them is painted by the processor too.
    for ([_]u24{ 0xff0000, 0x00ff00, 0x0000ff, 0xffffff }, 1..) |color, n| {
        try s.change(color);
        try s.check();
        try testing.expectEqual(n > 1, s.byCard());
        try testing.expectEqual(n - 1, s.paper.frames);
        try testing.expectEqual(n + 1, s.r.presents);
    }
    try testing.expectEqual(2, s.comp.card.?.taken);
    // Only what changed is painted and told: the box.
    const on = s.comp.surface(s.id()).?;
    try testing.expectEqual([4]i32{ 20, 10, 30, 20 }, on.damage_bounds);
    try s.close();
}

test "an opaque window's pictures say that they are, and one with its own frame has its corners cut" {
    {
        const s = try Stage.start(.{ .card = .{} }, plain);
        try s.change(0xff0000);
        try testing.expectEqual(0x34325258, formatOf(s));
        try s.close();
    }
    var own = plain;
    own.frame = .own;
    const s = try Stage.start(.{ .card = .{}, .decoration_mode = wl.protocol.zxdg_toplevel_decoration_v1.Mode.client_side }, own);
    try s.change(0xff0000);
    try testing.expect(s.byCard());
    try testing.expectEqual(0x34325241, formatOf(s));
    // The outline is the last thing on it, after the corners.
    try testing.expectEqual(0, s.paper.last.?.fill[3]);
    try testing.expect(s.paper.last.?.edge[3] > 0);
    try s.close();
}

fn formatOf(s: *Stage) u32 {
    return s.comp.shows(s.id()).?.format;
}

test "without a painter, without a card in common, or with a compositor that won't, the processor paints everything" {
    for ([_]Compositor{
        .{},
        .{ .card = .{ .version = 3 } },
        .{ .card = .{ .device = 0xe281 } },
        .{ .card = .{ .layouts = .{ 44, 55 } } },
        .{ .card = .{ .refuses = true } },
        .{ .card = .{} },
    }, 0..) |comp, i| {
        const s = try Stage.open(comp, plain, i != 5);
        try s.settle();
        for ([_]u24{ 0xff0000, 0x00ff00, 0x0000ff }) |color| {
            try s.change(color);
            try s.check();
            try testing.expect(!s.byCard());
        }
        try testing.expectEqual(0, s.paper.frames);
        try testing.expectEqual(4, s.r.presents);
        try s.close();
    }
}

test "a painter that dies at any step costs one picture's wait at most, and its successor is found" {
    // After so many turns of the app and the painter: before it let the app in, with its pictures asked for, painting, done.
    for (0..18) |step| {
        const s = try Stage.open(.{ .card = .{} }, plain, true);
        const turns = step % 9;
        if (turns > 2 or step > 9) try s.settle();
        // With the card's pictures there already.
        if (step > 9) try s.change(0x3060c1);
        s.state.color = .hex(0xff0000);
        s.r.ui.refresh();
        for (0..turns) |_| try s.turn();
        s.fire();
        try s.settle();
        try s.check();
        try s.change(0x00ff00);
        try s.check();
        try testing.expect(!s.byCard());
        // There is one again, and after a second it is asked.
        try s.hire();
        try s.change(0x0000ff);
        try testing.expect(!s.byCard());
        sys.sleepNs(1010 * std.time.ns_per_ms);
        for ([_]u24{ 0x111111, 0x222222, 0x333333 }) |color| {
            try s.change(color);
            try s.check();
        }
        try testing.expect(s.byCard());
        try s.close();
    }
}

test "a painter that says nothing any more isn't waited for" {
    const s = try Stage.start(.{ .card = .{} }, plain);
    try s.change(0xff0000);
    try testing.expect(s.byCard());
    s.state.color = .hex(0x00ff00);
    s.r.ui.refresh();
    const from = sys.monoNs();
    try s.untilLent();
    // The loop, as it runs: it wakes by itself when it has been long enough.
    while (s.r.window.surface.lent) {
        try testing.expect(s.loop.deadline != null);
        try s.loop.wait();
        try s.loop.dispatch(&s.r);
        try s.r.update(&s.loop);
    }
    try testing.expect(sys.monoNs() - from < 2 * run.card.patience_ns);
    try s.settle();
    try s.check();
    try testing.expect(!s.byCard());
    try s.close();
}

test "a card that isn't done in time isn't waited for either" {
    const s = try Stage.start(.{ .card = .{} }, plain);
    try s.change(0xff0000);
    s.paper.slow = true;
    try s.change(0x00ff00);
    try s.check();
    try testing.expect(!s.byCard());
    try s.close();
}

test "while the window is dragged larger no wrong size is shown, and new memory is asked for now and then" {
    const s = try Stage.start(.{ .card = .{} }, plain);
    try s.change(0xff0000);
    const before = s.comp.card.?.taken;
    try s.comp.send(&s.display.conn, state, .{ .resizing, true });
    var size: [2]i32 = .{ 200, 60 };
    for (0..100) |n| {
        size = .{ size[0] + 9, size[1] + 5 };
        try s.resize(size[0], size[1]);
        // Sizes come faster than pictures, too.
        if (n % 3 == 0) try s.turn() else {
            s.state.color = .hex(@intCast(0x200000 + n));
            s.r.ui.refresh();
            try s.settle();
            try s.check();
        }
        const on = s.comp.surface(s.id()).?;
        // What is shown is of one size in itself.
        const from = on.source;
        if (from[2] > 0) try testing.expectEqual([2]i32{ on.destination[0] * 256, on.destination[1] * 256 }, [2]i32{ from[2], from[3] });
    }
    try s.settle();
    try s.check();
    try testing.expect(s.byCard());
    try testing.expect(s.comp.card.?.taken - before <= 2 * 12);
    // Small again: the large pictures go.
    try s.resize(200, 60);
    try s.settle();
    try s.check();
    try testing.expectEqual([2]i32{ 256, 128 }, s.comp.bufferSize(s.id()).?);
    // Let go, its next pictures are as large as it is, in steps.
    try s.comp.send(&s.display.conn, state, .{ .resizing, false });
    try s.resize(200, 60);
    try s.change(0x00ff00);
    try s.check();
    try testing.expectEqual([2]i32{ 256, 64 }, s.comp.bufferSize(s.id()).?);
    try s.close();
}

test "without a viewport the pictures are as large as the window" {
    const s = try Stage.start(.{ .card = .{}, .offer_fractional = false }, plain);
    try s.change(0xff0000);
    try testing.expect(s.byCard());
    for ([_]i32{ 210, 205, 300 }) |width| {
        try s.resize(width, 70);
        try s.settle();
        try testing.expectEqual([2]i32{ width, 70 }, s.comp.bufferSize(s.id()).?);
        try testing.expectEqual(@as(?u32, 0xffff0000), s.comp.pixel(s.id(), 24, 14));
    }
    try s.close();
}

test "what changes while the card paints is on the next picture" {
    const s = try Stage.start(.{ .card = .{} }, plain);
    try s.change(0xff0000);
    s.state.color = .hex(0x00ff00);
    s.r.ui.refresh();
    try s.untilLent();
    const builds = s.r.builds;
    s.state.at = .{ 120, 30 };
    s.r.ui.refresh();
    // All of it, too: a new theme, say.
    s.r.window.surface.damageAll();
    for (0..3) |_| try s.appTurn();
    // No picture is built that nobody can show yet.
    try testing.expectEqual(builds, s.r.builds);
    try s.settle();
    try s.check();
    try testing.expectEqual(@as(?u32, ground), s.comp.pixel(s.id(), 24, 14));
    try testing.expect(s.byCard());
    try s.close();
}

test "a large photo is painted by the card, and one that is another at every picture by the processor" {
    const pixels = try gpa.alloc(u32, 1100 * 1000);
    defer gpa.free(pixels);
    @memset(pixels, 0xff808080);
    const s = try Stage.start(.{ .card = .{} }, .{ .size = .{ 1120, 1020 }, .view = Look.view });
    try s.change(0xff0000);
    try testing.expect(s.byCard());
    s.state.photo = .{ .pixels = pixels, .width = 1100, .height = 1000, .id = 1 };
    for ([_]u24{ 0x00ff00, 0x0000ff }) |color| {
        try s.change(color);
        try s.check();
        try testing.expect(s.byCard());
    }
    // Two tiles, and they stay.
    try testing.expectEqual(2, s.paper.marks);
    for (0..6) |_| {
        s.state.photo.?.id += 1;
        try s.change(0x00ff00);
        if (!s.byCard()) break;
    }
    try testing.expect(!s.byCard());
    try testing.expectEqual(0, s.paper.sheets);
    try testing.expectEqual(0, s.paper.pages);
    try testing.expectEqual(@as(?u32, 0xff808080), s.comp.pixel(s.id(), 900, 900));
    try testing.expectEqual(@as(?u32, 0xff00ff00), s.comp.pixel(s.id(), 24, 14));
    // Standing still, the card paints it again, after a while.
    sys.sleepNs(1010 * std.time.ns_per_ms);
    for (0..8) |i| if (!s.byCard()) try s.change(@intCast(0x00ff00 + i));
    try testing.expect(s.byCard());
    try s.close();
}

test "a hidden window gives its pictures back, and comes back whole" {
    var options = plain;
    options.reclaim_hidden_ns = 10 * std.time.ns_per_ms;
    const s = try Stage.start(.{ .card = .{} }, options);
    try s.change(0xff0000);
    try testing.expectEqual(2, s.paper.sheets);
    try s.comp.send(&s.display.conn, state, .{ .suspended, true });
    try s.resize(0, 0);
    for (0..40) |_| {
        try s.turn();
        sys.sleepNs(std.time.ns_per_ms);
    }
    try testing.expectEqual(0, s.paper.sheets);
    // It is still shown where small pictures of windows are.
    try testing.expectEqual(0, s.r.window.surface.pool.count);
    s.state.color = .hex(0x00ff00);
    s.r.ui.refresh();
    try s.comp.send(&s.display.conn, state, .{ .suspended, false });
    try s.resize(0, 0);
    try s.settle();
    try s.check();
    try testing.expect(s.byCard());
    try s.close();
}

fn state(comp: *Compositor, which: enum { suspended, resizing }, on: bool) anyerror!void {
    const S = wl.protocol.xdg_toplevel.State;
    comp.states[0] = if (which == .resizing) S.resizing else S.suspended;
    comp.state_count = @intFromBool(on);
}

test "fuzz: whatever happens in whatever order, the window shows its page in the end" {
    var rng: os.fuzz.Rng = .init(20270101);
    for (0..@max(os.fuzz.rounds / 200, 4)) |_| {
        const s = try Stage.open(.{ .card = .{}, .releases = if (rng.chance(30)) .at_once else .on_replace }, plain, rng.chance(80));
        for (0..120) |_| switch (rng.below(12)) {
            0, 1, 2, 3 => {
                s.state.color = .hex(@intCast(rng.below(0x1000000)));
                s.state.at = .{ @floatFromInt(1 + rng.below(80)), @floatFromInt(1 + rng.below(30)) };
                s.r.ui.refresh();
            },
            4 => try s.resize(@intCast(100 + rng.below(400)), @intCast(50 + rng.below(300))),
            5 => s.r.window.surface.damageAll(),
            6 => if (s.painter != null and rng.chance(20)) s.fire() else if (s.painter == null) try s.hire(),
            7 => try s.appTurn(),
            8 => if (s.painter) |*p| try p.turn(0),
            9 => if (rng.chance(20)) s.r.card.?.way.rest(s.r.card.?.it),
            else => try s.turn(),
        };
        try s.settle();
        try s.check();
        try s.close();
    }
}

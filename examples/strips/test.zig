//! Every picture made of strips must be, pixel for pixel, the one drawn whole.

const std = @import("std");
const zui = @import("zui");
const main = @import("main.zig");
const strips = @import("strips.zig");

const surface = zui.surface;
const Compositor = surface.testing.Compositor;

const Bench = struct {
    comp: Compositor,
    display: surface.Display = undefined,
    fonts: zui.text.Fonts = .{},
    cache: zui.text.GlyphCache = undefined,
    renderer: zui.text.Renderer = undefined,
    list: zui.draw.List = undefined,
    window: surface.Toplevel = undefined,
    seat: zui.input.Seat = undefined,
    app: main.App = undefined,
    whole: []u32 = &.{},

    fn start(b: *Bench, size: [2]u32) !void {
        const gpa = std.testing.allocator;
        const conn = try b.comp.start();
        try b.display.initConn(conn);
        _ = try b.fonts.add(zui.ui.fonts.inter_medium);
        b.cache = try .init(gpa, .{});
        b.renderer = .{ .fonts = &b.fonts, .cache = &b.cache };
        b.list = .init(gpa);
        try b.seat.init(&b.display.conn, &b.display.globals, .{ .xkb = false });
        try b.window.init(&b.display, .{ .size = size });
        b.app = .{ .display = &b.display, .fonts = &b.fonts, .renderer = &b.renderer, .list = &b.list, .window = &b.window, .seat = &b.seat, .strips = .init(&b.window), .scroll = try .init(0, .{}) };
    }

    fn stop(b: *Bench) !void {
        const gpa = std.testing.allocator;
        b.window.deinit();
        b.app.strips.deinit();
        b.seat.deinit();
        b.cache.deinit();
        b.list.deinit();
        gpa.free(b.whole);
        b.display.deinit();
        try b.comp.join();
        for (0..@min(b.comp.problem_count, b.comp.problems.len)) |i| std.debug.print("compositor: {s}\n", .{b.comp.problem(i)});
        try std.testing.expectEqual(@as(usize, 0), b.comp.problem_count);
    }

    /// Runs the app until it has shown everything.
    fn settle(b: *Bench) !void {
        var loop = surface.Loop.init(&b.display.conn);
        for (0..8) |_| {
            try b.comp.sync(&b.display.conn);
            try b.display.conn.roundtrip(&b.app);
            try b.app.update(&loop);
        }
        try b.comp.sync(&b.display.conn);
        try std.testing.expect(!b.app.dirty);
    }

    fn show(b: *Bench, top: f64) !void {
        try b.app.scroll.jump(top);
        try b.settle();
    }

    /// What is on the screen against the same drawn whole.
    fn check(b: *Bench) !void {
        const gpa = std.testing.allocator;
        if (!b.app.strips.on) std.debug.print("no strips at {d}\n", .{b.window.surface.wanted().per120});
        try std.testing.expect(b.app.strips.on);
        const app = &b.app;
        const scale = b.window.surface.wanted();
        const size = try b.window.surface.bufferSize();
        gpa.free(b.whole);
        b.whole = &.{};
        b.whole = try gpa.alloc(u32, @as(usize, size[0]) * size[1]);
        var canvas: zui.draw.Canvas = .init(b.whole, size[0], size[1], .xrgb8888, scale);
        try app.paintWhole(&canvas, &.{.whole(size[0], size[1])});
        const got = b.comp.screen;
        try std.testing.expectEqual(@as(usize, size[0]), got.width);
        try std.testing.expectEqual(b.whole.len, got.pixels.len);
        for (b.whole, got.pixels, 0..) |want, is, i| if ((want ^ is) & 0xffffff != 0) {
            std.debug.print("at {d}%, row {d} on top: pixel {d},{d} is {x}, not {x}\n", .{ scale.per120 * 100 / 120, app.top, i % got.width, i / got.width, is, want });
            return error.TestUnexpectedResult;
        };
    }
};

fn scrolling(scale: u32, releases: surface.testing.Releases, size: [2]u32, kwin: bool) !void {
    var b: Bench = .{ .comp = .{ .kwin = kwin, .card = true, .offer_subsurfaces = true, .screens = std.testing.allocator, .fractional_scale = scale, .releases = releases, .watchdog_ns = null } };
    try b.start(size);
    // Small steps, back and forth over where strips meet, far jumps, and both ends.
    for ([_]f64{ 0, 1, 3, 102, 103, 128, 257, 256, 119, 5000, 5150, 5090, 12_345_678, 1e9, 1e9 - 1, 7 }, 0..) |top, i| {
        try b.show(top);
        try b.check();
        if (i % 3 == 0) {
            // The pointer over the list and a row picked. Then memory goes back, and a row far down is picked.
            b.app.pointer = .{ 50, @floatFromInt(90 + i * 5) };
            b.app.pick(b.app.rowAt(.{ 50, 100 }).?);
            try b.settle();
            try b.check();
            b.app.strips.check(std.math.maxInt(u64));
            b.app.pick(b.app.rowAt(.{ 50, 400 }).?);
            try b.settle();
            try b.check();
        }
    }
    try b.stop();
}

test "strips look like one picture, at every scale" {
    for ([_]u32{ 120, 126, 150, 180, 204, 240 }) |scale| try scrolling(scale, .on_replace, .{ 300, 420 }, false);
}

test "strips look like one picture over the window's own surface, as on KWin" {
    for ([_]u32{ 120, 150 }) |scale| try scrolling(scale, .on_replace, .{ 300, 420 }, true);
}

test "strips look like one picture when their memory comes back at once" {
    for ([_]u32{ 120, 150, 180 }) |scale| try scrolling(scale, .at_once, .{ 300, 420 }, false);
}

test "strips look like one picture in windows of odd sizes" {
    for ([_]u32{ 126, 150, 180 }) |scale| for ([_][2]u32{ .{ 301, 421 }, .{ 303, 555 } }) |size| try scrolling(scale, .on_replace, size, false);
}

test "another size, one picture of the whole window, and back" {
    var b: Bench = .{ .comp = .{ .card = true, .offer_subsurfaces = true, .screens = std.testing.allocator, .fractional_scale = 150, .watchdog_ns = null } };
    try b.start(.{ 300, 420 });
    try b.show(500);
    try b.check();
    const id = b.window.surface.id;
    for ([_][2]i32{ .{ 340, 700 }, .{ 260, 440 }, .{ 260, 441 } }) |size| {
        try b.comp.send(&b.display.conn, Compositor.configureToplevel, .{ id, size[0], size[1] });
        try b.settle();
        try b.check();
    }
    for (0..3) |_| {
        b.app.flat = true;
        try b.show(b.app.scroll.target + 33);
        try std.testing.expect(!b.app.strips.on);
        try b.show(b.app.scroll.target + 33);
        b.app.flat = false;
        try b.show(b.app.scroll.target + 33);
        try b.check();
    }
    // Too low for strips to be worth it: as always.
    try b.comp.send(&b.display.conn, Compositor.configureToplevel, .{ id, 300, 200 });
    try b.settle();
    try std.testing.expect(!b.app.strips.on and b.window.surface.pool.count == 2);
    try b.stop();
}

test "without a card or subsurfaces, or scaled by the desktop, the window is drawn as always" {
    for ([_]Compositor{ .{}, .{ .offer_subsurfaces = true }, .{ .card = true, .offer_subsurfaces = true, .offer_fractional = false }, .{ .card = true, .offer_subsurfaces = true, .fractional_scale = 480 }, .{ .card = true, .offer_subsurfaces = true, .fractional_scale = 198 } }) |comp| {
        var b: Bench = .{ .comp = comp };
        try b.start(.{ 300, 420 });
        try b.show(100);
        try std.testing.expect(!b.app.strips.on and b.window.surface.shown);
        try b.stop();
    }
}

test "a small step of a scroll sends no picture at all" {
    var b: Bench = .{ .comp = .{ .card = true, .offer_subsurfaces = true, .screens = std.testing.allocator, .watchdog_ns = null } };
    try b.start(.{ 300, 420 });
    try b.show(1000);
    var before: u32 = 0;
    for (b.comp.surfaces[0..b.comp.surface_count]) |s| before += s.buffer_commits;
    try b.show(1002);
    var after: u32 = 0;
    for (b.comp.surfaces[0..b.comp.surface_count]) |s| after += s.buffer_commits;
    try std.testing.expectEqual(before, after);
    try b.check();
    try b.stop();
}

test "a turn of the wheel runs to its end, and then the row under the pointer lights up" {
    var b: Bench = .{ .comp = .{ .card = true, .offer_subsurfaces = true, .screens = std.testing.allocator } };
    try b.start(.{ 300, 420 });
    try b.show(0);
    var turn: zui.input.Frame = .{ .surface = b.window.surface.id, .x = 50, .y = 100, .moved = true };
    try b.app.point(turn);
    try b.settle();
    try std.testing.expectEqual(1, b.app.hover);
    turn = .{ .surface = b.window.surface.id, .x = 50, .y = 100, .scroll = .{ .steps120 = .{ 0, 240 } } };
    try b.app.point(turn);
    var loop = surface.Loop.init(&b.display.conn);
    const end = zui.os.sys.monoNs() + 5 * std.time.ns_per_s;
    while (b.app.hover == 1) {
        try b.app.update(&loop);
        // Nothing but the desktop's answers wakes it: a scroll that forgets to ask for one stops here.
        loop.wakeAt(end);
        try loop.wait();
        try std.testing.expect(zui.os.sys.monoNs() < end);
        try loop.dispatch(&b.app);
    }
    try std.testing.expectEqual(6 * 26, b.app.top);
    try std.testing.expectEqual(7, b.app.hover);
    try b.settle();
    try b.check();
    try b.stop();
}

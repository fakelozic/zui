//! Scrolling: the rules of `Scroll` alone, then a list through the headless harness, where every frame is
//! checked byte for byte against a whole redraw (`Harness.check_every_frame`).

const std = @import("std");
const draw = @import("draw");
const motion = @import("motion");
const text = @import("text");
const root = @import("root.zig");
const Scroll = @import("scroll.zig").Scroll;
const testing = std.testing;

const Ui = root.Ui;
const Harness = root.testing.Harness;
const ms = std.time.ns_per_ms;

// ── the rules ────────────────────────────────────────────────────────────────────────────────────

/// Frames at `hz` until it rests; how many it took.
fn rest(s: *Scroll, from: u64, hz: u64) !usize {
    for (0..5 * hz) |i| if (s.frame(from + i * std.time.ns_per_s / hz, .one) == .rest) return i;
    return error.NeverRests;
}

/// Fingers that move `each` every 8 ms, `count` times; when the last one came.
fn fingers(s: *Scroll, from: u64, each: f32, count: usize) u64 {
    for (0..count) |i| s.swipe(each, from + (i + 1) * 8 * ms);
    return from + count * 8 * ms;
}

test "scroll: clicks of the wheel add up, parts of one too, and turning round loses nothing" {
    var s: Scroll = .{ .most = 1000 };
    s.by(60, 0);
    _ = s.frame(30 * ms, .one);
    try testing.expect(s.offset > 0 and s.offset < 60);
    s.by(60, 30 * ms);
    s.by(15, 31 * ms);
    try testing.expectEqual(@as(f64, 135), s.heading());
    _ = try rest(&s, 31 * ms, 60);
    try testing.expectEqual(@as(f32, 135), s.offset);
    s.by(60, 1000 * ms);
    s.by(-60, 1050 * ms);
    _ = try rest(&s, 1050 * ms, 60);
    try testing.expectEqual(@as(f32, 135), s.offset);
}

test "scroll: the glide gets there soon and then rests" {
    var s: Scroll = .{ .most = 1000 };
    s.by(60, 0);
    _ = s.frame(125 * ms, .one);
    try testing.expect(s.offset >= 54);
    s.jump(0);
    s.by(60, 0);
    try testing.expect(try rest(&s, 0, 120) <= 36);
}

test "scroll: the same moves give the same places at 60 and at 144 frames a second" {
    var a: Scroll = .{ .most = 100_000 };
    var b = a;
    for ([_]*Scroll{ &a, &b }, [_]u64{ 60, 144 }) |s, hz| {
        s.by(300, 5 * ms);
        for (0..hz / 20) |i| _ = s.frame(5 * ms + i * std.time.ns_per_s / hz, .one);
        const up = fingers(s, 60 * ms, 9, 12);
        s.lift(up + 2 * ms);
        for (0..hz / 4) |i| _ = s.frame(up + 2 * ms + i * std.time.ns_per_s / hz, .one);
        _ = s.frame(500 * ms, .one);
    }
    try testing.expectEqual(a.exact, b.exact);
    _ = try rest(&a, 500 * ms, 60);
    _ = try rest(&b, 500 * ms, 144);
    try testing.expectEqual(a.exact, b.exact);
}

test "scroll: the content is where the fingers are, rolls on when they let go, and not when they lay still" {
    var s: Scroll = .{ .most = 100_000 };
    const up = fingers(&s, 0, 8, 10);
    try testing.expectEqual(motion.Next.rest, s.frame(up, .one));
    try testing.expectEqual(@as(f32, 80), s.offset);
    var held = s;
    s.lift(up + 5 * ms);
    try testing.expectEqual(motion.Next.frame, s.frame(up + 10 * ms, .one));
    _ = try rest(&s, up + 10 * ms, 60);
    // A thousand pixels a second, for a third of one.
    try testing.expectApproxEqAbs(@as(f32, 80 + 325), s.offset, 10);
    held.lift(up + 60 * ms);
    try testing.expectEqual(motion.Next.rest, held.frame(up + 60 * ms, .one));
    try testing.expectEqual(@as(f32, 80), held.offset);
    // The next fingers start from nothing.
    const again = fingers(&s, up + 9000 * ms, -8, 1);
    s.lift(again);
    try testing.expectEqual(motion.Next.rest, s.frame(again, .one));
}

test "scroll: the slow end of a roll builds only pictures that differ" {
    for ([_]u32{ 120, 180 }) |per| {
        const scale: draw.Scale = .{ .per120 = per };
        var s: Scroll = .{ .most = 100_000 };
        const up = fingers(&s, 0, 12, 12);
        s.lift(up);
        var now = up;
        var before: f64 = -1;
        var frames: usize = 0;
        var same: usize = 0;
        while (true) {
            const next = s.frame(now, scale);
            frames += 1;
            if (s.exact == before) same += 1;
            before = s.exact;
            now = switch (next) {
                .rest => break,
                .frame => now + 8_333_333,
                .at => |t| t,
            };
        }
        // Two seconds, which would be 265 pictures at 120 Hz.
        try testing.expect(now - up > 1800 * ms);
        errdefer std.debug.print("{d}: {d} frames, {d} the same\n", .{ per, frames, same });
        try testing.expect(frames < 170 and same < 15);
        try testing.expectApproxEqAbs(s.track.target, s.exact, 0.5);
    }
}

test "scroll: both ends stop it at once, also while it rolls or the content gets shorter" {
    var s: Scroll = .{ .most = 200 };
    s.by(-60, 0);
    try testing.expectEqual(motion.Next.rest, s.frame(1 * ms, .one));
    try testing.expectEqual(@as(f32, 0), s.offset);
    s.by(5000, 2 * ms);
    try testing.expectEqual(@as(f64, 200), s.heading());
    _ = try rest(&s, 2 * ms, 60);
    try testing.expectEqual(@as(f32, 200), s.offset);

    s.jump(100);
    const up = fingers(&s, 1000 * ms, 9, 10);
    s.lift(up);
    _ = try rest(&s, up, 60);
    try testing.expectEqual(@as(f32, 200), s.offset);
    // Back at once, with nothing left over from the push past the end.
    s.by(-10, up + 1000 * ms);
    _ = try rest(&s, up + 1000 * ms, 60);
    try testing.expectEqual(@as(f32, 190), s.offset);

    s.limit(50);
    try testing.expectEqual(motion.Next.rest, s.frame(up + 3000 * ms, .one));
    try testing.expectEqual(@as(f32, 50), s.offset);
    s.limit(-20);
    _ = s.frame(up + 3001 * ms, .one);
    try testing.expectEqual(@as(f32, 0), s.offset);
}

test "scroll: a list that gets shorter on the way goes on to where it was going, if that is still there" {
    for ([_]f64{ 900, 300 }, [_]f32{ 400, 300 }) |most, want| {
        var s: Scroll = .{ .most = 1000 };
        s.jump(1000);
        s.to(400, 0);
        _ = s.frame(8 * ms, .one);
        s.limit(@floatCast(most));
        const next = s.frame(12 * ms, .one);
        try testing.expectEqual(most, s.exact);
        try testing.expectEqual(want == 400, next != .rest);
        _ = try rest(&s, 12 * ms, 60);
        try testing.expectEqual(want, s.offset);
    }
    // What rolls up from the end rolls on.
    var s: Scroll = .{ .most = 1000 };
    s.jump(1000);
    const up = fingers(&s, 0, -4, 10);
    s.lift(up);
    const going = s.track.target;
    s.limit(900);
    try testing.expect(s.frame(up + 8 * ms, .one) != .rest);
    try testing.expectApproxEqAbs(going, s.track.target, 1e-6);
    _ = try rest(&s, up + 8 * ms, 60);
    try testing.expectApproxEqAbs(going, s.exact, 0.5);
}

test "scroll: the wheel stops a roll and goes on from there" {
    var s: Scroll = .{ .most = 100_000, .notch = 50 };
    const up = fingers(&s, 0, 20, 10);
    s.lift(up);
    _ = s.frame(up + 50 * ms, .one);
    const here = s.track.state(up + 50 * ms).value;
    s.by(-50, up + 50 * ms);
    try testing.expectApproxEqAbs(here - 50, s.heading(), 0.001);
    _ = try rest(&s, up + 50 * ms, 60);
    try testing.expectApproxEqAbs(here - 50, s.exact, 0.5);
}

test "scroll: what is shown is on whole device pixels at every scale" {
    for ([_]u32{ 120, 132, 150, 180, 210, 240 }) |per| {
        const scale: draw.Scale = .{ .per120 = per };
        var s: Scroll = .{ .most = 10_000 };
        s.by(777, 0);
        for (0..20) |i| {
            _ = s.frame(i * 9 * ms, scale);
            const device = s.exact * @as(f64, @floatFromInt(per)) / 120;
            try testing.expectApproxEqAbs(@round(device), device, 1e-6);
        }
    }
}

test "scroll: the rows in sight, also at the end of a list of a million" {
    var s: Scroll = .{ .most = 24 * 100 - 200 };
    try testing.expectEqual(Scroll.Rows{ .first = 0, .end = 9, .top = 0 }, s.rows(24, 100, 200));
    s.jump(30);
    _ = s.frame(0, .one);
    try testing.expectEqual(Scroll.Rows{ .first = 1, .end = 10, .top = -6 }, s.rows(24, 100, 200));
    s.jump(1e9);
    _ = s.frame(0, .one);
    try testing.expectEqual(@as(usize, 100), s.rows(24, 100, 200).end);
    try testing.expectEqual(Scroll.Rows{}, s.rows(0, 100, 200));
    try testing.expectEqual(@as(usize, 0), s.rows(24, 0, 200).end);

    s.limit(24e6 - 200);
    s.jump(23_000_001);
    _ = s.frame(0, .one);
    try testing.expectEqual(Scroll.Rows{ .first = 958_333, .end = 958_342, .top = -9 }, s.rows(24, 1_000_000, 200));
}

test "scroll: a row is shown with the smallest move" {
    var s: Scroll = .{ .most = 1000 };
    s.jump(100);
    s.show(120, 144, 200, 0);
    try testing.expectEqual(@as(f64, 100), s.heading());
    s.show(290, 314, 200, 0);
    try testing.expectEqual(@as(f64, 114), s.heading());
    s.show(60, 84, 200, 0);
    try testing.expectEqual(@as(f64, 60), s.heading());
    s.show(80, 900, 200, 0);
    try testing.expectEqual(@as(f64, 80), s.heading());
}

test "scroll: numbers that are none change nothing" {
    var s: Scroll = .{ .most = 1000 };
    s.jump(100);
    for ([_]f32{ std.math.nan(f32), std.math.inf(f32), -std.math.inf(f32) }) |bad| {
        s.swipe(bad, 5 * ms);
        s.lift(6 * ms);
        s.jump(std.math.nan(f64));
        s.to(std.math.nan(f64), 7 * ms);
        _ = s.frame(8 * ms, .one);
        try testing.expectEqual(@as(f32, 100), s.offset);
        _ = s.rows(bad, 10, bad);
    }
    s.limit(std.math.nan(f32));
    _ = s.frame(9 * ms, .one);
    try testing.expectEqual(@as(f32, 0), s.offset);
}

// ── in a window ──────────────────────────────────────────────────────────────────────────────────

const row = 24;

const Page = struct {
    list: Scroll = .{},
    side: Scroll = .{},
    count: usize = 100,
    two: bool = false,
    both: bool = false,
    inner: bool = false,
    covered: bool = false,
    off: bool = false,
    built: usize = 0,
    clicks: usize = 0,

    const box: draw.Rect = .{ .x = 20, .y = 30, .w = 200, .h = 180 };

    fn view(ui: *Ui, s: *Page) void {
        s.built += 1;
        ui.column(.{});
        defer ui.end();
        const all: f32 = @floatFromInt(s.count * row);
        const l = &ui.list;
        if (!s.covered) ui.scrollArea("list", box, .{ .down = &s.list, .across = if (s.both) &s.side else null, .enabled = !s.off });
        l.pushClip(box) catch return ui.fail(error.OutOfMemory);
        defer l.popClip() catch ui.fail(error.OutOfMemory);
        const seen = s.list.rows(row, s.count, box.h);
        var y = box.y + seen.top;
        for (seen.first..seen.end) |i| {
            l.box(.{ .x = box.x, .y = y, .w = 150 + @as(f32, @floatFromInt(i % 7)) * 5, .h = row - 4 }, .{ .fill = draw.Color.rgba(@intCast(i % 200), 90, 160, 1) }, null) catch return;
            y += row;
        }
        if (s.inner) ui.scrollArea("inner", .{ .x = 40, .y = 60, .w = 50, .h = 50 }, .{ .down = &s.side });
        if (s.both) ui.scrollBar("across", box, &s.side, 500, .{ .across = true });
        ui.scrollBar("list", box, &s.list, all, .{});
        const h = ui.handle("row", .{ .x = 30, .y = 40, .w = 60, .h = 60 });
        while (ui.dragged(h)) |d| if (d.phase == .grab) {
            s.clicks += 1;
        };
    }
};

fn start(h: *Harness, s: *Page, options: root.testing.Options) !void {
    try h.init(testing.allocator, options);
    errdefer h.deinit();
    _ = try h.settle(Page.view, s);
    h.move(150, 100);
    _ = try h.settle(Page.view, s);
}

test "scroll area: the wheel glides to its place, frame by frame, and then nothing is built any more" {
    for ([_]draw.Scale{ .one, .{ .per120 = 150 }, .{ .per120 = 180 } }) |scale| {
        var h: Harness = undefined;
        var s: Page = .{};
        try start(&h, &s, .{ .scale = scale });
        defer h.deinit();
        h.wheel(1);
        try testing.expect(h.ui.needsFrame());
        try testing.expect(try h.settle(Page.view, &s) > 5);
        try testing.expectApproxEqAbs(@as(f32, 60), s.list.offset, 0.5);
        try testing.expectEqual(s.list.offset, (try h.scrollArea("list")).value);
        const built = s.built;
        h.advance(10 * std.time.ns_per_s);
        try testing.expect(!h.ui.needsFrameAt(h.now));
        try testing.expectEqual(@as(usize, 0), try h.settle(Page.view, &s));
        try testing.expectEqual(built, s.built);
    }
}

/// Rows as an app has them: a card, words in its middle, and a mark.
const Cards = struct {
    list: Scroll = .{},
    high: f32,

    const box: draw.Rect = .{ .x = 20, .y = 30, .w = 200, .h = 180 };
    const count = 200;

    fn view(ui: *Ui, s: *Cards) void {
        ui.column(.{});
        defer ui.end();
        const l = &ui.list;
        s.list.limit(count * s.high - box.h);
        ui.scrollArea("list", box, .{ .down = &s.list });
        l.pushClip(box) catch return ui.fail(error.OutOfMemory);
        defer l.popClip() catch ui.fail(error.OutOfMemory);
        const seen = s.list.rows(s.high, count, box.h);
        var y = box.y + seen.top;
        for (seen.first..seen.end) |i| {
            l.element(1000 + i) catch return;
            l.box(.{ .x = box.x, .y = y, .w = 190, .h = s.high - 4 }, .{ .fill = draw.Color.rgba(@intCast(i % 200), 90, 160, 1), .radius = 5 }, null) catch return;
            var buf: [16]u8 = undefined;
            const words = std.fmt.bufPrint(&buf, "Row {d}", .{i}) catch unreachable;
            const style: text.Style = .{ .face = ui.faces.body, .size = 13 };
            const face = ui.fonts.get(style.face);
            _ = text.addText(l, ui.fonts, style, box.x + 30, y + (s.high - 4 - face.lineHeight(13)) / 2, .white, words, null) catch return;
            l.box(.{ .x = box.x + 9, .y = y + (s.high - 4 - 9) / 2, .w = 9, .h = 9 }, .{ .fill = .white }, null) catch return;
            y += s.high;
        }
    }
};

test "scroll area: all of a list moves as if painted on the page, whatever lies between two pixels" {
    for ([_]u16{ 120, 126, 150, 168, 180, 210, 216, 300 }) |per| for ([_]f32{ 24, 26, 30, 33 }) |high| {
        var h: Harness = undefined;
        var s: Cards = .{ .high = high };
        try h.init(testing.allocator, .{ .size = .{ 320, 240 }, .scale = .{ .per120 = per } });
        defer h.deinit();
        h.move(150, 100);
        _ = try h.settle(Cards.view, &s);
        const wide = h.width;
        const old = try testing.allocator.dupe(u32, h.pixels);
        defer testing.allocator.free(old);
        const area = Cards.box.snap(.{ .per120 = per });
        var was = s.list.exact;
        for (0..90) |n| {
            if (n % 30 == 0) h.wheel(if (n < 60) 3 else -1);
            h.advance(8 * ms);
            _ = try h.frame(Cards.view, &s);
            const by: i32 = @trunc(@round((s.list.exact - was) * @as(f64, @floatFromInt(per)) / 120));
            was = s.list.exact;
            var y = area.y0 + 2 + @max(-by, 0);
            while (y < area.y1 - 2 - @max(by, 0)) : (y += 1) {
                const now = h.pixels[@as(usize, @intCast(y)) * wide ..][@intCast(area.x0)..@intCast(area.x1)];
                const before = old[@as(usize, @intCast(y + by)) * wide ..][@intCast(area.x0)..@intCast(area.x1)];
                if (!std.mem.eql(u32, before, now)) {
                    std.debug.print("at {d}/120, rows of {d}, picture {d}: what was on row {d} didn't move by {d}\n", .{ per, high, n, y + by, by });
                    return error.Hopped;
                }
            }
            @memcpy(old, h.pixels);
        }
    };
}

test "scroll area: a step of the fingers costs one frame" {
    var h: Harness = undefined;
    var s: Page = .{};
    try start(&h, &s, .{});
    defer h.deinit();
    for (0..5) |i| {
        const built = s.built;
        h.swipe(7);
        _ = try h.settle(Page.view, &s);
        try testing.expectEqual(built + 1, s.built);
        try testing.expectEqual(@as(f32, @floatFromInt(7 * (i + 1))), s.list.offset);
    }
}

test "scroll area: a swipe rolls on, and a press stops it without being lost" {
    var h: Harness = undefined;
    var s: Page = .{};
    try start(&h, &s, .{});
    defer h.deinit();
    for (0..8) |_| {
        h.advance(8 * ms);
        h.swipe(10);
        _ = try h.frame(Page.view, &s);
    }
    h.lift();
    h.advance(50 * ms);
    _ = try h.frame(Page.view, &s);
    try testing.expect(s.list.offset > 110);
    h.move(50, 60);
    h.press(50, 60);
    _ = try h.frame(Page.view, &s);
    const held = s.list.offset;
    try testing.expectEqual(@as(usize, 1), s.clicks);
    h.release(50, 60);
    h.advance(100 * ms);
    _ = try h.settle(Page.view, &s);
    try testing.expectEqual(held, s.list.offset);
}

test "scroll area: with reduced motion the wheel jumps and nothing rolls" {
    var h: Harness = undefined;
    var s: Page = .{};
    try start(&h, &s, .{ .motion = false });
    defer h.deinit();
    h.wheel(2);
    _ = try h.frame(Page.view, &s);
    try testing.expectEqual(@as(f32, 120), s.list.offset);
    for (0..8) |_| {
        h.advance(8 * ms);
        h.swipe(10);
    }
    h.lift();
    _ = try h.settle(Page.view, &s);
    try testing.expectEqual(@as(f32, 200), s.list.offset);
    // Switched on in the middle of a glide.
    h.ui.setMotion(true);
    h.wheel(1);
    _ = try h.frame(Page.view, &s);
    h.ui.setMotion(false);
    _ = try h.settle(Page.view, &s);
    try testing.expectEqual(@as(f32, 260), s.list.offset);
}

test "scroll area: only where it is visible, the topmost one, and not while something covers it" {
    var h: Harness = undefined;
    var s: Page = .{ .inner = true };
    s.side.limit(500);
    try start(&h, &s, .{ .motion = false });
    defer h.deinit();
    h.move(10, 100);
    h.wheel(1);
    _ = try h.settle(Page.view, &s);
    try testing.expectEqual(@as(f32, 0), s.list.offset);
    h.move(60, 80);
    h.wheel(1);
    _ = try h.settle(Page.view, &s);
    try testing.expectEqual(@as(f32, 60), s.side.offset);
    try testing.expectEqual(@as(f32, 0), s.list.offset);
    h.move(150, 100);
    s.covered = true;
    h.ui.refresh();
    _ = try h.settle(Page.view, &s);
    h.wheel(1);
    s.covered = false;
    h.ui.refresh();
    _ = try h.settle(Page.view, &s);
    try testing.expectEqual(@as(f32, 0), s.list.offset);
    // Off, it keeps its place and passes nothing on.
    s.off = true;
    h.ui.refresh();
    _ = try h.settle(Page.view, &s);
    h.wheel(1);
    try testing.expect(!h.ui.needsFrame());
    s.off = false;
    h.ui.refresh();
    _ = try h.settle(Page.view, &s);
    try testing.expectEqual(@as(f32, 0), s.list.offset);
    _ = h.send(.pointer_leave);
    h.wheel(1);
    _ = try h.settle(Page.view, &s);
    try testing.expectEqual(@as(f32, 0), s.list.offset);
}

/// A page with a list on it, 250 down: 100 pixels of scrolling bring the list under (150, 150).
const Nested = struct {
    page: Scroll = .{},
    list: Scroll = .{},
    sheet: Scroll = .{},
    off: bool = false,
    gone: bool = false,
    /// How far down the page itself lies.
    down: f32 = 0,
    asks: bool = false,

    fn view(ui: *Ui, s: *Nested) void {
        s.page.limit(1000);
        s.list.limit(500);
        s.sheet.limit(500);
        defer if (s.asks) {
            _ = ui.modal("ask", .{});
            defer ui.end();
            ui.scrollArea("sheet", .{ .w = 300, .h = 300 }, .{ .down = &s.sheet });
        };
        if (!s.gone) ui.scrollArea("page", .{ .y = s.down, .w = 300, .h = 300 }, .{ .down = &s.page, .enabled = !s.off });
        ui.scrollArea("list", .{ .x = 50, .y = 250 - s.page.offset, .w = 200, .h = 1000 }, .{ .down = &s.list });
    }

    fn start(h: *Harness, s: *Nested) !void {
        try h.init(testing.allocator, .{ .size = .{ 300, 300 }, .motion = false });
        errdefer h.deinit();
        h.move(150, 150);
        _ = try h.settle(view, s);
    }

    fn step(s: *Nested, h: *Harness, wait: u64) !void {
        h.advance(wait);
        _ = try h.frame(view, s);
    }

    fn expect(s: *const Nested, page: f32, list: f32) !void {
        try testing.expectEqual([2]f32{ page, list }, [2]f32{ s.page.offset, s.list.offset });
    }
};

test "scroll area: a swipe stays with the page it began on, also when a list comes under the pointer and the fingers rest" {
    var h: Harness = undefined;
    var s: Nested = .{};
    try Nested.start(&h, &s);
    defer h.deinit();
    for (0..20) |_| {
        h.swipe(10);
        try s.step(&h, 8 * ms);
    }
    try s.expect(200, 0);
    try s.step(&h, 3000 * ms);
    h.swipe(10);
    try s.step(&h, 8 * ms);
    try s.expect(210, 0);
    // The next one soon after is still for the page; after a rest it is for what lies there.
    h.lift();
    try s.step(&h, 300 * ms);
    h.swipe(10);
    try s.step(&h, 8 * ms);
    try s.expect(220, 0);
    h.lift();
    try s.step(&h, 501 * ms);
    h.swipe(10);
    try s.step(&h, 8 * ms);
    try s.expect(220, 10);
}

test "scroll area: the page whose swipe it was rolls on, not the list that lies there when the fingers are lifted" {
    var h: Harness = undefined;
    var s: Nested = .{};
    try Nested.start(&h, &s);
    defer h.deinit();
    h.ui.setMotion(true);
    for (0..15) |_| {
        h.swipe(10);
        try s.step(&h, 8 * ms);
    }
    h.lift();
    _ = try h.settle(Nested.view, &s);
    try testing.expect(s.page.offset > 160);
    try testing.expectEqual(0, s.list.offset);
}

test "scroll area: clicks of the wheel that follow each other stay with the page, until a pause or until the pointer goes elsewhere" {
    var h: Harness = undefined;
    var s: Nested = .{};
    try Nested.start(&h, &s);
    defer h.deinit();
    for (0..4) |i| {
        h.wheel(1);
        // The hand pushes the mouse a little.
        h.move(150 + @as(f32, @floatFromInt(i)), 150);
        try s.step(&h, 400 * ms);
    }
    try s.expect(240, 0);
    try s.step(&h, 101 * ms);
    h.wheel(1);
    try s.step(&h, 8 * ms);
    try s.expect(240, 60);
    // Out of the list, onto the page beside it, without a pause.
    h.move(20, 150);
    h.wheel(1);
    try s.step(&h, 8 * ms);
    try s.expect(300, 60);
}

test "scroll area: what ends a movement: the page is off, gone, elsewhere or behind a modal, the pointer leaves, and any press" {
    var h: Harness = undefined;
    var s: Nested = .{};
    try Nested.start(&h, &s);
    defer h.deinit();
    const Case = enum { off, gone, elsewhere, modal, left, cancelled, pressed, middle, right, near, far };
    for (std.enums.values(Case)) |what| {
        s = .{};
        h.ui.refresh();
        try s.step(&h, 1000 * ms);
        _ = h.send(.pointer_leave);
        h.move(150, 150);
        h.swipe(150);
        try s.step(&h, 8 * ms);
        try s.expect(150, 0);
        switch (what) {
            .off => s.off = true,
            .gone => s.gone = true,
            .elsewhere => s.down = 200,
            .modal => s.asks = true,
            .left => _ = h.send(.pointer_leave),
            .cancelled => _ = h.send(.pointer_cancel),
            .pressed, .middle, .right => {
                const press: root.event.Press = .{ .x = 150, .y = 150, .button = switch (what) {
                    .pressed => .left,
                    .middle => .middle,
                    else => .right,
                } };
                _ = h.send(.{ .pointer_press = press });
                _ = h.send(.{ .pointer_release = press });
            },
            .near => h.move(159, 141),
            .far => h.move(161, 150),
        }
        if (what == .left or what == .cancelled) h.move(150, 150);
        h.ui.refresh();
        try s.step(&h, 8 * ms);
        h.swipe(10);
        try s.step(&h, 8 * ms);
        errdefer std.debug.print("{t}\n", .{what});
        try s.expect(if (what == .near) 160 else 150, if (what == .near or what == .modal) 0 else 10);
        try testing.expectEqual(@as(f32, if (what == .modal) 10 else 0), s.sheet.offset);
    }
}

test "scroll area: what never says that it ended, a trackpoint, ends with a pause" {
    var h: Harness = undefined;
    var s: Nested = .{};
    try Nested.start(&h, &s);
    defer h.deinit();
    for ([_]u64{ 8, 400, 501 }) |wait| {
        _ = h.send(.{ .scroll = .{ .dy = 75 } });
        try s.step(&h, wait * ms);
    }
    try s.expect(225, 0);
    _ = h.send(.{ .scroll = .{ .dy = 75 } });
    try s.step(&h, 8 * ms);
    try s.expect(225, 75);
}

test "scroll area: fingers that stop going across still hold what goes down" {
    var h: Harness = undefined;
    var s: Nested = .{};
    try Nested.start(&h, &s);
    defer h.deinit();
    _ = h.send(.{ .scroll = .{ .dx = 1, .dy = 150, .fingers = true } });
    _ = h.send(.{ .scroll = .{ .lifted = .{ true, false } } });
    try s.step(&h, 600 * ms);
    h.swipe(10);
    try s.step(&h, 8 * ms);
    try s.expect(160, 0);
}

test "scroll area: another swipe while the page still rolls is for the page, however long it rolls" {
    var h: Harness = undefined;
    var s: Nested = .{};
    try Nested.start(&h, &s);
    defer h.deinit();
    h.ui.setMotion(true);
    for (0..8) |_| {
        h.swipe(20);
        try s.step(&h, 8 * ms);
    }
    h.lift();
    for (0..88) |_| try s.step(&h, 8 * ms);
    try testing.expect(s.page.track.segment == .decay);
    h.swipe(10);
    try s.step(&h, 8 * ms);
    try testing.expectEqual(0, s.list.offset);
    h.lift();
    _ = try h.settle(Nested.view, &s);
    try s.step(&h, 501 * ms);
    h.swipe(10);
    try s.step(&h, 8 * ms);
    try testing.expectEqual(10, s.list.offset);
}

/// A list of 100 pixels more than it shows, on a page, under (150, 150). `Nested` with the list in sight at the start.
const Ends = struct {
    page: Scroll = .{},
    list: Scroll = .{},
    most: f32 = 100,
    hands_on: bool = true,
    off: bool = false,
    across: bool = false,
    bar: bool = false,

    fn view(ui: *Ui, s: *Ends) void {
        const list: draw.Rect = .{ .x = 50, .y = 50, .w = 200, .h = 200 };
        s.page.limit(1000);
        if (!s.bar) s.list.limit(s.most);
        ui.scrollArea("page", .{ .w = 300, .h = 300 }, .{ .down = &s.page });
        ui.scrollArea("list", list, .{ .down = if (s.across) null else &s.list, .across = if (s.across) &s.list else null, .enabled = !s.off, .hands_on = s.hands_on });
        if (s.bar) ui.scrollBar("list", list, &s.list, list.h + s.most, .{});
    }

    fn start(h: *Harness, s: *Ends) !void {
        try h.init(testing.allocator, .{ .size = .{ 300, 300 }, .motion = false });
        errdefer h.deinit();
        h.move(150, 150);
        _ = try h.settle(view, s);
    }

    /// The fingers go `steps` times `far`, are lifted, and 50 ms pass.
    fn swipe(s: *Ends, h: *Harness, far: f32, steps: usize) !void {
        for (0..steps) |_| {
            h.swipe(far);
            h.advance(8 * ms);
            _ = try h.frame(view, s);
        }
        h.lift();
        h.advance(50 * ms);
        _ = try h.frame(view, s);
    }

    fn expect(s: *const Ends, page: f32, list: f32) !void {
        try testing.expectEqual([2]f32{ page, list }, [2]f32{ s.page.offset, s.list.offset });
    }
};

test "scroll area: a swipe ends at the end of the list, and the next one moves the page, both ways" {
    var h: Harness = undefined;
    var s: Ends = .{};
    try Ends.start(&h, &s);
    defer h.deinit();
    try s.swipe(&h, 20, 10);
    try s.expect(0, 100);
    try s.swipe(&h, 20, 5);
    try s.expect(100, 100);
    // Back up soon after is still for the page. After a rest the list can move again and comes first.
    try s.swipe(&h, -20, 1);
    try s.expect(80, 100);
    h.advance(501 * ms);
    try s.swipe(&h, -20, 10);
    try s.expect(80, 0);
    try s.swipe(&h, -20, 10);
    try s.expect(0, 0);
    // Nothing can go further up: it stays with the list, and down again is for the list.
    try s.swipe(&h, -20, 2);
    try s.expect(0, 0);
    try s.swipe(&h, 20, 2);
    try s.expect(0, 40);
}

test "scroll area: clicks of the wheel at the end of a list move the page only after a pause" {
    var h: Harness = undefined;
    var s: Ends = .{};
    try Ends.start(&h, &s);
    defer h.deinit();
    for (0..6) |_| {
        h.wheel(1);
        h.advance(100 * ms);
        _ = try h.frame(Ends.view, &s);
    }
    try s.expect(0, 100);
    h.advance(501 * ms);
    for (0..2) |_| h.wheel(1);
    _ = try h.settle(Ends.view, &s);
    try s.expect(120, 100);
}

test "scroll area: a wheel that glided to the end of a list moves the page after a pause too, however many pictures came in it" {
    var h: Harness = undefined;
    var s: Ends = .{};
    try h.init(testing.allocator, .{ .size = .{ 300, 300 }, .motion = true });
    defer h.deinit();
    h.move(150, 150);
    _ = try h.settle(Ends.view, &s);
    for (0..4) |_| h.wheel(1);
    _ = try h.settle(Ends.view, &s);
    try s.expect(0, 100);
    for ([_]f32{ 60, 120, 180 }) |page| {
        // Something else moves meanwhile, such as a caret.
        for (0..6) |_| {
            h.advance(100 * ms);
            _ = try h.frame(Ends.view, &s);
        }
        h.wheel(1);
        _ = try h.settle(Ends.view, &s);
        try s.expect(page, 100);
    }
}

test "scroll area: a list that fits lets the page move, one that keeps to itself or is off doesn't" {
    const Case = struct { s: Ends, page: f32, list: f32 };
    for ([_]Case{
        .{ .s = .{ .most = 0 }, .page = 200, .list = 0 },
        .{ .s = .{ .most = 0, .bar = true }, .page = 200, .list = 0 },
        .{ .s = .{ .most = 0, .hands_on = false }, .page = 0, .list = 0 },
        .{ .s = .{ .most = 0, .off = true }, .page = 0, .list = 0 },
        // The bar says how long the list is, after the area.
        .{ .s = .{ .bar = true }, .page = 0, .list = 100 },
    }) |case| {
        var h: Harness = undefined;
        var s = case.s;
        try Ends.start(&h, &s);
        defer h.deinit();
        try s.swipe(&h, 20, 10);
        try s.expect(case.page, case.list);
    }
}

test "scroll area: fingers that go down over a list that goes across move the page, a wheel the list until its end" {
    var h: Harness = undefined;
    var s: Ends = .{ .across = true };
    try Ends.start(&h, &s);
    defer h.deinit();
    _ = h.send(.{ .scroll = .{ .dx = 2, .dy = 20, .fingers = true } });
    _ = h.send(.{ .scroll = .{ .lifted = .{ true, true } } });
    _ = try h.settle(Ends.view, &s);
    try s.expect(20, 0);
    _ = h.send(.{ .scroll = .{ .dx = 20, .dy = 2, .fingers = true } });
    _ = h.send(.{ .scroll = .{ .lifted = .{ true, true } } });
    _ = try h.settle(Ends.view, &s);
    try s.expect(20, 20);
    for (0..2) |_| {
        h.advance(501 * ms);
        h.wheel(2);
        _ = try h.settle(Ends.view, &s);
    }
    try s.expect(140, 100);
}

test "scroll area: fingers that go straight down over a list that goes across move the page" {
    var h: Harness = undefined;
    var s: Ends = .{ .across = true };
    try Ends.start(&h, &s);
    defer h.deinit();
    try s.swipe(&h, 20, 1);
    try s.expect(20, 0);
}

test "scroll area: a hand that goes on after one way was lifted stays at the end of its list" {
    var h: Harness = undefined;
    var s: Ends = .{};
    try Ends.start(&h, &s);
    defer h.deinit();
    _ = h.send(.{ .scroll = .{ .dx = 1, .dy = 150, .fingers = true } });
    _ = h.send(.{ .scroll = .{ .lifted = .{ true, false } } });
    _ = try h.settle(Ends.view, &s);
    h.swipe(50);
    _ = try h.settle(Ends.view, &s);
    try s.expect(0, 100);
}

test "scroll area: both ways at once, each with its own" {
    var h: Harness = undefined;
    var s: Page = .{ .both = true };
    try start(&h, &s, .{});
    defer h.deinit();
    _ = h.send(.{ .scroll = .{ .dx = 30, .dy = 45 } });
    _ = try h.settle(Page.view, &s);
    try testing.expectEqual(@as(f32, 30), s.side.offset);
    try testing.expectEqual(@as(f32, 45), s.list.offset);
    h.wheel(1);
    _ = try h.settle(Page.view, &s);
    try testing.expectEqual(@as(f32, 30), s.side.offset);
    try testing.expectEqual(@as(f32, 105), s.list.offset);
}

test "scroll area: more turns than fit before one slow frame, and none is lost" {
    var h: Harness = undefined;
    var s: Page = .{};
    try start(&h, &s, .{ .motion = false });
    defer h.deinit();
    for (0..30) |_| h.wheel(0.5);
    for (0..30) |_| h.swipe(1);
    _ = try h.settle(Page.view, &s);
    // Full, the wheel's and the fingers' share one place: the wheel's way counts there.
    try testing.expect(s.list.offset >= 900);
}

test "scroll bar: the thumb is taken without a jump, follows the pointer, and Escape's cancel puts it back" {
    var h: Harness = undefined;
    var s: Page = .{};
    try start(&h, &s, .{});
    defer h.deinit();
    s.list.jump(300);
    h.ui.refresh();
    _ = try h.settle(Page.view, &s);
    const most = s.list.most;
    try testing.expectEqual(@as(f32, 100 * row - 180), most);
    // 164 long, the thumb at its shortest, 28.
    const travel: f32 = 164 - 28;
    const at = Page.box.y + 6 + 14 + travel * 300 / most;
    h.move(214, at + 5);
    h.press(214, at + 5);
    _ = try h.settle(Page.view, &s);
    try testing.expectEqual(@as(f32, 300), s.list.offset);
    h.move(400, at + 5 + 34);
    _ = try h.settle(Page.view, &s);
    try testing.expectApproxEqAbs(300 + most / 4, s.list.offset, 1);
    _ = h.send(.pointer_cancel);
    _ = try h.settle(Page.view, &s);
    try testing.expectEqual(@as(f32, 300), s.list.offset);
    // Beside the thumb: its middle comes to the pointer.
    h.press(214, Page.box.y + 6 + 14 + travel);
    h.release(214, Page.box.y + 6 + 14 + travel);
    _ = try h.settle(Page.view, &s);
    try testing.expectEqual(most, s.list.offset);
}

test "scroll bar: a list that gets shorter comes back, one that fits has no bar, and an end between pixels rests" {
    var h: Harness = undefined;
    var s: Page = .{};
    try start(&h, &s, .{ .scale = .{ .per120 = 132 } });
    defer h.deinit();
    for ([_]usize{ 61, 37, 8, 7, 0 }) |count| {
        s.list.jump(1e6);
        h.ui.refresh();
        _ = try h.settle(Page.view, &s);
        s.count = count;
        h.ui.refresh();
        _ = try h.settle(Page.view, &s);
        const most = @max(@as(f32, @floatFromInt(count * row)) - 180, 0);
        try testing.expectApproxEqAbs(most, s.list.offset, 0.5);
        try testing.expectEqual(most > 0, if (h.ui.find(.handle, "list")) |_| true else false);
    }
}

test "scroll area: scrolling allocates nothing once every place was seen" {
    var h: Harness = undefined;
    var s: Page = .{};
    try start(&h, &s, .{});
    defer h.deinit();
    for (0..2) |round| {
        const before = h.ui.list.commands.capacity + h.ui.states.capacity + h.ui.marks.capacity;
        for (0..6) |i| {
            h.wheel(if (i < 3) 4 else -4);
            _ = try h.settle(Page.view, &s);
        }
        if (round == 1) try testing.expectEqual(before, h.ui.list.commands.capacity + h.ui.states.capacity + h.ui.marks.capacity);
    }
}

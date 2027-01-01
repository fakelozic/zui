//! The moves example's tests: the real view, without a window, at exact instants.

const std = @import("std");
const zui = @import("zui");
const app = @import("main.zig");
const testing = std.testing;

const draw = zui.draw;
const motion = zui.motion;
const ms = motion.ms;
const Harness = zui.ui.testing.Harness;

fn slot(i: usize, top: f32) draw.Rect {
    return .{ .x = 16, .y = top + 64 * @as(f32, @floatFromInt(i)), .w = 420 - 32, .h = 56 };
}

fn card(s: *const app.State, id: u32) *const app.Card {
    for (s.cards[0..s.len]) |*c| if (c.id == id) return c;
    unreachable;
}

/// Presses the card's own button.
fn remove(h: *Harness, s: *const app.State, id: u32) void {
    const r = card(s, id).place.?.value(h.now);
    h.press(r.x + r.w - 50, r.y + r.h / 2);
    h.release(r.x + r.w - 50, r.y + r.h / 2);
}

/// Everything at once, on a display of `hz`, until `at` ns in: shuffled, a card taken out half way, shuffled again, one added.
fn busy(h: *Harness, s: *app.State, hz: u32, at: u64) !void {
    var r: zui.ui.testing.Replay(app.State) = .{
        .harness = h,
        .state = s,
        .view = app.view,
        .steps = &.{
            .{ .at = 0, .do = .{ .click = "Shuffle" } },
            .{ .at = ms(130), .do = .{ .click = "Shuffle" } },
            .{ .at = ms(171), .do = .{ .click = "Add" } },
        },
        .schedule = .{ .hz = hz },
    };
    try r.run(ms(95));
    remove(h, s, 1); // where it is in that moment
    try r.run(at);
}

test "cards that are shuffled, taken out and added while they still move are at the same place at any frame rate" {
    for ([_]u64{ ms(120), ms(210), ms(330), ms(2500) }) |at| {
        var want: ?[6]draw.Rect = null;
        var seen: [6]f32 = undefined;
        for ([_]u32{ 60, 144, 240 }) |hz| {
            var h: Harness = undefined;
            try h.init(testing.allocator, .{ .size = app.size });
            defer h.deinit();
            var s: app.State = .init();
            try busy(&h, &s, hz, at);
            var all: [6]draw.Rect = @splat(.{});
            var here: [6]f32 = @splat(0);
            for (s.cards[0..s.len]) |c| {
                all[c.id] = c.place.?.value(h.now);
                here[c.id] = c.here.value(h.now);
            }
            if (want) |w| {
                try testing.expectEqual(w, all);
                try testing.expectEqual(seen, here);
            }
            want = all;
            seen = here;
        }
    }
}

test "a card that leaves fades where it was, the others close the gap, and then it is really gone" {
    var h: Harness = undefined;
    try h.init(testing.allocator, .{ .size = app.size });
    defer h.deinit();
    var s: app.State = .init();
    _ = try h.settle(app.view, &s);
    const top = card(&s, 0).place.?.value(h.now).y;
    for (0..4) |i| try testing.expectEqual(slot(i, top), card(&s, @intCast(i)).place.?.value(h.now));
    remove(&h, &s, 1);
    _ = try h.frame(app.view, &s);
    _ = try h.frame(app.view, &s);
    h.advance(ms(80));
    _ = try h.frame(app.view, &s);
    try testing.expectEqual(4, s.len);
    const seen = card(&s, 1).here.value(h.now);
    try testing.expect(seen > 0.05 and seen < 0.95);
    try testing.expectEqual(slot(1, top), card(&s, 1).place.?.value(h.now));
    const closing = card(&s, 2).place.?.value(h.now).y;
    try testing.expect(closing < slot(2, top).y and closing > slot(1, top).y);
    _ = try h.settle(app.view, &s);
    try testing.expectEqual(3, s.len);
    try testing.expectEqual(slot(1, top), card(&s, 2).place.?.value(h.now));
    // A window that is made wider takes them with it at once.
    try h.resize(.{ 600, 480 });
    _ = try h.frame(app.view, &s);
    try testing.expectEqual(568, card(&s, 2).place.?.value(h.now).w);
    try h.expectFullRedraw();
}

test "a page opens from its card, follows the hand, and goes on with its speed" {
    var h: Harness = undefined;
    try h.init(testing.allocator, .{ .size = app.size });
    defer h.deinit();
    var s: app.State = .init();
    _ = try h.settle(app.view, &s);
    const at = card(&s, 2).place.?.value(h.now);
    h.press(at.x + 200, at.y + 20);
    h.release(at.x + 200, at.y + 20);
    _ = try h.settle(app.view, &s);
    try testing.expectEqual(1, s.open.value(h.now));
    // A third down and let go at rest: it goes back up.
    try pull(&h, &s, 160, true);
    try testing.expectApproxEqAbs(1 - 160.0 / 480.0, s.open.value(h.now), 1e-4);
    _ = try h.settle(app.view, &s);
    try testing.expectEqual(1, s.open.value(h.now));
    // As far and thrown: it closes, and the card is a card again.
    try pull(&h, &s, 160, false);
    _ = try h.settle(app.view, &s);
    try testing.expectEqual(0, s.open.value(h.now));
    try testing.expectEqual(null, s.opened);
    // Escape in the middle of opening turns it round without a jump.
    h.press(at.x + 200, at.y + 20);
    h.release(at.x + 200, at.y + 20);
    _ = try h.frame(app.view, &s);
    h.advance(ms(90));
    _ = try h.frame(app.view, &s);
    const before = s.open.sample(h.now);
    try testing.expect(before.value > 0.02 and before.value < 0.9);
    h.tap(.escape, .{});
    _ = try h.frame(app.view, &s);
    try testing.expectEqual(before.value, s.open.value(h.now));
    try testing.expectEqual(0, s.open.target);
    _ = try h.settle(app.view, &s);
    try testing.expectEqual(null, s.opened);
}

/// Takes the page by its upper edge, moves it down in steps of 8 ms, and lets go: after a rest, or still moving.
fn pull(h: *Harness, s: *app.State, far: f32, rest: bool) !void {
    h.press(200, 20);
    for (1..11) |i| {
        h.advance(ms(8));
        h.move(200, 20 + far * @as(f32, @floatFromInt(i)) / 10);
        _ = try h.frame(app.view, s);
    }
    if (rest) h.advance(ms(200));
    h.release(200, 20 + far);
    _ = try h.frame(app.view, s);
}

test "a new card waits for its words, is drawn while it breathes, and then everything sleeps" {
    for ([_]bool{ true, false }) |moves| {
        var h: Harness = undefined;
        try h.init(testing.allocator, .{ .size = app.size, .motion = moves });
        defer h.deinit();
        var s: app.State = .init();
        _ = try h.settle(app.view, &s);
        try h.click("Add");
        _ = try h.frame(app.view, &s);
        const added = h.now;
        h.advance(ms(1500));
        const out = try h.frame(app.view, &s);
        try testing.expectEqual(moves, out.animating);
        _ = try h.settle(app.view, &s);
        try testing.expect(h.now >= added + app.fetched and h.now < added + app.fetched + ms(16));
        try testing.expect(!h.ui.needsFrame() and h.ui.deadline() == null);
    }
}

test "with less motion every card is at its place at once, and one that leaves is gone at once" {
    var h: Harness = undefined;
    try h.init(testing.allocator, .{ .size = app.size, .motion = false });
    defer h.deinit();
    var s: app.State = .init();
    _ = try h.settle(app.view, &s);
    remove(&h, &s, 1);
    const now = h.now;
    _ = try h.settle(app.view, &s);
    try testing.expectEqual(3, s.len);
    try testing.expectEqual(now, h.now);
}

test "the cards and a page half open, in both themes" {
    for ([_]zui.ui.Theme{ .dark, .light }, [_][]const u8{ "example-moves-dark-1x", "example-moves-light-1x" }) |theme, name| {
        var h: Harness = undefined;
        try h.init(testing.allocator, .{ .size = app.size, .theme = theme });
        defer h.deinit();
        var s: app.State = .init();
        _ = try h.settle(app.view, &s);
        try h.click("Add");
        _ = try h.frame(app.view, &s);
        h.advance(ms(450));
        _ = try h.frame(app.view, &s);
        const at = card(&s, 1).place.?.value(h.now);
        h.press(at.x + 200, at.y + 20);
        h.release(at.x + 200, at.y + 20);
        _ = try h.frame(app.view, &s);
        h.advance(ms(120));
        _ = try h.frame(app.view, &s);
        try h.expectGolden(name);
    }
}

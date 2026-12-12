//! The motion example's tests: the real view, headless, at exact instants.

const std = @import("std");
const zui = @import("zui");
const app = @import("main.zig");
const testing = std.testing;

const motion = zui.motion;
const ms = motion.ms;
const Harness = zui.ui.testing.Harness;
const replay = zui.ui.testing.replay;

// shows: Replay Replay().run Step Schedule Harness
// snippet: reversal-test
/// Chooses Bouncy, changes to Smooth 95 ms later, and looks `at` ns in, on a display of `hz`.
fn reversed(h: *Harness, state: *app.State, hz: u32, at: u64) !void {
    var r: zui.ui.testing.Replay(app.State) = .{
        .harness = h,
        .state = state,
        .view = app.view,
        .steps = &.{
            .{ .at = 0, .do = .{ .click = "Bouncy" } },
            .{ .at = ms(95), .do = .{ .click = "Smooth" } },
        },
        .schedule = .{ .hz = hz },
    };
    try r.run(at);
}

test "the selection is at the same place at any frame rate" {
    var want: ?motion.Track = null;
    for ([_]u32{ 60, 144, 240 }) |hz| {
        var h: Harness = undefined;
        try h.init(testing.allocator, .{ .size = app.size });
        defer h.deinit();
        var state: app.State = .{};
        try reversed(&h, &state, hz, ms(168)); // 73 ms after it changed its mind
        try testing.expectEqual(want orelse state.selection, state.selection);
        want = state.selection;
    }
}
// end-snippet

test "preset segments meet at their edges and use the spring named on the button" {
    var h: Harness = undefined;
    var state: app.State = .{};
    try start(&h, &state, .{});
    defer h.deinit();
    const a = (try h.button("Smooth")).rect;
    const b = (try h.button("Snappy")).rect;
    const c = (try h.button("Bouncy")).rect;
    try testing.expectEqual(a.x + a.w, b.x);
    try testing.expectEqual(b.x + b.w, c.x);
    // The space beside the label is part of the button too.
    h.press(b.x + 1, b.y + b.h / 2);
    h.release(b.x + 1, b.y + b.h / 2);
    _ = try h.settle(app.view, &state);
    try testing.expectEqual(motion.Spring.snappy, state.selection.spring);
    try testing.expectEqual(b.x - a.x, state.selection.value(h.now));
    // Tab moves focus without selecting, then Space activates the new segment.
    h.tap(.tab, .{});
    _ = try h.settle(app.view, &state);
    try testing.expect((try h.button("Bouncy")).focused);
    try testing.expectEqual(@as(usize, 1), state.item);
    h.tap(.space, .{});
    _ = try h.settle(app.view, &state);
    try testing.expectEqual(motion.Spring.bouncy, state.selection.spring);
    try testing.expectEqual(c.x - a.x, state.selection.value(h.now));
    try h.click("Smooth");
    _ = try h.settle(app.view, &state);
    try testing.expectEqual(motion.Spring.smooth, state.selection.spring);
    try testing.expectEqual(@as(f32, 0), state.selection.value(h.now));
}

test "four choices between frames reach the same final track as four separate frames" {
    for ([_]bool{ true, false }) |enabled| {
        var want: ?motion.Track = null;
        for ([_]u32{ 240, 3 }) |hz| {
            var h: Harness = undefined;
            try h.init(testing.allocator, .{ .size = app.size, .motion = enabled });
            defer h.deinit();
            var state: app.State = .{};
            var r: zui.ui.testing.Replay(app.State) = .{
                .harness = &h,
                .state = &state,
                .view = app.view,
                .steps = &.{
                    .{ .at = ms(5), .do = .{ .click = "Bouncy" } },
                    .{ .at = ms(10), .do = .{ .click = "Smooth" } },
                    .{ .at = ms(15), .do = .{ .click = "Snappy" } },
                    .{ .at = ms(20), .do = .{ .click = "Bouncy" } },
                },
                .schedule = .{ .hz = hz },
            };
            try r.run(ms(100));
            try testing.expectEqual(@as(usize, 2), state.item);
            try testing.expectEqual(want orelse state.selection, state.selection);
            if (!enabled) try testing.expect(!h.ui.needsFrame());
            want = state.selection;
        }
    }
}

test "a throw and immediate catch keep their order even when the handle is built first" {
    var want: ?motion.Track = null;
    for ([_]u32{ 240, 3 }) |hz| {
        var h: Harness = undefined;
        try h.init(testing.allocator, .{ .size = app.size });
        defer h.deinit();
        var state: app.State = .{};
        var r: zui.ui.testing.Replay(app.State) = .{
            .harness = &h,
            .state = &state,
            .view = app.view,
            .steps = &.{
                try replay.Step.parse("5 click Throw puck"),
                try replay.Step.parse("10 press 50 114"),
                try replay.Step.parse("15 release 50 114"),
            },
            .schedule = .{ .hz = hz },
        };
        try r.run(ms(100));
        const caught = state.puck.sample(h.now);
        try testing.expect(caught.value > 0 and caught.value < 10);
        try testing.expectEqual(motion.Next.rest, caught.next);
        try testing.expectEqual(want orelse state.puck, state.puck);
        want = state.puck;
    }
}

fn start(h: *Harness, state: *app.State, options: zui.ui.testing.Options) !void {
    var o = options;
    o.size = app.size;
    try h.init(testing.allocator, o);
    _ = try h.settle(app.view, state);
}

fn play(h: *Harness, state: *app.State, steps: []const replay.Step, at: u64) !void {
    var r: zui.ui.testing.Replay(app.State) = .{ .harness = h, .state = state, .view = app.view, .steps = steps, .schedule = .{ .hz = 144 } };
    try r.run(at);
}

test "golden: at rest, and 73 ms into a reversal, at 1x and 1.5x" {
    for ([_]zui.draw.Scale{ .one, .{ .per120 = 180 } }, [_][2][]const u8{
        .{ "example-motion-rest-1x", "example-motion-reversal-1x" },
        .{ "example-motion-rest-1.5x", "example-motion-reversal-1.5x" },
    }) |scale, names| {
        var h: Harness = undefined;
        var state: app.State = .{};
        try start(&h, &state, .{ .scale = scale });
        defer h.deinit();
        try h.expectGolden(names[0]);
        try reversed(&h, &state, 144, ms(168));
        try h.expectGolden(names[1]);
    }
}

test "golden: the card half way in, the star past its size" {
    const steps = [_]replay.Step{.{ .at = 0, .do = .{ .click = "Play card" } }};
    for ([_]u64{ ms(330), app.star.start + ms(200) }, [_][]const u8{ "example-motion-card", "example-motion-star" }) |at, name| {
        var h: Harness = undefined;
        var state: app.State = .{};
        try start(&h, &state, .{});
        defer h.deinit();
        try play(&h, &state, &steps, at);
        try h.expectGolden(name);
    }
}

test "golden: the light theme, the puck thrown" {
    var h: Harness = undefined;
    var state: app.State = .{};
    try start(&h, &state, .{ .theme = .light, .scale = .{ .per120 = 150 } });
    defer h.deinit();
    try play(&h, &state, &.{.{ .at = 0, .do = .{ .click = "Throw puck" } }}, ms(180));
    try h.expectGolden("example-motion-throw-light-1.25x");
}

test "the puck is dragged, thrown past the end, and comes to rest on it" {
    var h: Harness = undefined;
    var state: app.State = .{};
    try start(&h, &state, .{ .check_every_frame = false }); // the state alone: the goldens check pixels
    defer h.deinit();
    const c = (try h.handle("puck")).center();
    var steps: [8]replay.Step = undefined;
    steps[0] = .{ .at = 0, .do = .{ .press = .{ .x = c[0], .y = c[1] } } };
    for (steps[1..7], 1..) |*step, i| step.* = .{ .at = ms(i * 10), .do = .{ .move = .{ .x = c[0] + @as(f32, @floatFromInt(i * 22)), .y = c[1] + 3 } } };
    steps[7] = .{ .at = ms(70), .do = .{ .release = .{ .x = c[0] + 154, .y = c[1] + 3 } } };
    var r: zui.ui.testing.Replay(app.State) = .{ .harness = &h, .state = &state, .view = app.view, .steps = &steps, .schedule = .{ .hz = 144 } };
    try r.run(ms(60));
    try testing.expectEqual(@as(f32, 132), state.puck.value(h.now)); // in the hand
    var far: f32 = 0;
    for (8..60) |i| {
        try r.run(ms(i * 10));
        far = @max(far, state.puck.value(h.now));
    }
    try testing.expect(far > app.rail_length);
    _ = try h.settle(app.view, &state);
    try testing.expectEqual(@as(f32, app.rail_length), state.puck.value(h.now));
}

test "a card that waits for its star asks for one frame, at its time" {
    var h: Harness = undefined;
    var state: app.State = .{};
    try start(&h, &state, .{ .check_every_frame = false }); // the state alone: the goldens check pixels
    defer h.deinit();
    try play(&h, &state, &.{.{ .at = 0, .do = .{ .click = "Play card" } }}, ms(1200));
    try testing.expect(!h.ui.needsFrame());
    try testing.expectEqual(@as(?u64, state.played.? + app.star.start), h.ui.deadline());
    _ = try h.settle(app.view, &state);
    try testing.expect(h.ui.deadline() == null);
}

test "reducing motion in the middle ends it; allowing it again moves the next thing" {
    var h: Harness = undefined;
    var state: app.State = .{};
    try start(&h, &state, .{ .check_every_frame = false }); // the state alone: the goldens check pixels
    defer h.deinit();
    var r: zui.ui.testing.Replay(app.State) = .{ .harness = &h, .state = &state, .view = app.view, .schedule = .{ .hz = 144 }, .steps = &.{
        .{ .at = 0, .do = .{ .click = "Play card" } },
        .{ .at = ms(5), .do = .{ .click = "Bouncy" } },
        .{ .at = ms(60), .do = .{ .click = "Reduce motion" } },
        .{ .at = ms(300), .do = .{ .click = "Allow motion" } },
        .{ .at = ms(600), .do = .{ .click = "Smooth" } },
    } };
    try r.run(ms(70));
    const end = (try h.button("Bouncy")).rect.x - (try h.button("Smooth")).rect.x;
    try testing.expectEqual(end, state.selection.value(h.now));
    try testing.expect(h.ui.deadline() == null); // nor does the star keep anyone waiting
    try r.run(ms(640));
    const x = state.selection.value(h.now);
    try testing.expect(x > 0 and x < end);
}

test "steady frames allocate nothing with everything moving" {
    var counting: testing.FailingAllocator = .init(testing.allocator, .{});
    var h: Harness = undefined;
    try h.init(counting.allocator(), .{ .size = app.size, .check_every_frame = false });
    defer h.deinit();
    var state: app.State = .{};
    _ = try h.settle(app.view, &state);
    var mark: [2]usize = undefined;
    for (0..600) |i| {
        if (i == 300) mark = .{ counting.alloc_index, counting.resize_index };
        if (i % 31 == 0) try h.click(app.presets[i / 31 % app.presets.len].label);
        if (i % 150 == 10) try h.click("Throw puck");
        if (i % 280 == 20) try h.click("Play card");
        h.advance(std.time.ns_per_s / 144);
        _ = try h.frame(app.view, &state);
    }
    try testing.expectEqual(mark[0], counting.alloc_index);
    try testing.expectEqual(mark[1], counting.resize_index);
}

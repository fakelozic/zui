//! Motion through `Ui`: one small scene (a selection that slides, a knob that is dragged and flung,
//! a card that comes in) played by scripts on many schedules of frames. What an event starts, starts
//! with the event; a frame only ever looks. Every partial frame is checked byte for byte against a
//! whole redraw.

const builtin = @import("builtin");
const std = @import("std");
const draw = @import("draw");
const motion = @import("motion");
const root = @import("root.zig");
const replay = @import("replay.zig");
const testing = std.testing;

const Ui = root.Ui;
const Harness = root.testing.Harness;
const Replay = replay.Replay;
const Step = replay.Step;
const ms = motion.ms;

const names = [_][]const u8{ "Days", "Weeks", "Months", "Years" };

const Scene = struct {
    // Selection.
    item: usize = 0,
    pill: motion.Track = .{ .spring = .snappy, .tolerance = .pixels },
    // A knob on a rail, 0 to 200.
    knob: motion.Track = .{ .spring = .smooth, .tolerance = .pixels },
    grabbed_at: f32 = 0,
    show_knob: bool = true,
    // A card: in from below, then a badge a second later.
    opened: ?u64 = null,
    // What the tests look at.
    builds: usize = 0,
    cancels: usize = 0,

    const card: motion.Part = .{ .length = ms(200) };
    const badge = card.after(ms(1000), ms(100));
    const rail = 200;
};

fn box(ui: *Ui, rect: draw.Rect, color: draw.Color, shadow: bool) void {
    ui.list.element(ui.placeKey()) catch |e| return ui.fail(e);
    ui.list.box(rect, .{ .radius = 6, .fill = color }, if (shadow) .{ .blur = 12, .dy = 4, .color = .rgba(0, 0, 0, 160) } else null) catch |e| ui.fail(e);
}

fn view(ui: *Ui, s: *Scene) void {
    s.builds += 1;
    ui.column(.{ .pad = 16, .gap = 12 });
    defer ui.end();
    {
        ui.row(.{ .gap = 8 });
        defer ui.end();
        for (names, 0..) |name, i| if (ui.button(name, .{ .kind = .plain })) {
            s.item = i;
        };
        if (ui.button("Open", .{})) s.opened = ui.eventTime();
    }
    const at = ui.place(400, 12);
    const x = ui.animate(&s.pill, @floatFromInt(s.item * 90));
    box(ui, .{ .x = at.x + x, .y = at.y, .w = 60, .h = 8 }, ui.theme.focus, true);

    if (s.show_knob) {
        const rail = ui.place(Scene.rail + 24, 32);
        // Where it was at the last build is where the hand took hold of it.
        const knob = ui.handle("knob", .{ .x = rail.x + s.knob.value(ui.time()), .y = rail.y, .w = 24, .h = 24 });
        while (ui.dragged(knob)) |d| switch (d.phase) {
            .grab => {
                s.knob.stop(ui.eventTime());
                s.grabbed_at = s.knob.value(ui.eventTime());
            },
            .move => s.knob.jump(std.math.clamp(s.grabbed_at + d.dx, 0, Scene.rail)) catch unreachable,
            .release => s.knob.fling(d.velocity[0], .{}, ui.eventTime()) catch unreachable,
            .cancel => {
                s.cancels += 1;
                s.knob.to(s.grabbed_at, ui.eventTime()) catch unreachable;
            },
        };
        const k = ui.followWithin(&s.knob, 0, Scene.rail);
        box(ui, .{ .x = rail.x + k.value, .y = rail.y, .w = 24, .h = 24 }, ui.theme.text, true);
    }

    if (s.opened) |origin| {
        const in = ui.progress(Scene.card, origin);
        const pop = ui.progress(Scene.badge, origin);
        const place = ui.place(120, 60);
        box(ui, .{ .x = place.x, .y = place.y + (1 - in) * 24, .w = 120, .h = 48 }, ui.theme.normal.fill, true);
        if (pop > 0) box(ui, .{ .x = place.x + 110 - 8 * pop, .y = place.y - 8 * pop, .w = 16 * pop, .h = 16 * pop }, ui.theme.primary.fill, false);
    }
}

const size = .{ 440, 220 };

/// For tests of the state alone: the pixels are checked by others.
const quick: root.testing.Options = .{ .check_every_frame = false };

/// Plays `steps` to `until` and gives the state it ended in, and the picture if `pixels`.
fn play(steps: []const Step, schedule: replay.Schedule, until: u64, options: root.testing.Options, pixels: ?*std.ArrayList(u32)) !Scene {
    var h: Harness = undefined;
    var o = options;
    o.size = size;
    try h.init(testing.allocator, o);
    defer h.deinit();
    var s: Scene = .{};
    var r: Replay(Scene) = .{ .harness = &h, .state = &s, .view = view, .steps = steps, .schedule = schedule };
    try r.run(until);
    if (pixels) |p| try p.appendSlice(testing.allocator, h.pixels);
    return s;
}

const schedules = [_]replay.Schedule{
    .{ .hz = 240 },
    .{ .hz = 144 },
    .{ .hz = 120 },
    .{ .hz = 90 },
    .{ .hz = 60 },
    .{ .hz = 60, .missed = &.{ .{ ms(1), ms(120) }, .{ ms(130), ms(165) } } },
    .{ .hz = 3 },
};

const reversal = [_]Step{
    .{ .at = 0, .do = .{ .click = "Months" } },
    .{ .at = ms(95), .do = .{ .click = "Days" } },
};

test "a selection reversed at 95 ms is the same track and the same picture at any frame rate" {
    for ([_]u64{ 73, 95, 96, 120, 168, 900 }) |at| {
        var want: std.ArrayList(u32) = .empty;
        defer want.deinit(testing.allocator);
        // Without gliding: it asks whether something moved since the frame before, and at 3 Hz that
        // is another frame.
        const first = try play(&reversal, schedules[0], ms(at), .{ .glide = false }, &want);
        for (schedules[1..]) |schedule| {
            var got: std.ArrayList(u32) = .empty;
            defer got.deinit(testing.allocator);
            const s = try play(&reversal, schedule, ms(at), .{ .glide = false }, &got);
            try testing.expectEqual(first.pill, s.pill);
            try testing.expectEqualSlices(u32, want.items, got.items);
        }
    }
}

test "the reversal starts where the pill was at 95 ms, with its speed, however late the frame" {
    const s = try play(&reversal, .{ .hz = 3 }, ms(300), .{}, null);
    // The same two edits made by hand: 0 ms and 95 ms into the replay.
    var by_hand: motion.Track = .{ .spring = .snappy, .tolerance = .pixels };
    const origin = s.pill.start - ms(95);
    try by_hand.to(180, origin);
    const then = by_hand.sample(origin + ms(95));
    try testing.expect(then.value > 20 and then.velocity > 100);
    try by_hand.to(0, origin + ms(95));
    try testing.expectEqual(by_hand, s.pill);
    const after = s.pill.sample(s.pill.start);
    try testing.expectEqual(then.value, after.value);
    try testing.expectEqual(then.velocity, after.velocity);
}

test "control: a view that uses the frame's time instead of the event's doesn't agree with itself" {
    const Naive = struct {
        fn view(ui: *Ui, s: *Scene) void {
            ui.row(.{});
            defer ui.end();
            for (names, 0..) |name, i| if (ui.button(name, .{})) {
                s.item = i;
            };
            s.pill.to(@floatFromInt(s.item * 90), ui.time()) catch unreachable;
            _ = ui.follow(&s.pill);
        }
    };
    var seen: [2]f32 = undefined;
    for ([_]u32{ 60, 144 }, &seen) |hz, *v| {
        var h: Harness = undefined;
        try h.init(testing.allocator, .{ .size = size, .check_every_frame = false });
        defer h.deinit();
        var s: Scene = .{};
        var r: Replay(Scene) = .{ .harness = &h, .state = &s, .view = Naive.view, .steps = &reversal, .schedule = .{ .hz = hz } };
        try r.run(ms(168));
        v.* = s.pill.value(h.now);
    }
    try testing.expect(@abs(seen[0] - seen[1]) > 1);
}

test "a drag let go flings, turns round at the rail's end, and agrees at every rate" {
    // Grab in the middle, pull 112 px in 80 ms. The last 30 px arrive with the release.
    const y = 16 + 36 + 12 + 12 + 12 + 12;
    const steps = [_]Step{
        .{ .at = ms(10), .do = .{ .press = .{ .x = 28, .y = y } } },
        .{ .at = ms(30), .do = .{ .move = .{ .x = 50, .y = y } } },
        .{ .at = ms(50), .do = .{ .move = .{ .x = 80, .y = y } } },
        .{ .at = ms(70), .do = .{ .move = .{ .x = 110, .y = y } } },
        .{ .at = ms(90), .do = .{ .release = .{ .x = 140, .y = y } } },
    };
    for ([_]u64{ 60, 90, 140, 200, 3000 }) |at| {
        const first = try play(&steps, schedules[0], ms(at), quick, null);
        for (schedules[1..]) |schedule| try testing.expectEqual(first.knob, (try play(&steps, schedule, ms(at), quick, null)).knob);
        const now = first.knob;
        switch (at) {
            60 => try testing.expectEqual(@as(f64, 52), now.target), // in the hand, 80 − 28
            90 => {
                try testing.expectEqual(@as(f32, 112), now.value(ms(90)));
                try testing.expect(now.segment == .decay and now.velocity > 1000);
            },
            140 => try testing.expect(now.segment == .decay or now.segment == .spring),
            200 => try testing.expect(now.segment == .spring and now.target == Scene.rail), // past the end, coming back
            else => try testing.expectEqual(@as(f32, Scene.rail), now.value(std.math.maxInt(u64))),
        }
    }
}

test "one million pointer events leave each drag at its release point or cancelled" {
    const Probe = struct {
        position: [2]f32 = .{ 0, 0 },
        grabs: usize = 0,
        ends: usize = 0,
        cancelled: bool = false,

        fn view(ui: *Ui, s: *@This()) void {
            const handle = ui.handle("probe", .{ .w = 8, .h = 8 });
            while (ui.dragged(handle)) |d| switch (d.phase) {
                .grab => {
                    s.grabs += 1;
                    s.position = .{ d.x, d.y };
                },
                .move => s.position = .{ d.x, d.y },
                .cancel, .release => {
                    s.ends += 1;
                    s.cancelled = d.phase == .cancel;
                },
            };
        }
    };
    var h: Harness = undefined;
    try h.init(testing.allocator, .{ .size = .{ 8, 8 }, .check_every_frame = false });
    defer h.deinit();
    var probe: Probe = .{};
    _ = try h.settle(Probe.view, &probe);
    var prng: std.Random.DefaultPrng = .init(0x7569);
    const r = prng.random();
    for (0..25_000) |i| {
        h.press(4, 4);
        // Wrap the velocity history. Vary how much of it arrives between frames.
        for (0..38) |_| {
            h.advance(ms(r.int(u3)));
            h.move(@floatFromInt(r.int(i8)), @floatFromInt(r.int(i8)));
            if (r.int(u5) == 0) _ = try h.frame(Probe.view, &probe);
        }
        const cancel = r.boolean();
        const end = [2]f32{ @floatFromInt(r.int(i8)), @floatFromInt(r.int(i8)) };
        if (cancel) {
            _ = h.send(.pointer_cancel);
        } else h.release(end[0], end[1]);
        _ = try h.settle(Probe.view, &probe);
        try testing.expectEqual(i + 1, probe.grabs);
        try testing.expectEqual(i + 1, probe.ends);
        try testing.expectEqual(cancel, probe.cancelled);
        if (!cancel) try testing.expectEqual(end, probe.position);
        try testing.expect(h.ui.holds().active == null);
    }
}

test "a drag interrupts a fling, and one taken away by the compositor goes back" {
    var h: Harness = undefined;
    try h.init(testing.allocator, .{ .size = size });
    defer h.deinit();
    var s: Scene = .{};
    _ = try h.settle(view, &s);
    const knob = (try h.handle("knob")).center();
    h.press(knob[0], knob[1]);
    for (1..5) |i| {
        h.advance(ms(8));
        h.move(knob[0] + @as(f32, @floatFromInt(i * 6)), knob[1]);
    }
    h.advance(ms(8));
    h.release(knob[0] + 30, knob[1]);
    _ = try h.frame(view, &s);
    try testing.expect(s.knob.segment == .decay);
    // Catch it on the way: it stops under the pointer.
    h.advance(ms(60));
    _ = try h.frame(view, &s);
    const caught = s.knob.value(h.now);
    try testing.expect(caught > 40);
    const now = (try h.handle("knob")).center();
    h.press(now[0], now[1]);
    const out = try h.frame(view, &s);
    try testing.expectEqual(caught, s.knob.value(h.now));
    try testing.expect(s.knob.segment == .still);
    try testing.expect(!out.animating);
    // Pulled along, then taken away: back to where it was caught, then quiet.
    h.move(now[0] - 30, now[1]);
    _ = try h.frame(view, &s);
    try testing.expectApproxEqAbs(caught - 30, s.knob.value(h.now), 0.001);
    _ = h.send(.pointer_cancel);
    _ = try h.settle(view, &s);
    try testing.expectEqual(@as(usize, 1), s.cancels);
    try testing.expectEqual(caught, s.knob.value(h.now));
    // Let go after holding still: it stays.
    const c = (try h.handle("knob")).center();
    h.press(c[0], c[1]);
    h.advance(ms(16));
    h.move(c[0] + 20, c[1]);
    h.advance(ms(400));
    h.release(c[0] + 20, c[1]);
    _ = try h.settle(view, &s);
    try testing.expectApproxEqAbs(caught + 20, s.knob.value(h.now), 0.001);
    // Escape takes a drag away too.
    h.press(c[0] + 20, c[1]);
    h.move(c[0] + 50, c[1]);
    h.tap(.escape, .{});
    _ = try h.settle(view, &s);
    try testing.expectEqual(@as(usize, 2), s.cancels);
    try testing.expect(h.ui.held() == null);
}

test "motions that overlap share one need: frames until the last rests, then a deadline, then nothing" {
    var h: Harness = undefined;
    try h.init(testing.allocator, .{ .size = size });
    defer h.deinit();
    var s: Scene = .{};
    _ = try h.settle(view, &s);
    try testing.expect(!h.ui.needsFrame() and h.ui.deadline() == null);
    try h.click("Years");
    const origin = h.now + ms(40);
    h.advance(ms(40));
    try h.click("Open");
    // Off the buttons, whose fades would ask for frames too.
    h.move(430, 210);
    var out = try h.frame(view, &s);
    while (h.ui.needs) out = try h.frame(view, &s);
    try testing.expectEqual(origin, s.opened.?);
    try testing.expectEqual(motion.Next.frame, out.next);
    var frames: usize = 0;
    while (h.ui.animating) : (frames += 1) {
        h.advance(ms(8));
        out = try h.frame(view, &s);
    }
    try testing.expect(frames > 20 and frames < 120);
    // Everything rests but the badge, which waits. No frames until then.
    const due = origin + Scene.badge.start;
    try testing.expectEqual(motion.Next{ .at = due }, out.next);
    try testing.expectEqual(@as(?u64, due), h.ui.deadline());
    try testing.expect(!h.ui.needsFrame() and !h.ui.needsFrameAt(due - 1) and h.ui.needsFrameAt(due));
    h.now = due;
    out = try h.frame(view, &s);
    try testing.expectEqual(motion.Next.frame, out.next);
    // A frame 3 s late shows the end, and asks for nothing more.
    h.advance(ms(3000));
    out = try h.frame(view, &s);
    try testing.expect(!out.damage.isEmpty()); // the settled picture is drawn
    try testing.expectEqual(motion.Next.rest, out.next);
    try testing.expect(!h.ui.needsFrameAt(std.math.maxInt(u64)));
    // Looking again draws nothing.
    h.advance(ms(1000));
    out = try h.frame(view, &s);
    try testing.expect(out.damage.isEmpty());
}

test "a thing no longer shown keeps nothing awake" {
    var h: Harness = undefined;
    try h.init(testing.allocator, .{ .size = size });
    defer h.deinit();
    var s: Scene = .{};
    _ = try h.settle(view, &s);
    const c = (try h.handle("knob")).center();
    h.press(c[0], c[1]);
    _ = try h.frame(view, &s);
    try s.knob.throwTo(100, 900, h.now);
    h.advance(ms(16));
    try testing.expect((try h.frame(view, &s)).animating);
    // Gone in the middle of both its motion and its drag.
    s.show_knob = false;
    h.ui.needs = true;
    h.advance(ms(16));
    const out = try h.frame(view, &s);
    try testing.expectEqual(motion.Next.rest, out.next);
    try testing.expect(h.ui.held() == null and !h.ui.needsFrame());
    h.release(c[0], c[1]);
    _ = try h.settle(view, &s);
    // Back again: it is where its motion says, and the old drag isn't there.
    s.show_knob = true;
    h.ui.needs = true;
    _ = try h.settle(view, &s);
    try testing.expectEqual(@as(f32, 100), s.knob.value(h.now));
    try testing.expectEqual(@as(usize, 0), s.cancels);
}

test "damage covers where a thing was and is, its shadow too, at fractional scales" {
    for ([_]u32{ 120, 150, 180, 240 }) |per120| {
        const scale: draw.Scale = .{ .per120 = per120 };
        var h: Harness = undefined;
        try h.init(testing.allocator, .{ .size = size, .scale = scale }); // checks each frame against a whole redraw
        defer h.deinit();
        var s: Scene = .{};
        _ = try h.settle(view, &s);
        try h.click("Years");
        h.move(430, 210);
        _ = try h.settle(view, &s);
        s.item = 0;
        h.ui.needs = true;
        _ = try h.frame(view, &s);
        for (0..12) |_| {
            const from = s.pill.value(h.now);
            h.advance(ms(16));
            h.forget();
            const out = try h.frame(view, &s);
            const now = s.pill.value(h.now);
            const top = 16 + 36 + 12;
            for ([_]f32{ from, now }) |x| {
                // The pill, and where its shadow reaches: 12 px of blur, 4 px down.
                for ([_][2]f32{ .{ 16 + x + 30, top + 4 }, .{ 16 + x + 30, top + 8 + 8 } }) |p| {
                    const dx: i32 = @trunc(p[0] * scale.factor());
                    const dy: i32 = @trunc(p[1] * scale.factor());
                    const covered = for (out.damage.items()) |r| {
                        if (dx >= r.x0 and dx < r.x1 and dy >= r.y0 and dy < r.y1) break true;
                    } else false;
                    try testing.expect(covered);
                }
            }
            // And little else: not the buttons above, nor the rest of the window.
            try testing.expect(out.damage.area() < h.width * h.height / 3);
        }
    }
}

test "invalidating in the middle of a motion draws everything once and moves nothing" {
    var h: Harness = undefined;
    try h.init(testing.allocator, .{ .size = size });
    defer h.deinit();
    var s: Scene = .{};
    _ = try h.settle(view, &s);
    try h.click("Years");
    _ = try h.frame(view, &s);
    _ = try h.frame(view, &s);
    h.advance(ms(50));
    const track = s.pill;
    h.ui.invalidate();
    const out = try h.frame(view, &s);
    try testing.expectEqual(@as(u64, h.width * h.height), out.damage.area());
    try testing.expectEqual(track, s.pill);
}

test "reduced motion: there at once, from the start or in the middle, and back to moving after" {
    var h: Harness = undefined;
    try h.init(testing.allocator, .{ .size = size, .motion = false });
    defer h.deinit();
    var s: Scene = .{};
    _ = try h.settle(view, &s);
    try h.click("Months");
    try h.click("Open");
    var out = try h.frame(view, &s);
    while (h.ui.needs) out = try h.frame(view, &s);
    try testing.expectEqual(@as(f32, 180), s.pill.value(h.now));
    // The badge is there too, without its second of waiting.
    try testing.expectEqual(motion.Next.rest, out.next);
    try testing.expect(h.ui.deadline() == null);

    h.ui.setMotion(true);
    try h.click("Days");
    _ = try h.frame(view, &s);
    _ = try h.frame(view, &s);
    h.advance(ms(40));
    out = try h.frame(view, &s);
    const part = s.pill.value(h.now);
    try testing.expect(out.animating and part < 180 and part > 0);
    // Turned off on the way: the next frame is the last.
    h.ui.setMotion(false);
    try testing.expect(h.ui.needsFrame());
    h.advance(ms(8));
    out = try h.frame(view, &s);
    try testing.expectEqual(@as(f32, 0), s.pill.value(h.now));
    try testing.expectEqual(motion.Next.rest, out.next);
    // A fling with it off is where it would have ended, and inside the rail.
    const c = (try h.handle("knob")).center();
    h.press(c[0], c[1]);
    for (1..4) |i| {
        h.advance(ms(8));
        h.move(c[0] + @as(f32, @floatFromInt(i * 20)), c[1]);
    }
    h.release(c[0] + 60, c[1]);
    out = try h.frame(view, &s);
    try testing.expectEqual(motion.Next.rest, out.next);
    const rest = s.knob.value(h.now);
    try testing.expect(rest == Scene.rail);
}

test "one click is handed out per build, in the order they came, each with its own time" {
    const Log = struct {
        taken: [6]struct { usize, u64 } = undefined,
        len: usize = 0,

        fn view(ui: *Ui, s: *@This()) void {
            ui.row(.{});
            defer ui.end();
            for (names, 0..) |name, i| if (ui.button(name, .{})) {
                s.taken[s.len] = .{ i, ui.eventTime() };
                s.len += 1;
            };
        }
    };
    var h: Harness = undefined;
    try h.init(testing.allocator, .{ .size = .{ 440, 60 } });
    defer h.deinit();
    var s: Log = .{};
    _ = try h.settle(Log.view, &s);
    const t = h.now;
    for ([_][]const u8{ "Years", "Days", "Years", "Weeks" }) |name| {
        try h.click(name);
        h.advance(ms(10));
    }
    for (1..5) |n| {
        try testing.expect(h.ui.needsFrame());
        _ = try h.frame(Log.view, &s);
        try testing.expectEqual(n, s.len);
    }
    try testing.expectEqual(.{ @as(usize, 3), t }, s.taken[0]);
    try testing.expectEqual(.{ @as(usize, 0), t + ms(10) }, s.taken[1]);
    try testing.expectEqual(.{ @as(usize, 3), t + ms(20) }, s.taken[2]);
    try testing.expectEqual(.{ @as(usize, 1), t + ms(30) }, s.taken[3]);
    // An untimed click counts from the frame that takes it.
    const c = (try h.button("Days")).center();
    _ = h.ui.input(.{ .pointer_press = .{ .x = c[0], .y = c[1] } });
    _ = h.ui.input(.{ .pointer_release = .{ .x = c[0], .y = c[1] } });
    h.advance(ms(70));
    _ = try h.frame(Log.view, &s);
    try testing.expectEqual(.{ @as(usize, 0), h.now }, s.taken[4]);
}

test "a key click separates drag moves even when their timestamps are identical" {
    const Log = struct {
        events: [8]u8 = undefined,
        len: usize = 0,

        fn record(s: *@This(), ch: u8) void {
            s.events[s.len] = ch;
            s.len += 1;
        }

        fn view(ui: *Ui, s: *@This()) void {
            ui.column(.{});
            defer ui.end();
            if (ui.button("Go", .{})) s.record('c');
            const handle = ui.handle("knob", ui.place(40, 40));
            while (ui.dragged(handle)) |d| s.record(switch (d.phase) {
                .grab => 'g',
                .move => 'm',
                .release => 'r',
                .cancel => 'x',
            });
        }
    };
    var h: Harness = undefined;
    try h.init(testing.allocator, .{ .motion = false });
    defer h.deinit();
    var s: Log = .{};
    _ = try h.settle(Log.view, &s);
    try h.click("Go");
    const p = (try h.handle("knob")).center();
    h.press(p[0], p[1]);
    h.move(p[0] + 1, p[1]);
    h.tap(.enter, .{});
    h.move(p[0] + 2, p[1]);
    h.release(p[0] + 2, p[1]);
    try h.click("Go");
    _ = try h.settle(Log.view, &s);
    try testing.expectEqualStrings("cgmcmrc", s.events[0..s.len]);
}

test "a handle that never takes its drag holds nothing up" {
    const Deaf = struct {
        clicks: usize = 0,

        fn view(ui: *Ui, s: *@This()) void {
            ui.column(.{});
            defer ui.end();
            _ = ui.handle("deaf", ui.place(40, 40));
            if (ui.button("Go", .{})) s.clicks += 1;
        }
    };
    var h: Harness = undefined;
    try h.init(testing.allocator, .{});
    defer h.deinit();
    var s: Deaf = .{};
    _ = try h.settle(Deaf.view, &s);
    h.press(10, 10);
    h.move(50, 50);
    h.release(50, 50);
    try h.click("Go");
    _ = try h.settle(Deaf.view, &s);
    try testing.expectEqual(@as(usize, 1), s.clicks);
}

test "a view that leaves out dragged for one build is told that the drag is over" {
    const Busy = struct {
        seen: [16]u8 = undefined,
        len: usize = 0,
        busy: bool = false,
        held: bool = false,

        fn view(ui: *Ui, s: *@This()) void {
            const h = ui.handle("knob", ui.place(40, 40));
            s.held = h.held;
            if (s.busy) return;
            while (ui.dragged(h)) |d| {
                s.seen[s.len] = @tagName(d.phase)[0];
                s.len += 1;
            }
        }
    };
    var h: Harness = undefined;
    try h.init(testing.allocator, .{});
    defer h.deinit();
    var s: Busy = .{};
    _ = try h.settle(Busy.view, &s);
    h.press(10, 10);
    h.move(12, 10);
    _ = try h.settle(Busy.view, &s);
    try testing.expectEqualStrings("gm", s.seen[0..s.len]);
    try testing.expect(s.held);
    // No event waits: a build may leave it out and miss nothing.
    s.busy = true;
    h.ui.refresh();
    _ = try h.frame(Busy.view, &s);
    s.busy = false;
    h.move(14, 10);
    _ = try h.settle(Busy.view, &s);
    try testing.expectEqualStrings("gmm", s.seen[0..s.len]);
    // One waits.
    s.busy = true;
    h.move(20, 10);
    _ = try h.settle(Busy.view, &s);
    try testing.expect(!h.ui.needsFrame() and !s.held);
    h.move(25, 10);
    s.busy = false;
    h.ui.refresh();
    _ = try h.settle(Busy.view, &s);
    try testing.expectEqualStrings("gmmc", s.seen[0..s.len]);
    // The release of the lost drag is nobody's, and the next drag is whole.
    h.release(25, 10);
    h.press(10, 10);
    h.release(10, 10);
    _ = try h.settle(Busy.view, &s);
    try testing.expectEqualStrings("gmmcgr", s.seen[0..s.len]);
}

test "a target that is no number is reported, and the track keeps its place" {
    const Bad = struct {
        x: motion.Track = .{ .target = 5 },
        to: f32 = std.math.nan(f32),

        fn view(ui: *Ui, s: *@This()) void {
            _ = ui.animate(&s.x, s.to);
        }
    };
    var h: Harness = undefined;
    try h.init(testing.allocator, .{});
    defer h.deinit();
    var s: Bad = .{};
    if (builtin.mode.runtimeSafety()) try testing.expectError(error.BadMotion, h.frame(Bad.view, &s));
    s.to = 7;
    _ = try h.settle(Bad.view, &s);
    try testing.expectEqual(@as(f32, 7), s.x.value(h.now));
}

test "frames in motion allocate nothing once warm" {
    var failing = testing.FailingAllocator.init(testing.allocator, .{});
    var h: Harness = undefined;
    try h.init(failing.allocator(), .{ .size = size, .check_every_frame = false });
    defer h.deinit();
    var s: Scene = .{};
    _ = try h.settle(view, &s);
    try h.click("Open");
    _ = try h.settle(view, &s);
    var mark: [2]usize = undefined;
    for (0..240) |i| {
        if (i == 60) mark = .{ failing.alloc_index, failing.resize_index };
        if (i % 11 == 0) try h.click(names[i / 11 % names.len]);
        const c = (try h.handle("knob")).center();
        switch (i % 40) {
            5 => h.press(c[0], c[1]),
            6...9 => h.move(c[0] + if (i % 80 < 40) @as(f32, 15) else -15, c[1]),
            10 => h.release(c[0], c[1]),
            else => {},
        }
        h.advance(std.time.ns_per_s / 144);
        _ = try h.frame(view, &s);
    }
    try testing.expectEqual(mark[0], failing.alloc_index);
    try testing.expectEqual(mark[1], failing.resize_index);
}

test "the trace is the same bytes twice, and says what moved and why" {
    var first: [64 * 1024]u8 = undefined;
    var second: [64 * 1024]u8 = undefined;
    var texts: [2][]const u8 = undefined;
    for ([_][]u8{ &first, &second }, &texts) |buf, *text| {
        var h: Harness = undefined;
        try h.init(testing.allocator, .{ .size = size });
        defer h.deinit();
        var s: Scene = .{};
        var w: std.Io.Writer = .fixed(buf);
        var trace: replay.Trace = .init(&w, &.{
            .{ .name = "pill", .what = .{ .track = &s.pill } },
            .{ .name = "badge", .what = .{ .part = .{ .part = Scene.badge, .started = &s.opened } } },
        });
        var r: Replay(Scene) = .{ .harness = &h, .state = &s, .view = view, .steps = &.{
            .{ .at = 0, .do = .{ .click = "Months" } },
            .{ .at = ms(10), .do = .{ .click = "Open" } },
            .{ .at = ms(95), .do = .{ .click = "Days" } },
        }, .schedule = .{ .hz = 144 }, .trace = &trace };
        try r.run(ms(1200));
        try trace.finish(&r);
        text.* = w.buffered();
    }
    try testing.expectEqualStrings(texts[0], texts[1]);
    const doc = try std.json.parseFromSlice(std.json.Value, testing.allocator, texts[0], .{});
    defer doc.deinit();
    const top = doc.value.object;
    try testing.expectEqual(@as(i64, replay.Trace.schema), top.get("schema").?.integer);
    var events: usize = 0;
    var waits: usize = 0;
    var by_deadline: usize = 0;
    var last: i64 = 0;
    for (top.get("log").?.array.items) |entry| {
        const e = entry.object;
        const at = e.get("t_ns").?.integer;
        try testing.expect(at >= last); // chronological
        last = at;
        if (e.get("event")) |_| {
            events += 1;
            try testing.expectEqualStrings("button", e.get("widget").?.object.get("role").?.string);
            continue;
        }
        for (e.get("because").?.array.items) |b| if (std.mem.eql(u8, b.string, "deadline")) {
            by_deadline += 1;
        };
        if (std.mem.eql(u8, e.get("next").?.string, "at")) {
            waits += 1;
            try testing.expectEqual(@as(i64, 1_210_000_000), e.get("next_ns").?.integer);
        }
        try testing.expectEqual(@as(usize, 2), e.get("motion").?.array.items.len);
    }
    try testing.expectEqual(@as(usize, 3), events);
    try testing.expect(waits >= 1);
    try testing.expectEqual(@as(usize, 0), by_deadline); // it comes at 1210 ms
    try testing.expect(!top.get("idle").?.bool);
}

test "steps out of order are refused" {
    try testing.expectError(error.BadOrder, play(&.{ .{ .at = 5, .do = .cancel }, .{ .at = 4, .do = .cancel } }, .{}, ms(10), .{}, null));
}

const Slider = struct { y: motion.Track = .{ .spring = .smooth, .tolerance = .pixels }, started: bool = false };

fn slider(ui: *Ui, s: *Slider) void {
    if (!s.started) {
        s.started = true;
        s.y.to(8, ui.time()) catch unreachable;
    }
    const y = 20 + ui.follow(&s.y).value;
    ui.list.element(1) catch |e| ui.fail(e);
    ui.list.box(.{ .x = 20, .y = y, .w = 200, .h = 60 }, .{ .fill = ui.theme.normal.fill, .radius = 8 }, .{ .blur = 12, .color = draw.Color.black.withAlpha(0.4) }) catch |e| ui.fail(e);
    ui.list.text(.{ .bounds = .{ .x = 30, .y = y + 8, .w = 160, .h = 24 }, .x = 30, .baseline = y + 25, .face = 0, .size = 14, .color = ui.theme.text }, "Settings") catch |e| ui.fail(e);
}

test "a card that eases to its place glides in every frame, and is sharp in the one that ends it" {
    for ([_]draw.Scale{ .one, .{ .per120 = 150 }, .{ .per120 = 240 } }) |scale| {
        var h: Harness = undefined;
        try h.init(testing.allocator, .{ .size = size, .scale = scale });
        defer h.deinit();
        var s: Slider = .{};
        var before: std.ArrayList(u32) = .empty;
        defer before.deinit(testing.allocator);
        var glided: usize = 0;
        var stood: usize = 0;
        for (0..400) |i| {
            const out = try h.frame(slider, &s);
            const text = h.ui.list.commands.items[1].text;
            try testing.expectEqual(text.moving, h.ui.list.commands.items[0].box.moving);
            if (!out.animating) {
                try testing.expect(!text.moving);
                break;
            }
            // Once it is where it will rest, its shadow rests with it, and only the number goes on a little.
            if (i > 0 and text.moving and std.mem.eql(u32, before.items, h.pixels)) stood += 1;
            glided += @intFromBool(text.moving);
            before.clearRetainingCapacity();
            try before.appendSlice(testing.allocator, h.pixels);
            h.advance(std.time.ns_per_s / 144);
        } else return error.TestUnexpectedResult;
        try testing.expect(glided > 15);
        try testing.expect(stood <= 3);
        // At rest: the pixels of a card that never moved.
        var still: Harness = undefined;
        try still.init(testing.allocator, .{ .size = size, .scale = scale, .motion = false });
        defer still.deinit();
        var there: Slider = .{};
        _ = try still.frame(slider, &there);
        try testing.expectEqualSlices(u32, still.pixels, h.pixels);
    }
}

test "a held tween builds once at its deadline instead of polling for frames" {
    const View = struct {
        fn show(ui: *Ui, t: *motion.Track) void {
            const x = ui.follow(t).value;
            box(ui, .{ .x = 8 + x, .y = 2, .w = 10, .h = 10 }, ui.theme.focus, false);
        }
    };
    var h: Harness = undefined;
    try h.init(testing.allocator, .{ .size = .{ 64, 32 } });
    defer h.deinit();
    var t: motion.Track = .{};
    const due = h.now + ms(2000);
    try t.tween(30, ms(2000), .hold, h.now);
    const first = try h.frame(View.show, &t);
    try testing.expectEqual(motion.Next{ .at = due }, first.next);
    try testing.expect(!h.ui.needsFrameAt(due - 1) and h.ui.needsFrameAt(due));
    try testing.expectEqual(@as(usize, 1), try h.settle(View.show, &t));
    try testing.expectEqual(due, h.now);
    try testing.expectEqual(@as(f32, 30), t.value(h.now));
    try testing.expect(!h.ui.needsFrame() and h.ui.deadline() == null);
}

test "a list held still past its end comes back when let go, at once with reduced motion" {
    const View = struct {
        fn show(ui: *Ui, t: *motion.Track) void {
            _ = ui.followWithin(t, 0, 300);
        }
    };
    for ([_]bool{ true, false }) |moves| for ([_]f64{ -40, 340 }) |place| {
        var h: Harness = undefined;
        try h.init(testing.allocator, .{ .size = .{ 64, 32 } });
        defer h.deinit();
        h.ui.setMotion(moves);
        var t = try motion.Track.init(place, .{ .tolerance = .pixels });
        var grip: motion.Grip = .{};
        grip.add(0, 50);
        grip.add(ms(20), @floatCast(place));
        // The hand stood still for 180 ms.
        const speed = grip.velocity(ms(200));
        try testing.expectEqual(0, speed);
        try t.fling(speed, .{}, h.now);
        _ = try h.frame(View.show, &t);
        const builds = try h.settle(View.show, &t);
        try testing.expectEqual(@as(f32, if (place < 0) 0 else 300), t.value(h.now));
        try testing.expectEqual(moves, builds > 0);
    };
}

/// A panel of every kind of thing, in a container of each kind, all of it `seen` as much.
const Panel = struct {
    seen: f32 = 1,
    kind: enum { column, flex, place } = .column,
    on: bool = true,
    share: f32 = 0.4,
    place: motion.Tracks(draw.Rect) = motion.Tracks(draw.Rect).init(.{ .x = 20, .y = 20, .w = 200, .h = 160 }, .{ .tolerance = .pixels }) catch unreachable,
    to: draw.Rect = .{ .x = 20, .y = 20, .w = 200, .h = 160 },

    fn view(ui: *Ui, s: *Panel) void {
        switch (s.kind) {
            .column => ui.column(.{ .pad = 12, .gap = 8, .opacity = s.seen }),
            .flex => ui.flex(.{ .pad = 12, .gap = 8, .opacity = s.seen, .w = .fixed(260), .surface = .{ .style = .{ .radius = 12, .fill = ui.theme.normal.fill } } }),
            .place => ui.columnAt("panel", .{ .x = 0, .y = 0, .w = 300, .h = 300 }, .{ .pad = 12, .gap = 8, .opacity = s.seen }),
        }
        {
            defer ui.end();
            ui.heading("Panel");
            {
                // Half seen in something half seen is a quarter.
                ui.row(.{ .gap = 8, .opacity = 0.5 });
                defer ui.end();
                _ = ui.button("Save", .{ .kind = .primary });
            }
            _ = ui.toggle("On", &s.on);
            ui.label("Words", .{});
        }
    }

    fn moving(ui: *Ui, s: *Panel) void {
        const r = ui.animateAll(&s.place, s.to);
        box(ui, r, ui.theme.focus, true);
    }
};

/// How opaque each thing in the list is, one after the other.
fn opacities(h: *Harness, out: *[64]f32) []f32 {
    var n: usize = 0;
    for (h.ui.list.commands.items) |*cmd| switch (cmd.*) {
        .box => |*b| {
            out[n] = b.style.fill.a;
            out[n + 1] = b.style.border.color.a;
            out[n + 2] = if (b.shadow) |s| s.color.a else 0;
            n += 3;
        },
        .text => |t| {
            out[n] = t.color.a;
            n += 1;
        },
        else => {},
    };
    return out[0..n];
}

test "a container that is half seen has everything in it half seen, and what comes after it whole" {
    for (std.enums.values(@FieldType(Panel, "kind"))) |kind| {
        var h: Harness = undefined;
        try h.init(testing.allocator, .{ .size = .{ 320, 320 } });
        defer h.deinit();
        var s: Panel = .{ .kind = kind };
        _ = try h.frame(Panel.view, &s);
        var a: [64]f32 = undefined;
        var b: [64]f32 = undefined;
        const whole = opacities(&h, &a);
        try testing.expect(whole.len > 10);
        s.seen = 0.5;
        // The harness compares each partial picture with a whole one.
        _ = try h.frame(Panel.view, &s);
        for (whole, opacities(&h, &b)) |x, y| try testing.expectApproxEqAbs(x / 2, y, 1e-6);
        try testing.expectEqual(1, h.ui.list.opacity);
        // Gone for the eye, and there for the layout: a click still finds it.
        s.seen = 0;
        _ = try h.frame(Panel.view, &s);
        try testing.expectEqual(0, opacities(&h, &b).len);
        try h.clickToggle("On");
        _ = try h.frame(Panel.view, &s);
        try testing.expect(!s.on);
        // What isn't a number is nothing, and doesn't last.
        s.seen = std.math.nan(f32);
        _ = try h.frame(Panel.view, &s);
        s.seen = 7;
        s.on = true;
        for (0..20) |_| {
            h.advance(50 * std.time.ns_per_ms);
            _ = try h.frame(Panel.view, &s);
        }
        for (opacities(&h, &b)) |y| try testing.expect(y <= 1);
    }
}

test "a rectangle on its way to one place turns to another with the speed it has, at any frame rate" {
    var want: ?motion.Tracks(draw.Rect) = null;
    for ([_]u32{ 60, 144 }) |hz| {
        var h: Harness = undefined;
        try h.init(testing.allocator, .{ .size = .{ 640, 480 } });
        defer h.deinit();
        var s: Panel = .{};
        const start = h.now;
        _ = try h.frame(Panel.moving, &s);
        s.to = .{ .x = 300, .y = 200, .w = 80, .h = 80 };
        h.ui.needs = true;
        var turned = false;
        while (h.now < start + 400 * std.time.ns_per_ms) {
            _ = try h.frame(Panel.moving, &s);
            h.now += std.time.ns_per_s / hz;
            if (!turned and h.now >= start + 100 * std.time.ns_per_ms) {
                turned = true;
                h.now = start + 100 * std.time.ns_per_ms;
                s.to = .{ .x = 20, .y = 240, .w = 200, .h = 40 };
            }
        }
        h.now = start + 400 * std.time.ns_per_ms;
        _ = try h.frame(Panel.moving, &s);
        if (want) |w| try testing.expectEqual(w, s.place);
        want = s.place;
        h.ui.setMotion(false);
        try testing.expect(!(try h.frame(Panel.moving, &s)).animating);
        try testing.expectEqual(s.to, s.place.end());
    }
}

/// Light that runs over an empty place for half of each second, and waits for the other half.
const Shine = struct {
    began: u64 = 0,
    builds: u32 = 0,
    at: f32 = 0,

    const run: motion.Part = .{ .length = ms(500), .curve = .linear };

    fn view(ui: *Ui, s: *Shine) void {
        s.builds += 1;
        s.at = ui.progress(run, ui.round(s.began, ms(1000)));
        box(ui, .{ .x = 20 + 200 * s.at, .y = 20, .w = 40, .h = 40 }, ui.theme.focus, false);
    }
};

test "what comes round again is drawn while it moves, sleeps until the next round, and stands still with less motion" {
    var h: Harness = undefined;
    try h.init(testing.allocator, .{});
    defer h.deinit();
    var s: Shine = .{ .began = h.now };
    const began = h.now;
    for (0..3) |n| {
        h.now = began + n * ms(1000) + ms(250);
        try testing.expect((try h.frame(Shine.view, &s)).animating);
        try testing.expectApproxEqAbs(0.5, s.at, 1e-4);
        h.now = began + n * ms(1000) + ms(700);
        const out = try h.frame(Shine.view, &s);
        try testing.expect(!out.animating);
        try testing.expectEqual(1, s.at);
        try testing.expectEqual(began + (n + 1) * ms(1000), h.ui.deadline().?);
    }
    h.ui.setMotion(false);
    _ = try h.frame(Shine.view, &s);
    try testing.expectEqual(1, s.at);
    try testing.expectEqual(null, h.ui.deadline());
}

/// A card that moves, and a knob that is dragged meanwhile.
const Dragging = struct {
    y: motion.Track = .{ .spring = .smooth, .tolerance = .pixels },
    target: f32 = 0,
    hand: f32 = 0,
    const card_key = 77;

    fn view(ui: *Ui, s: *Dragging) void {
        const y = 20 + ui.animate(&s.y, s.target);
        ui.list.element(card_key) catch |e| return ui.fail(e);
        ui.list.box(.{ .x = 20, .y = y, .w = 120, .h = 30 }, .{ .radius = 8, .fill = .white }, null) catch |e| ui.fail(e);
        while (ui.dragged(ui.handle("knob", .{ .x = 200, .y = 10, .w = 100, .h = 150 }))) |d| s.hand = d.dy;
    }

    fn painted(h: *const Harness) f32 {
        var groups = h.ui.list.groups();
        while (groups.next()) |g| if (g.key == card_key) for (h.ui.list.commands.items[g.first..g.end]) |*c| switch (c.*) {
            .box => |b| return if (b.moving) b.rect.y else @round(b.rect.y),
            else => {},
        };
        unreachable;
    }
};

test "what moves goes as evenly while something else is dragged" {
    for ([_]u64{ 60, 144, 240 }) |hz| for ([_]bool{ false, true }) |drag| {
        var h: Harness = undefined;
        try h.init(testing.allocator, .{ .size = .{ 320, 200 }, .check_every_frame = false });
        defer h.deinit();
        var s: Dragging = .{};
        h.move(250, 50);
        if (drag) h.press(250, 50);
        _ = try h.settle(Dragging.view, &s);
        s.target = 60;
        h.ui.refresh();
        var was: ?f32 = null;
        var meant: f32 = 0;
        for (0..hz) |i| {
            h.advance(std.time.ns_per_s / hz);
            if (drag) h.move(250, 50 + @as(f32, @floatFromInt(i % 90)));
            for (0..h.ui.buildLimit()) |_| {
                _ = try h.frame(Dragging.view, &s);
                if (!h.ui.needs) break;
            }
            const at = Dragging.painted(&h);
            const right = 20 + s.y.value(h.now);
            // The first and the last picture are on whole pixels: between them each step is as long as it should be.
            if (s.y.sample(h.now).next == .rest) break;
            if (i > 1) if (was) |w| try testing.expectApproxEqAbs(right - meant, at - w, 0.25);
            was = at;
            meant = right;
        }
    };
}

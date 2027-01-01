//! The widget layer's tests: the button's interaction (pointer, keyboard, cancelling, single
//! activation), identity, idle, fades, damage, memory and pictures, all through the headless
//! harness with the real view, layout, damage and CPU canvas. Every frame is also checked byte
//! for byte against a whole redraw (`Harness.check_every_frame`).

const std = @import("std");
const draw = @import("draw");
const text = @import("text");
const root = @import("root.zig");
const testing = std.testing;

const Ui = root.Ui;
const Harness = root.testing.Harness;
const ms = std.time.ns_per_ms;

/// The counter of PLAN.md §4.2.
const Counter = struct { count: u32 = 0 };

fn counterView(ui: *Ui, s: *Counter) void {
    ui.column(.{ .pad = 16, .gap = 10 });
    defer ui.end();
    ui.heading("Counter");
    ui.label("Count: {d}", .{s.count});
    if (ui.button("Add one", .{ .kind = .primary })) s.count += 1;
}

/// Two buttons and a disabled one, for focus order.
const Pair = struct {
    adds: u32 = 0,
    resets: u32 = 0,
    locked: u32 = 0,
    show_reset: bool = true,
};

fn pairView(ui: *Ui, s: *Pair) void {
    ui.column(.{ .pad = 16, .gap = 8 });
    defer ui.end();
    if (ui.button("Add", .{ .kind = .primary })) s.adds += 1;
    if (ui.button("Locked", .{ .enabled = false })) s.locked += 1;
    if (s.show_reset) if (ui.button("Reset", .{})) {
        s.resets += 1;
    };
}

fn start(h: *Harness, options: root.testing.Options) !void {
    try h.init(testing.allocator, options);
}

test "a click on the button activates it once" {
    var h: Harness = undefined;
    try start(&h, .{});
    defer h.deinit();
    var s: Counter = .{};
    _ = try h.settle(counterView, &s);
    try h.click("Add one");
    try testing.expect(h.ui.needsFrame());
    _ = try h.frame(counterView, &s);
    try testing.expectEqual(@as(u32, 1), s.count);
    _ = try h.settle(counterView, &s);
    try testing.expectEqual(@as(u32, 1), s.count);
    try h.click("Add one");
    _ = try h.settle(counterView, &s);
    try testing.expectEqual(@as(u32, 2), s.count);
}

test "a resized harness builds at the new size and draws it whole" {
    var h: Harness = undefined;
    try start(&h, .{ .size = .{ 200, 120 } });
    defer h.deinit();
    var s: Counter = .{};
    _ = try h.settle(counterView, &s);
    try h.resize(.{ 320, 180 });
    try testing.expect(h.ui.needsFrame());
    _ = try h.frame(counterView, &s);
    try testing.expectEqual(@as(usize, 320), h.width);
    try testing.expectEqual(@as(usize, 180), h.height);
    try testing.expectEqual(@as(u32, 320), h.ui.info.size[0]);
    // Every pixel was drawn again: the frame equals a whole redraw (the harness checks this
    // after each frame), and the button still answers at its place in the new size.
    try h.expectFullRedraw();
    try h.click("Add one");
    _ = try h.settle(counterView, &s);
    try testing.expectEqual(@as(u32, 1), s.count);
}

test "two clicks before a frame activate twice, one per frame" {
    var h: Harness = undefined;
    try start(&h, .{});
    defer h.deinit();
    var s: Counter = .{};
    _ = try h.settle(counterView, &s);
    try h.click("Add one");
    try h.click("Add one");
    _ = try h.frame(counterView, &s);
    try testing.expectEqual(@as(u32, 1), s.count);
    try testing.expect(h.ui.needs); // the second waits for the next frame
    _ = try h.frame(counterView, &s);
    try testing.expectEqual(@as(u32, 2), s.count);
    _ = try h.settle(counterView, &s);
    try testing.expectEqual(@as(u32, 2), s.count);
}

test "a press dragged off the button and released there cancels" {
    var h: Harness = undefined;
    try start(&h, .{});
    defer h.deinit();
    var s: Counter = .{};
    _ = try h.settle(counterView, &s);
    const b = try h.button("Add one");
    const c = b.center();
    h.move(c[0], c[1]);
    h.press(c[0], c[1]);
    _ = try h.settle(counterView, &s);
    try testing.expect((try h.button("Add one")).pressed);
    // Off the button: no longer shown pressed, but the press is still held.
    h.move(c[0], b.rect.bottom() + 40);
    _ = try h.settle(counterView, &s);
    const off = try h.button("Add one");
    try testing.expect(!off.pressed and !off.hovered);
    // Back on: pressed again.
    h.move(c[0], c[1]);
    _ = try h.settle(counterView, &s);
    try testing.expect((try h.button("Add one")).pressed);
    h.move(c[0], b.rect.bottom() + 40);
    h.release(c[0], b.rect.bottom() + 40);
    _ = try h.settle(counterView, &s);
    try testing.expectEqual(@as(u32, 0), s.count);
    try testing.expect(!(try h.button("Add one")).pressed);
}

test "a press that began elsewhere doesn't activate on release over the button" {
    var h: Harness = undefined;
    try start(&h, .{});
    defer h.deinit();
    var s: Counter = .{};
    _ = try h.settle(counterView, &s);
    const c = (try h.button("Add one")).center();
    h.press(300, 190);
    h.move(c[0], c[1]);
    _ = try h.settle(counterView, &s);
    try testing.expect(!(try h.button("Add one")).pressed);
    h.release(c[0], c[1]);
    _ = try h.settle(counterView, &s);
    try testing.expectEqual(@as(u32, 0), s.count);
}

test "a cancelled press or Escape activates nothing" {
    var h: Harness = undefined;
    try start(&h, .{});
    defer h.deinit();
    var s: Counter = .{};
    _ = try h.settle(counterView, &s);
    const c = (try h.button("Add one")).center();
    h.move(c[0], c[1]);
    h.press(c[0], c[1]);
    _ = h.send(.pointer_cancel); // the compositor took the press (a window move)
    h.release(c[0], c[1]);
    _ = try h.settle(counterView, &s);
    try testing.expectEqual(@as(u32, 0), s.count);

    h.move(c[0], c[1]);
    h.press(c[0], c[1]);
    h.tap(.escape, .{});
    h.release(c[0], c[1]);
    _ = try h.settle(counterView, &s);
    try testing.expectEqual(@as(u32, 0), s.count);
}

test "the right button doesn't click" {
    var h: Harness = undefined;
    try start(&h, .{});
    defer h.deinit();
    var s: Counter = .{};
    _ = try h.settle(counterView, &s);
    const c = (try h.button("Add one")).center();
    _ = h.send(.{ .pointer_press = .{ .x = c[0], .y = c[1], .button = .right } });
    _ = h.send(.{ .pointer_release = .{ .x = c[0], .y = c[1], .button = .right } });
    _ = try h.settle(counterView, &s);
    try testing.expectEqual(@as(u32, 0), s.count);
}

test "a click before the first frame lands on nothing" {
    var h: Harness = undefined;
    try start(&h, .{});
    defer h.deinit();
    var s: Counter = .{};
    h.move(60, 90);
    h.press(60, 90);
    h.release(60, 90);
    _ = try h.settle(counterView, &s);
    try testing.expectEqual(@as(u32, 0), s.count);
}

test "Tab focuses, Enter activates once, its repeat never" {
    var h: Harness = undefined;
    try start(&h, .{});
    defer h.deinit();
    var s: Counter = .{};
    _ = try h.settle(counterView, &s);
    try testing.expect(h.ui.focused() == null);
    h.tap(.tab, .{});
    _ = try h.settle(counterView, &s);
    try testing.expect((try h.button("Add one")).focused);
    try testing.expect(h.ui.focus_visible);
    h.key(.enter, true, .{});
    _ = h.send(.{ .key = .{ .key = .enter, .down = true, .repeat = true } });
    h.key(.enter, false, .{});
    _ = try h.settle(counterView, &s);
    try testing.expectEqual(@as(u32, 1), s.count);
}

test "Space presses the focused button and activates on release" {
    var h: Harness = undefined;
    try start(&h, .{});
    defer h.deinit();
    var s: Counter = .{};
    _ = try h.settle(counterView, &s);
    h.tap(.tab, .{});
    h.key(.space, true, .{});
    _ = try h.settle(counterView, &s);
    try testing.expect((try h.button("Add one")).pressed);
    try testing.expectEqual(@as(u32, 0), s.count);
    _ = h.send(.{ .key = .{ .key = .space, .down = true, .repeat = true } });
    h.key(.space, false, .{});
    _ = try h.settle(counterView, &s);
    try testing.expectEqual(@as(u32, 1), s.count);
    try testing.expect(!(try h.button("Add one")).pressed);
}

test "Space is cancelled by Escape, by Tab away, and by the window losing focus" {
    var h: Harness = undefined;
    try start(&h, .{});
    defer h.deinit();
    var s: Pair = .{};
    _ = try h.settle(pairView, &s);
    h.tap(.tab, .{});
    h.key(.space, true, .{});
    h.tap(.escape, .{});
    h.key(.space, false, .{});
    h.key(.space, true, .{});
    h.tap(.tab, .{}); // to Reset
    h.key(.space, false, .{});
    h.tap(.tab, .{ .shift = true }); // back to Add
    h.key(.space, true, .{});
    _ = h.send(.{ .window_focus = false });
    _ = h.send(.{ .window_focus = true });
    h.key(.space, false, .{});
    _ = try h.settle(pairView, &s);
    try testing.expectEqual(@as(u32, 0), s.adds);
    try testing.expectEqual(@as(u32, 0), s.resets);
}

test "Tab skips the disabled button and wraps both ways" {
    var h: Harness = undefined;
    try start(&h, .{});
    defer h.deinit();
    var s: Pair = .{};
    _ = try h.settle(pairView, &s);
    h.tap(.tab, .{});
    try testing.expect((try h.button("Add")).focused);
    h.tap(.tab, .{});
    try testing.expect((try h.button("Reset")).focused);
    h.tap(.tab, .{});
    try testing.expect((try h.button("Add")).focused);
    h.tap(.tab, .{ .shift = true });
    try testing.expect((try h.button("Reset")).focused);
    // Ctrl+Tab belongs to the app (tabs), not to focus.
    h.tap(.tab, .{ .ctrl = true });
    try testing.expect((try h.button("Reset")).focused);
}

test "a disabled button never activates and takes no focus from a click" {
    var h: Harness = undefined;
    try start(&h, .{});
    defer h.deinit();
    var s: Pair = .{};
    _ = try h.settle(pairView, &s);
    try h.click("Locked");
    _ = try h.settle(pairView, &s);
    const n = try h.button("Locked");
    try testing.expect(!n.enabled and !n.focused and !n.pressed and !n.hovered);
    try testing.expectEqual(@as(u32, 0), s.locked);
}

test "a click focuses without the ring; the keyboard shows it; losing the window hides it" {
    var h: Harness = undefined;
    try start(&h, .{});
    defer h.deinit();
    var s: Pair = .{};
    _ = try h.settle(pairView, &s);
    try h.click("Reset");
    _ = try h.settle(pairView, &s);
    try testing.expect((try h.button("Reset")).focused);
    try testing.expect(!h.ui.focus_visible);
    h.tap(.tab, .{ .shift = true });
    try testing.expect(h.ui.focus_visible);
    try testing.expect((try h.button("Add")).focused);
    _ = h.send(.{ .window_focus = false });
    try testing.expect(h.ui.needsFrame());
    _ = try h.settle(pairView, &s);
    _ = h.send(.{ .window_focus = true });
    _ = try h.settle(pairView, &s);
    try testing.expect((try h.button("Add")).focused);
}

test "when the focused button goes, focus moves to the next one" {
    var h: Harness = undefined;
    try start(&h, .{});
    defer h.deinit();
    var s: Pair = .{};
    _ = try h.settle(pairView, &s);
    h.tap(.tab, .{ .shift = true }); // Reset
    _ = try h.settle(pairView, &s);
    s.show_reset = false;
    h.ui.invalidate();
    _ = try h.settle(pairView, &s);
    try testing.expect((try h.button("Add")).focused);
    // Pressed when it went: the press is dropped with it.
    s.show_reset = true;
    h.ui.invalidate();
    _ = try h.settle(pairView, &s);
    const c = (try h.button("Reset")).center();
    h.move(c[0], c[1]);
    h.press(c[0], c[1]);
    s.show_reset = false;
    _ = try h.settle(pairView, &s);
    try testing.expect(h.ui.active == null);
    s.show_reset = true;
    h.release(c[0], c[1]);
    _ = try h.settle(pairView, &s);
    try testing.expectEqual(@as(u32, 0), s.resets);
}

/// A play button whose label changes: with a key it keeps its state.
const Player = struct {
    playing: bool = false,
    keyed: bool = true,
    toggles: u32 = 0,
};

fn playerView(ui: *Ui, s: *Player) void {
    ui.column(.{ .pad = 16 });
    defer ui.end();
    const label = if (s.playing) "Pause" else "Play";
    if (ui.button(label, .{ .key = if (s.keyed) "play" else null })) {
        s.playing = !s.playing;
        s.toggles += 1;
    }
}

test "a keyed button keeps its focus when its label changes" {
    var h: Harness = undefined;
    try start(&h, .{});
    defer h.deinit();
    var s: Player = .{};
    _ = try h.settle(playerView, &s);
    h.tap(.tab, .{});
    h.tap(.enter, .{});
    _ = try h.settle(playerView, &s);
    try testing.expect(s.playing);
    try testing.expect((try h.button("Pause")).focused);
    h.tap(.enter, .{});
    _ = try h.settle(playerView, &s);
    try testing.expect(!s.playing);
    try testing.expectEqual(@as(u32, 2), s.toggles);
}

test "without a key, a new label is a new button" {
    var h: Harness = undefined;
    try start(&h, .{});
    defer h.deinit();
    var s: Player = .{ .keyed = false };
    _ = try h.settle(playerView, &s);
    const play = (try h.button("Play")).id;
    h.tap(.tab, .{});
    h.tap(.enter, .{});
    _ = try h.settle(playerView, &s);
    const pause = try h.button("Pause");
    try testing.expect(pause.id != play);
    // Focus followed to the only button left, as when any focused widget goes.
    try testing.expect(pause.focused);
}

/// Rows with the same labels, told apart by scope.
const List = struct { removed: [3]u32 = @splat(0), scoped: bool = true };

fn listView(ui: *Ui, s: *List) void {
    ui.column(.{ .pad = 8, .gap = 4 });
    defer ui.end();
    for (0..3) |i| {
        if (s.scoped) ui.scope(@as(u32, @intCast(i)));
        defer if (s.scoped) ui.end();
        if (ui.button("Remove", .{ .kind = .plain })) s.removed[i] += 1;
    }
}

test "scopes tell buttons with one label apart; without them the duplicate is an error" {
    var h: Harness = undefined;
    try start(&h, .{});
    defer h.deinit();
    var s: List = .{};
    _ = try h.settle(listView, &s);
    // Three buttons share the label: a query by label can't pick one.
    try testing.expectError(error.NotFound, h.button("Remove"));
    const second = h.ui.states.items[1];
    h.move(second.rect.x + 4, second.rect.y + 4);
    h.press(second.rect.x + 4, second.rect.y + 4);
    h.release(second.rect.x + 4, second.rect.y + 4);
    _ = try h.settle(listView, &s);
    try testing.expectEqual([3]u32{ 0, 1, 0 }, s.removed);

    s.scoped = false;
    h.ui.invalidate();
    try testing.expectError(error.DuplicateId, h.frame(listView, &s));
    try testing.expectEqualStrings("Remove", h.ui.duplicate());
}

test "an unclosed container is reported" {
    var h: Harness = undefined;
    try start(&h, .{});
    defer h.deinit();
    var s: Counter = .{};
    const Bad = struct {
        fn view(ui: *Ui, _: *Counter) void {
            ui.column(.{});
            ui.heading("Open");
        }
    };
    try testing.expectError(error.Unbalanced, h.frame(Bad.view, &s));
    // The next good frame draws everything again.
    _ = try h.frame(counterView, &s);
    try testing.expect(h.damage.area() == h.width * h.height);
}

test "idle: moving over nothing, or within the same button, needs no frame" {
    var h: Harness = undefined;
    try start(&h, .{});
    defer h.deinit();
    var s: Counter = .{};
    _ = try h.settle(counterView, &s);
    try testing.expect(!h.ui.needsFrame());
    try testing.expect(!h.send(.{ .pointer_move = .{ .x = 300, .y = 10 } }));
    try testing.expect(!h.send(.{ .pointer_move = .{ .x = 290, .y = 190 } }));
    try testing.expect(!h.send(.pointer_leave));
    const b = try h.button("Add one");
    try testing.expect(h.send(.{ .pointer_move = .{ .x = b.rect.x + 2, .y = b.rect.y + 2 } }));
    _ = try h.settle(counterView, &s);
    try testing.expect(!h.send(.{ .pointer_move = .{ .x = b.rect.x + 10, .y = b.rect.y + 5 } }));
    try testing.expect(!h.ui.needsFrame());
    // A settled frame changes no pixel.
    h.ui.needs = true;
    _ = try h.frame(counterView, &s);
    try testing.expect(h.damage.isEmpty());
}

test "hover fades in and out, then stops asking for frames" {
    var h: Harness = undefined;
    try start(&h, .{});
    defer h.deinit();
    var s: Counter = .{};
    _ = try h.settle(counterView, &s);
    const b = try h.button("Add one");
    const c = b.center();
    h.move(c[0], c[1]);
    var out = try h.frame(counterView, &s);
    try testing.expect(out.animating);
    const st = h.ui.states.items[0];
    const mid = st.feel.hover.value(h.now + 30 * ms);
    try testing.expect(mid > 0 and mid < 1);
    const frames = try h.settle(counterView, &s);
    try testing.expect(frames >= 3 and frames <= 10);
    try testing.expectEqual(@as(f32, 1), h.ui.states.items[0].feel.hover.value(h.now));
    h.move(300, 190);
    out = try h.frame(counterView, &s);
    try testing.expect(out.animating);
    _ = try h.settle(counterView, &s);
    try testing.expect(!h.ui.needsFrame());
    try testing.expectEqual(@as(f32, 0), h.ui.states.items[0].feel.hover.value(h.now));
}

test "a press shows at once; reduced motion shows every state at once" {
    var h: Harness = undefined;
    try start(&h, .{});
    defer h.deinit();
    var s: Counter = .{};
    _ = try h.settle(counterView, &s);
    const c = (try h.button("Add one")).center();
    h.move(c[0], c[1]);
    h.press(c[0], c[1]);
    _ = try h.frame(counterView, &s);
    try testing.expectEqual(@as(f32, 1), h.ui.states.items[0].feel.press.value(h.now));

    var r: Harness = undefined;
    try start(&r, .{ .motion = false });
    defer r.deinit();
    var t: Counter = .{};
    _ = try r.settle(counterView, &t);
    r.move(c[0], c[1]);
    const out = try r.frame(counterView, &t);
    try testing.expect(!out.animating);
    try testing.expectEqual(@as(f32, 1), r.ui.states.items[0].feel.hover.value(r.now));
}

/// A view whose button moves down when `shifted`.
const Shift = struct { shifted: bool = false, count: u32 = 0 };

fn shiftView(ui: *Ui, s: *Shift) void {
    ui.column(.{ .pad = 16, .gap = 8 });
    defer ui.end();
    if (s.shifted) ui.heading("A heading pushes it down");
    if (ui.button("Go", .{})) s.count += 1;
}

test "a button that moves under a still pointer gets its hover in one more frame" {
    var h: Harness = undefined;
    try start(&h, .{});
    defer h.deinit();
    var s: Shift = .{};
    _ = try h.settle(shiftView, &s);
    const before = try h.button("Go");
    h.move(before.rect.x + 4, before.rect.y + 4);
    _ = try h.settle(shiftView, &s);
    try testing.expect((try h.button("Go")).hovered);
    s.shifted = true;
    h.ui.invalidate();
    _ = try h.frame(shiftView, &s);
    // The layout moved it from under the pointer: a follow-up frame is due, and shows it.
    try testing.expect(h.ui.needs);
    _ = try h.settle(shiftView, &s);
    try testing.expect(!(try h.button("Go")).hovered);
}

test "damage: a click repaints the label and the button, nothing else" {
    var h: Harness = undefined;
    try start(&h, .{ .motion = false });
    defer h.deinit();
    var s: Counter = .{};
    _ = try h.settle(counterView, &s);
    const b = try h.button("Add one");
    // Pointer off to the side, then keyboard activation: only the label's text changes.
    h.tap(.tab, .{});
    _ = try h.settle(counterView, &s);
    h.forget();
    h.tap(.enter, .{});
    _ = try h.settle(counterView, &s);
    try testing.expectEqual(@as(u32, 1), s.count);
    const d = h.damage_total.bounds();
    // The heading (top) and the button are untouched: only the count's line changed.
    try testing.expect(!d.isEmpty());
    try testing.expect(d.y0 > 30);
    try testing.expect(d.y1 <= @as(i32, @intFromFloat(b.rect.y)));
    try testing.expect(h.damage_total.area() < h.width * h.height / 8);
}

test "steady frames allocate nothing (frames 10 to 20, hovering and clicking)" {
    var failing = std.testing.FailingAllocator.init(testing.allocator, .{});
    var h: Harness = undefined;
    try h.init(failing.allocator(), .{ .check_every_frame = false });
    defer h.deinit();
    var s: Counter = .{};
    const c = blk: {
        _ = try h.settle(counterView, &s);
        break :blk (try h.button("Add one")).center();
    };
    var marks: [2]usize = undefined;
    for (0..21) |i| {
        if (i == 10) marks = .{ failing.alloc_index, failing.resize_index };
        // Hover in and out, click, count past 9 so the label's width changes.
        if (i % 2 == 0) h.move(c[0], c[1]) else h.move(300, 190);
        if (i % 3 == 0) {
            h.move(c[0], c[1]);
            h.press(c[0], c[1]);
            h.release(c[0], c[1]);
        }
        h.ui.needs = true;
        h.advance(16 * ms);
        _ = try h.frame(counterView, &s);
    }
    try testing.expect(s.count >= 7);
    try testing.expectEqual(marks[0], failing.alloc_index);
    try testing.expectEqual(marks[1], failing.resize_index);
}

/// Many widgets with ids of the app's own, in any order.
const Crowd = struct {
    ids: [600]root.Id = undefined,
    len: usize = 0,
    fresh: usize = 0,
    clicked: root.Id = 0,

    fn view(ui: *Ui, s: *Crowd) void {
        ui.column(.{});
        defer ui.end();
        s.fresh = 0;
        for (s.ids[0..s.len]) |id| {
            const st = ui.claim(id, .button, "x") orelse return;
            std.debug.assert(st.id == id);
            s.fresh += @intFromBool(st.fresh);
            // What it is remembered by, to see that each finds its own.
            if (st.fresh) st.rect = .{ .x = @floatFromInt(id % 1000), .y = 0, .w = 1, .h = 1 };
            if (st.rect.x != @as(f32, @floatFromInt(id % 1000))) s.clicked = id;
        }
    }
};

test "each widget finds its own state, whatever the order, and new ones and old ones come and go" {
    var prng: std.Random.DefaultPrng = .init(6);
    const r = prng.random();
    for ([_]usize{ std.math.maxInt(usize), 40 }) |limit| {
        var failing: testing.FailingAllocator = .init(testing.allocator, .{});
        var h: Harness = undefined;
        try h.init(failing.allocator(), .{ .check_every_frame = false });
        defer h.deinit();
        var s: Crowd = .{};
        var known: std.AutoHashMapUnmanaged(root.Id, void) = .empty;
        defer known.deinit(testing.allocator);
        for (0..60) |n| {
            var next: Crowd = .{ .len = r.uintAtMost(usize, s.ids.len) };
            // Half of them from the frame before, the others in steps of 1 or 2^32.
            for (next.ids[0..next.len], 0..) |*id, i| {
                const step: u64 = if (n % 3 == 0) 1 << 32 else 1;
                id.* = if (i < s.len and r.boolean()) s.ids[i] else (n * 1000 + i + 1) * step;
            }
            // Without memory for its table it looks through them all.
            if (n > 30) failing.fail_index = if (limit == 40) failing.alloc_index else std.math.maxInt(usize);
            r.shuffle(root.Id, next.ids[0..next.len]);
            var want: usize = 0;
            for (next.ids[0..next.len]) |id| want += @intFromBool(!known.contains(id));
            _ = h.frame(Crowd.view, &next) catch |e| {
                try testing.expect(e == error.OutOfMemory and limit == 40);
                break;
            };
            try testing.expectEqual(want, next.fresh);
            try testing.expectEqual(0, next.clicked);
            known.clearRetainingCapacity();
            for (next.ids[0..next.len]) |id| try known.put(testing.allocator, id, {});
            s = next;
        }
    }
}

test "the same id twice is an error, however many widgets there are" {
    var h: Harness = undefined;
    try h.init(testing.allocator, .{ .check_every_frame = false });
    defer h.deinit();
    var s: Crowd = .{ .len = 300 };
    for (s.ids[0..300], 1..) |*id, i| id.* = i;
    s.ids[299] = 250;
    try testing.expectError(error.DuplicateId, h.frame(Crowd.view, &s));
    s.ids[299] = 300;
    std.mem.reverse(root.Id, s.ids[0..300]);
    _ = try h.frame(Crowd.view, &s);
}

test "a frame that runs out of memory is reported, and the next one is whole" {
    var failing = std.testing.FailingAllocator.init(testing.allocator, .{});
    var h: Harness = undefined;
    try h.init(failing.allocator(), .{ .check_every_frame = false });
    defer h.deinit();
    var s: Counter = .{};
    failing.fail_index = failing.alloc_index;
    failing.resize_fail_index = failing.resize_index;
    try testing.expectError(error.OutOfMemory, h.frame(counterView, &s));
    failing.fail_index = std.math.maxInt(usize);
    failing.resize_fail_index = std.math.maxInt(usize);
    _ = try h.settle(counterView, &s);
    try h.expectFullRedraw();
    try testing.expect(h.ui.find(.button, "Add one") != null);
}

test "failed placement keeps the previous button clickable" {
    // It once published the failed frame's rectangles: the click at the button's shown place was lost.
    const Case = struct {
        fail: bool = false,
        count: usize = 0,
        fn view(ui: *Ui, s: *@This()) void {
            ui.column(.{ .pad = 12 });
            defer ui.end();
            if (s.fail) _ = ui.place(20, 80);
            if (ui.button("Save", .{})) s.count += 1;
            if (s.fail) ui.fail(error.OutOfMemory);
        }
    };
    var h: Harness = undefined;
    try h.init(testing.allocator, .{ .size = .{ 200, 180 }, .motion = false });
    defer h.deinit();
    var s: Case = .{};
    _ = try h.settle(Case.view, &s);
    const p = (try h.button("Save")).center();
    s.fail = true;
    try testing.expectError(error.OutOfMemory, h.frame(Case.view, &s));
    s.fail = false;
    h.move(p[0], p[1]);
    h.press(p[0], p[1]);
    h.release(p[0], p[1]);
    _ = try h.settle(Case.view, &s);
    try testing.expectEqual(@as(usize, 1), s.count);
}

test "pictures: the counter at rest, hovered, pressed and focused (dark, 1x)" {
    var h: Harness = undefined;
    try start(&h, .{ .size = .{ 240, 140 } });
    defer h.deinit();
    var s: Counter = .{ .count = 3 };
    _ = try h.settle(counterView, &s);
    try h.expectGolden("ui-counter-rest-dark-1x");
    const c = (try h.button("Add one")).center();
    h.move(c[0], c[1]);
    _ = try h.settle(counterView, &s);
    try h.expectGolden("ui-counter-hover-dark-1x");
    h.press(c[0], c[1]);
    _ = try h.settle(counterView, &s);
    try h.expectGolden("ui-counter-pressed-dark-1x");
    h.release(c[0], c[1]);
    h.move(230, 130);
    h.tap(.tab, .{});
    h.tap(.tab, .{});
    _ = try h.settle(counterView, &s);
    try h.expectGolden("ui-counter-focus-dark-1x");
}

test "pictures: the counter in the light theme, and at 1.5x and 2x" {
    var h: Harness = undefined;
    try start(&h, .{ .size = .{ 240, 140 }, .theme = .light });
    defer h.deinit();
    var s: Counter = .{ .count = 3 };
    _ = try h.settle(counterView, &s);
    try h.expectGolden("ui-counter-rest-light-1x");
    inline for (.{ .{ 180, "ui-counter-rest-dark-1.5x" }, .{ 240, "ui-counter-rest-dark-2x" } }) |case| {
        var k: Harness = undefined;
        try start(&k, .{ .size = .{ 240, 140 }, .scale = .{ .per120 = case[0] } });
        defer k.deinit();
        _ = try k.settle(counterView, &s);
        try k.expectGolden(case[1]);
    }
}

/// Every kind of button, one disabled, one focused.
fn kindsView(ui: *Ui, _: *Counter) void {
    ui.column(.{ .pad = 12, .gap = 10 });
    defer ui.end();
    {
        ui.row(.{ .gap = 8 });
        defer ui.end();
        _ = ui.button("Primary", .{ .kind = .primary });
        _ = ui.button("Normal", .{});
        _ = ui.button("Plain", .{ .kind = .plain });
    }
    {
        ui.row(.{ .gap = 8 });
        defer ui.end();
        _ = ui.button("Off", .{ .kind = .primary, .enabled = false });
        _ = ui.button("Off too", .{ .enabled = false });
        _ = ui.button("Focused", .{});
    }
}

test "pictures: every kind of button, disabled and focused, dark and light" {
    inline for (.{ .{ root.Theme.dark, "ui-button-kinds-dark-1x" }, .{ root.Theme.light, "ui-button-kinds-light-1x" } }) |case| {
        var h: Harness = undefined;
        try start(&h, .{ .size = .{ 300, 116 }, .theme = case[0] });
        defer h.deinit();
        var s: Counter = .{};
        _ = try h.settle(kindsView, &s);
        h.tap(.tab, .{ .shift = true }); // the last focusable: "Focused"
        _ = try h.settle(kindsView, &s);
        try testing.expect((try h.button("Focused")).focused);
        try h.expectGolden(case[1]);
    }
}

test "the label is centred in the button and legible on it" {
    var h: Harness = undefined;
    try start(&h, .{ .size = .{ 240, 140 } });
    defer h.deinit();
    var s: Counter = .{};
    _ = try h.settle(counterView, &s);
    const b = try h.button("Add one");
    const fill = root.Theme.dark.primary.fill.pixel();
    const ink = root.Theme.dark.primary.text;
    // The label's ink: pixels near white inside the button. Its box is centred across.
    var left: usize = 10_000;
    var right: usize = 0;
    var top: usize = 10_000;
    var bottom: usize = 0;
    const x0: usize = @intFromFloat(b.rect.x);
    const y0: usize = @intFromFloat(b.rect.y);
    for (y0..y0 + @as(usize, @intFromFloat(b.rect.h))) |y| for (x0..x0 + @as(usize, @intFromFloat(b.rect.w))) |x| {
        const p = h.pixel(x, y);
        if (p == fill) continue;
        const r: f32 = @floatFromInt((p >> 16) & 0xff);
        if (r < 0.8 * 255 * ink.r) continue;
        left = @min(left, x);
        right = @max(right, x);
        top = @min(top, y);
        bottom = @max(bottom, y);
    };
    try testing.expect(right > left + 30);
    const across = (@as(f32, @floatFromInt(left)) + @as(f32, @floatFromInt(right)) + 1) / 2;
    try testing.expect(@abs(across - (b.rect.x + b.rect.w / 2)) <= 1.5);
    // Vertically: the ink's middle is within 2 px of the button's middle.
    const mid = (@as(f32, @floatFromInt(top)) + @as(f32, @floatFromInt(bottom)) + 1) / 2;
    try testing.expect(@abs(mid - (b.rect.y + b.rect.h / 2)) <= 2.5);
}

test "a pointer frame that presses and releases in one batch still clicks once" {
    var h: Harness = undefined;
    try start(&h, .{});
    defer h.deinit();
    var s: Counter = .{};
    _ = try h.settle(counterView, &s);
    const c = (try h.button("Add one")).center();
    // No move first: the press carries its own position.
    h.press(c[0], c[1]);
    h.release(c[0], c[1]);
    _ = try h.settle(counterView, &s);
    try testing.expectEqual(@as(u32, 1), s.count);
}

test "a long label is cut with an ellipsis inside a narrow window" {
    var h: Harness = undefined;
    try start(&h, .{ .size = .{ 120, 80 } });
    defer h.deinit();
    var s: Counter = .{};
    const Long = struct {
        fn view(ui: *Ui, _: *Counter) void {
            ui.column(.{ .pad = 8 });
            defer ui.end();
            _ = ui.button("A label far too long for this window", .{});
        }
    };
    _ = try h.settle(Long.view, &s);
    const b = try h.button("A label far too long for this window");
    try testing.expectEqual(@as(f32, 104), b.rect.w);
    var found = false;
    for (h.ui.list.commands.items) |*cmd| if (cmd.* == .text) {
        found = std.mem.endsWith(u8, h.ui.list.textOf(&cmd.text), "\u{2026}");
    };
    try testing.expect(found);
}

test "a button with room shows its whole label, whatever its face's advances" {
    const Labels = struct {
        fn view(ui: *Ui, _: *Counter) void {
            ui.column(.{ .pad = 7 });
            defer ui.end();
            for ([_][]const u8{ "Reset", "Save as", "For display", "Tillåt", "07:42", "Quit" }) |label| _ = ui.button(label, .{});
        }
    };
    var weight: f32 = 100;
    while (weight <= 900) : (weight += 37) {
        var fonts: text.Fonts = .{};
        _ = try fonts.addVariable(root.fonts.inter_variable, &.{.wght(weight)});
        var h: Harness = undefined;
        try start(&h, .{ .fonts = &fonts, .size = .{ 200, 320 } });
        defer h.deinit();
        var s: Counter = .{};
        _ = try h.settle(Labels.view, &s);
        for (h.ui.list.commands.items) |*cmd| if (cmd.* == .text) {
            try testing.expect(!std.mem.endsWith(u8, h.ui.list.textOf(&cmd.text), "\u{2026}"));
        };
    }
}

test "a column centres its children" {
    var h: Harness = undefined;
    try start(&h, .{ .size = .{ 200, 100 } });
    defer h.deinit();
    var s: Counter = .{};
    const Centred = struct {
        fn view(ui: *Ui, _: *Counter) void {
            ui.column(.{ .pad = 10, .@"align" = .center });
            defer ui.end();
            _ = ui.button("Mid", .{});
        }
    };
    _ = try h.settle(Centred.view, &s);
    const b = try h.button("Mid");
    try testing.expectApproxEqAbs(@as(f32, 100), b.rect.x + b.rect.w / 2, 0.01);
}

test "draw keys: a button's element is its id, text is known by its place" {
    var h: Harness = undefined;
    try start(&h, .{});
    defer h.deinit();
    var s: Counter = .{};
    _ = try h.settle(counterView, &s);
    var keys: std.ArrayList(u64) = .empty;
    defer keys.deinit(testing.allocator);
    for (h.ui.list.elements.items) |e| try keys.append(testing.allocator, e.key);
    try testing.expectEqual(@as(usize, 3), keys.items.len);
    std.mem.sort(u64, keys.items, {}, std.sort.asc(u64));
    for (keys.items[1..], keys.items[0 .. keys.items.len - 1]) |a, b| try testing.expect(a != b);
    _ = draw;
}

var letters_again: u64 = 0;

fn askLetters(_: u21, _: bool, _: usize) ?text.others.File {
    letters_late.again.store(letters_again, .monotonic);
    return null;
}

var letters_late: text.Others = .{ .ask = &askLetters };

test "letters that are still looked for bring a frame at their time, and once they are there all is drawn again" {
    const View = struct {
        fn view(ui: *Ui, _: *const void) void {
            ui.label("漢字", .{});
        }
    };
    var h: Harness = undefined;
    try h.init(testing.allocator, .{ .size = .{ 200, 60 } });
    defer h.deinit();
    h.fonts.others = &letters_late;
    letters_again = h.now + 70 * std.time.ns_per_ms;
    _ = try h.frame(View.view, &{});
    try testing.expectEqual(letters_again, h.ui.deadline().?);
    // Here they are. Another app's words would look the same to the one who compares two frames.
    h.now = letters_again;
    letters_again = 0;
    letters_late.renew();
    const out = try h.frame(View.view, &{});
    try testing.expectEqual(@as(?u64, null), h.ui.deadline());
    try testing.expectEqual(draw.DeviceRect.whole(h.width, h.height), out.damage.items()[0]);
    try testing.expect(h.ui.needs);
    try testing.expect((try h.frame(View.view, &{})).damage.isEmpty());
}

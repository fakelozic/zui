//! Regression tests for views built with the zui v0.1.0 API.
//!
//! Tests named "compat" cover interaction, geometry and damage that existing views rely on.
//! Tests named "released" document edge cases such as a narrow row or damage hidden by a clip.
//! Revisit those expectations when the layout rules change. One changed on purpose after v0.1.0:
//! a clipped handle no longer takes presses on its hidden part (its test says so in its name).
//!
//! The harness compares every frame with a full redraw, except in the allocation test.

const std = @import("std");
const draw = @import("draw");
const text = @import("text");
const motion = @import("motion");
const root = @import("root.zig");
const testing = std.testing;

const Ui = root.Ui;
const Id = root.Id;
const Harness = root.testing.Harness;
const ms = std.time.ns_per_ms;

// ── shared helpers ────────────────────────────────────────────────────────────────────────────

/// The state changes a view made, each with the build it made it in.
const Log = struct {
    entries: [64]Entry = undefined,
    len: usize = 0,
    /// Builds so far: the view adds one each time it runs.
    builds: u64 = 0,

    const Entry = struct { build: u64, what: []const u8 };

    fn add(l: *Log, what: []const u8) void {
        if (l.len == l.entries.len) return;
        l.entries[l.len] = .{ .build = l.builds, .what = what };
        l.len += 1;
    }

    fn count(l: *const Log, what: []const u8) usize {
        var n: usize = 0;
        for (l.entries[0..l.len]) |e| n += @intFromBool(std.mem.eql(u8, e.what, what));
        return n;
    }

    /// The changes, in order, are `want`.
    fn expectOrder(l: *const Log, want: []const []const u8) !void {
        try testing.expectEqual(want.len, l.len);
        for (want, l.entries[0..l.len]) |w, e| try testing.expectEqualStrings(w, e.what);
    }

    /// No build made two changes: each click (or key activation) was its own build.
    fn expectOneBuildEach(l: *const Log) !void {
        for (1..l.len) |i| try testing.expect(l.entries[i].build > l.entries[i - 1].build);
    }
};

/// The text command that shows exactly `words` in the frame on screen, if any.
fn textCommand(h: *const Harness, words: []const u8) ?draw.list.Text {
    for (h.ui.list.commands.items) |*cmd| switch (cmd.*) {
        .text => |*t| if (std.mem.eql(u8, h.ui.list.textOf(t), words)) return t.*,
        else => {},
    };
    return null;
}

/// Find by scoped id when several buttons have the same visible label.
fn centerOf(h: *const Harness, id: Id) ![2]f32 {
    for (h.ui.states.items) |st| if (st.id == id and st.seen == h.ui.shown_frame) {
        const r = st.rect;
        return .{ r.x + r.w / 2, r.y + r.h / 2 };
    };
    return error.NotFound;
}

/// The window is resized: as a configure does in `zui.run`, a new buffer (cleared) and a build at
/// the new size, then whatever follows. The harness has no resize of its own.
fn resize(h: *Harness, size: [2]u32, view: anytype, state: anytype) !void {
    const buffer = h.scale.bufferSize(size[0], size[1]);
    const pixels = try h.gpa.alloc(u32, @as(usize, buffer[0]) * buffer[1]);
    @memset(pixels, 0);
    h.gpa.free(h.pixels);
    h.pixels = pixels;
    h.width = buffer[0];
    h.height = buffer[1];
    h.size = size;
    _ = try h.frame(view, state);
    _ = try h.settle(view, state);
}

/// The app's state changed outside an event (a timer, a file, another window): it builds again,
/// with no input, as a view's own wake-up would. Partial damage, unlike `Ui.invalidate`.
fn rebuild(h: *Harness, view: anytype, state: anytype) !void {
    _ = try h.frame(view, state);
    _ = try h.settle(view, state);
}

/// Where a text command's line box starts (its bounds have a quarter em of room for overhangs).
fn lineTop(t: draw.list.Text) f32 {
    return t.bounds.y + t.size * 0.25;
}

/// The id of the widget with focus in the frame on screen.
fn focusedId(h: *const Harness) ?Id {
    return if (h.ui.focused()) |n| n.id else null;
}

fn clickAt(h: *Harness, p: [2]f32) void {
    h.move(p[0], p[1]);
    h.press(p[0], p[1]);
    h.release(p[0], p[1]);
}

/// Starts something the app draws itself, known by `name` in the current scope.
fn element(ui: *Ui, name: []const u8) void {
    ui.list.element(root.id.of(ui.scopeId(), name)) catch |e| ui.fail(e);
}

fn box(ui: *Ui, name: []const u8, rect: draw.Rect, style: draw.BoxStyle, shadow: ?draw.Shadow) void {
    element(ui, name);
    ui.list.box(rect, style, shadow) catch |e| ui.fail(e);
}

fn bodyWidth(h: *const Harness, words: []const u8) f32 {
    return text.measure(h.ui.fonts, .{ .face = h.ui.faces.body, .size = h.ui.theme.body.size }, words);
}

fn bodyLine(h: *const Harness) f32 {
    return h.ui.fonts.get(h.ui.faces.body).lineHeight(h.ui.theme.body.size);
}

// ── the counter ───────────────────────────────────────────────────────────────────────────────

const Counter = struct { count: u32 = 0, log: Log = .{} };

/// examples/counter's view, with a log.
fn counterView(ui: *Ui, s: *Counter) void {
    s.log.builds += 1;
    ui.column(.{ .pad = 16, .gap = 10 });
    defer ui.end();
    ui.heading("Counter");
    ui.label("Count: {d}", .{s.count});
    if (ui.button("Add one", .{ .kind = .primary })) {
        s.count += 1;
        s.log.add("add");
    }
}

/// The same counter centred, so a resize moves the button.
fn centredView(ui: *Ui, s: *Counter) void {
    s.log.builds += 1;
    ui.column(.{ .pad = 16, .gap = 10, .@"align" = .center });
    defer ui.end();
    ui.heading("Counter");
    ui.label("Count: {d}", .{s.count});
    if (ui.button("Add one", .{ .kind = .primary })) {
        s.count += 1;
        s.log.add("add");
    }
}

test "compat: the counter adds one per click, Enter or Space, each in its own build, shown before it settles" {
    var h: Harness = undefined;
    try h.init(testing.allocator, .{ .size = .{ 320, 220 }, .motion = false });
    defer h.deinit();
    var s: Counter = .{};
    _ = try h.settle(counterView, &s);
    try testing.expect(textCommand(&h, "Count: 0") != null);

    // One click: the build that takes it, and one more that shows the new count above the button.
    try h.click("Add one");
    const limit = h.ui.buildLimit();
    const built = try h.settle(counterView, &s);
    try testing.expectEqual(@as(u32, 1), s.count);
    try testing.expect(built <= limit);
    try testing.expect(textCommand(&h, "Count: 1") != null);

    // Three clicks before a frame: three builds take one each, in order, within the runner's limit.
    for (0..3) |_| try h.click("Add one");
    try testing.expectEqual(@as(usize, 5), h.ui.buildLimit());
    try testing.expect(try h.settle(counterView, &s) <= 5);
    try testing.expectEqual(@as(u32, 4), s.count);
    try testing.expect(textCommand(&h, "Count: 4") != null);

    // Keyboard: Tab, Enter (its repeat does nothing), Space down and up.
    h.tap(.tab, .{});
    h.key(.enter, true, .{});
    _ = h.send(.{ .key = .{ .key = .enter, .down = true, .repeat = true } });
    h.key(.enter, false, .{});
    h.tap(.space, .{});
    _ = try h.settle(counterView, &s);
    try testing.expectEqual(@as(u32, 6), s.count);
    try testing.expectEqual(@as(usize, 6), s.log.count("add"));
    try s.log.expectOneBuildEach();
}

test "compat: a press held through a resize clicks only if the release is over the button where it is now" {
    var h: Harness = undefined;
    try h.init(testing.allocator, .{ .size = .{ 320, 220 }, .motion = false });
    defer h.deinit();
    var s: Counter = .{};
    _ = try h.settle(centredView, &s);
    const wide = try h.button("Add one");
    const c = wide.center();

    // Narrower: the centred button moves left from under the still pointer.
    h.move(c[0], c[1]);
    h.press(c[0], c[1]);
    _ = try h.settle(centredView, &s);
    try resize(&h, .{ 200, 220 }, centredView, &s);
    const narrow = try h.button("Add one");
    try testing.expectApproxEqAbs(wide.rect.x - 60, narrow.rect.x, 0.01);
    try testing.expect(!narrow.rect.contains(c[0], c[1]));
    // Still captured, by id, but not shown pressed: the pointer is off it.
    try testing.expectEqual(wide.id, h.ui.held().?.id);
    try testing.expect(!narrow.pressed and !narrow.hovered);
    h.release(c[0], c[1]);
    _ = try h.settle(centredView, &s);
    try testing.expectEqual(@as(u32, 0), s.count);
    try testing.expect(h.ui.held() == null);

    // Pressed, resized away, then followed: the release over its new place clicks once.
    try resize(&h, .{ 320, 220 }, centredView, &s);
    h.move(c[0], c[1]);
    h.press(c[0], c[1]);
    try resize(&h, .{ 200, 220 }, centredView, &s);
    const there = (try h.button("Add one")).center();
    h.move(there[0], there[1]);
    _ = try h.settle(centredView, &s);
    try testing.expect((try h.button("Add one")).pressed);
    h.release(there[0], there[1]);
    _ = try h.settle(centredView, &s);
    try testing.expectEqual(@as(u32, 1), s.count);

    // A resize that leaves the button under the pointer (taller only): one click.
    const still = (try h.button("Add one")).center();
    h.move(still[0], still[1]);
    h.press(still[0], still[1]);
    try resize(&h, .{ 200, 300 }, centredView, &s);
    h.release(still[0], still[1]);
    _ = try h.settle(centredView, &s);
    try testing.expectEqual(@as(u32, 2), s.count);
    try s.log.expectOneBuildEach();
}

// ── a row of labels and buttons ───────────────────────────────────────────────────────────────

const Mixer = struct { volume: i32 = 9, log: Log = .{} };

fn mixerView(ui: *Ui, s: *Mixer) void {
    s.log.builds += 1;
    ui.column(.{ .pad = 12, .gap = 8 });
    defer ui.end();
    {
        ui.row(.{ .gap = 6 });
        defer ui.end();
        ui.label("Volume", .{});
        if (ui.button("Down", .{ .key = "down" })) {
            s.volume -= 1;
            s.log.add("down");
        }
        ui.label("{d} dB", .{s.volume});
        if (ui.button("Up", .{ .key = "up" })) {
            s.volume += 1;
            s.log.add("up");
        }
    }
    ui.label("Below the row", .{});
}

test "compat: a mixed row places labels and buttons left to right at its top, and keeps keyed buttons through width changes" {
    var h: Harness = undefined;
    try h.init(testing.allocator, .{ .size = .{ 420, 160 }, .motion = false });
    defer h.deinit();
    var s: Mixer = .{};
    _ = try h.settle(mixerView, &s);
    const t = h.ui.theme;

    const down = try h.button("Down");
    const up = try h.button("Up");
    // Each child starts where the last ended, plus the gap; all sit at the row's top.
    const volume_w = bodyWidth(&h, "Volume");
    try testing.expectEqual(@as(f32, 12 + volume_w + 6), down.rect.x);
    try testing.expectEqual(@as(f32, down.rect.right() + 6 + bodyWidth(&h, "9 dB") + 6), up.rect.x);
    try testing.expectEqual(@as(f32, 12), down.rect.y);
    try testing.expectEqual(@as(f32, 12), up.rect.y);
    try testing.expectEqual(t.control_height, up.rect.h);
    // The label's run starts at the row's top too, and the next line goes under the tallest child.
    try testing.expectEqual(@as(f32, 12), textCommand(&h, "Volume").?.x);
    const below = textCommand(&h, "Below the row").?;
    try testing.expectEqual(@as(f32, 12), below.x);
    const row_h = @max(t.control_height, bodyLine(&h));
    try testing.expectApproxEqAbs(12 + row_h + 8, lineTop(below), 0.01);
    try testing.expectApproxEqAbs(@as(f32, 12), lineTop(textCommand(&h, "Volume").?), 0.01);

    // 9 → 10 widens the value: Up moves right, keeps its id, and the next click finds it there.
    try h.click("Up");
    _ = try h.settle(mixerView, &s);
    const moved = try h.button("Up");
    try testing.expectEqual(up.id, moved.id);
    try testing.expectApproxEqAbs(up.rect.x + bodyWidth(&h, "10 dB") - bodyWidth(&h, "9 dB"), moved.rect.x, 0.01);
    // Down, then Up, before one frame: Down is built first and takes its click; Up waits a build.
    try h.click("Down");
    try h.click("Up");
    _ = try h.settle(mixerView, &s);
    try testing.expectEqual(@as(i32, 10), s.volume);
    try s.log.expectOrder(&.{ "up", "down", "up" });
    try s.log.expectOneBuildEach();
}

test "released: a row neither shrinks nor wraps; what comes last gets what is left, down to nothing" {
    var h: Harness = undefined;
    try h.init(testing.allocator, .{ .size = .{ 150, 160 }, .motion = false });
    defer h.deinit();
    var s: Mixer = .{};
    _ = try h.settle(mixerView, &s);
    const down = try h.button("Down");
    const up = try h.button("Up");
    const inner: f32 = 150 - 24;
    // "Volume" takes its whole width, Down what is left up to its own width...
    try testing.expectEqual(@as(f32, 12 + bodyWidth(&h, "Volume") + 6), down.rect.x);
    try testing.expectEqual(@min(root.button.widthOf(&h.ui, "Down"), inner - bodyWidth(&h, "Volume") - 6), down.rect.w);
    // ...and Up nothing: it is placed with no width, so it can't be clicked (layout §1 would shrink).
    // Children with no room still add their gaps: Up starts two gaps past the content edge.
    try testing.expectEqual(@as(f32, 0), up.rect.w);
    try testing.expectEqual(@as(f32, 12 + inner + 2 * 6), up.rect.x);
    try testing.expect(textCommand(&h, "9 dB") == null); // no room: not drawn at all
    // A press at its place reaches nothing.
    clickAt(&h, .{ up.rect.x, up.rect.y + 4 });
    _ = try h.settle(mixerView, &s);
    try testing.expectEqual(@as(usize, 0), s.log.len);
}

// ── a custom control, as the motion example draws one ─────────────────────────────────────────

const Custom = struct {
    knob: motion.Track = .{ .spring = .smooth, .tolerance = .pixels },
    held_from: f32 = 0,
    field: [64]u8 = undefined,
    field_len: usize = 0,
    card_x: f32 = 0,
    show_card: bool = true,
    /// Rail width as the view chose it from `available`.
    rail_max: f32 = 240,
    log: Log = .{},
    // What the view saw.
    avail: f32 = 0,
    places: [3]draw.Rect = undefined,
    keys: [3]u64 = undefined,

    const puck = 24;
};

fn customView(ui: *Ui, s: *Custom) void {
    s.log.builds += 1;
    ui.column(.{ .pad = 16, .gap = 10 });
    defer ui.end();
    s.avail = ui.available();

    // A puck on a rail: `place`, then drawn into the rectangle at once, with a handle on top.
    s.keys[0] = ui.placeKey();
    const rail = ui.place(@min(ui.available(), s.rail_max), Custom.puck);
    s.places[0] = rail;
    box(ui, "rail", .{ .x = rail.x, .y = rail.y + 10, .w = rail.w, .h = 4 }, .{ .radius = 2, .fill = ui.theme.normal.border }, null);
    const knob = ui.handle("knob", .{ .x = rail.x + s.knob.value(ui.time()), .y = rail.y, .w = Custom.puck, .h = Custom.puck });
    while (ui.dragged(knob)) |d| switch (d.phase) {
        .grab => {
            s.knob.stop(ui.eventTime());
            s.held_from = s.knob.value(ui.eventTime());
            s.log.add("grab");
        },
        .move => {
            s.knob.jump(std.math.clamp(s.held_from + d.dx, 0, rail.w - Custom.puck)) catch unreachable;
            s.log.add("move");
        },
        .release => {
            s.knob.fling(d.velocity[0], .{}, ui.eventTime()) catch unreachable;
            s.log.add("release");
        },
        .cancel => {
            s.knob.to(s.held_from, ui.eventTime()) catch unreachable;
            s.log.add("cancel");
        },
    };
    const x = ui.followWithin(&s.knob, 0, @max(rail.w - Custom.puck, 0)).value;
    box(ui, "puck", .{ .x = rail.x + x, .y = rail.y, .w = Custom.puck, .h = Custom.puck }, .{
        .radius = Custom.puck / 2,
        .exponent = 2,
        .fill = if (knob.held) ui.theme.primary.pressed else ui.theme.primary.fill,
    }, .{ .dy = 3, .blur = 10, .color = .hexAlpha(0x000000, 0.4) });

    // A text field the app draws: a target, its box and its text.
    s.keys[1] = ui.placeKey();
    const area = ui.place(200, 28);
    s.places[1] = area;
    const field = ui.textTarget("field", area);
    while (ui.typed(field)) |t| switch (t) {
        .text => |words| {
            @memcpy(s.field[s.field_len..][0..words.len], words);
            s.field_len += words.len;
            s.log.add("text");
        },
        .key => |k| if (k.key == .backspace and s.field_len > 0) {
            s.field_len -= 1;
            s.log.add("backspace");
        },
    };
    box(ui, "field", area, .{ .radius = 6, .border = .{ .width = 1, .color = if (field.focused) ui.theme.focus else ui.theme.normal.border } }, null);
    element(ui, "field text");
    const style: text.Style = .{ .face = ui.faces.body, .size = ui.theme.body.size };
    _ = text.addText(&ui.list, ui.fonts, style, area.x + 6, area.y + 4, ui.theme.text, s.field[0..s.field_len], area.w - 12) catch |e| ui.fail(e);

    // A card with a shadow that moves, and a star clipped to it.
    s.keys[2] = ui.placeKey();
    const card = ui.place(160, 60);
    s.places[2] = card;
    if (s.show_card) {
        const r: draw.Rect = .{ .x = card.x + s.card_x, .y = card.y, .w = 140, .h = 48 };
        box(ui, "card", r, .{ .radius = 10, .fill = ui.theme.normal.fill }, .{ .dy = 4, .blur = 12, .color = .hexAlpha(0x000000, 0.5) });
        element(ui, "star");
        ui.list.pushClip(r) catch |e| ui.fail(e);
        const star = [_][2]f32{ .{ 10, 0 }, .{ 13, 7 }, .{ 20, 7 }, .{ 14, 12 }, .{ 16, 20 }, .{ 10, 15 }, .{ 4, 20 }, .{ 6, 12 }, .{ 0, 7 }, .{ 7, 7 } };
        ui.list.path(.{ .x = r.right() - 14, .y = r.y + 30, .w = 20, .h = 20 }, .{ 20, 20 }, &.{&star}, .{ .fill = .hex(0xf2b63c) }) catch |e| ui.fail(e);
        ui.list.popClip() catch |e| ui.fail(e);
    }
}

test "compat: available and place give the rectangle at once, and placeKey is stable from frame to frame" {
    var h: Harness = undefined;
    try h.init(testing.allocator, .{ .size = .{ 360, 220 }, .motion = false });
    defer h.deinit();
    var s: Custom = .{};
    _ = try h.settle(customView, &s);
    try testing.expectEqual(@as(f32, 360 - 32), s.avail);
    try testing.expectEqual(draw.Rect{ .x = 16, .y = 16, .w = 240, .h = 24 }, s.places[0]);
    try testing.expectEqual(draw.Rect{ .x = 16, .y = 16 + 24 + 10, .w = 200, .h = 28 }, s.places[1]);
    try testing.expectEqual(draw.Rect{ .x = 16, .y = 50 + 28 + 10, .w = 160, .h = 60 }, s.places[2]);
    const keys = s.keys;
    try testing.expect(keys[0] != keys[1] and keys[1] != keys[2] and keys[0] != keys[2]);
    h.ui.invalidate();
    _ = try h.settle(customView, &s);
    try testing.expectEqualSlices(u64, &keys, &s.keys);
    // A narrower window: `available` follows, the view picks a smaller rail, the keys stay.
    try resize(&h, .{ 200, 220 }, customView, &s);
    try testing.expectEqual(@as(f32, 200 - 32), s.avail);
    try testing.expectEqual(@as(f32, 168), s.places[0].w);
    try testing.expectEqualSlices(u64, &keys, &s.keys);
}

test "compat: a drag handle grabs, moves and lets go once each, through a resize, by id" {
    var h: Harness = undefined;
    try h.init(testing.allocator, .{ .size = .{ 360, 220 }, .motion = false });
    defer h.deinit();
    var s: Custom = .{};
    _ = try h.settle(customView, &s);
    const k = (try h.handle("knob")).center();
    h.move(k[0], k[1]);
    h.press(k[0], k[1]);
    _ = try h.settle(customView, &s);
    try testing.expect((try h.handle("knob")).pressed);
    // The window narrows under the held puck: the drag stays with it.
    try resize(&h, .{ 220, 220 }, customView, &s);
    try testing.expectEqual((try h.handle("knob")).id, h.ui.held().?.id);
    h.advance(16 * ms);
    h.move(k[0] + 50, k[1] + 80); // far off the handle: still its drag
    _ = try h.settle(customView, &s);
    try testing.expectEqual(@as(f32, 50), s.knob.value(h.now));
    h.release(k[0] + 50, k[1] + 80);
    _ = try h.settle(customView, &s);
    try testing.expectEqual(@as(usize, 1), s.log.count("grab"));
    try testing.expectEqual(@as(usize, 1), s.log.count("move"));
    try testing.expectEqual(@as(usize, 1), s.log.count("release"));
    try testing.expectEqual(@as(usize, 0), s.log.count("cancel"));
    // Let go while moving: thrown with the hand's speed, it rests at the end of the shorter rail.
    try testing.expectEqual(@as(f32, 220 - 32 - Custom.puck), s.knob.value(h.now));
    try testing.expect(h.ui.held() == null);

    // Escape while held: one cancel, back to where it was.
    const k2 = (try h.handle("knob")).center();
    h.move(k2[0], k2[1]);
    h.press(k2[0], k2[1]);
    h.move(k2[0] + 30, k2[1]);
    h.tap(.escape, .{});
    h.release(k2[0] + 30, k2[1]);
    _ = try h.settle(customView, &s);
    try testing.expectEqual(@as(usize, 2), s.log.count("grab"));
    try testing.expectEqual(@as(usize, 1), s.log.count("cancel"));
    try testing.expectEqual(@as(usize, 1), s.log.count("release"));
    try testing.expectEqual(@as(f32, 220 - 32 - Custom.puck), s.knob.value(h.now));
}

test "compat: a text target the app draws takes focus by a press, and each piece of typing once" {
    var h: Harness = undefined;
    try h.init(testing.allocator, .{ .size = .{ 360, 220 }, .motion = false });
    defer h.deinit();
    var s: Custom = .{};
    _ = try h.settle(customView, &s);
    try testing.expect(!h.typeText("lost")); // nothing focused: refused
    clickAt(&h, (try h.textTarget("field")).center());
    try testing.expect(h.typeText("ab"));
    h.tap(.backspace, .{});
    try testing.expect(h.typeText("c"));
    _ = try h.settle(customView, &s);
    try testing.expectEqualStrings("ac", s.field[0..s.field_len]);
    try testing.expect((try h.textTarget("field")).focused);
    try testing.expect(textCommand(&h, "ac") != null);
    try s.log.expectOrder(&.{ "text", "backspace", "text" });
    // A resize moves nothing it depends on: focus and typing stay with the id.
    try resize(&h, .{ 240, 260 }, customView, &s);
    try testing.expect(h.typeText("d"));
    _ = try h.settle(customView, &s);
    try testing.expectEqualStrings("acd", s.field[0..s.field_len]);
}

// ── rows that move: focus and capture by stable id ────────────────────────────────────────────

const names = [_][]const u8{ "Alpha", "Beta", "Gamma", "Delta" };

const Rows = struct {
    order: [4]u32 = .{ 0, 1, 2, 3 },
    len: usize = 4,
    opened: [4]u32 = @splat(0),
    log: Log = .{},
};

fn rowsView(ui: *Ui, s: *Rows) void {
    s.log.builds += 1;
    ui.column(.{ .pad = 8, .gap = 4 });
    defer ui.end();
    for (s.order[0..s.len]) |item| {
        ui.scope(item);
        defer ui.end();
        ui.row(.{ .gap = 6 });
        defer ui.end();
        ui.label("{s}", .{names[item]});
        if (ui.button("Open", .{})) {
            s.opened[item] += 1;
            s.log.add(names[item]);
        }
    }
}

/// The "Open" button of row `item`: scoped ids are public (`id.ofValue`, `id.of`).
fn openId(item: u32) Id {
    return root.id.of(root.id.ofValue(root.id.root, item), "Open");
}

test "compat: focus stays on its row's button through a reorder, and Enter opens that row once" {
    var h: Harness = undefined;
    try h.init(testing.allocator, .{ .size = .{ 300, 200 }, .motion = false });
    defer h.deinit();
    var s: Rows = .{};
    _ = try h.settle(rowsView, &s);
    try testing.expectError(error.NotFound, h.button("Open")); // the label repeats
    h.tap(.tab, .{});
    h.tap(.tab, .{});
    _ = try h.settle(rowsView, &s);
    try testing.expectEqual(@as(?Id, openId(1)), focusedId(&h));
    const before = h.ui.focused().?.rect;

    s.order = .{ 3, 2, 1, 0 };
    try rebuild(&h, rowsView, &s);
    try testing.expectEqual(@as(?Id, openId(1)), focusedId(&h));
    const after = h.ui.focused().?;
    try testing.expect(after.rect.y > before.y);
    h.tap(.enter, .{});
    _ = try h.settle(rowsView, &s);
    try testing.expectEqual([4]u32{ 0, 1, 0, 0 }, s.opened);
    // Tab goes on in the new build order: Beta → Alpha.
    h.tap(.tab, .{});
    _ = try h.settle(rowsView, &s);
    try testing.expectEqual(@as(?Id, openId(0)), focusedId(&h));
}

test "compat: a press held through a reorder stays with its button; the release counts only over it" {
    var h: Harness = undefined;
    try h.init(testing.allocator, .{ .size = .{ 300, 200 }, .motion = false });
    defer h.deinit();
    var s: Rows = .{};
    _ = try h.settle(rowsView, &s);
    const gamma = try centerOf(&h, openId(2));

    // Released where Gamma was: that is Beta's button now, so nothing opens.
    h.move(gamma[0], gamma[1]);
    h.press(gamma[0], gamma[1]);
    s.order = .{ 0, 2, 1, 3 };
    try rebuild(&h, rowsView, &s);
    try testing.expectEqual(openId(2), h.ui.held().?.id);
    try testing.expectEqual(openId(1), h.ui.hot.?);
    h.release(gamma[0], gamma[1]);
    _ = try h.settle(rowsView, &s);
    try testing.expectEqual([4]u32{ 0, 0, 0, 0 }, s.opened);

    // Followed to its new place: Gamma opens once.
    const now_at = try centerOf(&h, openId(2));
    h.move(now_at[0], now_at[1]);
    h.press(now_at[0], now_at[1]);
    s.order = .{ 2, 0, 1, 3 };
    try rebuild(&h, rowsView, &s);
    const moved = try centerOf(&h, openId(2));
    h.move(moved[0], moved[1]);
    h.release(moved[0], moved[1]);
    _ = try h.settle(rowsView, &s);
    try testing.expectEqual([4]u32{ 0, 0, 1, 0 }, s.opened);
    try s.log.expectOrder(&.{"Gamma"});
}

test "compat: removing a row drops its press and its clicks, and focus moves to the row that took its place" {
    var h: Harness = undefined;
    try h.init(testing.allocator, .{ .size = .{ 300, 200 }, .motion = false });
    defer h.deinit();
    var s: Rows = .{};
    _ = try h.settle(rowsView, &s);

    // Focus Beta, then remove it: focus goes to the next row built after it (Gamma).
    h.tap(.tab, .{});
    h.tap(.tab, .{});
    _ = try h.settle(rowsView, &s);
    s.order = .{ 0, 2, 3, 1 };
    s.len = 3;
    try rebuild(&h, rowsView, &s);
    try testing.expectEqual(@as(?Id, openId(2)), focusedId(&h));

    // Pressed when removed: the press ends; the release over whatever is there now does nothing.
    const delta = try centerOf(&h, openId(3));
    h.move(delta[0], delta[1]);
    h.press(delta[0], delta[1]);
    s.len = 2;
    try rebuild(&h, rowsView, &s);
    try testing.expect(h.ui.held() == null);
    // Its state is kept a few frames, but where it was shown is empty now: nothing is under the pointer.
    h.move(delta[0], delta[1] + 1);
    try testing.expectEqual(@as(?Id, null), h.ui.hot);
    s.len = 3;
    try rebuild(&h, rowsView, &s);
    h.release(delta[0], delta[1]);
    _ = try h.settle(rowsView, &s);

    // A click queued for a row that goes before the next build is dropped, not passed on.
    clickAt(&h, try centerOf(&h, openId(0)));
    s.order = .{ 2, 3, 1, 0 };
    s.len = 2;
    _ = try h.settle(rowsView, &s);
    try testing.expectEqual([4]u32{ 0, 0, 0, 0 }, s.opened);
    try testing.expectEqual(@as(usize, 0), s.log.len);
}

// ── ids: scopes and keys ──────────────────────────────────────────────────────────────────────

const Sections = struct { removed: [2][2]u32 = @splat(@splat(0)), top: u32 = 0 };

fn sectionsView(ui: *Ui, s: *Sections) void {
    ui.column(.{ .pad = 8, .gap = 4 });
    defer ui.end();
    if (ui.button("Remove", .{})) s.top += 1;
    for ([_][]const u8{ "inbox", "sent" }, 0..) |section, i| {
        ui.scope(section);
        defer ui.end();
        for (0..2) |j| {
            ui.scope(@as(u32, @intCast(j)));
            defer ui.end();
            if (ui.button("Remove", .{ .kind = .plain })) s.removed[i][j] += 1;
        }
    }
}

test "compat: one label in nested scopes is five buttons; each click reaches only its own" {
    var h: Harness = undefined;
    try h.init(testing.allocator, .{ .size = .{ 240, 260 }, .motion = false });
    defer h.deinit();
    var s: Sections = .{};
    _ = try h.settle(sectionsView, &s);
    try testing.expectError(error.NotFound, h.button("Remove"));
    const top = root.id.of(root.id.root, "Remove");
    for ([_][]const u8{ "inbox", "sent" }, 0..) |section, i| for (0..2) |j| {
        const id = root.id.of(root.id.ofValue(root.id.ofValue(root.id.root, section), @as(u32, @intCast(j))), "Remove");
        try testing.expect(id != top);
        clickAt(&h, try centerOf(&h, id));
        _ = try h.settle(sectionsView, &s);
        try testing.expectEqual(@as(u32, 1), s.removed[i][j]);
    };
    clickAt(&h, try centerOf(&h, top));
    _ = try h.settle(sectionsView, &s);
    try testing.expectEqual(@as(u32, 1), s.top);
    try testing.expectEqual([2][2]u32{ .{ 1, 1 }, .{ 1, 1 } }, s.removed);
}

const Player = struct { plays: u32 = 0, playing: bool = false, log: Log = .{} };

fn playerView(ui: *Ui, s: *Player) void {
    s.log.builds += 1;
    ui.column(.{ .pad = 16, .gap = 8 });
    defer ui.end();
    // The label and its width change with every click; the key keeps the id.
    if (ui.button(if (s.playing) "Pause playback" else "Play", .{ .key = "play" })) {
        s.playing = !s.playing;
        s.plays += 1;
        s.log.add(if (s.playing) "play" else "pause");
    }
    ui.label("Played {d} times", .{s.plays});
}

test "compat: clicks queued on a keyed button whose label changes each toggle once, in order" {
    var h: Harness = undefined;
    try h.init(testing.allocator, .{ .size = .{ 320, 160 }, .motion = false });
    defer h.deinit();
    var s: Player = .{};
    _ = try h.settle(playerView, &s);
    const play = try h.button("Play");
    const id = play.id;
    const c = play.center();
    // Three clicks at one spot before any frame: the first build changes the label (and width).
    for (0..3) |_| clickAt(&h, c);
    _ = try h.settle(playerView, &s);
    try testing.expectEqual(@as(u32, 3), s.plays);
    try s.log.expectOrder(&.{ "play", "pause", "play" });
    try s.log.expectOneBuildEach();
    const now = try h.button("Pause playback");
    try testing.expectEqual(id, now.id);
    try testing.expect(now.rect.w > play.rect.w); // the clicks landed though it grew under the pointer
    try testing.expect(now.focused); // a click focuses (without the ring)
    try testing.expect(textCommand(&h, "Played 3 times") != null);
}

// ── order: clicks, then typing ────────────────────────────────────────────────────────────────

const Form = struct {
    adds: u32 = 0,
    field: [64]u8 = undefined,
    len: usize = 0,
    log: Log = .{},
};

fn formView(ui: *Ui, s: *Form) void {
    s.log.builds += 1;
    ui.column(.{ .pad = 16, .gap = 8 });
    defer ui.end();
    ui.label("Items: {d}", .{s.adds});
    const field = ui.textTarget("name", ui.place(200, 28));
    while (ui.typed(field)) |t| switch (t) {
        .text => |w| {
            @memcpy(s.field[s.len..][0..w.len], w);
            s.len += w.len;
            s.log.add("text");
        },
        .key => |k| if (k.key == .backspace and s.len > 0) {
            s.len -= 1;
            s.log.add("backspace");
        },
    };
    if (ui.button("Add", .{})) {
        s.adds += 1;
        s.log.add("add");
    }
}

test "compat: clicks queued before typing are taken first, one build each, then the typing in one build" {
    var h: Harness = undefined;
    try h.init(testing.allocator, .{ .size = .{ 320, 200 }, .motion = false });
    defer h.deinit();
    var s: Form = .{};
    _ = try h.settle(formView, &s);
    try h.click("Add");
    try h.click("Add");
    clickAt(&h, (try h.textTarget("name")).center());
    try testing.expect(h.typeText("x"));
    try testing.expect(h.typeText("y"));
    h.tap(.backspace, .{});
    try testing.expect(h.typeText("z"));
    _ = try h.settle(formView, &s);
    try testing.expectEqual(@as(u32, 2), s.adds);
    try testing.expectEqualStrings("xz", s.field[0..s.len]);
    // "x" and "y" commits in a row come out as one piece of text ("xy").
    try s.log.expectOrder(&.{ "add", "add", "text", "backspace", "text" });
    const e = s.log.entries;
    try testing.expect(e[0].build < e[1].build and e[1].build < e[2].build);
    try testing.expectEqual(e[2].build, e[4].build);

    // Interleaved: typing, a click, typing again keep that order.
    s.log = .{ .builds = s.log.builds };
    try testing.expect(h.typeText("a"));
    try h.click("Add"); // takes focus from the field
    clickAt(&h, (try h.textTarget("name")).center());
    try testing.expect(h.typeText("b"));
    _ = try h.settle(formView, &s);
    try s.log.expectOrder(&.{ "text", "add", "text" });
    try testing.expectEqualStrings("xzab", s.field[0..s.len]);
    try testing.expect(textCommand(&h, "Items: 3") != null);
}

// ── hit tests: the frame on screen ────────────────────────────────────────────────────────────

const Shift = struct { down: bool = false, hits: u32 = 0 };

fn shiftView(ui: *Ui, s: *Shift) void {
    ui.column(.{ .pad = 16 });
    defer ui.end();
    if (s.down) _ = ui.place(10, 80);
    if (ui.button("Target", .{})) s.hits += 1;
}

test "compat: input hits what the frame on screen shows, not what the app's state will build" {
    var h: Harness = undefined;
    try h.init(testing.allocator, .{ .size = .{ 240, 200 }, .motion = false });
    defer h.deinit();
    var s: Shift = .{};
    _ = try h.settle(shiftView, &s);
    const up = (try h.button("Target")).center();

    // The state moves the button, but no frame has shown that: a click where it is shown hits it.
    s.down = true;
    const below: [2]f32 = .{ up[0], up[1] + 80 };
    clickAt(&h, below); // where it will be: nothing there yet
    clickAt(&h, up);
    _ = try h.settle(shiftView, &s);
    try testing.expectEqual(@as(u32, 1), s.hits);
    try testing.expectApproxEqAbs(below[1], (try h.button("Target")).center()[1], 0.01);

    // And back: the click goes to where it is now shown, and the build that takes it moves it.
    s.down = false;
    clickAt(&h, below);
    _ = try h.frame(shiftView, &s);
    try testing.expectEqual(@as(u32, 2), s.hits);
    try testing.expectApproxEqAbs(up[1], (try h.button("Target")).center()[1], 0.01);
    _ = try h.settle(shiftView, &s);
    // The pointer stayed at `below`; the button left it: hover follows in one more frame.
    try testing.expect(!(try h.button("Target")).hovered);
}

test "compat: a handle takes presses only where its clip shows it, and a grab there holds outside it (changed after v0.1.0)" {
    const Clipped = struct {
        grabs: u32 = 0,
        moves: u32 = 0,
        releases: u32 = 0,
        fn view(ui: *Ui, s: *@This()) void {
            ui.column(.{ .pad = 10 });
            defer ui.end();
            const area = ui.place(100, 40);
            element(ui, "clip");
            ui.list.pushClip(area) catch |e| ui.fail(e);
            // Half of it hangs out of the clip, to the right.
            const r: draw.Rect = .{ .x = area.right() - 20, .y = area.y, .w = 40, .h = 40 };
            const k = ui.handle("half", r);
            while (ui.dragged(k)) |d| switch (d.phase) {
                .grab => s.grabs += 1,
                .move => s.moves += 1,
                .release => s.releases += 1,
                .cancel => {},
            };
            ui.list.box(r, .{ .fill = ui.theme.focus }, null) catch |e| ui.fail(e);
            ui.list.popClip() catch |e| ui.fail(e);
        }
    };
    var h: Harness = undefined;
    try h.init(testing.allocator, .{ .size = .{ 200, 80 }, .motion = false });
    defer h.deinit();
    var s: Clipped = .{};
    _ = try h.settle(Clipped.view, &s);
    // A press on the visible half starts a drag.
    try testing.expect(h.pixel(100, 30) != h.theme.background.pixel());
    clickAt(&h, .{ 100, 30 });
    _ = try h.settle(Clipped.view, &s);
    try testing.expectEqual(@as(u32, 1), s.grabs);
    s = .{};

    // v0.1.0 grabbed on the hidden half too (clips were paint only). Input now matches what the
    // frame shows: the hidden half reaches nothing.
    try testing.expectEqual(h.theme.background.pixel(), h.pixel(120, 30));
    clickAt(&h, .{ 120, 30 });
    _ = try h.settle(Clipped.view, &s);
    try testing.expectEqual(@as(u32, 0), s.grabs);
    try testing.expect(h.ui.held() == null);

    // A grab on the visible half keeps its capture when the pointer leaves the clip, moves out
    // there and is released there: one grab, its moves, one release.
    h.move(100, 30);
    h.press(100, 30);
    _ = try h.settle(Clipped.view, &s);
    try testing.expect((try h.handle("half")).pressed);
    h.move(125, 30);
    _ = try h.settle(Clipped.view, &s);
    h.move(170, 70);
    _ = try h.settle(Clipped.view, &s);
    // Still captured (shown at rest while the pointer is off it, as a button is).
    try testing.expectEqual((try h.handle("half")).id, h.ui.held().?.id);
    h.release(170, 70);
    _ = try h.settle(Clipped.view, &s);
    try testing.expectEqual(@as(u32, 1), s.grabs);
    try testing.expect(s.moves >= 2);
    try testing.expectEqual(@as(u32, 1), s.releases);
    try testing.expect(h.ui.held() == null);
}

// ── damage: partial redraws against whole ones ────────────────────────────────────────────────

const Paint = struct {
    step: u32 = 0,
    show_gone: bool = true,
};

fn paintView(ui: *Ui, s: *Paint) void {
    ui.column(.{ .pad = 10, .gap = 6 });
    defer ui.end();
    ui.label("Frame {d}", .{s.step});
    const f: f32 = @floatFromInt(s.step);
    // Clipped: a shadowed box that slides through a clip, half out of it at both ends.
    const area = ui.place(180, 50);
    element(ui, "clipped");
    ui.list.pushClip(area) catch |e| ui.fail(e);
    ui.list.box(.{ .x = area.x - 40 + f * 13.3, .y = area.y + 8, .w = 60, .h = 30 }, .{ .radius = 7, .fill = ui.theme.focus }, .{ .dy = 5, .blur = 14, .color = .hexAlpha(0x000000, 0.6) }) catch |e| ui.fail(e);
    ui.list.popClip() catch |e| ui.fail(e);
    // A shadow that moves by fractions of a pixel.
    const lane = ui.place(220, 50);
    box(ui, "mover", .{ .x = lane.x + 3.37 * f, .y = lane.y + 6 + 0.61 * f, .w = 70, .h = 26 }, .{ .radius = 8, .fill = ui.theme.normal.fill }, .{ .dx = 2.5, .dy = 6, .blur = 18, .spread = 2, .color = .hexAlpha(0x000000, 0.55) });
    // Something that goes away, with a big shadow: its old paint area must be cleared.
    const spot = ui.place(120, 50);
    if (s.show_gone) box(ui, "gone", .{ .x = spot.x + 20, .y = spot.y + 10, .w = 60, .h = 24 }, .{ .radius = 6, .fill = ui.theme.primary.fill }, .{ .dy = 8, .blur = 24, .spread = 3, .color = .hexAlpha(0x000000, 0.7) });
    _ = ui.button("Steady", .{});
}

test "compat: partial redraws equal whole ones at fractional scales, with clips, moving shadows and removal" {
    for ([_]u32{ 120, 150, 180, 210, 240 }) |per120| for ([_]root.Theme{ .dark, .light }) |theme| {
        var h: Harness = undefined;
        // `check_every_frame` compares each partial redraw with a whole one, byte for byte.
        try h.init(testing.allocator, .{ .size = .{ 260, 260 }, .scale = .{ .per120 = per120 }, .theme = theme, .motion = false });
        defer h.deinit();
        var s: Paint = .{};
        _ = try h.settle(paintView, &s);
        const whole = h.width * h.height;
        for (1..16) |i| {
            s.step = @intCast(i);
            const out = try h.frame(paintView, &s);
            try testing.expect(!out.damage.isEmpty());
            // Partial: what moved, not the window.
            try testing.expect(out.damage.area() < whole / 2);
        }
        // Removal: the previous paint area, shadow included, is redrawn to background.
        const before = try testing.allocator.dupe(u32, h.pixels);
        defer testing.allocator.free(before);
        s.show_gone = false;
        const out = try h.frame(paintView, &s);
        try testing.expect(!out.damage.isEmpty());
        const spot_box = (draw.Rect{ .x = 10 + 20, .y = 10 + bodyLine(&h) + 6 + 50 + 6 + 50 + 6 + 10, .w = 60, .h = 24 }).cover(h.scale, 0);
        var removed_outside: usize = 0;
        for (before, h.pixels, 0..) |was, now, p| if (was != now) {
            const x: i32 = @intCast(p % h.width);
            const y: i32 = @intCast(p / h.width);
            if (x < spot_box.x0 or x >= spot_box.x1 or y < spot_box.y0 or y >= spot_box.y1) removed_outside += 1;
        };
        // Each theme and scale must clear shadow pixels beyond the box itself.
        try testing.expect(removed_outside > 100);
        // Nothing else changes: one more frame with the same state has no damage.
        const again = try h.frame(paintView, &s);
        try testing.expect(again.damage.isEmpty());
    };
}

test "released: damage of content moving wholly outside its clip" {
    const Hidden = struct {
        x: f32 = 0,
        fn view(ui: *Ui, s: *@This()) void {
            ui.column(.{ .pad = 10 });
            defer ui.end();
            const area = ui.place(60, 40);
            element(ui, "hidden");
            ui.list.pushClip(area) catch |e| ui.fail(e);
            ui.list.box(.{ .x = 150 + s.x, .y = area.y, .w = 20, .h = 20 }, .{ .fill = ui.theme.focus }, null) catch |e| ui.fail(e);
            ui.list.popClip() catch |e| ui.fail(e);
        }
    };
    var h: Harness = undefined;
    try h.init(testing.allocator, .{ .size = .{ 240, 80 }, .motion = false });
    defer h.deinit();
    var s: Hidden = .{};
    _ = try h.settle(Hidden.view, &s);
    s.x = 30;
    const out = try h.frame(Hidden.view, &s);
    // v0.1.0 limits an element's damage to its clip: an invisible move repaints nothing.
    try testing.expect(out.damage.isEmpty());
}

test "compat: steady frames of the custom control and the row allocate nothing (frames 10 to 20)" {
    var failing = std.testing.FailingAllocator.init(testing.allocator, .{});
    var h: Harness = undefined;
    try h.init(failing.allocator(), .{ .size = .{ 360, 260 }, .check_every_frame = false });
    defer h.deinit();
    var s: Custom = .{};
    _ = try h.settle(customView, &s);
    clickAt(&h, (try h.textTarget("field")).center());
    var k: [2]f32 = undefined;
    var marks: [2]usize = undefined;
    for (0..21) |i| {
        if (i == 10) marks = .{ failing.alloc_index, failing.resize_index };
        // Drag the puck, type, move the shadowed card.
        switch (i % 4) {
            0 => {
                k = (try h.handle("knob")).center();
                h.move(k[0], k[1]);
                h.press(k[0], k[1]);
            },
            1 => h.move(k[0] + @as(f32, @floatFromInt(i)), k[1]),
            2 => h.release(k[0] + @as(f32, @floatFromInt(i)), k[1]),
            else => try testing.expect(h.typeText("é")),
        }
        s.card_x = @floatFromInt(i % 7);
        h.advance(16 * ms);
        _ = try h.frame(customView, &s);
    }
    try testing.expect(s.log.count("grab") >= 4);
    try testing.expectEqualStrings("ééééé", s.field[0..s.field_len]);
    try testing.expectEqual(marks[0], failing.alloc_index);
    try testing.expectEqual(marks[1], failing.resize_index);
}

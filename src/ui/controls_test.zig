//! Toggles and segmented controls through the headless harness, in both layout paths: pointer,
//! keyboard (one Tab stop per group, arrows that pick, Space and Enter as on a button),
//! cancelling, disabled and missing choices, the app's value never written by a redraw, stable
//! ids, resizes, clips at fractional scales, failed frames, queued input, slides that are
//! interrupted or cut short, damage, idle, memory and pictures. Every frame is also checked byte
//! for byte against a whole redraw (`Harness.check_every_frame`).

const std = @import("std");
const draw = @import("draw");
const text = @import("text");
const root = @import("root.zig");
const anim = @import("anim.zig");
const segmented_mod = @import("segmented.zig");
const testing = std.testing;

const Ui = root.Ui;
const Choice = root.Choice;
const Harness = root.testing.Harness;
const helpers = @import("test_helpers.zig");
const ms = std.time.ns_per_ms;

const resize = helpers.resize;
const clickAt = helpers.clickAt;
const focusedId = helpers.focusedId;

// ── fixtures ──────────────────────────────────────────────────────────────────────────────────

const sides = [_]Choice{ .{ .label = "Left" }, .{ .label = "Bottom" }, .{ .label = "Right" }, .{ .label = "Top", .enabled = false } };

/// A settings page: two toggles, a disabled one, and the panel position.
const Settings = struct {
    blur: bool = true,
    follows: bool = false,
    locked: bool = true,
    panel: usize = 1,
    choices: []const Choice = &sides,
    /// Inside a flexible region instead of placed at once.
    flexible: bool = false,
    /// How many times each call returned true.
    blur_changes: u32 = 0,
    follow_changes: u32 = 0,
    locked_changes: u32 = 0,
    panel_changes: u32 = 0,
    /// What the panel was set to, each time it changed.
    picks: [64]usize = undefined,
    pick_count: usize = 0,
    builds: u32 = 0,
};

fn settingsView(ui: *Ui, s: *Settings) void {
    s.builds += 1;
    ui.column(.{ .pad = 12, .gap = 8 });
    defer ui.end();
    if (s.flexible) ui.flex(.{ .w = .grow, .gap = 8 });
    defer if (s.flexible) ui.end();
    if (ui.toggle("Blur behind", &s.blur)) s.blur_changes += 1;
    if (ui.segmented("Panel position", &s.panel, s.choices, .{})) {
        s.panel_changes += 1;
        if (s.pick_count < s.picks.len) s.picks[s.pick_count] = s.panel;
        s.pick_count += 1;
    }
    if (ui.toggle("Focus follows the mouse", &s.follows)) s.follow_changes += 1;
    if (ui.toggleWith("Locked", &s.locked, .{ .enabled = false })) s.locked_changes += 1;
}

fn start(h: *Harness, s: *Settings, options: root.testing.Options) !void {
    try h.init(testing.allocator, options);
    errdefer h.deinit();
    _ = try h.settle(settingsView, s);
}

fn id(h: *Harness, group: []const u8, label: []const u8) !root.Id {
    return (try h.choice(group, label)).id;
}

/// The value a toggle's knob, or a segmented control's selection, shows now.
fn slideOf(h: *const Harness, which: root.Id) f32 {
    for (h.ui.states.items) |*st| if (st.id == which) return st.slide.value(h.now);
    return std.math.nan(f32);
}

/// Whether a text command in the frame on screen shows exactly `words`.
fn shows(h: *const Harness, words: []const u8) bool {
    return helpers.textCommand(h, words) != null;
}

fn showsCut(h: *const Harness, prefix: []const u8) bool {
    for (h.ui.list.commands.items) |*cmd| switch (cmd.*) {
        .text => |*t| {
            const w = h.ui.list.textOf(t);
            if (std.mem.endsWith(u8, w, text.ellipsis) and std.mem.startsWith(u8, prefix, w[0 .. w.len - text.ellipsis.len])) return true;
        },
        else => {},
    };
    return false;
}

const layouts = [_]bool{ false, true };

// ── the toggle ────────────────────────────────────────────────────────────────────────────────

test "toggle: a click flips the app's value once and returns true once; redraws never write it" {
    for (layouts) |flexible| {
        var h: Harness = undefined;
        var s: Settings = .{ .flexible = flexible };
        try start(&h, &s, .{ .size = .{ 360, 260 }, .motion = false });
        defer h.deinit();
        const blur = try h.toggle("Blur behind");
        try testing.expect(blur.checked and blur.enabled and blur.tab_stop);
        try testing.expectEqual(root.Role.toggle, blur.role);
        try h.clickToggle("Blur behind");
        _ = try h.settle(settingsView, &s);
        try testing.expect(!s.blur);
        try testing.expectEqual(@as(u32, 1), s.blur_changes);
        try testing.expect(!(try h.toggle("Blur behind")).checked);
        // The app changes it itself: shown at once, and no change is reported.
        s.blur = true;
        h.ui.needs = true;
        _ = try h.settle(settingsView, &s);
        try testing.expect((try h.toggle("Blur behind")).checked);
        for (0..5) |_| {
            h.ui.needs = true;
            _ = try h.settle(settingsView, &s);
        }
        try testing.expect(s.blur);
        try testing.expectEqual(@as(u32, 1), s.blur_changes);
        try testing.expectEqual(@as(u32, 0), s.follow_changes);
        // A click on its label flips it too.
        const label_point: [2]f32 = .{ blur.rect.x + 4, blur.rect.y + blur.rect.h / 2 };
        clickAt(&h, label_point);
        _ = try h.settle(settingsView, &s);
        try testing.expect(!s.blur);
        try testing.expectEqual(@as(u32, 2), s.blur_changes);
    }
}

test "toggle: Enter flips on key down and never on repeat; Space on release; Escape, Tab and focus loss cancel Space" {
    for (layouts) |flexible| {
        var h: Harness = undefined;
        var s: Settings = .{ .flexible = flexible };
        try start(&h, &s, .{ .size = .{ 360, 260 }, .motion = false });
        defer h.deinit();
        h.tap(.tab, .{});
        _ = try h.settle(settingsView, &s);
        try testing.expectEqual((try h.toggle("Blur behind")).id, focusedId(&h).?);
        h.key(.enter, true, .{});
        h.repeat(.enter, .{});
        h.repeat(.enter, .{});
        h.key(.enter, false, .{});
        _ = try h.settle(settingsView, &s);
        try testing.expect(!s.blur);
        try testing.expectEqual(@as(u32, 1), s.blur_changes);
        // Space: held shows pressed, flips on release only.
        h.key(.space, true, .{});
        h.repeat(.space, .{});
        _ = try h.settle(settingsView, &s);
        try testing.expect((try h.toggle("Blur behind")).pressed);
        try testing.expect(!s.blur);
        h.key(.space, false, .{});
        _ = try h.settle(settingsView, &s);
        try testing.expect(s.blur);
        try testing.expectEqual(@as(u32, 2), s.blur_changes);
        // Escape, the window losing focus, and Tab away each let go without flipping.
        h.key(.space, true, .{});
        h.tap(.escape, .{});
        h.key(.space, false, .{});
        h.key(.space, true, .{});
        _ = h.send(.{ .window_focus = false });
        _ = h.send(.{ .window_focus = true });
        h.key(.space, false, .{});
        _ = try h.settle(settingsView, &s);
        try testing.expect(s.blur);
        try testing.expectEqual(@as(u32, 2), s.blur_changes);
        // With Ctrl, neither key does anything.
        h.tap(.enter, .{ .ctrl = true });
        h.key(.space, true, .{ .ctrl = true });
        h.key(.space, false, .{ .ctrl = true });
        _ = try h.settle(settingsView, &s);
        try testing.expectEqual(@as(u32, 2), s.blur_changes);
    }
}

test "toggle: a press dragged off flips nothing; dragged back on, it flips; a cancel flips nothing" {
    for (layouts) |flexible| {
        var h: Harness = undefined;
        var s: Settings = .{ .flexible = flexible };
        try start(&h, &s, .{ .size = .{ 360, 260 }, .motion = false });
        defer h.deinit();
        const c = (try h.toggle("Blur behind")).center();
        h.move(c[0], c[1]);
        h.press(c[0], c[1]);
        _ = try h.settle(settingsView, &s);
        try testing.expect((try h.toggle("Blur behind")).pressed);
        h.move(c[0], 250);
        _ = try h.settle(settingsView, &s);
        try testing.expect(!(try h.toggle("Blur behind")).pressed);
        h.release(c[0], 250);
        _ = try h.settle(settingsView, &s);
        try testing.expectEqual(@as(u32, 0), s.blur_changes);
        h.press(c[0], c[1]);
        h.move(c[0], 250);
        h.move(c[0], c[1]);
        h.release(c[0], c[1]);
        _ = try h.settle(settingsView, &s);
        try testing.expectEqual(@as(u32, 1), s.blur_changes);
        h.press(c[0], c[1]);
        _ = h.send(.pointer_cancel);
        h.release(c[0], c[1]);
        _ = try h.settle(settingsView, &s);
        try testing.expectEqual(@as(u32, 1), s.blur_changes);
        // Another button than the left one never flips it.
        _ = h.send(.{ .pointer_press = .{ .x = c[0], .y = c[1], .button = .right } });
        _ = h.send(.{ .pointer_release = .{ .x = c[0], .y = c[1], .button = .right } });
        _ = try h.settle(settingsView, &s);
        try testing.expectEqual(@as(u32, 1), s.blur_changes);
    }
}

test "toggle: a disabled one shows its value, never flips, takes no focus and is skipped by Tab" {
    for (layouts) |flexible| {
        var h: Harness = undefined;
        var s: Settings = .{ .flexible = flexible };
        try start(&h, &s, .{ .size = .{ 360, 260 }, .motion = false });
        defer h.deinit();
        const locked = try h.toggle("Locked");
        try testing.expect(locked.checked and !locked.enabled and !locked.tab_stop);
        try h.clickToggle("Locked");
        _ = try h.settle(settingsView, &s);
        try testing.expect(s.locked);
        try testing.expectEqual(@as(u32, 0), s.locked_changes);
        try testing.expect(h.ui.focused() == null);
        // Blur, the panel's stop, Focus follows, then round to Blur: Locked is skipped.
        var seen: [4]root.Id = undefined;
        for (&seen) |*f| {
            h.tap(.tab, .{});
            f.* = focusedId(&h).?;
        }
        try testing.expectEqual((try h.toggle("Blur behind")).id, seen[0]);
        try testing.expectEqual(try id(&h, "Panel position", "Bottom"), seen[1]);
        try testing.expectEqual((try h.toggle("Focus follows the mouse")).id, seen[2]);
        try testing.expectEqual(seen[0], seen[3]);
    }
}

test "toggle: a key keeps its focus and slide when the label changes; without one it is a new toggle" {
    const Keyed = struct {
        on: bool = false,
        words: []const u8 = "Wi-Fi",
        keyed: bool = true,
        fn view(ui: *Ui, s: *@This()) void {
            ui.column(.{ .pad = 10 });
            defer ui.end();
            _ = ui.toggleWith(s.words, &s.on, .{ .key = if (s.keyed) "wifi" else null });
        }
    };
    var h: Harness = undefined;
    try h.init(testing.allocator, .{ .size = .{ 300, 80 }, .motion = false });
    defer h.deinit();
    var s: Keyed = .{};
    _ = try h.settle(Keyed.view, &s);
    h.tap(.tab, .{});
    _ = try h.settle(Keyed.view, &s);
    const was = focusedId(&h).?;
    s.words = "Wireless";
    _ = try h.frame(Keyed.view, &s);
    try testing.expectEqual(was, focusedId(&h).?);
    h.tap(.enter, .{});
    _ = try h.settle(Keyed.view, &s);
    try testing.expect(s.on);
    s.keyed = false;
    h.ui.needs = true;
    _ = try h.settle(Keyed.view, &s);
    try testing.expect(focusedId(&h).? != was);
    try testing.expectEqual((try h.toggle("Wireless")).id, focusedId(&h).?);
}

test "toggle: the knob slides from the click's time, turns round from where it is, and then nothing asks for frames" {
    var h: Harness = undefined;
    var s: Settings = .{};
    try start(&h, &s, .{ .size = .{ 360, 260 } });
    defer h.deinit();
    const t = h.ui.theme;
    const follows = try h.toggle("Focus follows the mouse");
    const c = follows.center();
    h.move(300, 250);
    _ = try h.settle(settingsView, &s);
    const t0 = h.now;
    h.move(c[0], c[1]);
    h.press(c[0], c[1]);
    h.release(c[0], c[1]);
    // The frame comes 50 ms late: the knob is where it would be 50 ms in.
    h.advance(50 * ms);
    _ = try h.frame(settingsView, &s);
    try testing.expect(s.follows);
    const want = anim.easeOut(@as(f32, 50) / 150);
    try testing.expectApproxEqAbs(want, slideOf(&h, follows.id), 1e-6);
    try testing.expect(h.ui.needsFrame());
    // Clicked again 30 ms later: it turns round from where it is then, towards off.
    h.advance(30 * ms);
    const at = slideOf(&h, follows.id);
    h.press(c[0], c[1]);
    h.release(c[0], c[1]);
    h.advance(20 * ms);
    _ = try h.frame(settingsView, &s);
    try testing.expect(!s.follows);
    const back = at + (0 - at) * anim.easeOut(@as(f32, 20) / @as(f32, @floatFromInt(t.slide_ns / ms)));
    try testing.expectApproxEqAbs(back, slideOf(&h, follows.id), 1e-6);
    _ = t0;
    _ = try h.settle(settingsView, &s);
    try testing.expectEqual(@as(f32, 0), slideOf(&h, follows.id));
    try testing.expect(!h.ui.needsFrame() and h.ui.deadline() == null);
    try testing.expectEqual(@as(u32, 2), s.follow_changes);
}

test "toggle: reduced motion puts the knob in place at once, also in the middle of a slide" {
    var h: Harness = undefined;
    var s: Settings = .{};
    try start(&h, &s, .{ .size = .{ 360, 260 } });
    defer h.deinit();
    const follows = try h.toggle("Focus follows the mouse");
    try h.clickToggle("Focus follows the mouse");
    h.advance(16 * ms);
    _ = try h.frame(settingsView, &s);
    const mid = slideOf(&h, follows.id);
    try testing.expect(mid > 0 and mid < 1);
    h.ui.setMotion(false);
    _ = try h.frame(settingsView, &s);
    try testing.expectEqual(@as(f32, 1), slideOf(&h, follows.id));
    try testing.expect(!h.ui.animating);
    try h.clickToggle("Focus follows the mouse");
    _ = try h.frame(settingsView, &s);
    try testing.expectEqual(@as(f32, 0), slideOf(&h, follows.id));
}

// ── the segmented control: values ─────────────────────────────────────────────────────────────

test "segmented: a click picks a choice and returns true; the picked one or a disabled one changes nothing" {
    for (layouts) |flexible| {
        var h: Harness = undefined;
        var s: Settings = .{ .flexible = flexible };
        try start(&h, &s, .{ .size = .{ 420, 260 }, .motion = false });
        defer h.deinit();
        const group = try h.segmented("Panel position");
        try testing.expectEqual(root.Role.segmented, group.role);
        try testing.expect(!group.tab_stop);
        const bottom = try h.choice("Panel position", "Bottom");
        try testing.expect(bottom.selected and bottom.tab_stop);
        try testing.expectEqual(group.id, bottom.group.?);
        try testing.expectEqual(bottom.id, (try h.picked("Panel position")).id);
        try h.clickChoice("Panel position", "Right");
        _ = try h.settle(settingsView, &s);
        try testing.expectEqual(@as(usize, 2), s.panel);
        try testing.expectEqual(@as(u32, 1), s.panel_changes);
        const right = try h.choice("Panel position", "Right");
        try testing.expect(right.selected and right.tab_stop and right.focused);
        try testing.expect(!(try h.choice("Panel position", "Bottom")).tab_stop);
        // Again on the picked one: nothing changes, nothing is reported.
        try h.clickChoice("Panel position", "Right");
        _ = try h.settle(settingsView, &s);
        try testing.expectEqual(@as(u32, 1), s.panel_changes);
        // The disabled one takes the press and does nothing; what is behind gets nothing either.
        const top = try h.choice("Panel position", "Top");
        try testing.expect(!top.enabled and !top.tab_stop);
        try h.clickChoice("Panel position", "Top");
        _ = try h.settle(settingsView, &s);
        try testing.expectEqual(@as(usize, 2), s.panel);
        try testing.expectEqual(@as(u32, 1), s.panel_changes);
        try testing.expectEqual(right.id, focusedId(&h).?);
    }
}

test "segmented: an index out of range, a disabled pick and an empty list are shown, never rewritten" {
    for (layouts) |flexible| {
        var h: Harness = undefined;
        var s: Settings = .{ .flexible = flexible, .panel = std.math.maxInt(usize) };
        try start(&h, &s, .{ .size = .{ 420, 260 }, .motion = false });
        defer h.deinit();
        // Out of range: nothing picked, and the stop is the first choice.
        try testing.expectError(error.NotFound, h.picked("Panel position"));
        try testing.expect((try h.choice("Panel position", "Left")).tab_stop);
        for (0..3) |_| {
            h.ui.needs = true;
            _ = try h.settle(settingsView, &s);
        }
        try testing.expectEqual(@as(usize, std.math.maxInt(usize)), s.panel);
        // Tab lands on the first choice without picking it; Space picks it.
        h.tap(.tab, .{});
        h.tap(.tab, .{});
        _ = try h.settle(settingsView, &s);
        try testing.expectEqual(try id(&h, "Panel position", "Left"), focusedId(&h).?);
        try testing.expectEqual(@as(u32, 0), s.panel_changes);
        h.tap(.space, .{});
        _ = try h.settle(settingsView, &s);
        try testing.expectEqual(@as(usize, 0), s.panel);
        try testing.expectEqual(@as(u32, 1), s.panel_changes);
        // A disabled choice picked by the app: shown picked and disabled; the stop is "Left".
        s.panel = 3;
        h.ui.needs = true;
        _ = try h.settle(settingsView, &s);
        const top = try h.picked("Panel position");
        try testing.expect(top.selected and !top.enabled and !top.tab_stop);
        try testing.expectEqual(try id(&h, "Panel position", "Top"), top.id);
        try testing.expect((try h.choice("Panel position", "Left")).tab_stop);
        try testing.expectEqual(@as(usize, 3), s.panel);
        // An empty list: an empty track, no choices, nothing to focus; the value is kept.
        s.choices = &.{};
        h.ui.needs = true;
        _ = try h.settle(settingsView, &s);
        const group = try h.segmented("Panel position");
        try testing.expect(group.rect.w > 0);
        try testing.expectError(error.NotFound, h.choice("Panel position", "Left"));
        try testing.expectEqual(@as(usize, 3), s.panel);
        try testing.expect(h.ui.focused() == null or h.ui.focused().?.role != .segment);
        // Back: the value still names "Top".
        s.choices = &sides;
        h.ui.needs = true;
        _ = try h.settle(settingsView, &s);
        try testing.expectEqual(try id(&h, "Panel position", "Top"), (try h.picked("Panel position")).id);
        try testing.expectEqual(@as(u32, 1), s.panel_changes);
    }
}

test "segmented: a whole control disabled picks nothing and is skipped by Tab" {
    const Off = struct {
        on: bool = false,
        corner: usize = 1,
        changes: u32 = 0,
        fn view(ui: *Ui, s: *@This()) void {
            ui.column(.{ .pad = 10, .gap = 6 });
            defer ui.end();
            const shapes = [_]Choice{ .{ .label = "Round" }, .{ .label = "Square" } };
            if (ui.segmented("Corners", &s.corner, &shapes, .{ .enabled = false })) s.changes += 1;
            _ = ui.toggle("Shadows", &s.on);
        }
    };
    var h: Harness = undefined;
    try h.init(testing.allocator, .{ .size = .{ 300, 120 }, .motion = false });
    defer h.deinit();
    var s: Off = .{};
    _ = try h.settle(Off.view, &s);
    try testing.expect(!(try h.segmented("Corners")).enabled);
    try h.clickChoice("Corners", "Round");
    h.tap(.tab, .{});
    _ = try h.settle(Off.view, &s);
    try testing.expectEqual((try h.toggle("Shadows")).id, focusedId(&h).?);
    try testing.expectEqual(@as(usize, 1), s.corner);
    try testing.expectEqual(@as(u32, 0), s.changes);
    try testing.expect((try h.picked("Corners")).selected);
}

// ── the segmented control: keyboard ───────────────────────────────────────────────────────────

test "segmented: one Tab stop; arrows move focus and selection together, skip disabled choices and stop at the ends" {
    for (layouts) |flexible| {
        var h: Harness = undefined;
        var s: Settings = .{ .flexible = flexible };
        try start(&h, &s, .{ .size = .{ 420, 260 }, .motion = false });
        defer h.deinit();
        h.tap(.tab, .{});
        h.tap(.tab, .{});
        _ = try h.settle(settingsView, &s);
        try testing.expectEqual(try id(&h, "Panel position", "Bottom"), focusedId(&h).?);
        try testing.expect((try h.choice("Panel position", "Bottom")).focused);
        h.tap(.right, .{});
        _ = try h.settle(settingsView, &s);
        try testing.expectEqual(@as(usize, 2), s.panel);
        try testing.expectEqual(try id(&h, "Panel position", "Right"), focusedId(&h).?);
        // "Top" is disabled: Right stays at "Right", and nothing changes.
        h.tap(.right, .{});
        h.repeat(.right, .{});
        _ = try h.settle(settingsView, &s);
        try testing.expectEqual(@as(usize, 2), s.panel);
        try testing.expectEqual(@as(u32, 1), s.panel_changes);
        // Held Left repeats down to the first choice and stops there.
        h.key(.left, true, .{});
        h.repeat(.left, .{});
        h.repeat(.left, .{});
        h.repeat(.left, .{});
        h.key(.left, false, .{});
        _ = try h.settle(settingsView, &s);
        try testing.expectEqual(@as(usize, 0), s.panel);
        try testing.expectEqualSlices(usize, &.{ 2, 1, 0 }, s.picks[0..s.pick_count]);
        // End goes to the last choice that can take focus, Home back to the first.
        h.tap(.end, .{});
        _ = try h.settle(settingsView, &s);
        try testing.expectEqual(@as(usize, 2), s.panel);
        h.tap(.home, .{});
        _ = try h.settle(settingsView, &s);
        try testing.expectEqual(@as(usize, 0), s.panel);
        try testing.expectEqual(@as(u32, 5), s.panel_changes);
        // Up and Down, and arrows with Shift, Ctrl, Alt or Super, are left alone.
        h.tap(.up, .{});
        h.tap(.down, .{});
        for ([_]root.event.Mods{ .{ .shift = true }, .{ .ctrl = true }, .{ .alt = true }, .{ .super = true } }) |m| h.tap(.right, m);
        _ = try h.settle(settingsView, &s);
        try testing.expectEqual(@as(usize, 0), s.panel);
        try testing.expectEqual(try id(&h, "Panel position", "Left"), focusedId(&h).?);
        // Tab leaves the group for the next control; Shift+Tab comes back to its stop.
        h.tap(.tab, .{});
        try testing.expectEqual((try h.toggle("Focus follows the mouse")).id, focusedId(&h).?);
        h.tap(.tab, .{ .shift = true });
        try testing.expectEqual(try id(&h, "Panel position", "Left"), focusedId(&h).?);
        h.tap(.tab, .{ .shift = true });
        try testing.expectEqual((try h.toggle("Blur behind")).id, focusedId(&h).?);
        try testing.expectEqual(@as(u32, 0), s.blur_changes + s.follow_changes);
    }
}

test "segmented: arrows before a frame are handed out in order, one build each, and agree with the frame on screen" {
    var h: Harness = undefined;
    var s: Settings = .{};
    try start(&h, &s, .{ .size = .{ 420, 260 }, .motion = false });
    defer h.deinit();
    h.tap(.tab, .{});
    h.tap(.tab, .{});
    _ = try h.settle(settingsView, &s);
    // Right, Right (nothing past "Right"), Left, a click on "Left", Enter on it: before any frame.
    h.tap(.right, .{});
    h.tap(.right, .{});
    h.tap(.left, .{});
    try h.clickChoice("Panel position", "Left");
    h.tap(.enter, .{});
    const builds = s.builds;
    _ = try h.settle(settingsView, &s);
    try testing.expectEqualSlices(usize, &.{ 2, 1, 0 }, s.picks[0..s.pick_count]);
    try testing.expectEqual(@as(u32, 3), s.panel_changes);
    // One build per pick, one per click that changed nothing, one to show the last.
    try testing.expect(s.builds - builds <= 7);
    try testing.expectEqual(try id(&h, "Panel position", "Left"), focusedId(&h).?);
}

test "segmented: Space held on a choice is let go by an arrow, Escape or losing the window" {
    var h: Harness = undefined;
    var s: Settings = .{ .panel = std.math.maxInt(usize) };
    try start(&h, &s, .{ .size = .{ 420, 260 }, .motion = false });
    defer h.deinit();
    h.tap(.tab, .{});
    h.tap(.tab, .{});
    // Space down on "Left" (focused, not picked), then Right: "Bottom" is picked, "Left" never.
    h.key(.space, true, .{});
    _ = try h.settle(settingsView, &s);
    try testing.expect((try h.choice("Panel position", "Left")).pressed);
    h.tap(.right, .{});
    _ = try h.settle(settingsView, &s);
    // Space is still down, but neither the choice it left nor the new one looks held.
    try testing.expect(!(try h.choice("Panel position", "Left")).pressed);
    try testing.expect(!(try h.choice("Panel position", "Bottom")).pressed);
    h.key(.space, false, .{});
    _ = try h.settle(settingsView, &s);
    try testing.expectEqualSlices(usize, &.{1}, s.picks[0..s.pick_count]);
    // Space on "Bottom" (picked) then Escape, or the window losing focus: nothing.
    h.tap(.left, .{});
    _ = try h.settle(settingsView, &s);
    try testing.expectEqual(@as(usize, 0), s.panel);
    h.tap(.right, .{});
    h.key(.space, true, .{});
    h.tap(.escape, .{});
    h.key(.space, false, .{});
    h.key(.space, true, .{});
    _ = h.send(.{ .window_focus = false });
    h.key(.space, false, .{});
    _ = h.send(.{ .window_focus = true });
    _ = try h.settle(settingsView, &s);
    try testing.expectEqualSlices(usize, &.{ 1, 0, 1 }, s.picks[0..s.pick_count]);
}

test "segmented: a press dragged to another choice picks nothing; a cancel picks nothing" {
    for (layouts) |flexible| {
        var h: Harness = undefined;
        var s: Settings = .{ .flexible = flexible };
        try start(&h, &s, .{ .size = .{ 420, 260 }, .motion = false });
        defer h.deinit();
        const left = (try h.choice("Panel position", "Left")).center();
        const right = (try h.choice("Panel position", "Right")).center();
        h.move(left[0], left[1]);
        h.press(left[0], left[1]);
        _ = try h.settle(settingsView, &s);
        try testing.expect((try h.choice("Panel position", "Left")).pressed);
        h.move(right[0], right[1]);
        _ = try h.settle(settingsView, &s);
        // Held elsewhere: neither lights up.
        try testing.expect(!(try h.choice("Panel position", "Left")).pressed);
        try testing.expect(!(try h.choice("Panel position", "Right")).hovered);
        h.release(right[0], right[1]);
        h.press(left[0], left[1]);
        _ = h.send(.pointer_cancel);
        _ = try h.settle(settingsView, &s);
        try testing.expectEqual(@as(usize, 1), s.panel);
        try testing.expectEqual(@as(u32, 0), s.panel_changes);
    }
}

test "segmented: keyed choices keep focus through a reorder and a new label; a removed one hands focus to the stop" {
    const a = [_]Choice{ .{ .label = "Left", .key = "l" }, .{ .label = "Bottom", .key = "b" }, .{ .label = "Right", .key = "r" } };
    const b = [_]Choice{ .{ .label = "Right", .key = "r" }, .{ .label = "Left", .key = "l" }, .{ .label = "Bottom", .key = "b" } };
    const c = [_]Choice{ .{ .label = "Gauche", .key = "l" }, .{ .label = "Bas", .key = "b" } };
    var h: Harness = undefined;
    var s: Settings = .{ .choices = &a };
    try start(&h, &s, .{ .size = .{ 420, 260 }, .motion = false });
    defer h.deinit();
    h.tap(.tab, .{});
    h.tap(.tab, .{});
    h.tap(.right, .{});
    _ = try h.settle(settingsView, &s);
    const r = try id(&h, "Panel position", "Right");
    try testing.expectEqual(r, focusedId(&h).?);
    // Reordered: focus stays on "Right"; the index is a place, so it now names "Bottom".
    s.choices = &b;
    h.ui.needs = true;
    _ = try h.settle(settingsView, &s);
    try testing.expectEqual(r, focusedId(&h).?);
    try testing.expectEqual(try id(&h, "Panel position", "Bottom"), (try h.picked("Panel position")).id);
    try testing.expectEqual(@as(usize, 2), s.panel);
    // Relabelled, and "Right" removed: index 2 is past the end, so nothing is picked and the
    // stop, which focus moves to, is the first choice. The ids of the others didn't change.
    const l = try id(&h, "Panel position", "Left");
    s.choices = &c;
    h.ui.needs = true;
    _ = try h.settle(settingsView, &s);
    try testing.expectEqual(l, try id(&h, "Panel position", "Gauche"));
    try testing.expectEqual(l, focusedId(&h).?);
    try testing.expectError(error.NotFound, h.picked("Panel position"));
    try testing.expectEqual(@as(usize, 2), s.panel);
    try testing.expectEqual(@as(u32, 1), s.panel_changes);
    // The keyboard still works from there.
    h.tap(.right, .{});
    _ = try h.settle(settingsView, &s);
    try testing.expectEqual(@as(usize, 1), s.panel);
}

test "focus goes to the widget after the one that went, however many before it go in the same build" {
    const Rows = struct {
        rows: []const []const u8,
        fn view(ui: *Ui, s: *@This()) void {
            ui.column(.{});
            defer ui.end();
            for (s.rows) |r| _ = ui.button(r, .{});
        }
    };
    const Case = struct { []const []const u8, []const u8 };
    for ([_]Case{
        .{ &.{ "D", "E", "F" }, "D" }, // it was drawn third and D is first now: "third" would be F
        .{ &.{ "A", "D", "E", "F" }, "D" },
        .{ &.{ "New", "A", "B", "D", "E" }, "D" },
        .{ &.{ "A", "B", "Undo", "D" }, "Undo" }, // what stands in its place now
        .{ &.{ "A", "B" }, "B" }, // nothing after it: the last
    }) |case| {
        var h: Harness = undefined;
        try h.init(testing.allocator, .{ .size = .{ 200, 300 }, .motion = false });
        defer h.deinit();
        var s: Rows = .{ .rows = &.{ "A", "B", "C", "D", "E", "F" } };
        _ = try h.settle(Rows.view, &s);
        for (0..3) |_| h.tap(.tab, .{});
        _ = try h.settle(Rows.view, &s);
        try testing.expect((try h.button("C")).focused);
        s.rows = case[0];
        h.ui.needs = true;
        _ = try h.settle(Rows.view, &s);
        try testing.expect((try h.button(case[1])).focused);
    }
}

test "segmented: two choices with one label and no key are a duplicate id" {
    const Twice = struct {
        i: usize = 0,
        fn view(ui: *Ui, s: *@This()) void {
            const same = [_]Choice{ .{ .label = "Auto" }, .{ .label = "Auto" } };
            _ = ui.segmented("Mode", &s.i, &same, .{});
        }
    };
    var h: Harness = undefined;
    try h.init(testing.allocator, .{ .size = .{ 300, 60 }, .motion = false });
    defer h.deinit();
    var s: Twice = .{};
    if (!std.debug.runtime_safety) return error.SkipZigTest;
    try testing.expectError(error.DuplicateId, h.frame(Twice.view, &s));
    try testing.expectEqualStrings("Auto", h.ui.duplicate());
}

// ── layout: narrow windows, resizes, clips, failed frames ────────────────────────────────────

test "segmented: in a narrow window its own label is cut first, its choices stay readable and share the track evenly" {
    for (layouts) |flexible| {
        for ([_]u32{ 460, 380, 300, 250 }) |width| {
            var h: Harness = undefined;
            var s: Settings = .{ .flexible = flexible };
            try start(&h, &s, .{ .size = .{ width, 260 }, .motion = false });
            defer h.deinit();
            const group = try h.segmented("Panel position");
            var x = (try h.choice("Panel position", "Left")).rect.x;
            var w: ?f32 = null;
            for ([_][]const u8{ "Left", "Bottom", "Right", "Top" }) |label| {
                const n = try h.choice("Panel position", label);
                try testing.expectApproxEqAbs(x, n.rect.x, 1e-3);
                if (w) |ww| try testing.expectApproxEqAbs(ww, n.rect.w, 1e-3);
                w = n.rect.w;
                x = n.rect.right();
                try testing.expect(n.rect.right() <= group.rect.right() + 1e-3);
                // Every choice's label is drawn whole, in a region at any width.
                if (flexible or width >= 300) try testing.expect(shows(&h, label));
            }
            if (width >= 460) try testing.expect(shows(&h, "Panel position"));
            if (width == 380) try testing.expect(showsCut(&h, "Panel position"));
            if (width <= 300) try testing.expect(!shows(&h, "Panel position"));
            // Placed at once it fits in the window; in a region it never goes below its floor.
            if (!flexible) try testing.expect(group.rect.right() <= @as(f32, @floatFromInt(width)) - 12 + 1e-3);
        }
    }
}

test "segmented and toggle: placed at once in a window too small for the choices, their labels are cut, never drawn outside" {
    var h: Harness = undefined;
    var s: Settings = .{};
    try start(&h, &s, .{ .size = .{ 170, 260 }, .motion = false });
    defer h.deinit();
    const group = try h.segmented("Panel position");
    try testing.expect(group.rect.right() <= 158 + 1e-3);
    try testing.expect(showsCut(&h, "Bottom") and !shows(&h, "Bottom"));
    const follows = try h.toggle("Focus follows the mouse");
    try testing.expect(follows.rect.right() <= 158 + 1e-3);
    try testing.expect(showsCut(&h, "Focus follows the mouse"));
    try h.clickToggle("Focus follows the mouse");
    try h.clickChoice("Panel position", "Right");
    _ = try h.settle(settingsView, &s);
    try testing.expect(s.follows);
    try testing.expectEqual(@as(usize, 2), s.panel);
}

test "controls: a press held through a resize counts only if released over the control where it now is" {
    const Wrap = struct {
        s: Settings = .{ .flexible = true },
        note: []const u8 = "Where the panel sits, and whether windows behind it show through. " ++
            "Both apply to every screen at once, and are kept when you sign in again. " ++
            "Pick a side, then check that nothing you use often is covered.",
        fn view(ui: *Ui, w: *@This()) void {
            ui.column(.{ .pad = 12, .gap = 8 });
            defer ui.end();
            ui.flex(.{ .w = .grow, .gap = 8 });
            defer ui.end();
            ui.paragraph("{s}", .{w.note});
            if (ui.segmented("Panel position", &w.s.panel, &sides, .{})) w.s.panel_changes += 1;
            if (ui.toggle("Blur behind", &w.s.blur)) w.s.blur_changes += 1;
        }
    };
    var h: Harness = undefined;
    try h.init(testing.allocator, .{ .size = .{ 520, 300 }, .motion = false });
    defer h.deinit();
    var w: Wrap = .{};
    _ = try h.settle(Wrap.view, &w);
    const wide = try h.choice("Panel position", "Right");
    const c = wide.center();
    h.move(c[0], c[1]);
    h.press(c[0], c[1]);
    _ = try h.settle(Wrap.view, &w);
    // Narrower: the paragraph wraps onto more lines and the control moves down under the pointer.
    try resize(&h, .{ 260, 300 }, Wrap.view, &w);
    const narrow = try h.choice("Panel position", "Right");
    try testing.expect(narrow.rect.y > wide.rect.bottom());
    try testing.expectEqual(wide.id, h.ui.held().?.id);
    h.release(c[0], c[1]);
    _ = try h.settle(Wrap.view, &w);
    try testing.expectEqual(@as(u32, 0), w.s.panel_changes);
    // Pressed again where it is now, the window widens, and the release is over it there.
    const n = narrow.center();
    h.move(n[0], n[1]);
    h.press(n[0], n[1]);
    _ = try h.settle(Wrap.view, &w);
    try resize(&h, .{ 520, 300 }, Wrap.view, &w);
    const back = (try h.choice("Panel position", "Right")).center();
    h.move(back[0], back[1]);
    h.release(back[0], back[1]);
    _ = try h.settle(Wrap.view, &w);
    try testing.expectEqual(@as(usize, 2), w.s.panel);
    try testing.expectEqual(@as(u32, 1), w.s.panel_changes);
    // Focus by id survives the reflow: narrow it, then the arrows.
    try resize(&h, .{ 260, 300 }, Wrap.view, &w);
    try testing.expectEqual(narrow.id, focusedId(&h).?);
    h.tap(.left, .{});
    _ = try h.settle(Wrap.view, &w);
    try testing.expectEqual(@as(usize, 1), w.s.panel);
    // The same for a toggle held through a resize.
    const held = try h.toggle("Blur behind");
    const tg = held.center();
    h.move(tg[0], tg[1]);
    h.press(tg[0], tg[1]);
    _ = try h.settle(Wrap.view, &w);
    try resize(&h, .{ 520, 300 }, Wrap.view, &w);
    try testing.expect((try h.toggle("Blur behind")).rect.bottom() < held.rect.y);
    h.release(tg[0], tg[1]);
    _ = try h.settle(Wrap.view, &w);
    try testing.expectEqual(@as(u32, 0), w.s.blur_changes);
}

/// A row that clips: the segmented control starts inside it and runs past its right edge.
const Clipped = struct {
    panel: usize = 0,
    on: bool = false,
    changes: u32 = 0,
    flips: u32 = 0,
    /// The clip's width; with 12 of padding its right edge is at 112.3.
    w: f32 = 100.3,

    fn spacer(_: *Clipped, ui: *Ui, area: root.Area) void {
        ui.list.element(area.key) catch |e| ui.fail(e);
        ui.list.box(area.rect, .{ .fill = .hex(0x3a6ea5) }, null) catch |e| ui.fail(e);
    }

    fn view(ui: *Ui, s: *Clipped) void {
        ui.column(.{ .pad = 12, .gap = 6 });
        defer ui.end();
        const abc = [_]Choice{ .{ .label = "A" }, .{ .label = "B" }, .{ .label = "C" } };
        {
            ui.flex(.{ .dir = .row, .w = .fixed(s.w), .clip = true, .gap = 10 });
            defer ui.end();
            ui.custom(.{ .w = .fixed(48), .h = .fixed(36) }, s, spacer);
            if (ui.segmented("Letter", &s.panel, &abc, .{ .show_label = false })) s.changes += 1;
        }
        {
            ui.flex(.{ .dir = .row, .w = .fixed(s.w), .clip = true, .gap = 10 });
            defer ui.end();
            ui.custom(.{ .w = .fixed(70), .h = .fixed(36) }, s, spacer);
            if (ui.toggleWith("", &s.on, .{ .key = "switch" })) s.flips += 1;
        }
    }
};

test "controls: only the visible part of a clipped control takes input, at 1x, 1.25x and 1.5x; hidden choices take no focus" {
    for ([_]u32{ 120, 150, 180 }) |per120| {
        var h: Harness = undefined;
        try h.init(testing.allocator, .{ .size = .{ 240, 120 }, .scale = .{ .per120 = per120 }, .motion = false });
        defer h.deinit();
        var s: Clipped = .{};
        _ = try h.settle(Clipped.view, &s);
        const f = h.scale.factor();
        const inside: f32 = 111.9;
        const outside: f32 = 112.1;
        const edge = @round(112.3 * f);
        try testing.expectEqual(edge - 1, @floor(inside * f));
        try testing.expectEqual(edge, @floor(outside * f));
        const b = try h.choice("Letter", "B");
        const cc = try h.choice("Letter", "C");
        try testing.expect(b.rect.x < inside and b.rect.right() > outside);
        // The query says what shows: B up to the device edge, C nothing.
        try testing.expectApproxEqAbs(edge / f, b.visible.right(), 1e-4);
        try testing.expect(cc.visible.isEmpty() and !cc.tab_stop);
        // A click past the painted edge reaches nothing; one before it picks B.
        const by = b.center()[1];
        clickAt(&h, .{ outside, by });
        _ = try h.settle(Clipped.view, &s);
        try testing.expectEqual(@as(usize, 0), s.panel);
        clickAt(&h, .{ inside, by });
        _ = try h.settle(Clipped.view, &s);
        try testing.expectEqual(@as(usize, 1), s.panel);
        // Right from B: C is wholly clipped, so nothing; Left goes back to A.
        h.tap(.right, .{});
        _ = try h.settle(Clipped.view, &s);
        try testing.expectEqual(@as(usize, 1), s.panel);
        h.tap(.left, .{});
        _ = try h.settle(Clipped.view, &s);
        try testing.expectEqual(@as(usize, 0), s.panel);
        // The app picks C, which can't show: the Tab stop moves to a choice that does.
        s.panel = 2;
        h.ui.focus = null;
        h.ui.needs = true;
        _ = try h.settle(Clipped.view, &s);
        h.tap(.tab, .{});
        try testing.expectEqual(try id(&h, "Letter", "A"), focusedId(&h).?);
        // The switch: half hidden; the hidden half takes nothing.
        const sw = try h.toggle("");
        try testing.expect(sw.rect.x < inside and sw.rect.right() > outside);
        const sy = sw.center()[1];
        clickAt(&h, .{ outside, sy });
        _ = try h.settle(Clipped.view, &s);
        try testing.expectEqual(@as(u32, 0), s.flips);
        h.clickNode(sw);
        _ = try h.settle(Clipped.view, &s);
        try testing.expectEqual(@as(u32, 1), s.flips);
    }
}

test "controls: a failed frame keeps the hits, focus and hold of the frame on screen; a change it took isn't given again" {
    const Failing = struct {
        s: Settings = .{},
        fail: bool = false,
        fn view(ui: *Ui, w: *@This()) void {
            settingsView(ui, &w.s);
            if (w.fail) ui.fail(error.OutOfMemory);
        }
    };
    for (layouts) |flexible| {
        var h: Harness = undefined;
        try h.init(testing.allocator, .{ .size = .{ 420, 260 }, .motion = false });
        defer h.deinit();
        var w: Failing = .{ .s = .{ .flexible = flexible } };
        _ = try h.settle(Failing.view, &w);
        h.tap(.tab, .{});
        h.tap(.tab, .{});
        _ = try h.settle(Failing.view, &w);
        const bottom = try h.choice("Panel position", "Bottom");
        // An arrow, then a build that fails after the view took it.
        h.tap(.right, .{});
        w.fail = true;
        try testing.expectError(error.OutOfMemory, h.frame(Failing.view, &w));
        try testing.expectEqual(@as(usize, 2), w.s.panel);
        // The frame on screen is the one before: its choices, still where they were.
        try testing.expectEqual(bottom.rect, (try h.choice("Panel position", "Bottom")).rect);
        try testing.expectEqual(try id(&h, "Panel position", "Right"), focusedId(&h).?);
        // A press held on the toggle survives more failed frames.
        const tg = (try h.toggle("Blur behind")).center();
        h.move(tg[0], tg[1]);
        h.press(tg[0], tg[1]);
        for (0..3) |_| try testing.expectError(error.OutOfMemory, h.frame(Failing.view, &w));
        try testing.expectEqual((try h.toggle("Blur behind")).id, h.ui.held().?.id);
        w.fail = false;
        h.release(tg[0], tg[1]);
        _ = try h.settle(Failing.view, &w);
        try testing.expect(!w.s.blur);
        try testing.expectEqual(@as(u32, 1), w.s.blur_changes);
        try testing.expectEqual(@as(u32, 1), w.s.panel_changes);
        try testing.expect((try h.picked("Panel position")).focused == false);
        try testing.expectEqual(try id(&h, "Panel position", "Right"), (try h.picked("Panel position")).id);
    }
}

// ── drawing: states, damage, pictures, idle, memory ──────────────────────────────────────────

test "segmented: picked, hover, held, focus and disabled each look different" {
    var h: Harness = undefined;
    var s: Settings = .{ .panel = 3 };
    try start(&h, &s, .{ .size = .{ 420, 260 }, .motion = false });
    defer h.deinit();
    const Probe = struct {
        fn fill(k: *Harness, label: []const u8) !u32 {
            const n = try k.choice("Panel position", label);
            return k.pixel(@intFromFloat(n.rect.x + 6), @intFromFloat(n.rect.y + n.rect.h / 2));
        }
        fn edge(k: *Harness, label: []const u8) !u32 {
            const n = try k.choice("Panel position", label);
            return k.pixel(@intFromFloat(n.rect.x + 1), @intFromFloat(n.rect.y + n.rect.h / 2));
        }
    };
    const rest = try Probe.fill(&h, "Right");
    const disabled_picked = try Probe.fill(&h, "Top");
    s.panel = 1;
    h.ui.needs = true;
    _ = try h.settle(settingsView, &s);
    const picked = try Probe.fill(&h, "Bottom");
    const right = (try h.choice("Panel position", "Right")).center();
    h.move(right[0], right[1]);
    _ = try h.settle(settingsView, &s);
    const hover = try Probe.fill(&h, "Right");
    const unfocused_edge = try Probe.edge(&h, "Left");
    h.press(right[0], right[1]);
    _ = try h.settle(settingsView, &s);
    const held = try Probe.fill(&h, "Right");
    h.move(400, 250);
    h.release(400, 250);
    // Focus on "Left", which isn't picked: with nothing picked, it is the stop.
    s.panel = std.math.maxInt(usize);
    h.ui.focus = null;
    h.ui.needs = true;
    _ = try h.settle(settingsView, &s);
    h.tap(.tab, .{});
    h.tap(.tab, .{});
    _ = try h.settle(settingsView, &s);
    try testing.expect((try h.choice("Panel position", "Left")).focused);
    const focused_edge = try Probe.edge(&h, "Left");
    const focused_fill = try Probe.fill(&h, "Left");
    const all = [_]u32{ rest, hover, held, picked, disabled_picked };
    for (all, 0..) |a, i| for (all[i + 1 ..]) |b| try testing.expect(a != b);
    try testing.expect(focused_edge != unfocused_edge);
    // Focus alone doesn't paint the choice as picked or hovered.
    try testing.expectEqual(rest, focused_fill);
}

test "toggle: on, off, hover, held, focus and disabled each look different" {
    var h: Harness = undefined;
    var s: Settings = .{ .blur = false };
    try start(&h, &s, .{ .size = .{ 360, 260 }, .motion = false });
    defer h.deinit();
    const t = h.ui.theme;
    const Probe = struct {
        /// The track at the end away from the knob (and its shadow).
        fn track(k: *Harness, label: []const u8, on: bool) !u32 {
            const n = try k.toggle(label);
            const sw = root.toggle.switchRect(k.ui.theme, n.rect);
            const x = if (on) sw.x + 6 else sw.right() - 6;
            return k.pixel(@intFromFloat(x), @intFromFloat(sw.y + sw.h / 2));
        }
    };
    const off = try Probe.track(&h, "Blur behind", false);
    try testing.expectEqual(t.track.fill.pixel(), off);
    const c = (try h.toggle("Blur behind")).center();
    h.move(c[0], c[1]);
    _ = try h.settle(settingsView, &s);
    const hover = try Probe.track(&h, "Blur behind", false);
    try testing.expectEqual(t.track.hover.pixel(), hover);
    h.press(c[0], c[1]);
    _ = try h.settle(settingsView, &s);
    const held = try Probe.track(&h, "Blur behind", false);
    try testing.expectEqual(t.track.pressed.pixel(), held);
    h.move(350, 250);
    h.release(350, 250);
    s.blur = true;
    h.ui.needs = true;
    _ = try h.settle(settingsView, &s);
    const on = try Probe.track(&h, "Blur behind", true);
    try testing.expectEqual(t.primary.fill.pixel(), on);
    const disabled = try Probe.track(&h, "Locked", true);
    const all = [_]u32{ off, hover, held, on, disabled };
    for (all, 0..) |a, i| for (all[i + 1 ..]) |b| try testing.expect(a != b);
    // Focus: a ring around the switch, outside it, only with the keyboard.
    const n = try h.toggle("Blur behind");
    const sw = root.toggle.switchRect(t, n.rect);
    const ring_x: usize = @intFromFloat(sw.x + sw.w / 2);
    const ring_y: usize = @intFromFloat(sw.y - t.focus_gap - t.focus_width / 2);
    try testing.expectEqual(t.background.pixel(), h.pixel(ring_x, ring_y));
    // The click focused it without the ring; the keyboard shows it.
    try testing.expect(n.focused);
    h.tap(.tab, .{ .shift = true });
    h.tap(.tab, .{});
    _ = try h.settle(settingsView, &s);
    try testing.expect((try h.toggle("Blur behind")).focused);
    try testing.expectEqual(t.focus.pixel(), h.pixel(ring_x, ring_y));
    _ = h.send(.{ .window_focus = false });
    _ = try h.settle(settingsView, &s);
    try testing.expectEqual(t.background.pixel(), h.pixel(ring_x, ring_y));
}

test "damage: flipping a toggle or picking a choice repaints that control, nothing else" {
    for (layouts) |flexible| {
        var h: Harness = undefined;
        var s: Settings = .{ .flexible = flexible };
        try start(&h, &s, .{ .size = .{ 420, 260 }, .motion = false });
        defer h.deinit();
        h.move(410, 250);
        _ = try h.settle(settingsView, &s);
        s.follows = true;
        h.ui.needs = true;
        h.forget();
        _ = try h.settle(settingsView, &s);
        const follows = (try h.toggle("Focus follows the mouse")).rect;
        // Its rect, grown for the knob's shadow and the ring.
        const around = follows.cover(h.scale, 6);
        for (h.damage_total.items()) |d| try testing.expect(around.holds(d));
        try testing.expect(!h.damage_total.isEmpty());
        s.panel = 0;
        h.ui.needs = true;
        h.forget();
        _ = try h.settle(settingsView, &s);
        // Its rect, grown for the text's own margin.
        const group = (try h.segmented("Panel position")).rect.cover(h.scale, 6);
        for (h.damage_total.items()) |d| try testing.expect(group.holds(d));
        // Nothing changed: nothing is repainted.
        h.ui.needs = true;
        h.forget();
        _ = try h.settle(settingsView, &s);
        try testing.expect(h.damage_total.isEmpty());
    }
}

test "idle: once a slide ends nothing asks for frames, and moving over nothing or within a control asks for none" {
    var h: Harness = undefined;
    var s: Settings = .{};
    try start(&h, &s, .{ .size = .{ 420, 260 } });
    defer h.deinit();
    try h.clickChoice("Panel position", "Left");
    try h.clickToggle("Blur behind");
    const n = try h.settle(settingsView, &s);
    // 150 ms of slide at 16 ms a frame, and the hover fade: about ten frames, not a hundred.
    try testing.expect(n >= 5 and n <= 20);
    try testing.expect(!h.ui.needsFrame() and h.ui.deadline() == null);
    const right = try h.choice("Panel position", "Right");
    h.move(right.rect.x + 4, right.center()[1]);
    _ = try h.settle(settingsView, &s);
    try testing.expect(!h.send(.{ .pointer_move = .{ .x = right.rect.x + 8, .y = right.center()[1] } }));
    try testing.expect(h.send(.{ .pointer_move = .{ .x = 410, .y = 250 } }));
    _ = try h.settle(settingsView, &s);
    try testing.expect(!h.send(.{ .pointer_move = .{ .x = 412, .y = 252 } }));
    try testing.expect(!h.ui.needsFrame());
}

test "segmented: the selection slides from the click's time, and a new pick turns it round where it is" {
    var h: Harness = undefined;
    var s: Settings = .{ .panel = 0 };
    try start(&h, &s, .{ .size = .{ 420, 260 } });
    defer h.deinit();
    const group = (try h.segmented("Panel position")).id;
    try testing.expectEqual(@as(f32, 0), slideOf(&h, group));
    try h.clickChoice("Panel position", "Right");
    h.advance(75 * ms);
    _ = try h.frame(settingsView, &s);
    try testing.expectEqual(@as(usize, 2), s.panel);
    const half = 2 * anim.easeOut(0.5);
    try testing.expectApproxEqAbs(half, slideOf(&h, group), 1e-5);
    try h.clickChoice("Panel position", "Left");
    h.advance(1 * ms);
    _ = try h.frame(settingsView, &s);
    const from = half;
    try testing.expect(@abs(slideOf(&h, group) - from) < 0.05);
    _ = try h.settle(settingsView, &s);
    try testing.expectEqual(@as(f32, 0), slideOf(&h, group));
    try testing.expectEqual(@as(usize, 0), s.panel);
    // From nothing picked, the selection appears where it is picked, without sliding.
    s.panel = std.math.maxInt(usize);
    h.ui.needs = true;
    _ = try h.settle(settingsView, &s);
    try h.clickChoice("Panel position", "Right");
    _ = try h.frame(settingsView, &s);
    try testing.expectEqual(@as(f32, 2), slideOf(&h, group));
}

test "steady frames allocate nothing (frames 10 to 20) in both layouts while clicking, arrowing and sliding" {
    for (layouts) |flexible| {
        var failing = std.testing.FailingAllocator.init(testing.allocator, .{});
        var h: Harness = undefined;
        try h.init(failing.allocator(), .{ .size = .{ 420, 260 }, .check_every_frame = false });
        defer h.deinit();
        var s: Settings = .{ .flexible = flexible };
        _ = try h.settle(settingsView, &s);
        const blur = (try h.toggle("Blur behind")).center();
        const right = (try h.choice("Panel position", "Right")).center();
        h.tap(.tab, .{});
        h.tap(.tab, .{});
        var marks: [2]usize = undefined;
        for (0..21) |i| {
            if (i == 10) marks = .{ failing.alloc_index, failing.resize_index };
            switch (i % 4) {
                0 => clickAt(&h, blur),
                1 => clickAt(&h, right),
                2 => h.tap(.left, .{}),
                else => h.move(410, 250),
            }
            h.ui.needs = true;
            h.advance(16 * ms);
            _ = try h.frame(settingsView, &s);
        }
        try testing.expect(s.blur_changes >= 4 and s.panel_changes >= 4);
        try testing.expectEqual(marks[0], failing.alloc_index);
        try testing.expectEqual(marks[1], failing.resize_index);
    }
}

/// The pictures: every state in one page.
const Pictures = struct {
    blur: bool = true,
    follows: bool = false,
    locked: bool = true,
    panel: usize = 1,
    corner: usize = 0,
    unset: usize = std.math.maxInt(usize),

    fn view(ui: *Ui, s: *Pictures) void {
        ui.column(.{ .pad = 12, .gap = 8 });
        defer ui.end();
        _ = ui.toggle("Blur behind", &s.blur);
        _ = ui.toggle("Focus follows the mouse", &s.follows);
        _ = ui.toggleWith("Locked", &s.locked, .{ .enabled = false });
        _ = ui.segmented("Panel position", &s.panel, &sides, .{});
        const shapes = [_]Choice{ .{ .label = "Round" }, .{ .label = "Square" } };
        _ = ui.segmented("Corners", &s.corner, &shapes, .{ .enabled = false });
        _ = ui.segmented("Dock", &s.unset, &sides, .{});
    }
};

test "segmented and the focus ring: the space between two round corners is as wide round them as along the sides" {
    for ([_]f32{ draw.circle_exponent, 3.3, draw.g2_exponent }) |exponent| for ([_]f32{ 6, 8, 12 }) |radius| {
        var theme: root.Theme = .dark;
        theme.exponent = exponent;
        theme.radius = radius;
        var h: Harness = undefined;
        try h.init(testing.allocator, .{ .size = .{ 440, 290 }, .theme = theme, .motion = false });
        defer h.deinit();
        var s: Pictures = .{};
        _ = try h.settle(Pictures.view, &s);
        s.panel = 0;
        h.ui.needs = true;
        _ = try h.settle(Pictures.view, &s);
        const first = (try h.choice("Panel position", "Left")).rect;
        const chosen = helpers.boxAt(&h, first.inset(theme.track_inset)).?;
        const track = for (h.ui.list.commands.items) |*cmd| switch (cmd.*) {
            .box => |b| if (@abs(b.rect.x - first.x) < 0.01 and @abs(b.rect.y - first.y) < 0.01 and b.rect.w > 2 * first.w) break b,
            else => {},
        } else return error.NoTrack;
        try helpers.expectEven(track, chosen);

        const Alone = struct {
            fn view(ui: *Ui, _: void) void {
                ui.column(.{ .pad = 20 });
                defer ui.end();
                _ = ui.button("Save", .{});
            }
        };
        h.ui.invalidate();
        h.tap(.tab, .{});
        _ = try h.settle(Alone.view, {});
        h.tap(.tab, .{});
        _ = try h.settle(Alone.view, {});
        const button = (try h.button("Save")).rect;
        const ring = helpers.boxAt(&h, button.inset(-theme.focus_gap - theme.focus_width)) orelse return error.NoRing;
        try helpers.expectEven(ring, helpers.boxAt(&h, button).?);
    };
}

test "pictures: controls in both themes at 1x, 1.5x and 2x: on, off, disabled, picked, hovered, held, focused" {
    inline for (.{ "dark", "light" }) |name| {
        const theme = if (comptime std.mem.eql(u8, name, "dark")) root.Theme.dark else root.Theme.light;
        inline for (.{ .{ 120, "1x" }, .{ 180, "1.5x" }, .{ 240, "2x" } }) |scale| {
            var h: Harness = undefined;
            try h.init(testing.allocator, .{ .size = .{ 440, 290 }, .scale = .{ .per120 = scale[0] }, .theme = theme, .motion = false });
            defer h.deinit();
            var s: Pictures = .{};
            _ = try h.settle(Pictures.view, &s);
            // Focus on "Dock"'s first choice (nothing picked there); hover on "Right"; held "Left".
            h.tap(.tab, .{ .shift = true });
            const right = (try h.choice("Panel position", "Right")).center();
            h.move(right[0], right[1]);
            _ = try h.settle(Pictures.view, &s);
            try testing.expect((try h.choice("Dock", "Left")).focused);
            try testing.expect((try h.choice("Panel position", "Right")).hovered);
            try h.expectGolden("ui-controls-" ++ name ++ "-" ++ scale[1]);
        }
    }
}

test "pictures: a switch held by Space, and a choice held by the pointer (dark, 1x)" {
    var h: Harness = undefined;
    try h.init(testing.allocator, .{ .size = .{ 440, 290 }, .motion = false });
    defer h.deinit();
    var s: Pictures = .{};
    _ = try h.settle(Pictures.view, &s);
    h.tap(.tab, .{});
    h.key(.space, true, .{});
    _ = try h.settle(Pictures.view, &s);
    try testing.expect((try h.toggle("Blur behind")).pressed);
    try h.expectGolden("ui-controls-held-switch-dark-1x");
    h.tap(.escape, .{});
    const right = (try h.choice("Dock", "Right")).center();
    h.move(right[0], right[1]);
    h.press(right[0], right[1]);
    _ = try h.settle(Pictures.view, &s);
    try testing.expect((try h.choice("Dock", "Right")).pressed);
    try h.expectGolden("ui-controls-held-choice-dark-1x");
}

test "fractional scale: partial redraws of sliding controls equal whole ones at 1.25x in both themes" {
    for ([_]root.Theme{ .dark, .light }) |theme| {
        var h: Harness = undefined;
        try h.init(testing.allocator, .{ .size = .{ 333, 241 }, .scale = .{ .per120 = 150 }, .theme = theme });
        defer h.deinit();
        var s: Settings = .{ .flexible = true };
        _ = try h.settle(settingsView, &s);
        // Every frame is compared with a whole redraw (check_every_frame).
        for ([_][]const u8{ "Left", "Right", "Bottom", "Left" }) |label| {
            try h.clickChoice("Panel position", label);
            try h.clickToggle("Blur behind");
            for (0..4) |_| {
                h.advance(23 * ms);
                _ = try h.frame(settingsView, &s);
            }
        }
        _ = try h.settle(settingsView, &s);
        try resize(&h, .{ 251, 199 }, settingsView, &s);
        try h.expectFullRedraw();
        try testing.expectEqual(@as(u32, 4), s.blur_changes);
    }
}

test "segmented: the record of a choice in a region is the same as placed at once" {
    // Both paths draw the same commands for the same box.
    var a: Harness = undefined;
    var s1: Settings = .{};
    try start(&a, &s1, .{ .size = .{ 420, 260 }, .motion = false });
    defer a.deinit();
    var b: Harness = undefined;
    var s2: Settings = .{ .flexible = true };
    try start(&b, &s2, .{ .size = .{ 420, 260 }, .motion = false });
    defer b.deinit();
    for ([_][]const u8{ "Left", "Bottom", "Right", "Top" }) |label| {
        try testing.expectEqual((try a.choice("Panel position", label)).rect, (try b.choice("Panel position", label)).rect);
    }
    try testing.expectEqual((try a.toggle("Blur behind")).rect, (try b.toggle("Blur behind")).rect);
    try testing.expectEqualSlices(u32, a.pixels, b.pixels);
    _ = segmented_mod;
    _ = draw;
}

test "segmented: after the app moves the pick under a focused choice, Tab and Shift+Tab leave the control" {
    for (layouts) |flexible| {
        for ([_]usize{ 0, 2 }) |moved| {
            var h: Harness = undefined;
            var s: Settings = .{ .flexible = flexible };
            try start(&h, &s, .{ .size = .{ 420, 260 }, .motion = false });
            defer h.deinit();
            h.tap(.tab, .{});
            h.tap(.tab, .{});
            const bottom = try id(&h, "Panel position", "Bottom");
            try testing.expectEqual(bottom, focusedId(&h).?);
            // The app picks another side: focus stays on "Bottom", the stop moves to the pick.
            s.panel = moved;
            h.ui.needs = true;
            _ = try h.settle(settingsView, &s);
            try testing.expectEqual(bottom, focusedId(&h).?);
            try testing.expect(!(try h.choice("Panel position", "Bottom")).tab_stop);
            h.tap(.tab, .{});
            try testing.expectEqual((try h.toggle("Focus follows the mouse")).id, focusedId(&h).?);
            h.tap(.tab, .{ .shift = true });
            h.tap(.tab, .{ .shift = true });
            try testing.expectEqual((try h.toggle("Blur behind")).id, focusedId(&h).?);
            try testing.expectEqual(moved, s.panel);
            try testing.expectEqual(@as(u32, 0), s.panel_changes);
        }
    }
}

test "controls: a click taken just before the app disables the control changes nothing, now or later" {
    const Late = struct {
        on: bool = false,
        index: usize = 0,
        enabled: bool = true,
        changes: u32 = 0,
        fn view(ui: *Ui, s: *@This()) void {
            ui.column(.{ .pad = 10, .gap = 8 });
            defer ui.end();
            if (ui.toggleWith("Wi-Fi", &s.on, .{ .enabled = s.enabled })) s.changes += 1;
            const choices = [_]Choice{ .{ .label = "Off" }, .{ .label = "On", .enabled = s.enabled } };
            if (ui.segmented("Sync", &s.index, &choices, .{})) s.changes += 1;
        }
    };
    var h: Harness = undefined;
    try h.init(testing.allocator, .{ .size = .{ 320, 120 }, .motion = false });
    defer h.deinit();
    var s: Late = .{};
    _ = try h.settle(Late.view, &s);
    // Both clicks are taken from the frame on screen, where both were enabled.
    try h.clickToggle("Wi-Fi");
    try h.clickChoice("Sync", "On");
    s.enabled = false;
    h.ui.needs = true;
    _ = try h.settle(Late.view, &s);
    try testing.expect(!s.on);
    try testing.expectEqual(@as(usize, 0), s.index);
    // Enabled again, nothing was left waiting.
    s.enabled = true;
    h.ui.needs = true;
    _ = try h.settle(Late.view, &s);
    try testing.expect(!s.on);
    try testing.expectEqual(@as(usize, 0), s.index);
    try testing.expectEqual(@as(u32, 0), s.changes);
}

test "controls: hidden for a frame and shown again, the knob and the selection are in place at once" {
    const Shown = struct {
        on: bool = false,
        index: usize = 0,
        show: bool = true,
        fn view(ui: *Ui, s: *@This()) void {
            ui.column(.{ .pad = 10, .gap = 8 });
            defer ui.end();
            if (!s.show) return;
            _ = ui.toggle("Wi-Fi", &s.on);
            _ = ui.segmented("Sync", &s.index, &[_]Choice{ .{ .label = "Off" }, .{ .label = "Daily" }, .{ .label = "Hourly" } }, .{});
        }
    };
    var h: Harness = undefined;
    try h.init(testing.allocator, .{ .size = .{ 360, 120 }, .motion = true });
    defer h.deinit();
    var s: Shown = .{};
    _ = try h.settle(Shown.view, &s);
    // Gone for one frame (its state is still kept), changed by the app meanwhile, then back.
    s.show = false;
    h.ui.needs = true;
    h.advance(16 * ms);
    _ = try h.frame(Shown.view, &s);
    s.on = true;
    s.index = 2;
    s.show = true;
    h.ui.needs = true;
    h.advance(16 * ms);
    _ = try h.frame(Shown.view, &s);
    try testing.expectEqual(@as(f32, 1), slideOf(&h, (try h.toggle("Wi-Fi")).id));
    try testing.expectEqual(@as(f32, 2), slideOf(&h, (try h.segmented("Sync")).id));
    _ = try h.settle(Shown.view, &s);
}

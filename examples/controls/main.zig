//! controls: a panel settings page with toggles, segmented controls and a slider. The first toggle and the
//! position are placed at once; below them a flexible region puts a toggle beside a paragraph that
//! wraps, a segmented control without its label, and a slider. Every control works with the pointer and the
//! keyboard (Tab between controls, the arrows inside the position and on the slider, Space and Enter), keeps its
//! state through a resize, and takes its colours from the theme.
//!
//! `zig build examples` builds it into zig-out/bin/controls; run it inside a Wayland session
//! (`ZUI_THEME=light` for the light theme). Its tests drive the same view headless
//! (docs/concepts/controls.md).

const std = @import("std");
const zui = @import("zui");

/// Less memory in every thread (see `zui.os.signal_stack_size`).
pub const std_options: std.Options = .{ .signal_stack_size = zui.os.signal_stack_size };

/// The page's application state: the controls read it and write it only when the person acts.
pub const State = struct {
    /// Blur what is behind the panel.
    blur: bool = true,
    /// Focus follows the mouse pointer.
    follows: bool = false,
    /// The panel's side, an index into `sides`.
    panel: usize = 1,
    /// The corner shape, an index into `corners`.
    corner: usize = 0,
    /// How round the corners are.
    radius: f32 = 12,
    /// Times a setting changed, for a save that runs only on a change.
    saves: u32 = 0,
};

// snippet: choices
/// Where the panel can go. "Top" isn't ready yet: shown, but it can't be picked.
pub const sides = [_]zui.ui.Choice{
    .{ .label = "Left" },
    .{ .label = "Bottom" },
    .{ .label = "Right" },
    .{ .label = "Top", .enabled = false },
};
// end-snippet

/// The panel's corner shapes.
pub const corners = [_]zui.ui.Choice{ .{ .label = "Round" }, .{ .label = "Square" } };

/// Opens the window; returns when it is closed.
pub fn main(init: std.process.Init) !void {
    var state: State = .{};
    try zui.run(init, State, &state, .{
        .app_id = "io.github.fakelozic.controls",
        .title = "Panel",
        .size = .{ 440, 350 },
        .view = view,
    });
}

// snippet: view
/// The page: placed at once above, flexible below.
pub fn view(ui: *zui.Ui, s: *State) void {
    ui.column(.{ .pad = 16, .gap = 12 });
    defer ui.end();
    ui.heading("Panel");
    if (ui.toggle("Blur behind", &s.blur)) s.saves += 1;
    // True only in the build where the person picked another side.
    if (ui.segmented("Panel position", &s.panel, &sides, .{})) s.saves += 1;

    ui.flex(.{ .w = .grow, .gap = 12 });
    defer ui.end();
    {
        ui.flex(.{ .dir = .row, .w = .grow, .gap = 12, .align_y = .center });
        defer ui.end();
        // Off while the panel is on the left, where focus-follows-mouse fights the dock.
        const options: zui.ui.ToggleOptions = .{ .key = "follows", .enabled = s.panel != 0 };
        if (ui.toggleWith("Focus follows the mouse", &s.follows, options)) s.saves += 1;
        ui.paragraph("Windows take focus when the pointer enters them.", .{});
    }
    if (ui.segmented("Corners", &s.corner, &corners, .{ .show_label = false })) s.saves += 1;
    // Dragged, it is true again and again: the page is drawn with the new size each time.
    const size: zui.ui.SliderOptions = .{ .max = 24, .step = 1, .show = zui.ui.slider.whole, .enabled = s.corner == 0 };
    if (ui.slider("Corner size", &s.radius, size)) s.saves += 1;
}
// end-snippet

const testing = std.testing;
const Harness = zui.ui.testing.Harness;

test "keyboard only: Tab between controls, arrows inside the position, Space flips" {
    var h: Harness = undefined;
    try h.init(testing.allocator, .{ .size = .{ 440, 300 }, .motion = false });
    defer h.deinit();
    var s: State = .{};
    _ = try h.settle(view, &s);
    h.tap(.tab, .{}); // Blur behind
    h.tap(.space, .{});
    _ = try h.settle(view, &s);
    try testing.expect(!s.blur);
    h.tap(.tab, .{}); // the position, at "Bottom"
    h.tap(.right, .{});
    h.tap(.right, .{}); // "Top" is disabled: stays on "Right"
    _ = try h.settle(view, &s);
    try testing.expectEqual(@as(usize, 2), s.panel);
    h.tap(.tab, .{}); // Focus follows the mouse
    h.tap(.enter, .{});
    h.tap(.tab, .{}); // Corners, at "Round"
    h.tap(.end, .{});
    _ = try h.settle(view, &s);
    try testing.expect(s.follows);
    try testing.expectEqual(@as(usize, 1), s.corner);
    try testing.expectEqual(@as(u32, 4), s.saves);
    try testing.expect((try h.choice("Corners", "Square")).focused);
}

test "pointer: clicks pick and flip; the left side disables the toggle without changing it" {
    for ([_]u32{ 440, 300 }) |width| {
        var h: Harness = undefined;
        try h.init(testing.allocator, .{ .size = .{ width, 340 }, .motion = false });
        defer h.deinit();
        var s: State = .{ .follows = true };
        _ = try h.settle(view, &s);
        try h.clickChoice("Panel position", "Left");
        _ = try h.settle(view, &s);
        try testing.expectEqual(@as(usize, 0), s.panel);
        const follows = try h.toggle("Focus follows the mouse");
        try testing.expect(!follows.enabled and follows.checked);
        try h.clickToggle("Focus follows the mouse");
        _ = try h.settle(view, &s);
        try testing.expect(s.follows);
        try h.clickChoice("Panel position", "Top");
        try h.clickChoice("Corners", "Square");
        try h.clickToggle("Blur behind");
        _ = try h.settle(view, &s);
        try testing.expectEqual(@as(usize, 0), s.panel);
        try testing.expectEqual(@as(usize, 1), s.corner);
        try testing.expect(!s.blur);
        try testing.expectEqual(@as(u32, 3), s.saves);
    }
}

test "the slider: dragged and with keys, and off while the corners are square" {
    var h: Harness = undefined;
    try h.init(testing.allocator, .{ .size = .{ 440, 350 }, .motion = false });
    defer h.deinit();
    var s: State = .{};
    _ = try h.settle(view, &s);
    try h.slide("Corner size", 0.75);
    h.tap(.right, .{});
    _ = try h.settle(view, &s);
    try testing.expectEqual(@as(f32, 19), s.radius);
    try h.clickChoice("Corners", "Square");
    _ = try h.settle(view, &s);
    try h.slide("Corner size", 0);
    _ = try h.settle(view, &s);
    try testing.expect(!(try h.slider("Corner size")).enabled);
    try testing.expectEqual(@as(f32, 19), s.radius);
}

test "steady frames allocate nothing while the controls are used" {
    var failing = testing.FailingAllocator.init(testing.allocator, .{});
    var h: Harness = undefined;
    try h.init(failing.allocator(), .{ .size = .{ 440, 300 }, .check_every_frame = false });
    defer h.deinit();
    var s: State = .{};
    _ = try h.settle(view, &s);
    var marks: [2]usize = undefined;
    for (0..21) |i| {
        if (i == 10) marks = .{ failing.alloc_index, failing.resize_index };
        if (i % 3 == 0) try h.clickToggle("Blur behind");
        if (i % 3 == 1) try h.clickChoice("Panel position", if (i % 2 == 0) "Left" else "Right");
        if (i % 3 == 2) try h.clickChoice("Corners", "Square");
        h.ui.needs = true;
        h.advance(16 * std.time.ns_per_ms);
        _ = try h.frame(view, &s);
    }
    try testing.expectEqual(marks[0], failing.alloc_index);
    try testing.expectEqual(marks[1], failing.resize_index);
}

//! settings: a settings page as in the desktop's own. Each row says what it is and has its control on the right; in a narrow
//! window the control goes under the words, if it isn't a small one.
//!
//! `zig build examples` builds it into zig-out/bin/settings. See docs/concepts/settings-page.md.

const std = @import("std");
const zui = @import("zui");
const parts = zui.parts;

/// Less memory in every thread (see `zui.os.signal_stack_size`).
pub const std_options: std.Options = .{ .signal_stack_size = zui.os.signal_stack_size };

/// What is set.
pub const State = struct {
    font: usize = 0,
    size: usize = 1,
    animations: bool = true,
    volume: f32 = 0.6,
};

const families = [_]zui.ui.Choice{ .{ .label = "Inter" }, .{ .label = "Cantarell" }, .{ .label = "Noto Sans" }, .{ .label = "Source Sans 3" } };
const sizes = [_]zui.ui.Choice{ .{ .label = "Small" }, .{ .label = "Default" }, .{ .label = "Large" } };

/// Opens the window; returns when it is closed.
pub fn main(init: std.process.Init) !void {
    var state: State = .{};
    try zui.run(init, State, &state, .{
        .app_id = "io.github.fakelozic.settings",
        .title = "Settings",
        .size = .{ 620, 400 },
        .view = view,
    });
}

// snippet: view
/// The page.
pub fn view(ui: *zui.Ui, s: *State) void {
    ui.flex(.{ .w = .grow, .pad = 24 });
    defer ui.end();
    ui.heading("Text and sound");
    ui.flex(.{ .w = .grow, .lines = true }); // the rows, with a thin line between them
    defer ui.end();
    {
        parts.setting(ui, "System font", .{});
        defer ui.end();
        _ = parts.dropdown(ui, "System font", &s.font, &families, .{});
    }
    {
        parts.setting(ui, "Text size", .{ .note = "Of menus, windows and messages." });
        defer ui.end();
        _ = ui.segmented("Text size", &s.size, &sizes, .{ .show_label = false });
    }
    {
        // A switch is small: it stays on the right in a narrow window too.
        parts.setting(ui, "Animations", .{ .note = "Things move to their place. Without them they are there at once.", .narrow = 0 });
        defer ui.end();
        _ = ui.toggleWith("Animations", &s.animations, .{ .show_label = false });
    }
    {
        parts.setting(ui, "Volume", .{});
        defer ui.end();
        _ = ui.slider("Volume", &s.volume, .{ .show_label = false, .show = zui.ui.slider.percent });
    }
}
// end-snippet

const testing = std.testing;
const Harness = zui.ui.testing.Harness;

test "the controls stand at the right edge, and under the words in a narrow window" {
    for ([_]u32{ 620, 300 }) |width| {
        var h: Harness = undefined;
        try h.init(testing.allocator, .{ .size = .{ width, 520 } });
        defer h.deinit();
        var s: State = .{};
        _ = try h.settle(view, &s);
        const font = h.ui.find(.dropdown, "System font").?.rect;
        const size = (try h.segmented("Text size")).rect;
        const edge: f32 = @floatFromInt(width - 24);
        try testing.expectEqual(edge, (try h.toggle("Animations")).rect.right());
        if (width == 620) {
            try testing.expectEqual(edge, font.right());
            try testing.expectEqual(edge, size.right());
        } else {
            try testing.expectEqual(24, font.x);
            try testing.expectEqual(24, size.x);
        }
    }
}

test "the keyboard alone: another font, and the animations off" {
    var h: Harness = undefined;
    try h.init(testing.allocator, .{ .size = .{ 620, 400 } });
    defer h.deinit();
    var s: State = .{};
    _ = try h.settle(view, &s);
    h.tap(.tab, .{});
    h.tap(.enter, .{});
    _ = try h.settle(view, &s);
    try h.pick("Noto Sans");
    _ = try h.settle(view, &s);
    try testing.expectEqual(2, s.font);
    h.tap(.tab, .{});
    h.tap(.tab, .{});
    h.tap(.space, .{});
    _ = try h.settle(view, &s);
    try testing.expect(!s.animations);
}

test "how the page looks, wide and narrow" {
    for ([_]zui.ui.Theme{ .dark, .light }, [_][]const u8{ "dark", "light" }) |theme, name| for ([_]u32{ 620, 300 }, [_][]const u8{ "wide", "narrow" }, [_]u32{ 330, 440 }) |width, how, high| {
        var h: Harness = undefined;
        try h.init(testing.allocator, .{ .size = .{ width, high }, .theme = theme, .scale = .{ .per120 = 240 } });
        defer h.deinit();
        var s: State = .{};
        _ = try h.settle(view, &s);
        var buf: [64]u8 = undefined;
        try h.expectGolden(try std.fmt.bufPrint(&buf, "example-settings-{s}-{s}-2x", .{ name, how }));
    };
}

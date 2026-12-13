//! layout: a settings page that mixes zui's immediate layout with a flexible region. A heading and
//! a button are placed at once; between them a region puts a fixed button beside a paragraph that
//! wraps, a row of controls, and a level meter the app draws itself in the box it gets. Resize the
//! window: the paragraph rewraps, nothing is cut, and every control stays clickable where it is.
//!
//! `zig build examples` builds it into zig-out/bin/layout; run it inside a Wayland session.
//! Its tests drive the same view headless (docs/concepts/layout.md).

const std = @import("std");
const zui = @import("zui");

/// std's per-thread signal stack is 256 KiB of resident memory by default; 128 KiB still prints
/// a whole stack trace (examples/hello says how this was measured).
pub const std_options: std.Options = .{ .signal_stack_size = 1 << 17 };

/// The page's application state.
pub const State = struct {
    /// Scale in percent.
    scale: u32 = 100,
    /// The last scale confirmed with Apply.
    applied: u32 = 100,
    /// Times the page was reset.
    resets: u32 = 0,
};

/// Opens the window; returns when it is closed.
pub fn main(init: std.process.Init) !void {
    var state: State = .{};
    try zui.run(init, State, &state, .{
        .app_id = "io.github.fakelozic.layout",
        .title = "Display",
        .size = .{ 420, 300 },
        .view = view,
    });
}

// snippet: view
/// The page: placed at once above and below, flexible in between.
pub fn view(ui: *zui.Ui, s: *State) void {
    ui.column(.{ .pad = 16, .gap = 12 });
    defer ui.end();
    ui.heading("Display"); // placed at once, as before

    {
        // Sized together when it ends: each row gets the window's width.
        ui.flex(.{ .w = .grow, .gap = 10 });
        defer ui.end();
        {
            ui.flex(.{ .dir = .row, .w = .grow, .gap = 12, .align_y = .center });
            defer ui.end();
            if (ui.button("Apply", .{ .kind = .primary })) s.applied = s.scale;
            // Takes what the button leaves, and wraps there.
            ui.paragraph("The current scale is {d}%. Adjust the preview below, then apply it.", .{s.applied});
        }
        {
            ui.flex(.{ .dir = .row, .gap = 8, .baseline = true });
            defer ui.end();
            if (ui.available() >= 280) ui.label("Scale", .{});
            if (ui.button("Smaller", .{}) and s.scale > 50) s.scale -= 25;
            ui.label("{d}%", .{s.scale});
            if (ui.button("Larger", .{}) and s.scale < 300) s.scale += 25;
        }
        // Anything else: drawn by the app in the box it gets.
        ui.custom(.{ .w = .grow, .h = .fixed(12) }, s, meter);
    }

    if (ui.button("Reset", .{ .kind = .plain })) { // placed at once, under the region
        s.scale = 100;
        s.applied = 100;
        s.resets += 1;
    }
}
// end-snippet

// snippet: custom
/// A level meter, drawn into the box the region gave it.
fn meter(s: *State, ui: *zui.Ui, area: zui.ui.Area) void {
    const r = area.rect;
    const level = @as(f32, @floatFromInt(s.scale - 50)) / 250;
    ui.list.element(area.key) catch |e| return ui.fail(e); // its own damage key
    ui.list.box(r, .{ .radius = r.h / 2, .fill = ui.theme.normal.fill }, null) catch |e| return ui.fail(e);
    ui.list.box(.{ .x = r.x, .y = r.y, .w = r.w * level, .h = r.h }, .{ .radius = r.h / 2, .fill = ui.theme.primary.fill }, null) catch |e| return ui.fail(e);
}
// end-snippet

test "the paragraph wraps beside its button, and every control works at narrow and wide widths" {
    for ([_]u32{ 640, 260 }) |width| {
        var h: zui.ui.testing.Harness = undefined;
        try h.init(std.testing.allocator, .{ .size = .{ width, 320 }, .motion = false });
        defer h.deinit();
        var s: State = .{};
        _ = try h.settle(view, &s);
        const apply = try h.button("Apply");
        // The fixed button keeps its width; the text beside it starts after the gap.
        try std.testing.expectEqual(zui.ui.button.widthOf(&h.ui, "Apply"), apply.rect.w);
        try h.click("Larger");
        try h.click("Larger");
        _ = try h.settle(view, &s);
        try std.testing.expectEqual(@as(u32, 150), s.scale);
        // Leave room for the full three-digit percentage even at the narrow width.
        const smaller = try h.button("Smaller");
        const larger = try h.button("Larger");
        try std.testing.expect(larger.rect.x - smaller.rect.right() >= 50);
        try h.click("Apply");
        _ = try h.settle(view, &s);
        try std.testing.expectEqual(@as(u32, 150), s.applied);
        // Reset, placed at once, sits under the region and still works.
        const reset = try h.button("Reset");
        try std.testing.expect(reset.rect.y > apply.rect.bottom());
        try h.click("Reset");
        _ = try h.settle(view, &s);
        try std.testing.expectEqual(@as(u32, 100), s.scale);
        try std.testing.expectEqual(@as(u32, 100), s.applied);
        try std.testing.expectEqual(@as(u32, 1), s.resets);
    }
}

test "the narrow page wraps its paragraph onto more lines, so what follows moves down" {
    var heights: [2]f32 = undefined;
    for ([_]u32{ 640, 260 }, 0..) |width, i| {
        var h: zui.ui.testing.Harness = undefined;
        try h.init(std.testing.allocator, .{ .size = .{ width, 320 }, .motion = false });
        defer h.deinit();
        var s: State = .{};
        _ = try h.settle(view, &s);
        heights[i] = (try h.button("Smaller")).rect.y;
    }
    try std.testing.expect(heights[1] > heights[0]);
}

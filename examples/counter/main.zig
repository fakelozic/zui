//! counter: PLAN.md §4.2's first app. A heading, a count, and a button that adds one, run by
//! `zui.run`. Click the button, or press Tab then Enter (or Space).
//!
//! `zig build examples` builds it into zig-out/bin/counter; run it inside a Wayland session.
//! `ZUI_THEME=light` picks the light theme. Its tests drive the same view headless.

const std = @import("std");
const zui = @import("zui");

/// std's per-thread signal stack is 256 KiB of resident memory by default; 128 KiB still prints
/// a whole stack trace (examples/hello says how this was measured).
pub const std_options: std.Options = .{ .signal_stack_size = 1 << 17 };

// snippet: counter
/// The counter's only application state.
pub const State = struct { count: u32 = 0 };

/// Opens the counter's window; returns when it is closed.
pub fn main(init: std.process.Init) !void {
    var state: State = .{};
    try zui.run(init, State, &state, .{
        .app_id = "io.github.fakelozic.counter",
        .title = "Counter",
        .size = .{ 320, 220 },
        .view = view,
    });
}

/// Draws the current count and handles the button.
pub fn view(ui: *zui.Ui, s: *State) void {
    ui.column(.{ .pad = 16, .gap = 10 });
    defer ui.end();

    ui.heading("Counter");
    ui.label("Count: {d}", .{s.count});
    if (ui.button("Add one", .{ .kind = .primary })) s.count += 1;
}
// end-snippet

test "clicking the button, or Tab then Enter, adds one each time" {
    // snippet: counter-test
    var h: zui.ui.testing.Harness = undefined;
    try h.init(std.testing.allocator, .{ .size = .{ 320, 220 } });
    defer h.deinit();
    var state: State = .{};
    _ = try h.settle(view, &state);

    try h.click("Add one");
    _ = try h.settle(view, &state);
    try std.testing.expectEqual(@as(u32, 1), state.count);

    h.tap(.tab, .{});
    h.tap(.enter, .{});
    _ = try h.settle(view, &state);
    try std.testing.expectEqual(@as(u32, 2), state.count);
    // end-snippet
}

//! own: a control zui doesn't have, made by the app from public bricks: nine bars that are a volume. It is dragged, it has the
//! arrow keys and a focus ring, and it takes its colours from the theme, as zui's own slider does.
//!
//! `zig build examples` builds it into zig-out/bin/own; run it inside a Wayland session. Its tests drive the same view headless
//! (docs/concepts/controls.md).

const std = @import("std");
const zui = @import("zui");

/// Less memory in every thread (see `zui.os.signal_stack_size`).
pub const std_options: std.Options = .{ .signal_stack_size = zui.os.signal_stack_size };

/// What the window shows.
pub const State = struct {
    /// So many bars are lit.
    volume: u8 = 4,
    /// Times it changed.
    changes: u32 = 0,
};

/// Opens the window; returns when it is closed.
pub fn main(init: std.process.Init) !void {
    var state: State = .{};
    try zui.run(init, State, &state, .{
        .app_id = "io.github.fakelozic.own",
        .title = "A control of its own",
        .size = .{ 320, 140 },
        .view = view,
    });
}

/// The window: a heading and the bars.
pub fn view(ui: *zui.Ui, s: *State) void {
    ui.column(.{ .pad = 20, .gap = 16 });
    defer ui.end();
    ui.heading("Volume");
    if (bars(ui, "volume", &s.volume)) s.changes += 1;
}

/// How many bars there are.
pub const count = 9;
/// How wide one is, and from one to the next.
pub const wide = 16;
/// See `wide`.
pub const step = 24;
const high = 44;

// shows: Ui.keyArea Ui.handle Ui.dragged Ui.typed Ui.focusRing Ui.focusOn
// snippet: bars
/// Nine bars, `value` of them lit. True when the person changed it.
fn bars(ui: *zui.Ui, name: []const u8, value: *u8) bool {
    ui.scope(name);
    defer ui.end();
    const at = ui.place(count * step - (step - wide), high);
    const before = value.*;

    // The keyboard: Tab stops here, and the arrows come as `typed`.
    const keys = ui.keyArea("keys", at);
    while (ui.typed(keys)) |typed| switch (typed) {
        .key => |k| switch (k.key) {
            .left, .down => value.* -|= 1,
            .right, .up => value.* = @min(value.* + 1, count),
            .home => value.* = 0,
            .end => value.* = count,
            else => {},
        },
        .text => {},
    };
    // The pointer: a press anywhere on it, and then wherever it goes.
    const hand = ui.handle("hand", at);
    while (ui.dragged(hand)) |d| {
        if (d.phase == .grab) ui.focusOn("keys");
        const along = (d.x - at.x + step / 2) / step;
        if (d.phase != .cancel) value.* = @trunc(std.math.clamp(along, 0, count));
    }

    // The look is all the app's.
    const t = ui.theme;
    ui.list.element(hand.id) catch |e| ui.fail(e);
    for (0..count) |i| {
        const n: f32 = @floatFromInt(i);
        const h = 12 + n * (high - 12) / (count - 1);
        const fill = if (i >= value.*) t.track.fill else if (hand.held) t.primary.pressed else if (hand.hovered) t.primary.hover else t.primary.fill;
        ui.list.box(.{ .x = at.x + n * step, .y = at.bottom() - h, .w = wide, .h = h }, .{ .radius = 5, .exponent = t.exponent, .fill = fill }, null) catch |e| ui.fail(e);
    }
    if (keys.ring) ui.focusRing(at, t.radius);
    return value.* != before;
}
// end-snippet

const testing = std.testing;
const Harness = zui.ui.testing.Harness;

test "the bars follow a drag, also outside them, and the keys from where it ended" {
    var h: Harness = undefined;
    try h.init(testing.allocator, .{ .size = .{ 320, 140 }, .motion = false });
    defer h.deinit();
    var s: State = .{};
    _ = try h.settle(view, &s);
    const y = 90;
    h.move(20 + 1 * step + 8, y);
    h.press(20 + 1 * step + 8, y);
    _ = try h.settle(view, &s);
    try testing.expectEqual(1, s.volume);
    h.move(20 + 6 * step + 14, 400);
    _ = try h.settle(view, &s);
    try testing.expectEqual(7, s.volume);
    h.move(5000, y);
    h.release(5000, y);
    _ = try h.settle(view, &s);
    try testing.expectEqual(count, s.volume);
    h.tap(.right, .{});
    h.tap(.left, .{});
    h.tap(.left, .{});
    _ = try h.settle(view, &s);
    try testing.expectEqual(count - 2, s.volume);
    h.tap(.home, .{});
    h.tap(.left, .{});
    _ = try h.settle(view, &s);
    try testing.expectEqual(0, s.volume);
}

test "Tab brings the keyboard to the bars and shows its ring" {
    var h: Harness = undefined;
    try h.init(testing.allocator, .{ .size = .{ 320, 140 }, .motion = false });
    defer h.deinit();
    var s: State = .{};
    _ = try h.settle(view, &s);
    const quiet = h.ui.list.commands.items.len;
    h.tap(.tab, .{});
    h.tap(.up, .{});
    _ = try h.settle(view, &s);
    try testing.expectEqual(5, s.volume);
    try testing.expectEqual(quiet + 1, h.ui.list.commands.items.len);
}

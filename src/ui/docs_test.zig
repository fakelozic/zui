//! The code on docs/concepts/ui.md, compiled and run: a keyed button whose label changes, a list
//! whose rows share a label, and a row of the three kinds.

const std = @import("std");
const testing = std.testing;
const root = @import("root.zig");

const Ui = root.Ui;
const Harness = root.testing.Harness;

const Player = struct { playing: bool = false };

// snippet: key
fn playerView(ui: *Ui, s: *Player) void {
    ui.column(.{ .pad = 16 });
    defer ui.end();
    // One button, two labels: the key keeps its id (and its focus) when the label changes.
    const words = if (s.playing) "Pause" else "Play";
    if (ui.button(words, .{ .key = "play" })) s.playing = !s.playing;
}
// end-snippet

const Inbox = struct {
    ids: [3]u32 = .{ 17, 42, 99 },
    removed: ?u32 = null,
};

// snippet: scope
fn inboxView(ui: *Ui, s: *Inbox) void {
    ui.column(.{ .pad = 8, .gap = 4 });
    defer ui.end();
    for (s.ids) |message| {
        // Every row says "Remove": a scope per row, keyed by the message's own id, tells them apart.
        ui.scope(message);
        defer ui.end();
        ui.label("Message {d}", .{message});
        if (ui.button("Remove", .{ .kind = .plain })) s.removed = message;
    }
}
// end-snippet

// snippet: kinds
fn kindsView(ui: *Ui, _: *Player) void {
    ui.row(.{ .pad = 12, .gap = 8 });
    defer ui.end();
    _ = ui.button("Save", .{ .kind = .primary }); // the one main action
    _ = ui.button("Cancel", .{}); // .normal
    _ = ui.button("Help", .{ .kind = .plain }); // text only, until hovered
    _ = ui.button("Delete", .{ .enabled = false }); // shown, never activates or takes focus
}
// end-snippet

test "docs: a keyed button keeps its focus when its label changes" {
    var h: Harness = undefined;
    try h.init(testing.allocator, .{});
    defer h.deinit();
    var s: Player = .{};
    _ = try h.settle(playerView, &s);
    h.tap(.tab, .{});
    h.tap(.enter, .{});
    _ = try h.settle(playerView, &s);
    try testing.expect(s.playing);
    try testing.expect((try h.button("Pause")).focused);
}

test "docs: each row's Remove removes its own message" {
    var h: Harness = undefined;
    try h.init(testing.allocator, .{});
    defer h.deinit();
    var s: Inbox = .{};
    _ = try h.settle(inboxView, &s);
    // Tab twice: the second row's button.
    h.tap(.tab, .{});
    h.tap(.tab, .{});
    h.tap(.enter, .{});
    _ = try h.settle(inboxView, &s);
    try testing.expectEqual(@as(?u32, 42), s.removed);
}

test "docs: Tab skips the disabled button" {
    var h: Harness = undefined;
    try h.init(testing.allocator, .{ .size = .{ 360, 64 } });
    defer h.deinit();
    var s: Player = .{};
    _ = try h.settle(kindsView, &s);
    for ([_][]const u8{ "Save", "Cancel", "Help", "Save" }) |want| {
        h.tap(.tab, .{});
        _ = try h.settle(kindsView, &s);
        try testing.expect((try h.button(want)).focused);
    }
}

//! list: ten thousand lines in a window, of which only those in sight are built. Turn the wheel, swipe on
//! the touchpad, drag the bar, click a line.
//!
//! `zig build examples` builds it into zig-out/bin/list; run it inside a Wayland session (`ZUI_THEME=light`
//! for the light theme). Its tests drive the same view headless (docs/concepts/scrolling.md).

const std = @import("std");
const zui = @import("zui");

/// Less memory in every thread (see `zui.os.signal_stack_size`).
pub const std_options: std.Options = .{ .signal_stack_size = zui.os.signal_stack_size };

const count = 10_000;
const row_height = 28;

/// Which line was clicked, and how far the list is scrolled.
pub const State = struct {
    list: zui.ui.Scroll = .{},
    picked: ?usize = null,
};

/// Opens the window; returns when it is closed.
pub fn main(init: std.process.Init) !void {
    var state: State = .{};
    try zui.run(init, State, &state, .{
        .app_id = "io.github.fakelozic.list",
        .title = "List",
        .size = .{ 360, 480 },
        .view = view,
    });
}

/// A heading, and the list in what is left of the window.
pub fn view(ui: *zui.Ui, s: *State) void {
    ui.column(.{ .pad = 16, .gap = 10 });
    defer ui.end();
    if (s.picked) |i| ui.label("Line {d}", .{i + 1}) else ui.label("{d} lines", .{count});
    const top = ui.place(ui.available(), 0).y;
    lines(ui, s, .{ .y = top, .w = @floatFromInt(ui.info.size[0]), .h = @as(f32, @floatFromInt(ui.info.size[1])) - top }) catch |e| ui.fail(e);
}

// snippet: list
fn lines(ui: *zui.Ui, s: *State, box: zui.draw.Rect) !void {
    const all = count * row_height;
    s.list.limit(all - box.h);
    ui.scrollArea("lines", box, .{ .down = &s.list }); // takes the wheel and the touchpad

    const rows = ui.handle("rows", box);
    while (ui.dragged(rows)) |d| if (d.phase == .grab) {
        s.picked = @intFromFloat((d.y - box.y + s.list.exact) / row_height);
    };

    try ui.list.pushClip(box);
    const seen = s.list.rows(row_height, count, box.h);
    var y = box.y + seen.top;
    for (seen.first..seen.end) |i| { // only the lines in sight
        try ui.list.element(i);
        if (s.picked == i) try ui.list.box(.{ .x = 8, .y = y, .w = box.w - 28, .h = row_height }, .{ .radius = 6, .fill = ui.theme.track.fill }, null);
        var buf: [32]u8 = undefined;
        const words = std.fmt.bufPrint(&buf, "Line {d}", .{i + 1}) catch unreachable; // 32 bytes hold it
        _ = try zui.text.render.addText(&ui.list, ui.fonts, .{ .face = ui.faces.body, .size = 14 }, 16, y + 5, ui.theme.text, words, null);
        y += row_height;
    }
    try ui.list.popClip();
    ui.scrollBar("bar", box, &s.list, all, .{});
}
// end-snippet

const testing = std.testing;
const Harness = zui.ui.testing.Harness;

test "the wheel, a swipe and a click, and only what is in sight is drawn" {
    // snippet: list-test
    var h: Harness = undefined;
    try h.init(testing.allocator, .{ .size = .{ 360, 480 } });
    defer h.deinit();
    var s: State = .{};
    _ = try h.settle(view, &s);

    h.move(100, 200);
    h.wheel(3);
    _ = try h.settle(view, &s);
    try testing.expectEqual(@as(f32, 180), s.list.offset);

    h.swipe(100); // the fingers move the list at once
    _ = try h.settle(view, &s);
    try testing.expectEqual(@as(f32, 280), s.list.offset);
    // end-snippet

    const box = (try h.scrollArea("lines")).rect;
    h.press(100, box.y + 5);
    h.release(100, box.y + 5);
    _ = try h.settle(view, &s);
    try testing.expectEqual(@as(?usize, 10), s.picked);
    try testing.expect(h.ui.list.commands.items.len < 60);
}

test "the list in both themes" {
    for ([_]zui.ui.Theme{ .dark, .light }, [_][]const u8{ "example-list-dark-1x", "example-list-light-1x" }) |theme, name| {
        var h: Harness = undefined;
        try h.init(testing.allocator, .{ .size = .{ 360, 300 }, .theme = theme, .motion = false });
        defer h.deinit();
        var s: State = .{ .picked = 5003 };
        _ = try h.settle(view, &s);
        s.list.jump(5000 * row_height + 10);
        h.ui.refresh();
        _ = try h.settle(view, &s);
        try h.expectGolden(name);
    }
}

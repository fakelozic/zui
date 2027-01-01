//! Tests of the settings row (setting.zig) and the dropdown (dropdown.zig).

const std = @import("std");
const draw = @import("draw");
const root = @import("root.zig");

const testing = std.testing;
const Ui = root.Ui;
const Harness = root.testing.Harness;

const names = [_]root.Choice{ .{ .label = "Short" }, .{ .label = "A much longer one" }, .{ .label = "Off", .enabled = false } };

const Page = struct {
    at: usize = 0,
    changed: u32 = 0,
    in_flex: bool = true,
    enabled: bool = true,
    width: root.Size = .fit,
    choices: []const root.Choice = &names,

    fn view(ui: *Ui, p: *Page) void {
        if (p.in_flex) ui.flex(.{ .w = .grow, .pad = 10 }) else ui.column(.{ .pad = 10 });
        defer ui.end();
        if (ui.dropdown("Which", &p.at, p.choices, .{ .enabled = p.enabled, .width = p.width, .none = "None" })) p.changed += 1;
    }
};

fn which(h: *Harness) root.Node {
    return h.ui.find(.dropdown, "Which").?;
}

test "a dropdown is as wide as its widest choice, whatever is chosen" {
    for ([_]bool{ false, true }) |in_flex| {
        var p: Page = .{ .in_flex = in_flex };
        var h: Harness = undefined;
        try h.init(testing.allocator, .{});
        defer h.deinit();
        _ = try h.settle(Page.view, &p);
        const wide = which(&h).rect.w;
        for ([_]usize{ 1, 2, 77 }) |at| {
            p.at = at;
            _ = try h.frame(Page.view, &p);
            try testing.expectEqual(wide, which(&h).rect.w);
        }
        p.width = .fixed(140);
        _ = try h.frame(Page.view, &p);
        try testing.expectEqual(140, which(&h).rect.w);
        p.width = .grow;
        _ = try h.frame(Page.view, &p);
        try testing.expectEqual(300, which(&h).rect.w);
    }
}

test "a dropdown opens with the press, on the chosen row, and says once that another was picked" {
    var p: Page = .{ .at = 1 };
    var h: Harness = undefined;
    try h.init(testing.allocator, .{});
    defer h.deinit();
    _ = try h.settle(Page.view, &p);
    const at = which(&h).center();
    h.move(at[0], at[1]);
    h.press(at[0], at[1]);
    _ = try h.settle(Page.view, &p);
    const o = h.menu.?;
    try testing.expectEqual(1, o.levels[0].lit);
    try testing.expect(o.levels[0].items[1].chosen and !o.levels[0].items[0].chosen and !o.levels[0].items[2].enabled);
    try testing.expect(o.levels[0].size[0] >= which(&h).rect.w);
    try h.pick("A much longer one");
    _ = try h.settle(Page.view, &p);
    try testing.expectEqual(0, p.changed); // that one it was already
    h.press(at[0], at[1]);
    _ = try h.settle(Page.view, &p);
    try h.pick("Short");
    _ = try h.settle(Page.view, &p);
    try testing.expectEqual(1, p.changed);
    try testing.expectEqual(0, p.at);
    try testing.expectEqual(0, which(&h).value);
}

test "Enter, Space, Up and Down all open a dropdown that has the keyboard" {
    for ([_]root.event.Key{ .enter, .space, .up, .down }) |key| {
        var p: Page = .{ .at = 1 };
        var h: Harness = undefined;
        try h.init(testing.allocator, .{});
        defer h.deinit();
        _ = try h.settle(Page.view, &p);
        h.tap(.tab, .{});
        h.tap(key, .{});
        _ = try h.settle(Page.view, &p);
        try testing.expectEqual(1, h.menu.?.levels[0].lit);
    }
}

test "a dropdown with nothing to choose, or switched off, doesn't open" {
    for ([_]Page{ .{ .choices = &.{} }, .{ .enabled = false } }) |start| {
        var p = start;
        var h: Harness = undefined;
        try h.init(testing.allocator, .{});
        defer h.deinit();
        _ = try h.settle(Page.view, &p);
        h.clickNode(which(&h));
        h.tap(.tab, .{});
        h.tap(.enter, .{});
        _ = try h.settle(Page.view, &p);
        try testing.expect(h.menu == null and h.ui.focused() == null);
    }
}

test "a long dropdown opens with the chosen row in the middle" {
    var many: [200]root.Choice = undefined;
    var buf: [200][8]u8 = undefined;
    for (&many, &buf, 0..) |*c, *b, i| c.* = .{ .label = try std.fmt.bufPrint(b, "Row {d}", .{i}) };
    var p: Page = .{ .at = 120, .choices = &many, .width = .fixed(160) };
    var h: Harness = undefined;
    try h.init(testing.allocator, .{});
    defer h.deinit();
    _ = try h.settle(Page.view, &p);
    h.tap(.tab, .{});
    h.tap(.enter, .{});
    _ = try h.settle(Page.view, &p);
    const o = h.menu.?;
    o.placed(0, .{ .x = 10, .y = 46, .w = o.levels[0].size[0], .h = 300 });
    const l = &o.levels[0];
    const row = h.theme.menu.row + h.theme.menu.gap;
    const middle = h.theme.menu.pad + 120 * row + h.theme.menu.row / 2 - l.scroll.heading();
    try testing.expectApproxEqAbs(150, middle, 1);
    o.key(.{ .key = .down, .down = true }, h.now);
    try testing.expectEqual(121, l.lit);
}

const Rows = struct {
    heading: bool = false,

    fn view(ui: *Ui, r: *Rows) void {
        ui.flex(.{ .w = .grow, .pad = 10 });
        defer ui.end();
        for ([_][]const u8{ "One", "Two", "Three" }, 0..) |name, i| {
            if (r.heading and i == 2) ui.heading("More");
            ui.setting(name, .{ .note = if (i == 1) "A note that is long enough to take two lines or more in this window." else "" });
            defer ui.end();
            _ = ui.button(name, .{});
        }
    }
};

fn lines(list: *const draw.List) usize {
    var n: usize = 0;
    for (list.commands.items) |*c| if (c.* == .box and c.box.rect.h <= 1) {
        n += 1;
    };
    return n;
}

test "settings rows are parted by a line, but not before the first and not after something else" {
    var r: Rows = .{};
    var h: Harness = undefined;
    try h.init(testing.allocator, .{ .size = .{ 460, 400 } });
    defer h.deinit();
    try testing.expectEqual(2, lines((try h.frame(Rows.view, &r)).list));
    r.heading = true;
    try testing.expectEqual(1, lines((try h.frame(Rows.view, &r)).list));
    // In the middle of its row, beside a note of any length.
    const one = (try h.button("One")).rect;
    try testing.expectEqual(10 + 27, one.y + one.h / 2);
}

test "a settings row puts its control under the words below its width, never over them" {
    var r: Rows = .{};
    var h: Harness = undefined;
    try h.init(testing.allocator, .{ .size = .{ 420, 600 } });
    defer h.deinit();
    for ([_]u32{ 420, 419, 300, 200, 120 }) |width| {
        try h.resize(.{ width, 600 });
        const out = try h.frame(Rows.view, &r);
        const two = (try h.button("Two")).rect;
        if (width < 420) try testing.expectEqual(10, two.x) else try testing.expectEqual(410, two.right());
        for (out.list.commands.items) |*c| if (c.* == .text and !std.mem.eql(u8, out.list.textOf(&c.text), "Two")) {
            try testing.expect(c.text.x >= two.right() or c.text.x + 1 < two.x or c.text.baseline >= two.bottom() + 8 or c.text.baseline <= two.y);
        };
    }
}

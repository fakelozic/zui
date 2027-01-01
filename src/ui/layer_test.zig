//! Tests of what lies over the rest of a window: `Ui.layer`, `Ui.modal`, `Ui.focusOn` and `Flex.surface`.

const std = @import("std");
const draw = @import("draw");
const root = @import("root.zig");
const event = @import("event.zig");

const testing = std.testing;
const Ui = root.Ui;
const Harness = root.testing.Harness;
const ms = std.time.ns_per_ms;

const Page = struct {
    open: bool = false,
    second: bool = false,
    wait_ns: u64 = 0,
    /// Which button of the modal gets the keyboard.
    on: ?[]const u8 = null,
    behind: u32 = 0,
    yes: u32 = 0,
    left: u32 = 0,
    fresh: u32 = 0,
    since: u64 = 0,
    turned: f32 = 0,
    menus: u32 = 0,
    fail: bool = false,
    has_open: bool = true,
    in_flex: bool = false,

    fn view(ui: *Ui, p: *Page) void {
        {
            ui.column(.{ .pad = 10, .gap = 10 });
            defer ui.end();
            if (ui.button("Behind", .{})) p.behind += 1;
            if (p.has_open and ui.button("Open", .{})) p.open = true;
            _ = ui.button("Last", .{});
            if (ui.menuArea("area", .{ .w = 320, .h = 200 }) != null) p.menus += 1;
            ui.scrollArea("wheel", .{ .w = 320, .h = 200 }, .{ .down = &wheel });
        }
        if (p.open) {
            const m = ui.modal("ask", .{ .wait_ns = p.wait_ns });
            defer ui.end();
            if (m.fresh) p.fresh += 1;
            if (m.fresh) if (p.on) |name| ui.focusOn(name);
            p.since = m.since;
            if (m.left) {
                p.left += 1;
                p.open = false;
            }
            _ = ui.place(0, 100);
            if (ui.button("Yes", .{})) {
                p.yes += 1;
                p.open = false;
            }
            if (ui.button("No", .{})) p.open = false;
        }
        if (p.second) {
            const m = ui.modal("again", .{});
            defer ui.end();
            if (m.left) p.second = false;
            _ = ui.button("Sure", .{});
        }
        if (p.fail) ui.fail(error.BadLayout);
    }

    var wheel: root.Scroll = .{};
};

fn start(h: *Harness, p: *Page) !void {
    Page.wheel = .{};
    try h.init(testing.allocator, .{});
    _ = try h.settle(Page.view, p);
}

fn focusedLabel(h: *Harness, name: []const u8) bool {
    return h.ui.focus == (h.ui.find(.button, name) orelse return false).id;
}

test "behind a modal nothing is hovered, pressed, scrolled or opened, and after it everything is" {
    var p: Page = .{};
    var h: Harness = undefined;
    try start(&h, &p);
    defer h.deinit();
    const at = (try h.button("Behind")).center();
    for ([_]bool{ true, false }) |open| {
        p = .{ .open = open };
        try h.calm(Page.view, &p);
        h.move(at[0], at[1]);
        try testing.expectEqual(!open, (try h.button("Behind")).hovered);
        h.press(at[0], at[1]);
        h.release(at[0], at[1]);
        _ = h.send(.{ .pointer_press = .{ .x = at[0], .y = at[1], .button = .right } });
        // A press stops what still rolls there, so it is told of it too.
        try testing.expectEqual(@as(usize, if (open) 0 else 1), h.ui.turn_len);
        try h.calm(Page.view, &p);
        h.wheel(1);
        try testing.expectEqual(@as(usize, if (open) 0 else 1), h.ui.turn_len);
        try h.calm(Page.view, &p);
        try testing.expectEqual(@as(u32, if (open) 0 else 1), p.behind);
        try testing.expectEqual(@as(u32, if (open) 0 else 1), p.menus);
    }
}

test "the keyboard is where the modal wants it, stays in it, and comes back when it goes" {
    for ([_]bool{ false, true }) |by_key| {
        var p: Page = .{ .on = "No" };
        var h: Harness = undefined;
        try start(&h, &p);
        defer h.deinit();
        h.tap(.tab, .{});
        h.tap(.tab, .{});
        try testing.expect(focusedLabel(&h, "Open"));
        h.tap(.enter, .{});
        try h.calm(Page.view, &p);
        try testing.expect(p.open);
        try testing.expect(focusedLabel(&h, "No"));
        // Round and round, both ways.
        for ([_][]const u8{ "Yes", "No", "Yes" }) |name| {
            h.tap(.tab, .{});
            try testing.expect(focusedLabel(&h, name));
        }
        h.tap(.tab, .{ .shift = true });
        try testing.expect(focusedLabel(&h, "No"));
        if (by_key) h.tap(.enter, .{}) else try h.click("No");
        try h.calm(Page.view, &p);
        try testing.expect(!p.open);
        try testing.expect(focusedLabel(&h, "Open"));
        try testing.expectEqual(0, p.behind);
    }
}

test "without a wish the keyboard is on nothing, and Tab goes to the first in it" {
    var p: Page = .{ .on = "Nobody" };
    var h: Harness = undefined;
    try start(&h, &p);
    defer h.deinit();
    h.tap(.tab, .{});
    p.open = true;
    try h.calm(Page.view, &p);
    try testing.expectEqual(null, h.ui.focus);
    h.tap(.enter, .{});
    try h.calm(Page.view, &p);
    try testing.expectEqual(0, p.behind);
    h.tap(.tab, .{});
    try testing.expect(focusedLabel(&h, "Yes"));
}

test "the keyboard isn't put on something behind a modal" {
    const View = struct {
        fn view(ui: *Ui, p: *Page) void {
            Page.view(ui, p);
            ui.focusOn("Behind");
        }
    };
    var p: Page = .{ .open = true };
    var h: Harness = undefined;
    try start(&h, &p);
    defer h.deinit();
    try h.calm(View.view, &p);
    try testing.expectEqual(null, h.ui.focus);
    p.open = false;
    try h.calm(View.view, &p);
    try testing.expect(focusedLabel(&h, "Behind"));
}

test "where the keyboard came from is gone: it goes to what is near it" {
    var p: Page = .{ .on = "Yes" };
    var h: Harness = undefined;
    try start(&h, &p);
    defer h.deinit();
    h.tap(.tab, .{});
    h.tap(.tab, .{});
    h.tap(.enter, .{});
    try h.calm(Page.view, &p);
    h.tap(.enter, .{});
    p.has_open = false;
    try h.calm(Page.view, &p);
    try testing.expectEqual(1, p.yes);
    try testing.expect(focusedLabel(&h, "Last"));
}

test "a button of a modal that goes leaves the keyboard in it" {
    const View = struct {
        fn view(ui: *Ui, more: *bool) void {
            _ = ui.button("Behind", .{});
            const m = ui.modal("ask", .{});
            defer ui.end();
            if (m.fresh) ui.focusOn("More");
            _ = ui.button("Close", .{});
            if (more.*) _ = ui.button("More", .{});
        }
    };
    var more = true;
    var h: Harness = undefined;
    try h.init(testing.allocator, .{});
    defer h.deinit();
    try h.calm(View.view, &more);
    try testing.expect(focusedLabel(&h, "More"));
    more = false;
    try h.calm(View.view, &more);
    try testing.expect(focusedLabel(&h, "Close"));
}

test "Escape is said once, to the topmost, and first lets go of a press" {
    var p: Page = .{ .open = true, .second = true };
    var h: Harness = undefined;
    try start(&h, &p);
    defer h.deinit();
    const at = (try h.button("Sure")).center();
    h.press(at[0], at[1]);
    h.tap(.escape, .{});
    try h.calm(Page.view, &p);
    try testing.expect(p.second);
    h.tap(.escape, .{});
    try h.calm(Page.view, &p);
    try testing.expect(!p.second and p.open);
    h.tap(.escape, .{});
    try h.calm(Page.view, &p);
    try testing.expectEqual(1, p.left);
    h.tap(.escape, .{});
    try h.calm(Page.view, &p);
    try testing.expectEqual(1, p.left);
}

test "two on each other give the keyboard back one after the other" {
    var p: Page = .{ .on = "No" };
    var h: Harness = undefined;
    try start(&h, &p);
    defer h.deinit();
    h.tap(.tab, .{});
    p.open = true;
    try h.calm(Page.view, &p);
    p.second = true;
    try h.calm(Page.view, &p);
    try testing.expectEqual(null, h.ui.focus);
    const at = (try h.button("Yes")).center();
    h.move(at[0], at[1]);
    h.press(at[0], at[1]);
    h.release(at[0], at[1]);
    try h.calm(Page.view, &p);
    try testing.expectEqual(0, p.yes);
    h.tap(.escape, .{});
    try h.calm(Page.view, &p);
    try testing.expect(focusedLabel(&h, "No"));
    h.tap(.escape, .{});
    try h.calm(Page.view, &p);
    try testing.expect(focusedLabel(&h, "Behind"));
}

test "one that takes another's place gives the keyboard back to where that one had it from" {
    var p: Page = .{ .open = true, .on = "No" };
    var h: Harness = undefined;
    p.open = false;
    try start(&h, &p);
    defer h.deinit();
    h.tap(.tab, .{});
    p.open = true;
    try h.calm(Page.view, &p);
    p.open = false;
    p.second = true;
    try h.calm(Page.view, &p);
    p.second = false;
    try h.calm(Page.view, &p);
    try testing.expect(focusedLabel(&h, "Behind"));
}

test "a press, Enter and Space too soon after it came do nothing; Escape and later ones do" {
    for (0..3) |how| for ([_]u64{ 299, 300 }) |later| {
        var p: Page = .{ .on = "Yes", .wait_ns = 300 * ms };
        var h: Harness = undefined;
        try start(&h, &p);
        defer h.deinit();
        try h.click("Open");
        const clicked = h.now;
        _ = try h.frame(Page.view, &p);
        _ = try h.frame(Page.view, &p);
        try testing.expectEqual(clicked, p.since);
        h.now = clicked + later * ms;
        switch (how) {
            0 => try h.click("Yes"),
            1 => h.tap(.enter, .{}),
            else => h.tap(.space, .{}),
        }
        try h.calm(Page.view, &p);
        try testing.expectEqual(@as(u32, if (later == 300) 1 else 0), p.yes);
        if (later < 300 and how == 0) {
            h.now = @max(h.now, clicked + 10 * ms);
            h.tap(.escape, .{});
            try h.calm(Page.view, &p);
            try testing.expectEqual(1, p.left);
        }
    };
}

test "a modal that comes lets go of what was held behind it" {
    const View = struct {
        open: bool = false,
        cancelled: u32 = 0,
        fn view(ui: *Ui, v: *@This()) void {
            const knob = ui.handle("knob", .{ .x = 10, .y = 10, .w = 40, .h = 40 });
            while (ui.dragged(knob)) |d| if (d.phase == .cancel) {
                v.cancelled += 1;
            };
            if (v.open) {
                _ = ui.modal("ask", .{});
                ui.end();
            }
        }
    };
    var v: View = .{};
    var h: Harness = undefined;
    try h.init(testing.allocator, .{});
    defer h.deinit();
    try h.calm(View.view, &v);
    h.press(20, 20);
    try h.calm(View.view, &v);
    v.open = true;
    try h.calm(View.view, &v);
    try testing.expectEqual(null, h.ui.active);
    try testing.expectEqual(1, v.cancelled);
}

test "a frame that fails changes nothing of who has the keyboard and the window" {
    var p: Page = .{ .on = "No" };
    var h: Harness = undefined;
    try start(&h, &p);
    defer h.deinit();
    h.tap(.tab, .{});
    p.open = true;
    p.fail = true;
    for (0..2) |_| try testing.expectError(error.BadLayout, h.frame(Page.view, &p));
    try testing.expect(focusedLabel(&h, "Behind"));
    try testing.expectEqual(0, h.ui.front_len);
    p.fail = false;
    try h.calm(Page.view, &p);
    try testing.expect(focusedLabel(&h, "No"));
    p.open = false;
    p.fail = true;
    try testing.expectError(error.BadLayout, h.frame(Page.view, &p));
    try testing.expect(focusedLabel(&h, "No"));
    p.fail = false;
    try h.calm(Page.view, &p);
    try testing.expect(focusedLabel(&h, "Behind"));
}

test "more modals than there is room for, and a layer in a flexible box, are errors that keep every end balanced" {
    const Views = struct {
        fn many(ui: *Ui, _: *u8) void {
            for (0..root.ui.max_modals + 1) |i| {
                ui.scope(i);
                _ = ui.modal("m", .{});
            }
            for (0..root.ui.max_modals + 1) |_| {
                ui.end();
                ui.end();
            }
        }
        fn inside(ui: *Ui, _: *u8) void {
            ui.flex(.{});
            defer ui.end();
            _ = ui.modal("m", .{});
            defer ui.end();
            _ = ui.button("In it", .{});
        }
    };
    var h: Harness = undefined;
    try h.init(testing.allocator, .{});
    defer h.deinit();
    var n: u8 = 0;
    try testing.expectError(error.TooDeep, h.frame(Views.many, &n));
    try testing.expectError(error.BadLayout, h.frame(Views.inside, &n));
}

test "a layer takes no room, lies on top, and leaves the rest as it is" {
    const View = struct {
        layer: bool = false,
        under: u32 = 0,
        over: u32 = 0,
        fn view(ui: *Ui, v: *@This()) void {
            ui.column(.{ .pad = 10 });
            defer ui.end();
            if (ui.button("Under", .{})) v.under += 1;
            if (v.layer) {
                ui.layer("top");
                defer ui.end();
                if (ui.button("Over", .{ .width = .fixed(40) })) v.over += 1;
            }
            _ = ui.button("Below", .{});
        }
    };
    var v: View = .{};
    var h: Harness = undefined;
    try h.init(testing.allocator, .{});
    defer h.deinit();
    try h.calm(View.view, &v);
    const below = (try h.button("Below")).rect;
    v.layer = true;
    try h.calm(View.view, &v);
    try testing.expectEqual(below, (try h.button("Below")).rect);
    const over = (try h.button("Over")).rect;
    try testing.expectEqual(0, over.x);
    try testing.expectEqual(0, over.y);
    h.press(20, 20);
    h.release(20, 20);
    h.press(60, 20);
    h.release(60, 20);
    try h.calm(View.view, &v);
    try testing.expectEqual(1, v.over);
    try testing.expectEqual(1, v.under);
}

test "a surface is drawn behind what is in its box, and as big" {
    const View = struct {
        fn view(ui: *Ui, _: *u8) void {
            ui.flex(.{ .pad = 10, .surface = .{ .style = .{ .fill = .hex(0x336699) } } });
            defer ui.end();
            ui.flex(.{ .w = .fixed(50), .h = .fixed(20), .surface = .{ .style = .{ .fill = .hex(0xff0000) } } });
            ui.end();
        }
    };
    var h: Harness = undefined;
    try h.init(testing.allocator, .{});
    defer h.deinit();
    var n: u8 = 0;
    try h.calm(View.view, &n);
    const ground = h.pixel(200, 100);
    try testing.expectEqual(0x336699, h.pixel(69, 39) & 0xffffff);
    try testing.expectEqual(0xff0000, h.pixel(10, 10) & 0xffffff);
    try testing.expectEqual(0xff0000, h.pixel(59, 29) & 0xffffff);
    try testing.expectEqual(0x336699, h.pixel(60, 29) & 0xffffff);
    try testing.expectEqual(ground, h.pixel(70, 39));
    try testing.expectEqual(ground, h.pixel(69, 40));
}

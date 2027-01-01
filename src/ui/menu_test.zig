//! Tests of the menus and tips (menu.zig): opening them from a view, the pointer, the keys, and their look.

const std = @import("std");
const draw = @import("draw");
const root = @import("root.zig");
const menu = @import("menu.zig");
const helpers = @import("test_helpers.zig");

const testing = std.testing;
const Ui = root.Ui;
const Harness = root.testing.Harness;
const Open = menu.Open;
const ms = std.time.ns_per_ms;

fn paintDot(_: ?*const anyopaque, list: *draw.List, box: draw.Rect, inks: menu.Inks) error{OutOfMemory}!void {
    try list.box(box.inset(2.75), .{ .radius = 3, .border = .{ .width = 1.5, .color = inks.line } }, null);
    try list.circle(box.x + box.w / 2, box.y + box.h / 2, 2, inks.accent);
}
const dot: menu.Symbol = .{ .paint = paintDot };

const deep = [_]menu.Item{ .{ .words = "Small", .id = 31 }, .{ .words = "Large", .id = 32 } };
const sorts = [_]menu.Item{ .{ .words = "Name", .id = 21, .chosen = true }, .{ .words = "Size", .items = &deep }, .{ .words = "Date", .id = 23 } };
const rows = [_]menu.Item{
    .{ .words = "Open", .hint = "Enter", .id = 1, .symbol = dot },
    .{ .words = "Open with", .enabled = false, .id = 2 },
    .line,
    .{ .words = "Sort by", .items = &sorts, .symbol = dot },
    .heading("Danger"),
    .{ .words = "Ωmega", .id = 5 },
    .{ .words = "Delete", .hint = "Del", .id = 6 },
};

const App = struct {
    got: std.ArrayList(u32) = .empty,
    clicks: u32 = 0,
    in_flex: bool = false,

    fn view(ui: *Ui, a: *App) void {
        if (a.in_flex) ui.flex(.{ .pad = 10 }) else ui.column(.{ .pad = 10, .gap = 8 });
        if (ui.menuButton("File", &rows, .{})) |id| a.got.append(testing.allocator, id) catch unreachable;
        if (ui.button("Count", .{})) a.clicks += 1;
        ui.tip("Adds one");
        if (ui.button("Other", .{})) a.clicks += 100;
        ui.tip("Adds a hundred");
        ui.end();
        if (ui.contextMenu("page", .{ .x = 0, .y = 100, .w = 320, .h = 100 }, &rows)) |id| a.got.append(testing.allocator, 1000 + id) catch unreachable;
    }
};

fn rightPress(h: *Harness, x: f32, y: f32) void {
    h.move(x, y);
    _ = h.send(.{ .pointer_press = .{ .x = x, .y = y, .button = .right } });
    _ = h.send(.{ .pointer_release = .{ .x = x, .y = y, .button = .right } });
}

test "a menu button opens on the press, looks pressed while its menu is open, and gives the picked row once" {
    for ([_]bool{ false, true }) |in_flex| {
        var app: App = .{ .in_flex = in_flex };
        defer app.got.deinit(testing.allocator);
        var h: Harness = undefined;
        try h.init(testing.allocator, .{});
        defer h.deinit();
        _ = try h.settle(App.view, &app);
        const quiet = h.pixel(16, 28);
        const b = (try h.button("File")).center();
        h.move(b[0], b[1]);
        h.press(b[0], b[1]);
        _ = try h.settle(App.view, &app);
        const o = h.menu.?;
        try testing.expectEqual((try h.button("File")).rect, o.at.below);
        try testing.expectEqual(@as(?usize, null), o.levels[0].lit); // opened with the pointer
        // The platform takes the pointer away from the window: it still looks pressed.
        h.release(b[0], b[1]);
        _ = h.send(.pointer_leave);
        h.advance(500 * ms);
        _ = try h.settle(App.view, &app);
        try testing.expect(h.pixel(16, 28) != quiet);
        try testing.expectEqual(0, app.got.items.len);
        try h.pick("Delete");
        try testing.expect(h.menu == null);
        _ = try h.settle(App.view, &app);
        _ = try h.settle(App.view, &app);
        try testing.expectEqualSlices(u32, &.{6}, app.got.items);
        try testing.expectEqual(quiet, h.pixel(16, 28));
    }
}

test "from the keyboard a menu opens with its first row lit, and Escape picks nothing" {
    var app: App = .{};
    defer app.got.deinit(testing.allocator);
    var h: Harness = undefined;
    try h.init(testing.allocator, .{});
    defer h.deinit();
    _ = try h.settle(App.view, &app);
    h.tap(.tab, .{});
    h.tap(.enter, .{});
    _ = try h.settle(App.view, &app);
    try testing.expectEqual(@as(?usize, 0), h.menu.?.levels[0].lit);
    h.menu.?.key(.{ .key = .escape, .down = true }, h.now);
    h.endMenu();
    _ = try h.settle(App.view, &app);
    try testing.expect(h.menu == null and app.got.items.len == 0);
}

test "the right button opens a context menu where it was pressed, only in its area, and nothing else happens" {
    var app: App = .{};
    defer app.got.deinit(testing.allocator);
    var h: Harness = undefined;
    try h.init(testing.allocator, .{});
    defer h.deinit();
    _ = try h.settle(App.view, &app);
    const c = (try h.button("Count")).center();
    rightPress(&h, c[0], c[1]);
    _ = try h.settle(App.view, &app);
    try testing.expect(h.menu == null and app.clicks == 0);
    rightPress(&h, 200, 150);
    _ = try h.settle(App.view, &app);
    try testing.expectEqual([2]f32{ 200, 150 }, h.menu.?.at.point);
    try h.pick("Sort by");
    try h.pick("Size");
    try h.pick("Large");
    _ = try h.settle(App.view, &app);
    try testing.expectEqualSlices(u32, &.{1032}, app.got.items);
}

test "of menus nobody showed only the last is kept, and nothing leaks" {
    var h: Harness = undefined;
    try h.init(testing.allocator, .{});
    defer h.deinit();
    for (0..3) |_| {
        h.ui.beginFrame(.{ .size = .{ 320, 200 }, .now = h.now });
        h.ui.openMenu("a", .{ .point = .{ 1, 2 } }, &rows);
        h.ui.openMenu("a", .{ .point = .{ 3, 4 } }, &rows);
        _ = try h.ui.endFrame();
    }
    const o = h.ui.takeMenu().?;
    defer o.destroy();
    try testing.expectEqual([2]f32{ 3, 4 }, o.at.point);
    try testing.expect(h.ui.takeMenu() == null and h.ui.menuOpen("a"));
    h.ui.menuEnded(o, null);
    try testing.expect(!h.ui.menuOpen("a"));
}

/// A menu whose windows are where a compositor with room would put them.
const Shown = struct {
    h: Harness,
    o: *Open,

    fn init(s: *Shown, items: []const menu.Item, by_key: bool) !void {
        try s.h.init(testing.allocator, .{});
        s.o = try Open.create(testing.allocator, 7, .{ .point = .{ 100, 50 } }, items, by_key, &s.h.fonts, &s.h.theme);
        s.place();
    }
    fn deinit(s: *Shown) void {
        s.o.destroy();
        s.h.deinit();
    }
    fn place(s: *Shown) void {
        for (s.o.levels[0..s.o.len], 0..) |*l, i| if (l.box == null) {
            const size = l.size;
            if (i == 0) l.box = .{ .x = 100, .y = 50, .w = size[0], .h = size[1] } else {
                const before = s.o.levels[i - 1].box.?;
                const r = s.o.rowOf(i);
                s.o.placed(i, .{ .x = before.x + r.right(), .y = before.y + r.y, .w = size[0], .h = size[1] });
            }
        };
    }
    /// The middle of a row.
    fn at(s: *Shown, level: usize, row: usize) [2]f32 {
        const l = &s.o.levels[level];
        const m = &s.o.theme.menu;
        var y = l.box.?.y + m.pad - l.scroll.offset;
        for (l.items[0..row]) |i| y += (if (i.kind == .line) 5 else m.row) + m.gap;
        return .{ l.box.?.x + 40, y + (if (l.items[row].kind == .line) 2.5 else m.row / 2) };
    }
    fn to(s: *Shown, p: [2]f32, now: u64) void {
        s.o.pointer(p[0], p[1], now);
        s.o.update(now);
        s.place();
    }
    fn key(s: *Shown, k: root.event.Key) void {
        s.o.key(.{ .key = k, .down = true }, s.h.now);
        s.place();
    }
    fn wait(s: *Shown, now: u64) void {
        s.o.update(now);
        s.place();
    }
};

test "the row under the pointer is lit, but not a line, a heading or one that can't be used" {
    var s: Shown = undefined;
    try s.init(&rows, false);
    defer s.deinit();
    // It comes up under the pointer: nothing is pointed at yet.
    s.to(s.at(0, 0), 0);
    try testing.expectEqual(@as(?usize, null), s.o.levels[0].lit);
    var p = s.at(0, 0);
    p[0] += 1;
    s.to(p, 1);
    try testing.expectEqual(@as(?usize, 0), s.o.levels[0].lit);
    for ([_]usize{ 1, 2, 4 }) |row| {
        s.to(s.at(0, row), 2);
        try testing.expectEqual(@as(?usize, null), s.o.levels[0].lit);
    }
    s.to(s.at(0, 6), 3);
    try testing.expectEqual(@as(?usize, 6), s.o.levels[0].lit);
    // Between two rows there is no gap where nothing is lit.
    p = s.at(0, 6);
    p[1] -= 12.9;
    s.to(p, 4);
    try testing.expectEqual(@as(?usize, 6), s.o.levels[0].lit);
    s.to(.{ 5, 5 }, 5);
    try testing.expectEqual(@as(?usize, null), s.o.levels[0].lit);
    try testing.expectEqual(@as(?u64, null), s.o.deadline());
}

test "a press picks when it is let go, on that row; one on a line or outside doesn't" {
    var s: Shown = undefined;
    try s.init(&rows, false);
    defer s.deinit();
    const line = s.at(0, 2);
    try testing.expect(s.o.press(line[0], line[1]));
    s.o.release(line[0], line[1]);
    const gray = s.at(0, 1);
    try testing.expect(s.o.press(gray[0], gray[1]));
    s.o.release(gray[0], gray[1]);
    try testing.expect(s.o.result == null);
    const a = s.at(0, 0);
    try testing.expect(s.o.press(a[0], a[1]));
    try testing.expect(s.o.result == null);
    s.o.release(a[0], a[1]);
    try testing.expectEqual(menu.Result{ .picked = 1 }, s.o.result.?);
    s.o.result = null;
    try testing.expect(!s.o.press(5, 5));
    try testing.expectEqual(menu.Result.closed, s.o.result.?);
}

test "press, drag and let go picks in one go; let go where it opened, nothing is picked" {
    var s: Shown = undefined;
    try s.init(&rows, false);
    defer s.deinit();
    const a = s.at(0, 0);
    s.to(a, 0);
    s.o.release(a[0], a[1]);
    s.to(.{ a[0] + 2, a[1] + 1 }, 1);
    s.o.release(a[0] + 2, a[1] + 1);
    try testing.expect(s.o.result == null);
    const d = s.at(0, 6);
    s.to(d, 2);
    s.o.release(d[0], d[1]);
    try testing.expectEqual(menu.Result{ .picked = 6 }, s.o.result.?);
}

test "a row's own menu opens after a moment, and stays while the pointer crosses other rows on its way there" {
    var s: Shown = undefined;
    try s.init(&rows, false);
    defer s.deinit();
    s.to(s.at(0, 0), 0);
    s.to(s.at(0, 3), 10 * ms);
    try testing.expectEqual(1, s.o.len);
    try testing.expectEqual(@as(?u64, 110 * ms), s.o.deadline());
    s.wait(110 * ms);
    try testing.expectEqual(2, s.o.len);
    try testing.expectEqual(@as(?usize, null), s.o.levels[1].lit);
    // Down and to the right, over "Danger" and "Ωmega", to the last row of the other menu.
    const from = s.at(0, 3);
    const to = s.at(1, 2);
    for (1..11) |i| {
        const k = @as(f32, @floatFromInt(i)) / 10;
        s.to(.{ from[0] + (to[0] - from[0]) * k, from[1] + (to[1] - from[1]) * k }, (110 + 20 * i) * ms);
        try testing.expectEqual(2, s.o.len);
        try testing.expectEqual(@as(?usize, 3), s.o.levels[0].lit);
    }
    try testing.expectEqual(@as(?usize, 2), s.o.levels[1].lit);
    try testing.expectEqual(@as(?u64, null), s.o.deadline());
    // Straight up: that isn't the way there.
    s.to(s.at(0, 3), 400 * ms);
    try testing.expectEqual(@as(?usize, null), s.o.levels[1].lit);
    s.to(s.at(0, 0), 410 * ms);
    try testing.expectEqual(1, s.o.len);
    try testing.expectEqual(@as(?usize, 0), s.o.levels[0].lit);
}

test "a pointer that stops on the way gets the row it is on" {
    var s: Shown = undefined;
    try s.init(&rows, false);
    defer s.deinit();
    s.to(.{ 0, 0 }, 0);
    s.to(s.at(0, 3), 0);
    s.wait(100 * ms);
    const from = s.at(0, 3);
    s.to(.{ from[0] + 60, from[1] + 22 }, 120 * ms);
    try testing.expectEqual(2, s.o.len);
    s.wait(419 * ms);
    try testing.expectEqual(2, s.o.len);
    s.wait(420 * ms);
    try testing.expectEqual(1, s.o.len);
}

test "the keys go round the rows, into a row's menu and back, and pick" {
    var s: Shown = undefined;
    try s.init(&rows, true);
    defer s.deinit();
    const lit = struct {
        fn of(x: *Shown) ?usize {
            return x.o.levels[x.o.len - 1].lit;
        }
    }.of;
    try testing.expectEqual(@as(?usize, 0), lit(&s));
    for ([_]usize{ 3, 5, 6, 0 }) |want| {
        s.key(.down);
        try testing.expectEqual(@as(?usize, want), lit(&s));
    }
    s.key(.up);
    try testing.expectEqual(@as(?usize, 6), lit(&s));
    s.key(.home);
    s.key(.right); // no menu of its own
    try testing.expectEqual(@as(?usize, 0), lit(&s));
    s.key(.down);
    s.key(.right);
    try testing.expectEqual(2, s.o.len);
    try testing.expectEqual(@as(?usize, 0), lit(&s));
    s.key(.down);
    s.key(.enter);
    try testing.expectEqual(3, s.o.len);
    s.key(.left);
    try testing.expectEqual(2, s.o.len);
    s.key(.escape);
    try testing.expectEqual(1, s.o.len);
    try testing.expectEqual(@as(?usize, 3), lit(&s));
    s.key(.end);
    s.key(.space);
    try testing.expectEqual(menu.Result{ .picked = 6 }, s.o.result.?);
    s.o.result = null;
    s.key(.escape);
    try testing.expectEqual(menu.Result.closed, s.o.result.?);
}

test "first letters go to the rows that start with them" {
    var s: Shown = undefined;
    try s.init(&.{ .{ .words = "Copy", .id = 1 }, .{ .words = "Cut", .id = 2 }, .{ .words = "cute", .id = 3 }, .{ .words = "Ωmega", .id = 4 }, .{ .words = "Copper", .enabled = false } }, false);
    defer s.deinit();
    const Step = struct { []const u8, u64, ?usize };
    for ([_]Step{
        .{ "x", 0, null },  .{ "c", 2000, 0 }, .{ "c", 2100, 1 }, .{ "c", 2200, 2 }, .{ "c", 2300, 0 },
        .{ "c", 4000, 1 },  .{ "o", 4100, 0 }, .{ "u", 6000, 0 }, .{ "c", 8000, 1 }, .{ "u", 8100, 1 },
        .{ "t", 8200, 1 },  .{ "e", 8300, 2 },
        .{ "Ω", 9900, 3 },
        .{ " ", 12000, 3 },
    }) |step| {
        s.o.typed(step[0], step[1] * ms);
        try testing.expectEqual(step[2], s.o.levels[0].lit);
    }
}

test "a menu lower than its rows scrolls to the one the keys go to" {
    var s: Shown = undefined;
    var many: [40]menu.Item = undefined;
    for (&many, 0..) |*i, n| i.* = .{ .words = "Row", .id = @intCast(n) };
    try s.init(&many, true);
    defer s.deinit();
    const l = &s.o.levels[0];
    l.box.?.h = 120;
    s.key(.end);
    const Pane = struct {
        fn view(ui: *Ui, o: *Open) void {
            o.paint(ui, 0, .{ .x = 20, .y = 20, .w = o.levels[0].size[0], .h = 120 });
        }
    };
    _ = try s.h.settle(Pane.view, s.o);
    try testing.expectEqual(l.size[1] - 120, l.scroll.offset);
    // The pointer finds the rows where they are now.
    s.to(.{ 0, 0 }, 0);
    s.to(.{ 130, 50 + 120 - 15 }, 1);
    try testing.expectEqual(@as(?usize, 39), l.lit);
    s.key(.home);
    s.h.ui.refresh();
    _ = try s.h.settle(Pane.view, s.o);
    try testing.expectEqual(0, l.scroll.offset);
    // And the wheel turns them.
    s.h.move(60, 60);
    s.h.wheel(1);
    _ = try s.h.settle(Pane.view, s.o);
    try testing.expectEqual(60, l.scroll.offset);
}

test "menus and tips look as they should, light and dark" {
    for ([_]root.Theme{ .dark, .light }, [_][]const u8{ "menu-dark", "menu-light" }) |theme, name| for ([_]draw.Scale{ .one, .{ .per120 = 180 } }, [_][]const u8{ "", "-150" }) |scale, tail| {
        var h: Harness = undefined;
        try h.init(testing.allocator, .{ .size = .{ 400, 230 }, .theme = theme, .scale = scale });
        defer h.deinit();
        const o = try Open.create(testing.allocator, 7, .{ .point = .{ 0, 0 } }, &rows, true, &h.fonts, &h.theme);
        defer o.destroy();
        for ([_]root.event.Key{ .down, .right, .down }) |k| o.key(.{ .key = k, .down = true }, 0);
        const View = struct {
            fn view(ui: *Ui, open: *Open) void {
                ui.scope("first");
                const a = open.levels[0].size;
                open.paint(ui, 0, .{ .x = 20, .y = 16, .w = a[0], .h = a[1] });
                ui.end();
            }
            fn beside(ui: *Ui, open: *Open) void {
                const b = open.levels[1].size;
                open.paint(ui, 1, .{ .x = 20, .y = 16, .w = b[0], .h = b[1] });
            }
            fn tip(ui: *Ui, _: void) void {
                const t: menu.Tip = .{ .words = "Go back (Alt+Left)", .by = .{} };
                const s = t.size(ui.fonts, ui.theme);
                t.paint(ui, .{ .x = 20, .y = 16, .w = s[0], .h = s[1] });
            }
        };
        var buf: [64]u8 = undefined;
        _ = try h.settle(View.view, o);
        try h.expectGolden(try std.fmt.bufPrint(&buf, "{s}{s}", .{ name, tail }));
        h.ui.invalidate();
        _ = try h.settle(View.beside, o);
        try h.expectGolden(try std.fmt.bufPrint(&buf, "{s}-beside{s}", .{ name, tail }));
        h.ui.invalidate();
        _ = try h.settle(View.tip, {});
        try h.expectGolden(try std.fmt.bufPrint(&buf, "{s}-tip{s}", .{ name, tail }));
    };
}

test "a lit row follows its menu's corner, with the same space all the way round" {
    for ([_][2]f32{ .{ draw.circle_exponent, 11 }, .{ 3.3, 13 }, .{ draw.g2_exponent, 18 } }) |look| {
        var theme: root.Theme = .dark;
        theme.exponent = look[0];
        theme.menu.radius = look[1];
        var h: Harness = undefined;
        try h.init(testing.allocator, .{ .size = .{ 400, 230 }, .theme = theme });
        defer h.deinit();
        const o = try Open.create(testing.allocator, 7, .{ .point = .{ 0, 0 } }, &rows, true, &h.fonts, &h.theme);
        defer o.destroy();
        const box: draw.Rect = .{ .x = 20, .y = 16, .w = o.levels[0].size[0], .h = o.levels[0].size[1] };
        const View = struct {
            fn view(ui: *Ui, open: *Open) void {
                open.paint(ui, 0, .{ .x = 20, .y = 16, .w = open.levels[0].size[0], .h = open.levels[0].size[1] });
            }
        };
        _ = try h.settle(View.view, o);
        const pad = theme.menu.pad;
        const row = helpers.boxAt(&h, .{ .x = box.x + pad, .y = box.y + pad, .w = box.w - 2 * pad, .h = theme.menu.row }).?;
        try helpers.expectEven(helpers.boxAt(&h, box).?, row);
    }
}

test "only the two rows that change are drawn again when another is lit" {
    var s: Shown = undefined;
    try s.init(&rows, true);
    defer s.deinit();
    const Pane = struct {
        fn view(ui: *Ui, o: *Open) void {
            o.paint(ui, 0, .{ .x = 20, .y = 20, .w = o.levels[0].size[0], .h = o.levels[0].size[1] });
        }
    };
    _ = try s.h.settle(Pane.view, s.o);
    s.key(.end);
    try testing.expect(s.o.levels[0].changed);
    const out = try s.h.frame(Pane.view, s.o);
    const row = (s.o.levels[0].size[0] - 10) * 26;
    try testing.expect(out.damage.area() <= @as(u64, @intFromFloat(2 * row)));
    try testing.expect(!s.o.levels[0].changed);
}

test "a tip comes when the pointer rests, goes with a press, and the next one comes at once" {
    var app: App = .{};
    defer app.got.deinit(testing.allocator);
    var h: Harness = undefined;
    try h.init(testing.allocator, .{});
    defer h.deinit();
    _ = try h.settle(App.view, &app);
    const count = (try h.button("Count")).center();
    const other = (try h.button("Other")).center();
    const step = struct {
        fn step(x: *Harness, a: *App, after: u64) !?[]const u8 {
            x.advance(after * ms);
            while (x.ui.needsFrameAt(x.now)) {
                _ = try x.frame(App.view, a);
                if (x.ui.animating) x.advance(16 * ms);
            }
            return if (x.ui.tipNow()) |t| t.words else null;
        }
    }.step;
    h.move(count[0], count[1]);
    try testing.expectEqual(null, try step(&h, &app, 1));
    // It moves on: the rest starts again.
    h.advance(200 * ms);
    h.move(count[0] + 1, count[1]);
    try testing.expectEqual(null, try step(&h, &app, 490));
    try testing.expectEqualStrings("Adds one", (try step(&h, &app, 12)).?);
    try testing.expectEqual((try h.button("Count")).rect, h.ui.tipNow().?.by);
    try testing.expect(h.ui.deadline() == null); // it stays, and nothing wakes for it
    h.move(other[0], other[1]);
    try testing.expectEqualStrings("Adds a hundred", (try step(&h, &app, 1)).?);
    h.press(other[0], other[1]);
    try testing.expectEqual(null, try step(&h, &app, 1));
    h.release(other[0], other[1]);
    try testing.expectEqual(null, try step(&h, &app, 2000));
    h.move(300, 190);
    _ = try step(&h, &app, 1);
    h.move(other[0], other[1]);
    try testing.expectEqual(null, try step(&h, &app, 1));
    try testing.expect(try step(&h, &app, 600) != null);
    h.move(300, 190);
    try testing.expectEqual(null, try step(&h, &app, 1));
    try testing.expectEqual(100, app.clicks);
}

/// A menu and the one that opened from it, both in one window: as a desktop shows the two windows.
const Pair = struct {
    o: *Open,
    up: draw.Rect,
    beside: draw.Rect,

    fn view(ui: *Ui, s: *Pair) void {
        s.o.levels[0].box = s.up;
        s.o.levels[1].box = s.beside;
        s.o.paint(ui, 0, s.up);
        s.o.paint(ui, 1, s.beside);
    }
};

test "a menu and the one beside it are one shape, wherever they meet" {
    const Case = struct { name: []const u8, theme: root.Theme, scale: draw.Scale = .one, left: bool = false, y: f32 };
    const cases = [_]Case{
        .{ .name = "menu-joined-below", .theme = .dark, .y = 126 },
        .{ .name = "menu-joined-even", .theme = .dark, .left = true, .y = 95 },
        .{ .name = "menu-joined-top", .theme = .light, .y = 20 },
        .{ .name = "menu-joined-above", .theme = .light, .scale = .{ .per120 = 180 }, .left = true, .y = 6 },
    };
    for (cases) |c| {
        var h: Harness = undefined;
        try h.init(testing.allocator, .{ .size = .{ 420, 300 }, .theme = c.theme, .scale = c.scale });
        defer h.deinit();
        const o = try Open.create(testing.allocator, 7, .{ .point = .{ 0, 0 } }, &rows, true, &h.fonts, &h.theme);
        defer o.destroy();
        for ([_]root.event.Key{ .down, .right, .down }) |k| o.key(.{ .key = k, .down = true }, 0);
        const a = o.levels[0].size;
        const b = o.levels[1].size;
        const pad = h.theme.menu.pad;
        const x: f32 = if (c.left) 180 else 20;
        var s: Pair = .{
            .o = o,
            .up = .{ .x = x, .y = 20, .w = a[0], .h = a[1] },
            .beside = .{ .x = if (c.left) x + pad - b[0] else x + a[0] - pad, .y = c.y, .w = b[0], .h = b[1] },
        };
        // It grows, and is the same then as one that was there at once.
        _ = try h.frame(Pair.view, &s);
        try testing.expect(o.levels[1].grown > 0 and o.levels[1].grown < 0.3 and h.ui.animating);
        _ = try h.settle(Pair.view, &s);
        try testing.expectEqual(1, o.levels[1].grown);
        try h.expectGolden(c.name);
        try h.expectFullRedraw();
    }
}

test "a row's menu goes back into the row, and another one comes at once" {
    var s: Shown = undefined;
    try s.init(&rows, false);
    defer s.deinit();
    const o = s.o;
    const View = struct {
        fn view(ui: *Ui, open: *Open) void {
            const box: draw.Rect = .{ .x = 150, .y = 60, .w = 120, .h = 60 };
            if (open.len > 1) open.paint(ui, 1, box) else open.paintLeaving(ui, box);
        }
    };
    const sub = for (rows, 0..) |r, i| {
        if (r.items.len > 0) break i;
    } else unreachable;
    o.key(.{ .key = .down, .down = true }, 0);
    while (o.levels[0].lit != sub) o.key(.{ .key = .down, .down = true }, 0);
    o.key(.{ .key = .right, .down = true }, 0);
    s.place();
    _ = try s.h.settle(View.view, o);
    try testing.expectEqual(1, o.levels[1].grown);
    o.key(.{ .key = .left, .down = true }, 0);
    try testing.expect(o.len == 1 and o.leaving != null);
    s.h.ui.invalidate();
    _ = try s.h.frame(View.view, o);
    try testing.expect(o.leaving.?.grown < 1 and s.h.ui.animating);
    s.h.advance(h_close);
    _ = try s.h.frame(View.view, o);
    try testing.expect(o.leaving == null);

    // Opened again while it goes: that is a new one, and nothing of the old stays.
    o.key(.{ .key = .right, .down = true }, 0);
    s.place();
    _ = try s.h.settle(View.view, o);
    o.key(.{ .key = .left, .down = true }, 0);
    o.key(.{ .key = .right, .down = true }, 0);
    try testing.expect(o.leaving == null and o.len == 2 and o.levels[1].grown == 0);
}

const h_close = 90 * std.time.ns_per_ms;

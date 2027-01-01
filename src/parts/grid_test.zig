//! Tests of the card grid, through the headless harness an app has too. Every frame is also compared with a whole redraw.

const std = @import("std");
const draw = @import("draw");
const root = @import("ui");
const parts = @import("root.zig");

const testing = std.testing;
const expect = testing.expect;
const expectEqual = testing.expectEqual;
const Ui = root.Ui;
const Harness = root.testing.Harness;

const Shelf = struct {
    grid: parts.Grid = .{},
    options: parts.GridOptions = .{ .count = 100, .least = 90, .high = 60, .gap = 10, .pad = 10 },
    /// The key of card 0; the others count on.
    from: u32 = 1000,
    box: ?draw.Rect = null,
    card: parts.CardOptions = .{},
    clicked: [8]u32 = undefined,
    clicks: usize = 0,
    removed: u32 = 0,
    built: usize = 0,
    buttons: bool = false,
    on: ?u32 = null,

    fn view(ui: *Ui, s: *Shelf) void {
        const box = s.box orelse draw.Rect{ .w = @floatFromInt(ui.info.size[0]), .h = @floatFromInt(ui.info.size[1]) };
        parts.grid(ui, "shelf", box, &s.grid, s.options);
        defer ui.end();
        s.built = 0;
        s.on = null;
        for (s.grid.first..s.grid.end) |i| {
            const key = s.from + @as(u32, @intCast(i));
            const c = parts.card(ui, &s.grid, i, key, s.card);
            defer ui.end();
            s.built += 1;
            if (c.on) s.on = key;
            if (c.clicked) {
                s.clicked[s.clicks % s.clicked.len] = key;
                s.clicks += 1;
            }
            ui.flex(.{ .w = .grow, .h = .grow, .align_y = .center });
            defer ui.end();
            ui.label("{d}", .{key});
            if (s.buttons and ui.button("x", .{})) s.removed = key;
        }
    }

    fn settle(s: *Shelf, h: *Harness) !void {
        _ = try h.settle(view, s);
    }
    fn again(s: *Shelf, h: *Harness) !void {
        h.ui.refresh();
        try s.settle(h);
    }
    fn click(s: *Shelf, h: *Harness, i: usize) !void {
        const r = s.grid.place(i);
        h.press(r.x + r.w / 2, r.y + 8);
        h.release(r.x + r.w / 2, r.y + 8);
        try s.settle(h);
    }
    fn tap(s: *Shelf, h: *Harness, k: root.event.Key) !void {
        h.tap(k, .{});
        try s.settle(h);
    }
};

fn start(h: *Harness, s: *Shelf, size: [2]u32) !void {
    try h.init(testing.allocator, .{ .size = size });
    errdefer h.deinit();
    try s.settle(h);
}

test "a grid has as many cards in a row as fit, equally wide, from edge to edge" {
    var s: Shelf = .{};
    var h: Harness = undefined;
    try start(&h, &s, .{ 420, 300 });
    defer h.deinit();
    for ([_]u32{ 120, 209, 210, 309, 310, 333, 420, 999 }, [_]usize{ 1, 1, 2, 2, 3, 3, 4, 9 }) |w, n| {
        try h.resize(.{ w, 300 });
        try s.again(&h);
        try expectEqual(n, s.grid.columns());
        const a = s.grid.place(0);
        const b = s.grid.place(n - 1);
        try expect(a.w >= 90 and a.w == @floor(a.w) and a.w == b.w and a.x == @floor(a.x));
        // What doesn't divide is less than a pixel for each.
        try expect(a.x >= 10 and a.x - 10 <= @as(f32, @floatFromInt(n)) and @as(f32, @floatFromInt(w)) - 10 - b.right() <= @as(f32, @floatFromInt(n)));
        try expectEqual(10, a.y);
    }
    // Where not even one has room there is still one.
    try h.resize(.{ 50, 300 });
    try s.again(&h);
    try expectEqual(1, s.grid.columns());
    try expectEqual(30, s.grid.place(0).w);
    // As high as its width says.
    s.options.shape = 0.5;
    try s.again(&h);
    try expectEqual(75, s.grid.place(0).h);
}

test "a grid builds the cards in sight, all of them and no more" {
    var rng: std.Random.DefaultPrng = .init(0x6772_6964);
    const r = rng.random();
    for (0..60) |_| {
        var s: Shelf = .{ .options = .{
            .count = r.uintLessThan(usize, 400),
            .least = 40 + r.float(f32) * 100,
            .high = 20 + r.float(f32) * 100,
            .gap = r.float(f32) * 20,
            .pad = r.float(f32) * 30,
        } };
        s.box = .{ .x = r.float(f32) * 40, .y = r.float(f32) * 40, .w = 100 + r.float(f32) * 200, .h = 60 + r.float(f32) * 200 };
        var h: Harness = undefined;
        try h.init(testing.allocator, .{ .size = .{ 360, 320 }, .scale = .{ .per120 = ([_]u32{ 120, 150, 180, 240 })[r.uintLessThan(usize, 4)] } });
        defer h.deinit();
        try s.settle(&h);
        for (0..5) |_| {
            s.grid.scroll.jump(r.float(f64) * s.grid.scroll.most);
            try s.again(&h);
            const box = s.box.?;
            for (0..s.options.count) |i| {
                const c = s.grid.place(i);
                const seen = c.bottom() > box.y and c.y < box.bottom();
                const built = i >= s.grid.first and i < s.grid.end;
                // At the very edge either is right.
                if (@abs(c.bottom() - box.y) < 0.01 or @abs(c.y - box.bottom()) < 0.01) continue;
                try expectEqual(seen, built);
            }
            try expectEqual(s.grid.end - s.grid.first, s.built);
        }
        // Scrolled to the end, the last one is whole in sight, with the space below it.
        s.grid.scroll.jump(std.math.inf(f64));
        try s.again(&h);
        if (s.options.count > 0 and s.grid.scroll.most > 0)
            try testing.expectApproxEqAbs(s.box.?.bottom() - s.grid.plan.pad, s.grid.place(s.options.count - 1).bottom(), 1.1);
    }
}

test "Tab comes to a grid once, and the arrows go from card to card and bring them into sight" {
    var s: Shelf = .{ .options = .{ .count = 23, .least = 90, .high = 60, .gap = 10, .pad = 10 } };
    var h: Harness = undefined;
    try start(&h, &s, .{ 420, 200 });
    defer h.deinit();
    try expectEqual(null, s.on);
    try s.tap(&h, .tab);
    try expectEqual(1000, s.on.?);
    const Step = struct { root.event.Key, u32 };
    for ([_]Step{
        .{ .left, 0 }, .{ .up, 0 }, .{ .right, 1 }, .{ .down, 5 }, .{ .down, 9 }, .{ .down, 13 }, .{ .right, 14 },
        .{ .right, 15 },     .{ .right, 16 },   .{ .left, 15 },     .{ .down, 19 }, // Four in a row: the last one has three.
        .{ .down, 22 },      .{ .down, 22 },    .{ .right, 22 },    .{ .up, 18 },
        .{ .home, 0 },       .{ .right, 1 },    .{ .page_down, 9 }, .{ .page_down, 17 },
        .{ .page_down, 21 }, .{ .page_up, 13 }, .{ .page_up, 5 },   .{ .page_up, 1 },
        .{ .end, 22 },       .{ .page_up, 14 },
    }) |step| {
        try s.tap(&h, step[0]);
        errdefer std.debug.print("{t} to {d}\n", .{ step[0], step[1] });
        try expectEqual(1000 + step[1], s.on.?);
        const r = s.grid.place(s.grid.at);
        try expect(r.y >= 0 and r.bottom() <= 200);
    }
    try expectEqual(0, s.clicks);
    // At rest it asks for nothing, and another Tab leaves it: there is nothing else, so it stays.
    try expect(!h.ui.needsFrame() and h.ui.deadline() == null);
}

test "Enter and Space click the card the keyboard is on, once, also when it was scrolled away" {
    var s: Shelf = .{};
    var h: Harness = undefined;
    try start(&h, &s, .{ 420, 200 });
    defer h.deinit();
    try s.tap(&h, .tab);
    try s.tap(&h, .right);
    try s.tap(&h, .enter);
    try s.tap(&h, .space);
    try expectEqual(2, s.clicks);
    try expectEqual([2]u32{ 1001, 1001 }, s.clicked[0..2].*);
    h.repeat(.enter, .{});
    try s.settle(&h);
    try expectEqual(2, s.clicks);
    h.move(100, 100);
    h.wheel(15);
    try s.settle(&h);
    try expect(s.grid.first > 4 and s.on == null);
    try s.tap(&h, .enter);
    try expectEqual(3, s.clicks);
    try expectEqual(1001, s.clicked[2]);
    try expectEqual(0, s.grid.first);
    // Two between two frames are two.
    h.tap(.right, .{});
    h.tap(.enter, .{});
    try s.settle(&h);
    try expectEqual(1002, s.clicked[3]);
    // A card that can't be clicked isn't.
    s.card.enabled = false;
    try s.again(&h);
    try s.tap(&h, .enter);
    try s.click(&h, 0);
    try expectEqual(4, s.clicks);
}

test "a click is the card's under the pointer, and the keyboard goes on from there" {
    var s: Shelf = .{};
    var h: Harness = undefined;
    try start(&h, &s, .{ 420, 300 });
    defer h.deinit();
    try s.click(&h, 6);
    try expectEqual(1, s.clicks);
    try expectEqual(1006, s.clicked[0]);
    try expectEqual(1006, s.on.?);
    // No ring while the pointer is used.
    try expect(!s.grid.ring);
    try s.tap(&h, .down);
    try expectEqual(1010, s.on.?);
    try expect(s.grid.ring);
    // Let go elsewhere it is no click, and the space between two is nobody's.
    const r = s.grid.place(0);
    h.press(r.x + 5, r.y + 5);
    h.release(r.right() + 5, r.y + 5);
    h.press(r.right() + 5, r.y + 5);
    h.release(r.right() + 5, r.y + 5);
    try s.settle(&h);
    try expectEqual(1, s.clicks);
}

test "in another width the card at the top stays there, back and forth" {
    var s: Shelf = .{ .options = .{ .count = 500, .least = 90, .high = 60, .gap = 10, .pad = 10 } };
    var h: Harness = undefined;
    try start(&h, &s, .{ 420, 300 });
    defer h.deinit();
    s.grid.scroll.jump(70 * 30 + 20);
    try s.again(&h);
    try expectEqual(120, s.grid.first);
    for ([_]u32{ 320, 820, 560, 220, 130, 720, 420 }) |w| {
        try h.resize(.{ w, 300 });
        try s.again(&h);
        errdefer std.debug.print("{d} wide: {d} to {d}\n", .{ w, s.grid.first, s.grid.end });
        try expect(s.grid.first <= 120 and s.grid.first + s.grid.columns() > 120);
    }
    try expectEqual(70 * 30 + 20, s.grid.scroll.exact);
    // Scrolled in between, it is the new one.
    try h.resize(.{ 820, 300 });
    try s.again(&h);
    s.grid.scroll.jump(0);
    try s.again(&h);
    try h.resize(.{ 420, 300 });
    try s.again(&h);
    try expectEqual(0, s.grid.first);
}

test "a card that comes in before the others takes neither their click nor the keyboard" {
    var s: Shelf = .{};
    var h: Harness = undefined;
    try start(&h, &s, .{ 420, 300 });
    defer h.deinit();
    try s.click(&h, 5);
    try expectEqual(1005, s.on.?);
    // The press comes while the old picture is on the screen.
    const r = s.grid.place(2);
    h.press(r.x + 5, r.y + 5);
    h.release(r.x + 5, r.y + 5);
    s.from = 999;
    try s.settle(&h);
    try expectEqual(1002, s.clicked[1]);
    try expectEqual(1002, s.on.?);
    try expectEqual(3, s.grid.at);
    s.from = 998;
    try s.again(&h);
    try expectEqual(1002, s.on.?);
    try expectEqual(4, s.grid.at);
    // It went away: the keyboard stays at the place.
    s.from = 2000;
    try s.again(&h);
    try s.again(&h);
    try expectEqual(2004, s.on.?);
    try s.tap(&h, .right);
    try expectEqual(2005, s.on.?);
    // Fewer than it was at, or none at all.
    s.options.count = 2;
    try s.again(&h);
    try expectEqual(2001, s.on.?);
    s.options.count = 0;
    try s.again(&h);
    for ([_]root.event.Key{ .enter, .down, .end, .page_down }) |k| try s.tap(&h, k);
    s.options.count = 3;
    try s.again(&h);
    try expectEqual(2, s.clicks);
}

test "a button in a card is pressed for itself, and a flex fills the card" {
    var s: Shelf = .{ .buttons = true, .options = .{ .count = 6, .least = 110, .high = 90 } };
    var h: Harness = undefined;
    try start(&h, &s, .{ 420, 300 });
    defer h.deinit();
    const r = s.grid.place(1);
    const b = for (h.ui.states.items) |*st| {
        if (st.role == .button and st.rect.w < r.w and st.rect.x > r.x and st.rect.x < r.right() and st.rect.y < r.bottom()) break st.rect;
    } else return error.NoButton;
    // In the middle of it, and never out of it.
    try expect(b.y > r.y + 12 and b.bottom() <= r.bottom() - 12);
    h.press(b.x + 5, b.y + 5);
    h.release(b.x + 5, b.y + 5);
    try s.settle(&h);
    try expectEqual(1001, s.removed);
    try expectEqual(0, s.clicks);
}

test "without memory a grid breaks nothing and leaks nothing" {
    const Run = struct {
        fn go(gpa: std.mem.Allocator) !void {
            var s: Shelf = .{ .options = .{ .count = 9, .least = 90, .high = 60 } };
            var h: Harness = undefined;
            try h.init(gpa, .{ .size = .{ 240, 160 } });
            defer h.deinit();
            _ = try h.frame(Shelf.view, &s);
            h.tap(.tab, .{});
            h.tap(.down, .{});
            _ = try h.frame(Shelf.view, &s);
        }
    };
    try testing.checkAllAllocationFailures(testing.allocator, Run.go, .{});
}

test "a column at a place of its own is cut at its edges, and no box of a flex" {
    const P = struct {
        in_flex: bool = false,
        clicked: u32 = 0,
        fn view(ui: *Ui, s: *@This()) void {
            if (s.in_flex) ui.flex(.{});
            defer if (s.in_flex) ui.end();
            ui.columnAt(@as(u32, 7), .{ .x = 20, .y = 30, .w = 100, .h = 40 }, .{ .pad = 10, .clip = true });
            defer ui.end();
            if (ui.button("One", .{})) s.clicked += 1;
        }
    };
    var s: P = .{};
    var h: Harness = undefined;
    try h.init(testing.allocator, .{ .size = .{ 200, 120 } });
    defer h.deinit();
    _ = try h.settle(P.view, &s);
    const b = blk: {
        for (h.ui.states.items) |*st| if (st.role == .button) break :blk st.rect;
        return error.NoButton;
    };
    try expectEqual([2]f32{ 30, 40 }, [2]f32{ b.x, b.y });
    h.press(40, 65);
    h.release(40, 65);
    h.press(40, 72);
    h.release(40, 72);
    _ = try h.settle(P.view, &s);
    try expectEqual(1, s.clicked);
    s.in_flex = true;
    try testing.expectError(error.BadLayout, h.frame(P.view, &s));
}

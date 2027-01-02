//! Two widgets with one id, in an app that is handed out: it goes on, none of them can be used, and the log hears of it once.

const std = @import("std");
const testing = std.testing;
const motion = @import("motion");
const root = @import("root.zig");

const Ui = root.Ui;
const Harness = root.testing.Harness;

fn start(h: *Harness) !void {
    try h.init(testing.allocator, .{ .size = .{ 400, 300 }, .motion = false, .strict = false });
}

fn click(h: *Harness, at: [2]f32) void {
    h.move(at[0], at[1]);
    h.press(at[0], at[1]);
    h.release(at[0], at[1]);
}

/// Files in a list, each row a button that deletes it. They share a name unless told otherwise.
const List = struct {
    files: [4]u8 = "abcd".*,
    len: usize = 2,
    keyed: bool = false,
    deleted: [8]u8 = undefined,
    n: usize = 0,
    behind: usize = 0,

    fn view(ui: *Ui, s: *List) void {
        if (ui.pressArea("behind", .{ .w = 400, .h = 300 }, .{}).clicked) s.behind += 1;
        for (s.files[0..s.len], 0..) |f, i| {
            if (s.keyed) ui.scope(f);
            defer if (s.keyed) ui.end();
            if (!ui.pressArea("notes.txt", .{ .y = @floatFromInt(i * 40), .w = 200, .h = 40 }, .{}).clicked) continue;
            s.deleted[s.n] = f;
            s.n += 1;
            s.take(i);
            return;
        }
    }

    fn take(s: *List, i: usize) void {
        @memmove(s.files[i .. s.len - 1], s.files[i + 1 .. s.len]);
        s.len -= 1;
    }
};

test "of two files with one name none is deleted, not by a click, not by a double click, and nothing behind them gets it" {
    var h: Harness = undefined;
    try start(&h);
    defer h.deinit();
    var s: List = .{};
    try h.calm(List.view, &s);
    for ([_]f32{ 20, 60 }) |y| {
        click(&h, .{ 50, y });
        click(&h, .{ 50, y });
        try h.calm(List.view, &s);
    }
    try testing.expectEqual(0, s.n);
    try testing.expectEqual(0, s.behind);
    // With a key for each, both work.
    s.keyed = true;
    try h.calm(List.view, &s);
    click(&h, .{ 50, 60 });
    try h.calm(List.view, &s);
    try testing.expectEqualStrings("b", s.deleted[0..s.n]);
}

test "once one of two with one name is gone, the other works again by itself" {
    var h: Harness = undefined;
    try start(&h);
    defer h.deinit();
    var s: List = .{};
    try h.calm(List.view, &s);
    s.take(0);
    try h.calm(List.view, &s);
    // Nothing waits, and it needs no further picture.
    try testing.expect(!h.ui.needs);
    click(&h, .{ 50, 20 });
    try h.calm(List.view, &s);
    try testing.expectEqualStrings("b", s.deleted[0..s.n]);
}

test "a press that is held when a second one with its name comes does nothing when it is let go" {
    for ([_]usize{ 0, 1 }) |where| {
        var h: Harness = undefined;
        try start(&h);
        defer h.deinit();
        var s: List = .{ .len = 1 };
        try h.calm(List.view, &s);
        h.move(50, 20);
        h.press(50, 20);
        try h.calm(List.view, &s);
        // Before it or after it in the list.
        s.files[0..2].* = if (where == 0) "za".* else "az".*;
        s.len = 2;
        try h.calm(List.view, &s);
        h.release(50, 20);
        try h.calm(List.view, &s);
        try testing.expectEqual(0, s.n);
        try testing.expectEqual(null, h.ui.active);
    }
}

test "the log hears of each shared name once, and a picture that stays so costs no memory and no further one" {
    var h: Harness = undefined;
    try start(&h);
    defer h.deinit();
    var s: List = .{ .len = 4 };
    try h.calm(List.view, &s);
    const words = h.ui.takeMistake().?;
    try testing.expect(std.mem.find(u8, words, "\"notes.txt\"") != null);
    try testing.expectEqual(null, h.ui.takeMistake());
    const states = h.ui.states.items.len;
    for (0..1000) |_| {
        _ = try h.frame(List.view, &s);
        try testing.expect(!h.ui.needs);
        try testing.expectEqual(null, h.ui.takeMistake());
    }
    // Gone and back: it was told already.
    s.keyed = true;
    try h.calm(List.view, &s);
    s.keyed = false;
    try h.calm(List.view, &s);
    try testing.expectEqual(null, h.ui.takeMistake());
    for (0..root.types.keep_frames + 2) |_| _ = try h.frame(List.view, &s);
    try testing.expectEqual(states, h.ui.states.items.len);
}

test "however many names are shared, the log stays short" {
    const Many = struct {
        from: u32 = 0,
        fn view(ui: *Ui, s: *@This()) void {
            for (0..2) |_| for (s.from..s.from + 3) |i| {
                var b: [16]u8 = undefined;
                _ = ui.button(std.fmt.bufPrint(&b, "name {d}", .{i}) catch unreachable, .{});
            };
        }
    };
    var h: Harness = undefined;
    try start(&h);
    defer h.deinit();
    var s: Many = .{};
    var told: usize = 0;
    while (s.from < 300) : (s.from += 3) {
        try h.calm(Many.view, &s);
        while (h.ui.takeMistake()) |_| told += 1;
    }
    try testing.expectEqual(16, told);
}

/// One of everything that can be used, twice.
const All = struct {
    twice: bool = false,
    on: [2]bool = @splat(false),
    at: [2]f32 = @splat(0.5),
    which: [2]usize = @splat(0),
    one: [2]root.TextField = .{ .{}, .{} },
    many: [2]root.TextArea = .{ .{}, .{} },
    scrolled: [2]root.scroll.Scroll = @splat(.{ .most = 100 }),
    pressed: usize = 0,
    picked: usize = 0,
    dragged: usize = 0,
    typed: usize = 0,
    second: usize = 0,
    links: usize = 0,
    handles: [2]root.drag.Handle = undefined,
    targets: [2]root.typing.Target = undefined,

    fn view(ui: *Ui, s: *All) void {
        for (0..if (s.twice) 2 else 1) |i| {
            const x: f32 = @floatFromInt(200 * i);
            ui.columnAt("same", .{ .x = x, .w = 200, .h = 200 }, .{});
            defer ui.end();
            if (ui.button("Save", .{})) s.pressed += 1;
            if (ui.menuButton("More", &.{.{ .words = "One", .id = 1 }}, .{}) != null) s.picked += 1;
            _ = ui.toggle("On", &s.on[i]);
            _ = ui.slider("Loud", &s.at[i], .{});
            _ = ui.segmented("Mode", &s.which[i], if (i == 0) &.{ .{ .label = "A" }, .{ .label = "B" } } else &.{ .{ .label = "C" }, .{ .label = "D" } }, .{});
            _ = ui.textField("Name", &s.one[i], .{});
            _ = ui.textAreaAt("Text", .{ .x = x, .y = 210, .w = 90, .h = 60 }, &s.many[i], .{});
            if (ui.richText(&.{.{ .words = "a link", .link = 1 }}, .{}) != null) s.links += 1;
            s.handles[i] = ui.handle("knob", .{ .x = x + 100, .y = 210, .w = 20, .h = 20 });
            while (ui.dragged(s.handles[i])) |_| s.dragged += 1;
            s.targets[i] = ui.keyArea("keys", .{ .x = x + 130, .y = 210, .w = 20, .h = 20 });
            while (ui.typed(s.targets[i])) |_| s.typed += 1;
            ui.scrollArea("list", .{ .x = x + 100, .y = 240, .w = 50, .h = 30 }, .{ .down = &s.scrolled[i] });
            if (ui.menuArea("list", .{ .x = x + 100, .y = 240, .w = 50, .h = 30 }) != null) s.second += 1;
            ui.progressBar("Done", 0.5, .{});
        }
    }

    fn deinit(s: *All) void {
        for (&s.one) |*f| f.deinit(testing.allocator);
        for (&s.many) |*f| f.deinit(testing.allocator);
    }

    fn untouched(s: *const All) !void {
        try testing.expectEqual([2]bool{ false, false }, s.on);
        try testing.expectEqual([2]f32{ 0.5, 0.5 }, s.at);
        try testing.expectEqual([2]usize{ 0, 0 }, s.which);
        for (&s.one) |*f| try testing.expectEqualStrings("", f.text());
        for (&s.many) |*f| try testing.expectEqualStrings("", f.text());
        for (&s.scrolled) |*r| try testing.expectEqual(0, r.offset);
        for ([_]usize{ s.pressed, s.picked, s.dragged, s.typed, s.second, s.links }) |n| try testing.expectEqual(0, n);
    }
};

test "every kind of widget: with the name of another it takes no press, no key, no wheel and no drag, and says so" {
    var h: Harness = undefined;
    try start(&h);
    defer h.deinit();
    var s: All = .{ .twice = true };
    defer s.deinit();
    try h.calm(All.view, &s);
    var seen: usize = 0;
    var y: f32 = 4;
    while (y < 300) : (y += 14) {
        var x: f32 = 4;
        while (x < 400) : (x += 24) {
            click(&h, .{ x, y });
            h.press(x, y);
            h.move(x + 10, y);
            h.release(x + 10, y);
            h.wheel(1);
            _ = h.send(.{ .pointer_press = .{ .x = x, .y = y, .button = .right } });
            _ = h.send(.{ .pointer_press = .{ .x = x, .y = y, .button = .middle } });
            _ = h.typeText("x");
            for ([_]root.event.Key{ .tab, .enter, .space, .right, .down }) |k| h.tap(k, .{});
            try h.calm(All.view, &s);
            try testing.expectEqual(null, h.ui.focus);
            try testing.expectEqual(null, h.menu);
            for (s.handles) |k| seen += @intFromBool(k.held or k.hovered);
            for (s.targets) |k| seen += @intFromBool(k.focused or k.ring or k.hovered);
        }
    }
    try testing.expectEqual(0, seen);
    try s.untouched();
    // The rows inside a text area have a name of their own: they can still be scrolled, and read.
    for (h.ui.states.items) |*st| if (st.hit) |hit| {
        if (hit.enabled or hit.focusable) try testing.expect(!st.shared and st.role == .scroll);
    };
}

test "what had the keyboard, a drag or an open menu loses it when a second one with its name comes, and nothing goes to either" {
    var h: Harness = undefined;
    try start(&h);
    defer h.deinit();
    var s: All = .{};
    defer s.deinit();
    try h.calm(All.view, &s);
    const field = h.ui.find(.text, "Name").?.center();
    click(&h, field);
    try h.calm(All.view, &s);
    try testing.expect(h.ui.focus != null and s.one[0].on);
    s.twice = true;
    try h.calm(All.view, &s);
    _ = h.typeText("hello");
    h.ui.paste("there");
    try h.calm(All.view, &s);
    try testing.expectEqual(null, h.ui.focus);
    try testing.expect(!s.one[0].on and !s.one[1].on);
    try s.untouched();

    s.twice = false;
    try h.calm(All.view, &s);
    h.move(110, 220);
    h.press(110, 220);
    try h.calm(All.view, &s);
    try testing.expect(s.handles[0].held);
    s.twice = true;
    try h.calm(All.view, &s);
    const before = s.dragged;
    h.move(150, 250);
    h.release(150, 250);
    try h.calm(All.view, &s);
    try testing.expectEqual(before, s.dragged);
    s.dragged = 0;

    s.twice = false;
    try h.calm(All.view, &s);
    try h.click("More");
    try h.calm(All.view, &s);
    try testing.expect(h.menu != null);
    s.twice = true;
    try h.calm(All.view, &s);
    try h.pick("One");
    try h.calm(All.view, &s);
    try s.untouched();
}

test "what is drawn twice with one name is repainted right, looks as if it can't be used, and alone it looks as before" {
    var h: Harness = undefined;
    try start(&h);
    defer h.deinit();
    const Two = struct {
        twice: bool = false,
        enabled: bool = true,
        on: bool = true,
        fn view(ui: *Ui, s: *@This()) void {
            for (0..2) |i| {
                if (!s.twice) ui.scope(@as(u32, @intCast(i)));
                defer if (!s.twice) ui.end();
                _ = ui.button("Save", .{ .enabled = s.enabled });
                _ = ui.toggleWith("On", &s.on, .{ .enabled = s.enabled });
            }
        }
    };
    var s: Two = .{};
    try h.calm(Two.view, &s);
    const alone = try testing.allocator.dupe(u32, h.pixels);
    defer testing.allocator.free(alone);
    s.enabled = false;
    try h.calm(Two.view, &s);
    const grey = try testing.allocator.dupe(u32, h.pixels);
    defer testing.allocator.free(grey);
    s.enabled = true;
    s.twice = true;
    try h.calm(Two.view, &s);
    try testing.expectEqualSlices(u32, grey, h.pixels);
    s.twice = false;
    try h.calm(Two.view, &s);
    try testing.expectEqualSlices(u32, alone, h.pixels);
}

test "a target that is no number: an app that is used goes on and says it once" {
    const Bad = struct {
        x: motion.Track = .{ .target = 5 },
        fn view(ui: *Ui, s: *@This()) void {
            _ = ui.animate(&s.x, std.math.nan(f32));
        }
    };
    var h: Harness = undefined;
    try start(&h);
    defer h.deinit();
    var s: Bad = .{};
    _ = try h.frame(Bad.view, &s);
    try testing.expect(h.ui.takeMistake() != null);
    _ = try h.frame(Bad.view, &s);
    try testing.expectEqual(null, h.ui.takeMistake());
    try testing.expectEqual(5, s.x.target);
}

test "a widget an app makes itself: none of two with one name is pressed, and the one that stays works again" {
    const Own = struct {
        twice: bool = true,
        pressed: usize = 0,
        fn view(ui: *Ui, s: *@This()) void {
            for (0..if (s.twice) 2 else 1) |i| {
                // It knows nothing of names that are shared, and doesn't say whether it can be used.
                const st = ui.claim(root.id.of(ui.scopeId(), "own"), .button, "own") orelse return;
                st.rect = .{ .x = @floatFromInt(i * 100), .w = 80, .h = 40 };
                st.focusable = true;
                if (ui.clicked(root.id.of(ui.scopeId(), "own"))) s.pressed += 1;
            }
        }
    };
    var h: Harness = undefined;
    try start(&h);
    defer h.deinit();
    var s: Own = .{};
    try h.calm(Own.view, &s);
    for ([_]f32{ 20, 120 }) |x| click(&h, .{ x, 20 });
    h.tap(.tab, .{});
    h.tap(.enter, .{});
    try h.calm(Own.view, &s);
    try testing.expectEqual(0, s.pressed);
    s.twice = false;
    try h.calm(Own.view, &s);
    click(&h, .{ 20, 20 });
    try h.calm(Own.view, &s);
    try testing.expectEqual(1, s.pressed);
}

test "a right click on one of two rows with one name opens no menu, and not the page's either" {
    const V = struct {
        page: usize = 0,
        row: usize = 0,
        fn view(ui: *Ui, s: *@This()) void {
            if (ui.menuArea("page", .{ .w = 400, .h = 300 }) != null) s.page += 1;
            for (0..2) |i| if (ui.menuArea("notes.txt", .{ .y = @floatFromInt(i * 40), .w = 400, .h = 40 }) != null) {
                s.row += 1;
            };
        }
    };
    var h: Harness = undefined;
    try start(&h);
    defer h.deinit();
    var s: V = .{};
    try h.calm(V.view, &s);
    for ([_]f32{ 20, 60, 200 }, [_]usize{ 0, 0, 1 }) |y, page| {
        h.move(50, y);
        _ = h.send(.{ .pointer_press = .{ .x = 50, .y = y, .button = .right } });
        _ = h.send(.{ .pointer_release = .{ .x = 50, .y = y, .button = .right } });
        try h.calm(V.view, &s);
        try testing.expectEqual([2]usize{ page, 0 }, [2]usize{ s.page, s.row });
    }
}

//! The text field with several lines through the headless harness: where the rows break, the keys and the pointer over them,
//! scrolling, how it grows, memory and pictures. What it has in common with the field of one line is tested there.

const std = @import("std");
const draw = @import("draw");
const text = @import("text");
const root = @import("root.zig");
const testing = std.testing;

const Ui = root.Ui;
const Harness = root.testing.Harness;
const TextArea = root.TextArea;
const layouts = [_]bool{ false, true };

const Page = struct {
    note: TextArea = .{},
    options: root.TextAreaOptions = .{ .hint = "Write something" },
    flexible: bool = false,
    shown: bool = true,
    wide: f32 = 200,
    changes: u32 = 0,
    entered: u32 = 0,
    escaped: u32 = 0,
    after: root.TextField = .{},

    fn deinit(s: *Page) void {
        s.note.deinit(testing.allocator);
        s.after.deinit(testing.allocator);
    }

    fn view(ui: *Ui, s: *Page) void {
        ui.column(.{ .pad = 12, .gap = 8 });
        defer ui.end();
        if (s.flexible) ui.flex(.{ .w = .grow, .gap = 8 });
        defer if (s.flexible) ui.end();
        if (s.shown) {
            var o = s.options;
            o.width = .fixed(s.wide);
            const said = ui.textArea("Note", &s.note, o);
            if (said.changed) s.changes += 1;
            if (said.entered()) s.entered += 1;
            if (said.pressed(.escape)) s.escaped += 1;
        }
        _ = ui.textField("After", &s.after, .{});
    }
};

const Scene = struct {
    h: Harness,
    s: Page,

    fn init(c: *Scene, page: Page, words: []const u8) !void {
        c.s = page;
        try c.h.init(testing.allocator, .{ .size = .{ 260, 300 } });
        errdefer c.h.deinit();
        c.s.note.set(testing.allocator, words);
        try c.settle();
    }
    fn deinit(c: *Scene) void {
        c.s.deinit();
        c.h.deinit();
    }
    fn settle(c: *Scene) !void {
        _ = try c.h.settle(Page.view, &c.s);
    }
    /// After the app changed something.
    fn again(c: *Scene) !void {
        c.h.ui.refresh();
        try c.settle();
    }
    fn rect(c: *Scene) !draw.Rect {
        return (try c.h.textTarget("Note")).rect;
    }
    fn rows(c: *Scene) []const u32 {
        return c.s.note.flow.rows.items;
    }
    /// The left of the letters, and the middle of a row.
    fn spot(c: *Scene, row: usize, x: f32) ![2]f32 {
        const r = try c.rect();
        const p = &c.s.note.plan;
        return .{ r.x + p.pad + x, r.y + p.over + (@as(f32, @floatFromInt(row)) + 0.5) * p.row - @as(f32, @floatCast(c.s.note.scroll.offset)) };
    }
    fn click(c: *Scene, row: usize, x: f32) !void {
        const p = try c.spot(row, x);
        c.h.move(p[0], p[1]);
        c.h.press(p[0], p[1]);
        c.h.release(p[0], p[1]);
        try c.settle();
        c.h.advance(std.time.ns_per_s);
    }
    fn tap(c: *Scene, k: root.event.Key, mods: root.event.Mods) !void {
        c.h.tap(k, mods);
        try c.settle();
    }
    fn caret(c: *Scene, at: usize) !void {
        try testing.expectEqual(at, c.s.note.field.caret);
    }
    /// The rows kept are those that a fresh look at all the words finds.
    fn checkRows(c: *Scene) !void {
        const kept = try testing.allocator.dupe(u32, c.rows());
        defer testing.allocator.free(kept);
        c.s.note.flow.wide = -1;
        try c.again();
        try testing.expectEqualSlices(u32, c.rows(), kept);
    }
};

test "text area: Enter begins a line, with Ctrl it is the app's, and turned round it sends" {
    for (layouts) |flexible| {
        var c: Scene = undefined;
        try c.init(.{ .flexible = flexible }, "");
        defer c.deinit();
        try c.click(0, 0);
        _ = c.h.typeText("one");
        c.h.tap(.enter, .{});
        _ = c.h.typeText("two");
        c.h.tap(.enter, .{ .ctrl = true });
        try c.settle();
        try testing.expectEqualStrings("one\ntwo", c.s.note.text());
        try testing.expectEqual(1, c.s.entered);
        try testing.expectEqualSlices(u32, &.{ 0, 4 }, c.rows());
        c.s.options.enter = .app;
        try c.tap(.enter, .{});
        try testing.expectEqual(2, c.s.entered);
        try c.tap(.enter, .{ .shift = true });
        try testing.expectEqual(2, c.s.entered);
        try testing.expectEqualStrings("one\ntwo\n", c.s.note.text());
        try testing.expectEqual(3, c.rows().len);
        try c.tap(.escape, .{});
        try testing.expectEqual(1, c.s.escaped);
        // All of it can be taken back.
        while (c.s.note.text().len > 0) {
            const before = c.s.note.text().len;
            try c.tap(.undo, .{ .ctrl = true });
            try testing.expect(c.s.note.text().len < before);
        }
        // At rest it asks for nothing.
        try testing.expect(!c.h.ui.needsFrame() and c.h.ui.deadline() == null);
    }
}

test "text area: long lines go on below, and Up and Down keep to their place across" {
    var c: Scene = undefined;
    try c.init(.{}, "The quick brown fox jumps over the lazy dog and runs away\nx\nThe quick brown fox");
    defer c.deinit();
    const r = try testing.allocator.dupe(u32, c.rows());
    defer testing.allocator.free(r);
    try testing.expect(r.len >= 4);
    for (r[1 .. r.len - 2]) |at| try testing.expectEqual(' ', c.s.note.text()[at - 1]);
    // From the middle of the first row down through the short line and back.
    try c.click(0, 60);
    const began = c.s.note.field.caret;
    try testing.expect(began > 3 and began < r[1]);
    for (1..r.len) |_| try c.tap(.down, .{});
    try testing.expectEqual(began, c.s.note.field.caret - r[r.len - 1]);
    try c.tap(.up, .{});
    try c.caret(r[r.len - 1] - 1);
    for (2..r.len) |_| try c.tap(.up, .{});
    try c.caret(began);
    // Beyond the first and the last there is only the end.
    try c.tap(.up, .{});
    try c.caret(0);
    try c.tap(.end, .{ .ctrl = true });
    try c.caret(c.s.note.text().len);
    try c.tap(.home, .{});
    try c.caret(r[r.len - 1]);
    try c.tap(.down, .{ .shift = true });
    try testing.expectEqualStrings("The quick brown fox", c.s.note.field.picked());
}

test "text area: End stays in its row where a line is broken, also inside a word" {
    var c: Scene = undefined;
    try c.init(.{}, "The quick brown fox jumps over the lazy dog");
    defer c.deinit();
    try c.click(0, 10);
    try c.tap(.end, .{});
    // Before the blank the line was broken at.
    try c.caret(c.rows()[1] - 1);
    try c.tap(.end, .{});
    try c.caret(c.rows()[1] - 1);
    try c.tap(.home, .{});
    try c.caret(0);

    c.s.note.set(testing.allocator, "abcdefghijklmnopqrstuvwxyzabcdefghijklmnopqrstuvwxyz");
    try c.again();
    try testing.expect(c.rows().len == 2 or c.rows().len == 3);
    const second = c.rows()[1];
    try c.tap(.end, .{});
    try c.caret(second);
    try testing.expect(c.s.note.upper);
    try c.tap(.home, .{});
    try c.caret(0);
    try c.tap(.end, .{});
    // One step on is the letter after the break, in the row below.
    try c.tap(.right, .{});
    try c.caret(second + 1);
    try c.tap(.home, .{});
    try c.caret(second);
    try testing.expect(!c.s.note.upper);
}

test "text area: the pointer picks over lines, a double click a word, a third the line with its break" {
    for (layouts) |flexible| {
        var c: Scene = undefined;
        try c.init(.{ .flexible = flexible }, "one two\nthree four\nfive");
        defer c.deinit();
        const from = try c.spot(0, 0);
        const to = try c.spot(2, 0);
        c.h.press(from[0], from[1]);
        c.h.move(to[0] - 4, to[1]);
        c.h.release(to[0] - 4, to[1]);
        try c.settle();
        try testing.expectEqualStrings("one two\nthree four\n", c.s.note.field.picked());
        try testing.expectEqualStrings("one two\nthree four\n", c.h.picked_words.items);
        c.h.advance(std.time.ns_per_s);
        const in = try c.spot(1, 10);
        for ([_][]const u8{ "", "three", "three four\n" }) |want| {
            c.h.press(in[0], in[1]);
            c.h.release(in[0], in[1]);
            try c.settle();
            try testing.expectEqualStrings(want, c.s.note.field.picked());
        }
        // Held after the third it picks by lines.
        c.h.advance(std.time.ns_per_s);
        for (0..2) |_| {
            c.h.press(in[0], in[1]);
            c.h.release(in[0], in[1]);
        }
        c.h.press(in[0], in[1]);
        c.h.move(from[0], from[1]);
        try c.settle();
        try testing.expectEqualStrings("one two\nthree four\n", c.s.note.field.picked());
        c.h.move(to[0], to[1]);
        c.h.release(to[0], to[1]);
        try c.settle();
        try testing.expectEqualStrings("three four\nfive", c.s.note.field.picked());
    }
}

test "text area: what is pasted keeps its lines, also with the middle button, where it is pressed" {
    var c: Scene = undefined;
    try c.init(.{}, "one\ntwo");
    defer c.deinit();
    try c.h.setClipboard("a\r\nb\tc\n");
    try c.h.setPicked("X\nY");
    try c.click(1, 0);
    try c.tap(.paste, .{ .ctrl = true });
    try testing.expectEqualStrings("one\na\nb    c\ntwo", c.s.note.text());
    const at = try c.spot(0, 150);
    c.h.middleClick(at[0], at[1]);
    try c.settle();
    try testing.expectEqualStrings("oneX\nY\na\nb    c\ntwo", c.s.note.text());
}

test "text area: it grows with the text up to its most rows, then it scrolls with the caret in sight" {
    for (layouts) |flexible| {
        var c: Scene = undefined;
        try c.init(.{ .flexible = flexible, .options = .{ .rows = 2, .most_rows = 4 } }, "");
        defer c.deinit();
        const p = &c.s.note.plan;
        try testing.expectApproxEqAbs(2 * p.row + 2 * p.over, (try c.rect()).h, 0.01);
        try c.click(0, 0);
        for (1..10) |i| {
            try c.tap(.enter, .{});
            const want: f32 = @floatFromInt(std.math.clamp(i + 1, 2, 4));
            const r = try c.rect();
            try testing.expectApproxEqAbs(want * p.row + 2 * p.over, r.h, 0.01);
            // The caret's row is in sight.
            const s = try c.spot(i, 0);
            try testing.expect(s[1] - p.row / 2 >= r.y and s[1] + p.row / 2 <= r.bottom());
        }
        try testing.expect(c.s.note.scroll.offset > 0);
        // The wheel looks elsewhere, and leaves the caret.
        const r = try c.rect();
        c.h.move(r.x + 20, r.y + 20);
        for (0..5) |_| {
            c.h.wheel(-3);
            try c.settle();
        }
        try testing.expectEqual(0, c.s.note.scroll.offset);
        try c.caret(9);
        // Writing brings it back.
        _ = c.h.typeText("x");
        try c.settle();
        try testing.expect(c.s.note.scroll.offset > 0);
        try c.tap(.home, .{ .ctrl = true });
        try testing.expectEqual(0, c.s.note.scroll.offset);
        try c.tap(.page_down, .{});
        try c.caret(3);
        try c.tap(.page_up, .{ .shift = true });
        try testing.expectEqual([2]usize{ 0, 3 }, c.s.note.field.range());
        // And without the words it is small again.
        try c.tap(.select_all, .{ .ctrl = true });
        try c.tap(.delete, .{});
        try testing.expectApproxEqAbs(2 * p.row + 2 * p.over, (try c.rect()).h, 0.01);
        try testing.expectEqual(0, c.s.note.scroll.offset);
    }
}

test "text area: held below it the pointer pulls the text along, and rests at the end" {
    var c: Scene = undefined;
    try c.init(.{ .options = .{ .rows = 3 } }, "a\nb\nc\nd\ne\nf\ng\nh\ni\nj\nk\nl");
    defer c.deinit();
    const from = try c.spot(0, 0);
    const r = try c.rect();
    c.h.press(from[0], from[1]);
    c.h.move(from[0] + 50, r.bottom() + 20);
    _ = try c.h.frame(Page.view, &c.s);
    var frames: u32 = 0;
    while (c.s.note.scroll.offset < c.s.note.scroll.most) : (frames += 1) {
        try testing.expect(frames < 500 and c.h.ui.needsFrame());
        c.h.advance(16 * std.time.ns_per_ms);
        _ = try c.h.frame(Page.view, &c.s);
    }
    try testing.expect(frames > 5);
    try c.settle();
    try testing.expect(!c.h.ui.needsFrame());
    c.h.release(from[0] + 50, r.bottom() + 20);
    try c.settle();
    try testing.expectEqualStrings(c.s.note.text(), c.s.note.field.picked());
}

test "text area: Tab goes on, and coming back with it the words are not all picked" {
    var c: Scene = undefined;
    try c.init(.{}, "one\ntwo");
    defer c.deinit();
    try c.tap(.tab, .{});
    try testing.expect((try c.h.textTarget("Note")).focused);
    try testing.expectEqualStrings("", c.s.note.field.picked());
    try c.tap(.tab, .{});
    try testing.expect((try c.h.textTarget("After")).focused);
    try testing.expectEqualStrings("one\ntwo", c.s.note.text());
}

test "text area: the rows kept while writing are those a fresh look finds, whatever is done to the words" {
    var c: Scene = undefined;
    try c.init(.{ .options = .{ .rows = 3, .most_rows = 9 } }, "The quick brown fox jumps over the lazy dog\n\nand runs away");
    defer c.deinit();
    try c.click(0, 30);
    var rng: std.Random.DefaultPrng = .init(0x6c69_6e65_73);
    const random = rng.random();
    const typed = [_][]const u8{ "a", " ", "word ", "\u{e9}", "\u{5d0}\u{5d1} ", "WWWWWWWWWWWWWWWWWWWWWWWWWWWWW", "one two three four five six seven eight " };
    const keys = [_]root.event.Key{ .enter, .backspace, .delete, .up, .down, .left, .right, .home, .end, .page_up, .page_down, .undo, .redo, .cut, .paste };
    try c.h.setClipboard("p q\nr\r\n\ns");
    for (0..600) |i| {
        // Often several things before one build.
        for (0..random.uintLessThan(u8, 4)) |_| {
            if (random.uintLessThan(u8, 3) == 0) {
                _ = c.h.typeText(typed[random.uintLessThan(usize, typed.len)]);
            } else {
                const k = keys[random.uintLessThan(usize, keys.len)];
                c.h.tap(k, .{ .shift = k != .enter and random.boolean(), .ctrl = switch (k) {
                    .undo, .redo, .cut, .paste => true,
                    .enter => false,
                    else => random.uintLessThan(u8, 4) == 0,
                } });
            }
        }
        if (random.uintLessThan(u8, 30) == 0) c.s.wide = 60 + random.float(f32) * 170;
        if (random.uintLessThan(u8, 60) == 0) c.s.note.set(testing.allocator, "x\ny z\n");
        try c.again();
        errdefer std.debug.print("round {d}: {f}\n", .{ i, std.ascii.hexEscape(c.s.note.text(), .lower) });
        try c.checkRows();
    }
}

test "text area: words the app puts there may be anything" {
    var c: Scene = undefined;
    try c.init(.{}, "a\r\nb\rc\td\x00\xff\n\u{5d0}\u{5d1}\u{5d2} x\n");
    defer c.deinit();
    try testing.expectEqualSlices(u32, &.{ 0, 3, 11, 20 }, c.rows());
    try c.click(3, 0);
    try c.caret(20);
    for (0..25) |_| try c.tap(.left, .{});
    for (0..25) |_| try c.tap(.right, .{});
    for (0..5) |_| try c.tap(.up, .{ .shift = true });
    try testing.expect(c.s.note.field.picked().len > 0);
}

test "text area: a line in Hebrew begins at the right, its keys are turned, and the one below it isn't" {
    var c: Scene = undefined;
    try c.init(.{}, "\u{5e9}\u{5dc}\u{5d5}\u{5dd} \u{5e9}\u{5dc}\u{5d5}\u{5dd} 12 \u{5e9}\u{5dc}\u{5d5}\u{5dd} abc \u{5e9}\u{5dc}\u{5d5}\u{5dd} \u{5e9}\u{5dc}\u{5d5}\u{5dd}\nabc def");
    defer c.deinit();
    try testing.expect(c.rows().len >= 3);
    const p = &c.s.note.plan;
    const wide = (try c.rect()).w - 2 * p.pad;
    // At the right edge of both rows is where they start.
    try c.click(0, wide - 2);
    try c.caret(0);
    try c.click(1, wide - 2);
    try c.caret(c.rows()[1]);
    try c.tap(.left, .{});
    try c.caret(c.rows()[1] + 2);
    try c.tap(.up, .{});
    try c.caret(2);
    try c.tap(.end, .{});
    try c.caret(c.rows()[1] - 1);
    // The next line begins at the left.
    const last = c.rows()[c.rows().len - 1];
    try c.click(c.rows().len - 1, 1);
    try c.caret(last);
    try c.tap(.right, .{});
    try c.caret(last + 1);
}

test "text area: disabled it takes nothing, and gone while it is held it lets go" {
    var c: Scene = undefined;
    try c.init(.{}, "one\ntwo");
    defer c.deinit();
    const p = try c.spot(1, 0);
    c.h.press(p[0], p[1]);
    try c.settle();
    c.s.options.enabled = false;
    try c.again();
    _ = c.h.typeText("x");
    try c.settle();
    try testing.expectEqualStrings("one\ntwo", c.s.note.text());
    try testing.expect(!c.s.note.press.held and !c.s.note.on);
    c.h.release(p[0], p[1]);
    c.s.options.enabled = true;
    try c.again();
    c.h.press(p[0], p[1]);
    try c.settle();
    c.s.shown = false;
    try c.again();
    c.h.release(p[0], p[1]);
    c.s.shown = true;
    try c.again();
    try testing.expect(!c.s.note.press.held);
}

test "text area: only the rows in sight are drawn" {
    var words: std.ArrayList(u8) = .empty;
    defer words.deinit(testing.allocator);
    for (0..2000) |_| try words.appendSlice(testing.allocator, "a line of words\n");
    var c: Scene = undefined;
    try c.init(.{ .options = .{ .rows = 4 } }, words.items);
    defer c.deinit();
    const many = c.h.ui.list.elements.items.len;
    try testing.expect(many < 30);
    try testing.expectEqual(2001, c.rows().len);
}

test "text area: without memory nothing breaks and nothing leaks" {
    const Run = struct {
        fn go(gpa: std.mem.Allocator) !void {
            var s: Page = .{};
            defer {
                s.note.deinit(gpa);
                s.after.deinit(gpa);
            }
            var h: Harness = undefined;
            try h.init(gpa, .{ .size = .{ 260, 200 } });
            defer h.deinit();
            _ = try h.frame(Page.view, &s);
            h.tap(.tab, .{});
            _ = h.typeText("one two three four five six seven eight nine ten");
            h.tap(.enter, .{});
            _ = try h.frame(Page.view, &s);
            h.tap(.up, .{});
            h.tap(.undo, .{ .ctrl = true });
            _ = try h.frame(Page.view, &s);
        }
    };
    try testing.checkAllAllocationFailures(testing.allocator, Run.go, .{});
}

test "text area: pictures in both themes" {
    for ([_]bool{ true, false }) |dark| {
        var c: Scene = undefined;
        c.s = .{ .options = .{ .rows = 4 }, .wide = 230 };
        try c.h.init(testing.allocator, .{ .size = .{ 260, 180 }, .theme = if (dark) .dark else .light });
        defer c.deinit();
        c.s.note.set(testing.allocator, "Milk, bread and a few apples from the market on the corner.\n\nAsk for the blue card.\nAnd one line more\nthan fits.");
        try c.again();
        const from = try c.spot(0, 40);
        const to = try c.spot(3, 50);
        c.h.press(from[0], from[1]);
        c.h.move(to[0], to[1]);
        c.h.release(to[0], to[1]);
        try c.settle();
        try c.h.expectGolden(if (dark) "text-area-dark" else "text-area-light");
    }
}

//! `Ui.richText`: its lines, its looks and its links (rich.zig).

const std = @import("std");
const draw = @import("draw");
const text = @import("text");
const root = @import("root.zig");

const testing = std.testing;
const Ui = root.Ui;
const Harness = root.testing.Harness;
const Piece = root.TextPiece;

/// One text with 12 logical pixels around it, in a flexible region or placed at once.
const Page = struct {
    pieces: []const Piece,
    options: root.RichText = .{},
    flexible: bool = false,
    used: [4]u32 = @splat(0),

    fn view(ui: *Ui, p: *Page) void {
        ui.column(.{ .pad = 12 });
        defer ui.end();
        if (p.flexible) ui.flex(.{ .w = .grow });
        defer if (p.flexible) ui.end();
        if (ui.richText(p.pieces, p.options)) |link| p.used[link] += 1;
    }
};

fn wordsOf(h: *Harness, run: *const draw.list.Text) []const u8 {
    return h.ui.list.textOf(run);
}

/// The text command that says `words`.
fn said(h: *Harness, words: []const u8) !draw.list.Text {
    for (h.ui.list.commands.items) |*cmd| if (cmd.* == .text and std.mem.eql(u8, wordsOf(h, &cmd.text), words)) return cmd.text;
    return error.NotSaid;
}

fn widthOf(h: *Harness, run: *const draw.list.Text) f32 {
    return text.measure(h.ui.fonts, .{ .face = run.face, .size = run.size }, wordsOf(h, run));
}

test "a text of one piece is a paragraph, command for command" {
    const words = "Windows take focus when the pointer enters them.\n\nشلام and שלום עולם go the other way: 日本語のテキスト.";
    const Plain = struct {
        fn view(ui: *Ui, flexible: *const bool) void {
            ui.column(.{ .pad = 12 });
            defer ui.end();
            if (flexible.*) ui.flex(.{ .w = .grow });
            defer if (flexible.*) ui.end();
            ui.paragraph("{s}", .{words});
        }
    };
    for ([_]u32{ 90, 160, 700 }) |wide| for ([_]bool{ false, true }) |flexible| {
        var a: Harness = undefined;
        try a.init(testing.allocator, .{ .size = .{ wide, 400 } });
        defer a.deinit();
        var b: Harness = undefined;
        try b.init(testing.allocator, .{ .size = .{ wide, 400 } });
        defer b.deinit();
        var page: Page = .{ .pieces = &.{.{ .words = words }}, .flexible = flexible };
        _ = try a.frame(Page.view, &page);
        _ = try b.frame(Plain.view, &flexible);
        try testing.expectEqual(b.ui.list.commands.items.len, a.ui.list.commands.items.len);
        for (b.ui.list.commands.items, a.ui.list.commands.items) |*want, *got| {
            try testing.expectEqual(want.*, got.*);
            try testing.expectEqualStrings(wordsOf(&b, &want.text), wordsOf(&a, &got.text));
        }
        try testing.expectEqualSlices(u32, b.pixels, a.pixels);
    };
}

test "the lines of a text lie at the start, in the middle or at the end of the width there is" {
    for ([_]bool{ false, true }) |flexible| for ([_]root.types.Align{ .start, .center, .end }) |how| for ([_]bool{ false, true }) |right| {
        var h: Harness = undefined;
        try h.init(testing.allocator, .{ .size = .{ 200, 300 } });
        defer h.deinit();
        var page: Page = .{
            .pieces = &.{.{ .words = if (right) "שלום עולם שלום עולם שלום עולם שלום\nעולם" else "Nothing is here yet, add a folder to begin.\nOr not" }},
            .options = .{ .@"align" = how },
            .flexible = flexible,
        };
        _ = try h.frame(Page.view, &page);
        var lines: usize = 0;
        for (h.ui.list.commands.items) |*cmd| {
            const run = &cmd.text;
            lines += 1;
            const before = run.x - 12;
            const after = 188 - run.x - widthOf(&h, run);
            try testing.expect(before > -0.02 and after > -0.02);
            switch (how) {
                .center => try testing.expectApproxEqAbs(before, after, 0.02),
                // The text from the right starts at the right. Placed at once, one at its start takes no more than it needs.
                .start => if (!right) try testing.expectEqual(0, before) else if (flexible) try testing.expectApproxEqAbs(0, after, 0.02),
                .end => try testing.expectApproxEqAbs(0, if (right) before else after, 0.02),
            }
        }
        try testing.expect(lines >= 3);
    };
}

test "pieces break into lines together and stand on one baseline" {
    var h: Harness = undefined;
    try h.init(testing.allocator, .{ .size = .{ 220, 300 } });
    defer h.deinit();
    var page: Page = .{ .pieces = &.{
        .{ .words = "You have " },
        .{ .words = "12", .weight = 700, .size = 24, .color = .white },
        .{ .words = "new letters, and a " },
        .{ .words = "half", .weight = 700 },
        .{ .words = "word that may not be parted" },
    } };
    for ([_]bool{ false, true }) |flexible| {
        page.flexible = flexible;
        _ = try h.frame(Page.view, &page);
        const first = try said(&h, "You have ");
        const number = try said(&h, "12");
        try testing.expectEqual(first.baseline, number.baseline);
        try testing.expectEqual(@as(f32, 24), number.size);
        try testing.expectEqual(draw.Color.white, number.color);
        try testing.expect(first.face != number.face);
        try testing.expectApproxEqAbs(first.x + widthOf(&h, &first), number.x, 0.01);
        // "halfword" is one word, in two looks: on one line.
        const half = try said(&h, "half");
        try testing.expect(half.baseline > first.baseline);
        for (h.ui.list.commands.items) |*cmd| if (cmd.* == .text and std.mem.startsWith(u8, wordsOf(&h, &cmd.text), "word"))
            try testing.expectEqual(half.baseline, cmd.text.baseline);
        // Nothing leaves the window.
        for (h.ui.list.commands.items) |*cmd| try testing.expect(cmd.text.x + widthOf(&h, &cmd.text) <= 208.02);
    }
}

const linked = [_]Piece{
    .{ .words = "Before you go on, read " },
    .{ .words = "what is new in ", .link = 1 },
    .{ .words = "this", .link = 1, .weight = 700 },
    .{ .words = " version", .link = 1 },
    .{ .words = ", or " },
    .{ .words = "go back", .link = 2 },
    .{ .words = "." },
};

test "a line is as high as the largest in it, and an empty one as what it stands in" {
    var h: Harness = undefined;
    try h.init(testing.allocator, .{ .size = .{ 220, 400 } });
    defer h.deinit();
    const body = h.fonts.get(h.fonts.byWeight(500));
    const line = body.lineHeight(14);
    for ([_]bool{ false, true }) |flexible| {
        var page: Page = .{ .flexible = flexible, .pieces = &.{
            .{ .words = "Title\n", .size = 28 },
            .{ .words = "one\n\ntwo and a " },
            .{ .words = "large", .size = 28 },
            .{ .words = " word\nlast" },
        } };
        _ = try h.frame(Page.view, &page);
        const title = try said(&h, "Title");
        const one = try said(&h, "one");
        const two = try said(&h, "two and a ");
        const last = try said(&h, "last");
        try testing.expectApproxEqAbs(12 + body.ascent(28), title.baseline, 0.01);
        try testing.expectApproxEqAbs(12 + body.lineHeight(28) + body.ascent(14), one.baseline, 0.01);
        // An empty line, and then one that is as high as its large word.
        try testing.expectApproxEqAbs(one.baseline - body.ascent(14) + 2 * line + body.ascent(28), two.baseline, 0.01);
        try testing.expectApproxEqAbs(two.baseline - body.ascent(28) + body.lineHeight(28) + body.ascent(14), last.baseline, 0.01);
    }
}

test "a link is used wherever it shows, also on its second line, and not between its lines" {
    for ([_]bool{ false, true }) |flexible| {
        var h: Harness = undefined;
        try h.init(testing.allocator, .{ .size = .{ 250, 200 } });
        defer h.deinit();
        var page: Page = .{ .pieces = &linked, .flexible = flexible };
        _ = try h.settle(Page.view, &page);
        // Bold in the middle of it, and on two lines: still one link, known by all its words.
        const link = h.ui.find(.link, "what is new in this version") orelse return error.NoLink;
        const first = try said(&h, "what is");
        var second: ?draw.list.Text = null;
        for (h.ui.list.commands.items) |*cmd| if (cmd.* == .text and cmd.text.baseline > first.baseline and std.mem.startsWith(u8, wordsOf(&h, &cmd.text), "new in")) {
            second = cmd.text;
        };
        const places = [_][2]f32{ link.center(), .{ second.?.x + 4, second.?.baseline - 4 } };
        try testing.expect(places[1][1] > link.rect.bottom());
        for (places, 1..) |at, n| {
            h.move(at[0], at[1]);
            _ = try h.settle(Page.view, &page);
            try testing.expect(h.ui.overLink());
            try testing.expect(h.ui.find(.link, "what is new in this version").?.hovered);
            h.press(at[0], at[1]);
            h.release(at[0], at[1]);
            _ = try h.settle(Page.view, &page);
            try testing.expectEqual(@as(u32, @intCast(n)), page.used[1]);
        }
        // Pressed on one line and let go on the other is a click too, on the words before it isn't one.
        h.press(places[0][0], places[0][1]);
        h.release(places[1][0], places[1][1]);
        _ = try h.settle(Page.view, &page);
        try testing.expectEqual(3, page.used[1]);
        h.press(places[0][0], places[0][1]);
        h.release(20, places[0][1]);
        _ = try h.settle(Page.view, &page);
        try testing.expectEqual(3, page.used[1]);
        try testing.expect(!h.ui.overLink());
        try testing.expectEqual(0, page.used[2]);
    }
}

test "Tab stops once at each link, Enter uses it, and its ring is round all of it" {
    var h: Harness = undefined;
    try h.init(testing.allocator, .{ .size = .{ 250, 200 } });
    defer h.deinit();
    var page: Page = .{ .pieces = &linked };
    _ = try h.settle(Page.view, &page);
    const rings = struct {
        fn count(of: *Harness) usize {
            var n: usize = 0;
            for (of.ui.list.commands.items) |*cmd| if (cmd.* == .box and std.meta.eql(cmd.box.style.border.color, of.theme.focus)) {
                n += 1;
            };
            return n;
        }
    };
    try testing.expectEqual(0, rings.count(&h));
    h.tap(.tab, .{});
    _ = try h.settle(Page.view, &page);
    try testing.expect(h.ui.find(.link, "what is new in this version").?.focused);
    try testing.expectEqual(2, rings.count(&h));
    h.tap(.enter, .{});
    _ = try h.settle(Page.view, &page);
    try testing.expectEqual([4]u32{ 0, 1, 0, 0 }, page.used);
    h.tap(.tab, .{});
    _ = try h.settle(Page.view, &page);
    try testing.expect(h.ui.find(.link, "go back").?.focused);
    h.tap(.space, .{});
    _ = try h.settle(Page.view, &page);
    try testing.expectEqual([4]u32{ 0, 1, 1, 0 }, page.used);
    h.tap(.tab, .{});
    _ = try h.settle(Page.view, &page);
    try testing.expect(h.ui.find(.link, "what is new in this version").?.focused);
}

test "a link whose first line is scrolled out of sight is still found by the keyboard" {
    const Cut = struct {
        fn view(ui: *Ui, top: *const f32) void {
            ui.list.pushClip(.{ .x = 0, .y = 50, .w = 250, .h = 100 }) catch unreachable;
            defer ui.list.popClip() catch unreachable;
            ui.columnAt("text", .{ .x = 12, .y = top.*, .w = 226, .h = 300 }, .{});
            defer ui.end();
            _ = ui.richText(&linked, .{});
        }
    };
    // All of it shows, only its second line, nothing.
    for ([_]f32{ 60, 33, -200 }, [_]bool{ true, true, false }) |top, there| {
        var h: Harness = undefined;
        try h.init(testing.allocator, .{ .size = .{ 250, 200 } });
        defer h.deinit();
        _ = try h.frame(Cut.view, &top);
        h.tap(.tab, .{});
        _ = try h.settle(Cut.view, &top);
        const link = h.ui.find(.link, "what is new in this version").?;
        try testing.expectEqual(there, link.focused);
    }
}

test "a text that stays allocates nothing, and one without memory says so and goes on" {
    for ([_]bool{ false, true }) |flexible| {
        var at: usize = 0;
        const needed = while (true) : (at += 1) {
            var failing: testing.FailingAllocator = .init(testing.allocator, .{ .fail_index = at });
            var h: Harness = undefined;
            // Without a check of its pixels: a letter there is no memory for is left out of the picture.
            h.init(failing.allocator(), .{ .size = .{ 250, 200 }, .check_every_frame = false }) catch continue;
            defer h.deinit();
            var page: Page = .{ .pieces = &linked, .flexible = flexible, .options = .{ .@"align" = .center } };
            _ = h.frame(Page.view, &page) catch |e| {
                try testing.expectEqual(error.OutOfMemory, e);
                failing.fail_index = std.math.maxInt(usize);
                _ = try h.frame(Page.view, &page);
                continue;
            };
            if (failing.has_induced_failure) continue;
            // The next ones may ask for the other half of what is kept in turns.
            failing.fail_index = std.math.maxInt(usize);
            for (0..3) |_| _ = try h.frame(Page.view, &page);
            const before = failing.alloc_index;
            for (0..5) |_| _ = try h.frame(Page.view, &page);
            try testing.expectEqual(before, failing.alloc_index);
            break at;
        };
        try testing.expect(needed > 5);
    }
}

test "too long a text is cut at a whole letter, and no piece at all is nothing" {
    var h: Harness = undefined;
    try h.init(testing.allocator, .{ .size = .{ 800, 4000 }, .check_every_frame = false });
    defer h.deinit();
    const long: [root.types.max_paragraph - 1]u8 = @splat('i');
    var page: Page = .{ .pieces = &.{ .{ .words = &long }, .{ .words = "e\u{301}" }, .{ .words = "never", .link = 1 } } };
    _ = try h.frame(Page.view, &page);
    var bytes: usize = 0;
    for (h.ui.list.commands.items) |*cmd| bytes += wordsOf(&h, &cmd.text).len;
    try testing.expectEqual(long.len, bytes);
    try testing.expectEqual(null, h.ui.find(.link, "never"));
    page.pieces = &.{};
    _ = try h.frame(Page.view, &page);
    try testing.expectEqual(0, h.ui.list.commands.items.len);
}

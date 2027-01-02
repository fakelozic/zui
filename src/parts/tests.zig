//! Tests of the ready parts, through the headless harness an app has too.

const std = @import("std");
const root = @import("ui");
const parts = @import("root.zig");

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
        if (parts.dropdown(ui, "Which", &p.at, p.choices, .{ .enabled = p.enabled, .width = p.width, .none = "None" })) p.changed += 1;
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
    for (&many, &buf, 0..) |*c, *b, i| c.* = .{ .label = try std.mem.print(b, "Row {d}", .{i}) };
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
    fn view(ui: *Ui, _: *Rows) void {
        ui.flex(.{ .w = .grow, .pad = 10, .lines = true });
        defer ui.end();
        for ([_][]const u8{ "One", "Two", "Three" }, 0..) |name, i| {
            parts.setting(ui, name, .{ .note = if (i == 1) "A note that is long enough to take two lines or more in this window." else "" });
            defer ui.end();
            _ = ui.button(name, .{});
        }
    }
};

test "a settings row has its control at the right, in the middle of it" {
    var r: Rows = .{};
    var h: Harness = undefined;
    try h.init(testing.allocator, .{ .size = .{ 460, 400 } });
    defer h.deinit();
    _ = try h.frame(Rows.view, &r);
    const one = (try h.button("One")).rect;
    try testing.expectEqual(450, one.right());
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

// ── dialog ───────────────────────────────────────────────────────────────────────────────────────

const ms = std.time.ns_per_ms;

const Asking = struct {
    open: bool = false,
    options: parts.DialogOptions = .{ .words = "They can't be brought back.", .yes = "Delete" },
    title: []const u8 = "Delete 3 files?",
    answers: [3]u32 = @splat(0),

    fn view(ui: *Ui, a: *Asking) void {
        {
            ui.column(.{ .pad = 10 });
            defer ui.end();
            if (ui.button("Empty the Trash", .{})) a.open = true;
        }
        if (!a.open) return;
        const answer = parts.dialog(ui, a.title, a.options);
        if (answer == .none) return;
        a.answers[@backingInt(answer)] += 1;
        a.open = false;
    }
};

fn ask(h: *Harness, a: *Asking, size: [2]u32) !void {
    try h.init(testing.allocator, .{ .size = size });
    _ = try h.settle(Asking.view, a);
    h.tap(.tab, .{});
    h.tap(.enter, .{});
    _ = try h.settle(Asking.view, a);
    h.advance(400 * ms);
}

test "Enter does what the title asks, unless something would be lost: then it is Cancel" {
    for ([_]bool{ false, true }) |loses| {
        var a: Asking = .{};
        a.options.loses = loses;
        var h: Harness = undefined;
        try ask(&h, &a, .{ 500, 300 });
        defer h.deinit();
        h.tap(.enter, .{});
        _ = try h.settle(Asking.view, &a);
        const want: parts.Answer = if (loses) .no else .yes;
        try testing.expectEqual(1, a.answers[@backingInt(want)]);
        try testing.expect(!a.open);
        try testing.expectEqual((try h.button("Empty the Trash")).id, h.ui.focus.?);
    }
}

test "a dialog is answered with the pointer and with Escape, and not beside it" {
    for (0..3) |how| {
        var a: Asking = .{};
        var h: Harness = undefined;
        try ask(&h, &a, .{ 500, 300 });
        defer h.deinit();
        h.press(5, 290);
        h.release(5, 290);
        _ = try h.settle(Asking.view, &a);
        try testing.expect(a.open);
        switch (how) {
            0 => try h.click("Delete"),
            1 => try h.click("Cancel"),
            else => h.tap(.escape, .{}),
        }
        _ = try h.settle(Asking.view, &a);
        const want: [3]u32 = if (how == 0) .{ 0, 1, 0 } else .{ 0, 0, 1 };
        try testing.expectEqual(want, a.answers);
    }
}

test "the second half of a double click answers nothing" {
    var a: Asking = .{};
    var h: Harness = undefined;
    try h.init(testing.allocator, .{ .size = .{ 500, 300 } });
    defer h.deinit();
    _ = try h.settle(Asking.view, &a);
    try h.click("Empty the Trash");
    _ = try h.frame(Asking.view, &a);
    _ = try h.frame(Asking.view, &a);
    h.advance(150 * ms);
    try h.click("Delete");
    _ = try h.settle(Asking.view, &a);
    try testing.expect(a.open);
}

test "a dialog is in the middle, its buttons equally wide, and above each other where their words are long" {
    for ([_]bool{ false, true }) |long| for ([_]u32{ 700, 260 }) |width| {
        var a: Asking = .{};
        if (long) a.options.yes = "Delete all of them for good";
        var h: Harness = undefined;
        try ask(&h, &a, .{ width, 400 });
        defer h.deinit();
        const yes = (try h.button(a.options.yes)).rect;
        const no = (try h.button("Cancel")).rect;
        try testing.expectEqual(yes.w, no.w);
        const mid = @as(f32, @floatFromInt(width)) / 2;
        if (long) {
            try testing.expectEqual(yes.x, no.x);
            try testing.expect(yes.bottom() <= no.y);
            try testing.expectApproxEqAbs(mid, yes.x + yes.w / 2, 0.6);
        } else {
            try testing.expectEqual(yes.y, no.y);
            try testing.expectApproxEqAbs(mid, (no.x + yes.right()) / 2, 0.6);
        }
        try testing.expect(no.x >= 16 and yes.right() <= @as(f32, @floatFromInt(width)) - 16);
    };
}

test "a dialog that only tells has one button, and Escape is an answer too" {
    for ([_]bool{ false, true }) |escape| {
        var a: Asking = .{ .title = "The disk is full", .options = .{ .no = "" } };
        var h: Harness = undefined;
        try ask(&h, &a, .{ 500, 300 });
        defer h.deinit();
        try testing.expectError(error.NotFound, h.button("Cancel"));
        h.tap(if (escape) .escape else .enter, .{});
        _ = try h.settle(Asking.view, &a);
        try testing.expect(!a.open);
    }
}

// ── toast ────────────────────────────────────────────────────────────────────────────────────────

const Saying = struct {
    said: parts.Toast = .{},
    words: []const u8 = "3 files moved to the Trash",
    options: parts.ToastOptions = .{ .button = "Undo" },
    undone: u32 = 0,
    under: u32 = 0,

    fn view(ui: *Ui, s: *Saying) void {
        {
            ui.column(.{ .pad = 10, .gap = 10 });
            defer ui.end();
            if (ui.button("Delete", .{})) s.said.say(ui, s.words, s.options);
            _ = ui.place(0, 110);
            if (ui.button("Under", .{ .width = .grow })) s.under += 1;
        }
        if (parts.toast(ui, &s.said)) s.undone += 1;
    }
};

fn saying(h: *Harness, s: *Saying) !void {
    try h.init(testing.allocator, .{});
    try h.calm(Saying.view, s);
    try h.click("Delete");
    try h.calm(Saying.view, s);
}

test "a toast asks for one frame, when it is time to go, and is gone after that" {
    for ([_]bool{ false, true }) |with| {
        var s: Saying = .{};
        if (!with) s.options = .{};
        var h: Harness = undefined;
        try h.init(testing.allocator, .{});
        defer h.deinit();
        try h.calm(Saying.view, &s);
        const at = h.now;
        try h.click("Delete");
        h.move(0, 0);
        try h.calm(Saying.view, &s);
        const stay: u64 = if (with) 6000 else 4000;
        try testing.expectEqual(at + stay * ms, h.ui.deadline().?);
        h.now = at + stay * ms - 1;
        try testing.expect(!h.ui.needsFrameAt(h.now));
        h.advance(1);
        try testing.expect(h.ui.needsFrameAt(h.now));
        try testing.expect((try h.frame(Saying.view, &s)).animating);
        try h.calm(Saying.view, &s);
        try testing.expectEqual(.nothing, s.said.now);
        try testing.expectEqual(null, h.ui.deadline());
    }
}

test "Undo is said once, with the pointer or the keyboard, and the toast goes" {
    for ([_]bool{ false, true }) |by_key| {
        var s: Saying = .{};
        var h: Harness = undefined;
        try saying(&h, &s);
        defer h.deinit();
        if (by_key) {
            h.tap(.tab, .{});
            h.tap(.tab, .{});
            h.tap(.enter, .{});
        } else try h.click("Undo");
        try h.calm(Saying.view, &s);
        try testing.expectEqual(1, s.undone);
        try testing.expectEqual(.nothing, s.said.now);
        try testing.expectError(error.NotFound, h.button("Undo"));
    }
}

test "a toast waits while the pointer is on it or the keyboard is on its button, and a little longer" {
    for ([_]bool{ false, true }) |by_key| {
        var s: Saying = .{};
        var h: Harness = undefined;
        try saying(&h, &s);
        defer h.deinit();
        const at = s.said.rect;
        if (by_key) {
            h.tap(.tab, .{});
            h.tap(.tab, .{});
        } else h.move(at.x + 20, at.y + at.h / 2);
        try h.calm(Saying.view, &s);
        try testing.expectEqual(null, h.ui.deadline());
        h.advance(60_000 * ms);
        try h.calm(Saying.view, &s);
        try testing.expectEqual(.stays, s.said.now);
        if (by_key) h.tap(.tab, .{}) else h.move(1, 1);
        const left = h.now;
        _ = try h.frame(Saying.view, &s);
        try h.calm(Saying.view, &s);
        try testing.expectEqual(.stays, s.said.now);
        try testing.expectEqual(left + 2000 * ms, h.ui.deadline().?);
    }
}

test "what is under a toast isn't pressed through it, and what is beside it is" {
    var s: Saying = .{};
    var h: Harness = undefined;
    try saying(&h, &s);
    defer h.deinit();
    const r = s.said.rect;
    const under = (try h.button("Under")).rect;
    try testing.expect(under.y < r.bottom() and under.bottom() > r.y);
    const y = (@max(under.y, r.y) + @min(under.bottom(), r.bottom())) / 2;
    for ([_]f32{ r.x + 12, r.x - 6 }, [_]u32{ 0, 1 }) |x, want| {
        h.press(x, y);
        h.release(x, y);
        try h.calm(Saying.view, &s);
        try testing.expectEqual(want, s.under);
    }
}

test "a new message takes the old one's place, and long ones are cut in whole letters" {
    var s: Saying = .{};
    var h: Harness = undefined;
    try saying(&h, &s);
    defer h.deinit();
    const came = s.said.came;
    const long: [200][2]u8 = @splat("é".*);
    s.words = std.mem.asBytes(&long);
    s.options = .{};
    h.advance(1000 * ms);
    try h.click("Delete");
    try h.calm(Saying.view, &s);
    try testing.expectEqual(came, s.said.came);
    try testing.expectError(error.NotFound, h.button("Undo"));
    try testing.expectEqual(parts.Toast.max_words, s.said.words_len);
    try testing.expect(std.unicode.utf8ValidateSlice(s.said.words[0..s.said.words_len]));
    try testing.expect(s.said.rect.x >= 16 and s.said.rect.right() <= 320 - 16);
}

test "a toast that gets new words while it goes comes back from where it is" {
    var s: Saying = .{};
    var h: Harness = undefined;
    try saying(&h, &s);
    defer h.deinit();
    h.move(0, 0);
    s.said.hide(&h.ui);
    h.ui.refresh();
    _ = try h.frame(Saying.view, &s);
    h.advance(80 * ms);
    _ = try h.frame(Saying.view, &s);
    const going = s.said.rect.y;
    try testing.expect(s.said.now == .goes and going > 200 - 16 - s.said.rect.h + 2);
    s.said.say(&h.ui, "Another", .{});
    h.ui.refresh();
    _ = try h.frame(Saying.view, &s);
    try testing.expectApproxEqAbs(going, s.said.rect.y, 0.01);
    var was = going;
    for (0..30) |_| {
        h.advance(8 * ms);
        _ = try h.frame(Saying.view, &s);
        try testing.expect(s.said.rect.y <= was);
        was = s.said.rect.y;
    }
    try testing.expectEqual(200 - 16, s.said.rect.bottom());
}

test "with less motion a dialog and a toast are there at once" {
    var s: Saying = .{};
    var h: Harness = undefined;
    try h.init(testing.allocator, .{ .motion = false });
    defer h.deinit();
    try h.calm(Saying.view, &s);
    s.said.say(&h.ui, "Copied", .{});
    try testing.expect(!(try h.frame(Saying.view, &s)).animating);
    try testing.expect(s.said.rect.bottom() == 200 - 16);
}

const Framed = struct {
    now: root.Window = .{ .title = "Notes" },
    title: ?[]const u8 = null,
    asking: bool = false,
    clicks: u32 = 0,
    asked: ?root.WindowAsk = null,

    fn view(ui: *Ui, s: *Framed) void {
        ui.setWindow(s.now);
        parts.windowBarWith(ui, .{ .title = s.title });
        {
            ui.column(.{ .pad = 10 });
            defer ui.end();
            if (ui.button("Under", .{})) s.clicks += 1;
        }
        if (s.asking and parts.dialog(ui, "Really?", .{ .yes = "Yes" }) != .none) s.asking = false;
    }

    /// Builds until nothing more is needed, and returns what the window was asked last.
    fn run(s: *Framed, h: *Harness) !?root.WindowAsk {
        var last: ?root.WindowAsk = null;
        for (0..20) |_| {
            _ = try h.frame(view, s);
            if (h.ui.takeWindowAsk()) |a| last = a;
            if (!h.ui.needsFrame()) break;
        }
        return last;
    }
};

test "a window's bar: dragged, clicked twice, the right button, and its three buttons" {
    var s: Framed = .{};
    var h: Harness = undefined;
    try h.init(testing.allocator, .{ .size = .{ 320, 200 }, .motion = false });
    defer h.deinit();
    try testing.expectEqual(null, try s.run(&h));
    // The view begins below it.
    try testing.expectEqual(@as(f32, 46), (try h.button("Under")).rect.y);

    // A click that shakes a little is none of these.
    h.press(100, 18);
    h.move(103, 16);
    try testing.expectEqual(null, try s.run(&h));
    h.move(105, 18);
    try testing.expectEqual(root.WindowAsk.move, (try s.run(&h)).?);
    // Once for a drag.
    h.move(150, 30);
    try testing.expectEqual(null, try s.run(&h));
    h.release(150, 30);
    _ = try s.run(&h);

    h.advance(std.time.ns_per_s);
    for ([_]bool{ false, true, false, false }, 0..) |grows, i| {
        // The third comes right after the two, and the fourth a second later.
        h.advance(if (i == 3) std.time.ns_per_s else 100 * std.time.ns_per_ms);
        h.press(100, 18);
        h.release(100, 18);
        const asked = try s.run(&h);
        try testing.expect((asked != null) == grows);
        if (asked) |a| try testing.expectEqual(root.WindowAsk.maximize, a);
    }

    _ = h.send(.{ .pointer_press = .{ .x = 60, .y = 9, .button = .right } });
    try testing.expectEqual(root.WindowAsk{ .menu = .{ 60, 9 } }, (try s.run(&h)).?);

    for ([_]f32{ 250, 280, 319 }, [_]root.WindowAsk{ .minimize, .maximize, .close }) |x, want| {
        h.press(x, 2);
        try testing.expectEqual(null, try s.run(&h));
        h.release(x, 2);
        try testing.expectEqual(want, (try s.run(&h)).?);
    }
    // Let go somewhere else: not meant.
    h.press(319, 2);
    h.release(200, 100);
    try testing.expectEqual(null, try s.run(&h));
    try testing.expectEqual(0, s.clicks);
}

test "a dialog leaves the window's bar usable, and nothing else" {
    var s: Framed = .{ .asking = true };
    var h: Harness = undefined;
    try h.init(testing.allocator, .{ .size = .{ 320, 240 }, .motion = false });
    defer h.deinit();
    _ = try s.run(&h);
    _ = try s.run(&h);
    h.advance(std.time.ns_per_s);
    h.press(100, 18);
    h.move(120, 18);
    try testing.expectEqual(root.WindowAsk.move, (try s.run(&h)).?);
    h.release(120, 18);
    h.press(319, 2);
    h.release(319, 2);
    try testing.expectEqual(root.WindowAsk.close, (try s.run(&h)).?);
    h.press(20, 56);
    h.release(20, 56);
    _ = try s.run(&h);
    try testing.expect(s.clicks == 0 and s.asking);
}

test "no bar in full screen, nor where the desktop draws one" {
    var s: Framed = .{};
    var h: Harness = undefined;
    try h.init(testing.allocator, .{ .size = .{ 320, 200 } });
    defer h.deinit();
    for ([_]root.Window{ .{ .fullscreen = true }, .{ .framed = true }, .{} }, [_]f32{ 10, 10, 46 }) |now, y| {
        s.now = now;
        _ = try s.run(&h);
        _ = try s.run(&h);
        try testing.expectEqual(y, (try h.button("Under")).rect.y);
    }
}

/// From the first to the last column with something in the row of the title, between two places.
fn inked(h: *Harness, from: usize, to: usize) ?[2]usize {
    var out: ?[2]usize = null;
    const ground = h.pixel(from, 1);
    for (from..to) |x| for (10..27) |y| if (h.pixel(x, y) != ground) {
        const first = if (out) |o| o[0] else x;
        out = .{ first, x };
        break;
    };
    return out;
}

test "the title is in the middle, goes out of the buttons' way, and is paler when the window isn't in use" {
    var s: Framed = .{};
    var h: Harness = undefined;
    try h.init(testing.allocator, .{ .size = .{ 320, 200 } });
    defer h.deinit();
    _ = try s.run(&h);
    const mid = inked(&h, 0, 218).?;
    try testing.expect(@abs(@as(i32, @intCast(mid[0] + mid[1])) - 320) <= 3);
    var bright: u32 = 0;
    for (mid[0]..mid[1]) |x| bright = @max(bright, h.pixel(x, 18) & 0xff);
    s.now.active = false;
    _ = try s.run(&h);
    _ = try s.run(&h);
    var pale: u32 = 0;
    for (mid[0]..mid[1]) |x| pale = @max(pale, h.pixel(x, 18) & 0xff);
    try testing.expect(pale + 40 < bright);

    // Longer than the middle allows: as far to the right as the buttons let it, and then cut.
    for ([_][]const u8{ "A title just a little too long", "A title that is much longer than there is room for in a window as narrow as this" }) |words| {
        s.title = words;
        _ = try s.run(&h);
        const at = inked(&h, 0, 218).?;
        try testing.expect(at[0] >= 8 and at[1] <= 214 and at[1] >= 205);
    }
    // The buttons on the other side: room there.
    s.title = null;
    s.now.buttons = .parse("close,minimize,maximize:");
    _ = try s.run(&h);
    _ = try s.run(&h);
    try testing.expect(inked(&h, 230, 320) == null and inked(&h, 0, 96) != null);
}

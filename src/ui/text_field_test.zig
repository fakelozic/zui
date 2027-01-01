//! The text field through the headless harness, in both layout paths: pointer, keyboard, clipboard, long
//! text, focus, order between two frames, cut fields, failed frames, memory and pictures. Every frame is also
//! checked byte for byte against a whole redraw (`Harness.check_every_frame`). The line itself is tested in
//! text/field.zig, and where letters are in text/caret.zig.

const std = @import("std");
const draw = @import("draw");
const text = @import("text");
const root = @import("root.zig");
const text_field = @import("text_field.zig");
const testing = std.testing;

const Ui = root.Ui;
const Harness = root.testing.Harness;
const TextField = root.TextField;
const ms = std.time.ns_per_ms;
const layouts = [_]bool{ false, true };

const Page = struct {
    name: TextField = .{},
    city: TextField = .{},
    flexible: bool = false,
    enabled: bool = true,
    shown: bool = true,
    autofocus: bool = false,
    fail: bool = false,
    width: root.Size = .fit,
    changes: u32 = 0,
    entered: u32 = 0,
    escaped: u32 = 0,
    downs: u32 = 0,
    sent: u32 = 0,
    /// What the name was when Enter came.
    at_enter: [32]u8 = undefined,
    at_enter_len: usize = 0,

    fn deinit(s: *Page) void {
        s.name.deinit(testing.allocator);
        s.city.deinit(testing.allocator);
    }

    fn view(ui: *Ui, s: *Page) void {
        ui.column(.{ .pad = 12, .gap = 8 });
        defer ui.end();
        if (s.flexible) ui.flex(.{ .w = .grow, .gap = 8 });
        defer if (s.flexible) ui.end();
        if (s.shown) {
            const said = ui.textField("Name", &s.name, .{ .hint = "Your name", .enabled = s.enabled, .width = s.width, .autofocus = s.autofocus });
            if (said.changed) s.changes += 1;
            if (said.entered()) {
                s.entered += 1;
                s.at_enter_len = @min(s.name.text().len, s.at_enter.len);
                @memcpy(s.at_enter[0..s.at_enter_len], s.name.text()[0..s.at_enter_len]);
            }
            if (said.pressed(.escape)) s.escaped += 1;
            if (said.pressed(.down)) s.downs += 1;
        }
        _ = ui.textField("City", &s.city, .{});
        if (ui.button("Send", .{})) s.sent += 1;
        if (s.fail) ui.fail(error.BadLayout);
    }
};

/// The page in a window, with the pointer's places in the field "Name".
const Scene = struct {
    h: Harness,
    s: Page,

    fn init(c: *Scene, page: Page, options: root.testing.Options) !void {
        c.s = page;
        try c.h.init(testing.allocator, options);
        errdefer c.h.deinit();
        try c.settle();
    }
    fn deinit(c: *Scene) void {
        c.s.deinit();
        c.h.deinit();
    }
    fn settle(c: *Scene) !void {
        _ = try c.h.settle(Page.view, &c.s);
    }
    /// Where the caret before byte `at` is on the screen.
    fn spot(c: *Scene, at: usize) ![2]f32 {
        const n = try c.h.textTarget("Name");
        const p = &c.s.name.plan;
        return .{ n.rect.x + p.pad + text.caret.xOf(c.h.ui.fonts, p.style, c.s.name.text(), at) - c.s.name.painted, n.rect.y + n.rect.h / 2 };
    }
    fn pressAt(c: *Scene, at: usize) !void {
        const p = try c.spot(at);
        c.h.move(p[0], p[1]);
        c.h.press(p[0], p[1]);
    }
    fn clickAt(c: *Scene, at: usize) !void {
        try c.pressAt(at);
        const p = try c.spot(at);
        c.h.release(p[0], p[1]);
    }
    fn expect(c: *Scene, words: []const u8, picked: []const u8) !void {
        try testing.expectEqualStrings(words, c.s.name.text());
        try testing.expectEqualStrings(picked, c.s.name.field.picked());
    }
};

const small: root.testing.Options = .{ .size = .{ 260, 160 } };

test "text field: a click brings typing there, and what is typed shows at the caret" {
    for (layouts) |flexible| {
        var c: Scene = undefined;
        try c.init(.{ .flexible = flexible }, small);
        defer c.deinit();
        try testing.expect(!c.h.typeText("x"));
        try c.clickAt(0);
        try c.settle();
        try testing.expect((try c.h.textTarget("Name")).focused);
        try testing.expect(c.h.typeText("Ada"));
        try testing.expect(c.h.typeText(" Lovelace"));
        try c.settle();
        try c.expect("Ada Lovelace", "");
        try testing.expectEqual(@as(u32, 1), c.s.changes);
        // Between "d" and "a".
        try c.clickAt(2);
        _ = c.h.typeText("d");
        try c.settle();
        try c.expect("Adda Lovelace", "");
        // Redrawing changes nothing, and at rest it asks for nothing.
        c.h.ui.refresh();
        try c.settle();
        try testing.expectEqual(@as(u32, 2), c.s.changes);
        try testing.expect(!c.h.ui.needsFrame() and c.h.ui.deadline() == null);
    }
}

test "text field: what is typed before and after a click between two frames keeps its order" {
    var c: Scene = undefined;
    try c.init(.{}, small);
    defer c.deinit();
    try c.clickAt(0);
    try c.settle();
    _ = c.h.typeText("abc");
    try c.settle();
    _ = c.h.typeText("d");
    c.h.tap(.backspace, .{});
    try c.clickAt(0);
    _ = c.h.typeText("x");
    try c.clickAt(0);
    _ = c.h.typeText("y");
    try c.settle();
    try c.expect("yxabc", "");
}

test "text field: a drag picks, also backwards, and Shift picks from the caret to a click" {
    for (layouts) |flexible| {
        var c: Scene = undefined;
        try c.init(.{ .flexible = flexible }, small);
        defer c.deinit();
        c.s.name.set(testing.allocator, "one two three");
        try c.pressAt(4);
        for ([_]usize{ 5, 7, 2 }, [_][]const u8{ "t", "two", "e " }) |to, picked| {
            const p = try c.spot(to);
            c.h.move(p[0], p[1] + 40); // it goes on below the field
            try c.settle();
            try c.expect("one two three", picked);
        }
        const p = try c.spot(2);
        c.h.release(p[0], p[1] + 40);
        try c.settle();
        c.h.move(5, 5);
        try c.settle();
        try c.expect("one two three", "e ");
        // From where the first press was, to the click.
        c.h.hold(.{ .shift = true });
        try c.clickAt(13);
        try c.settle();
        try c.expect("one two three", "two three");
        c.h.hold(.{});
        _ = c.h.typeText("!");
        try c.settle();
        try c.expect("one !", "");
        // Shift doesn't stay when the window loses the keyboard with it held.
        c.h.hold(.{ .shift = true });
        _ = c.h.send(.{ .window_focus = false });
        _ = c.h.send(.{ .window_focus = true });
        try c.clickAt(1);
        try c.settle();
        try c.expect("one !", "");
    }
}

test "text field: a double click picks a word and drags by words, a third picks everything" {
    var c: Scene = undefined;
    try c.init(.{}, small);
    defer c.deinit();
    const words = "one two, three";
    c.s.name.set(testing.allocator, words);
    try c.clickAt(5);
    c.h.advance(100 * ms);
    try c.pressAt(5);
    try c.settle();
    try c.expect(words, "two");
    for ([_]usize{ 10, 1, 5 }, [_][]const u8{ "two, three", "one two", "two" }) |to, picked| {
        const p = try c.spot(to);
        c.h.move(p[0], p[1]);
        try c.settle();
        try c.expect(words, picked);
    }
    const p = try c.spot(5);
    c.h.release(p[0], p[1]);
    c.h.advance(100 * ms);
    try c.clickAt(5);
    try c.settle();
    try c.expect(words, words);
    // A fourth starts anew, one that comes late too, and one somewhere else.
    c.h.advance(100 * ms);
    try c.clickAt(5);
    try c.settle();
    try c.expect(words, "");
    c.h.advance(500 * ms);
    try c.clickAt(5);
    try c.settle();
    try c.expect(words, "");
    c.h.advance(100 * ms);
    try c.clickAt(12);
    try c.settle();
    try c.expect(words, "");
    try testing.expectEqual(@as(u32, 0), c.s.changes);
}

test "text field: copy, cut and paste, in the order they come" {
    var c: Scene = undefined;
    try c.init(.{}, small);
    defer c.deinit();
    c.s.name.set(testing.allocator, "one two");
    try c.clickAt(7);
    try c.settle();
    // Nothing picked: what is there stays.
    try c.h.setClipboard("kept");
    c.h.tap(.copy, .{ .ctrl = true });
    c.h.tap(.cut, .{ .ctrl = true });
    try c.settle();
    try testing.expectEqualStrings("kept", c.h.clipboard.items);
    try c.expect("one two", "");
    // All before one frame: each finds the clipboard as the last one left it.
    c.h.tap(.left, .{ .shift = true, .ctrl = true });
    c.h.tap(.cut, .{ .ctrl = true });
    c.h.tap(.home, .{});
    c.h.tap(.paste, .{ .ctrl = true });
    _ = try c.h.frame(Page.view, &c.s);
    try c.settle();
    try testing.expectEqualStrings("two", c.h.clipboard.items);
    try c.expect("twoone ", "");
    // Several lines become one, and it is undone at once.
    try c.h.setClipboard("a\nb\r\nc\n");
    c.h.tap(.select_all, .{ .ctrl = true });
    c.h.tap(.paste, .{ .ctrl = true });
    try c.settle();
    try c.expect("a b c", "");
    c.h.tap(.undo, .{ .ctrl = true });
    try c.settle();
    try testing.expectEqualStrings("twoone ", c.s.name.text());
    c.h.tap(.redo, .{ .ctrl = true });
    try c.settle();
    try c.expect("a b c", "");
    // An empty clipboard puts nothing in the place of what is picked.
    try c.h.setClipboard("");
    c.h.tap(.select_all, .{ .ctrl = true });
    c.h.tap(.paste, .{ .ctrl = true });
    try c.settle();
    try c.expect("a b c", "a b c");
}

test "text field: a paste that comes late goes to the field that asked, or nowhere if it is gone" {
    var c: Scene = undefined;
    try c.init(.{}, small);
    defer c.deinit();
    try c.clickAt(0);
    c.h.tap(.paste, .{ .ctrl = true });
    // The platform takes its time.
    c.h.ui.beginFrame(.{ .size = c.h.size, .now = c.h.now });
    Page.view(&c.h.ui, &c.s);
    _ = try c.h.ui.endFrame();
    try testing.expect(c.h.ui.takeClip().? == .paste);
    try testing.expect(c.h.ui.takeClip() == null);
    c.h.tap(.tab, .{});
    _ = c.h.typeText("Rome");
    try c.settle();
    c.h.ui.paste("Ada");
    // A click that waits goes first, and nothing is lost.
    try c.h.click("Send");
    try c.settle();
    try c.expect("Ada", "");
    try testing.expectEqualStrings("Rome", c.s.city.text());
    try testing.expectEqual(@as(u32, 1), c.s.sent);
    // The field is gone when it comes.
    c.s.shown = false;
    c.h.ui.paste("Bob");
    try c.settle();
    c.s.shown = true;
    c.h.ui.refresh();
    try c.settle();
    try c.expect("Ada", "");
}

test "text field: the middle button pastes what was picked last, where it is pressed, and the clipboard stays" {
    var c: Scene = undefined;
    try c.init(.{}, small);
    defer c.deinit();
    const h = &c.h;
    try h.setClipboard("copied");
    try c.clickAt(0);
    _ = h.typeText("one two");
    try c.settle();
    const city = (try h.textTarget("City")).rect;
    const pad = c.s.city.plan.pad;

    // Nothing is picked: it only brings typing there.
    h.middleClick(city.x + pad, city.y + 10);
    try c.settle();
    try testing.expect(c.s.city.on and !c.s.name.on);
    try testing.expectEqualStrings("", c.s.city.text());

    // A double click picks a word.
    try c.clickAt(1);
    try c.clickAt(1);
    try c.settle();
    try c.expect("one two", "one");
    try testing.expectEqualStrings("one", h.picked_words.items);
    h.middleClick(city.right() - pad, city.y + 10);
    try c.settle();
    try testing.expectEqualStrings("one", c.s.city.text());
    try testing.expectEqualStrings("copied", h.clipboard.items);
    try testing.expect(c.s.city.on and !c.s.name.on);

    // Before the first letter, not where the caret was, as one line, and one step to undo.
    try h.setPicked("x\ny ");
    h.middleClick(city.x + pad, city.y + 10);
    try c.settle();
    try testing.expectEqualStrings("x y one", c.s.city.text());
    h.tap(.undo, .{ .ctrl = true });
    try c.settle();
    try testing.expectEqualStrings("one", c.s.city.text());

    // Typed before it in the same frame, and while the left button is held.
    _ = h.typeText("!");
    h.middleClick(city.right() - pad, city.y + 10);
    try c.settle();
    try testing.expect(std.mem.endsWith(u8, c.s.city.text(), "x y "));
    const was = c.s.city.text().len;
    try c.pressAt(0);
    h.middleClick(city.x + pad, city.y + 10);
    try c.settle();
    h.release(city.x + pad, city.y + 10);
    try c.settle();
    try testing.expectEqual(was, c.s.city.text().len);

    // A field that is switched off takes nothing.
    c.s.enabled = false;
    h.ui.refresh();
    try c.settle();
    const at = try c.spot(0);
    h.middleClick(at[0], at[1]);
    try c.settle();
    try testing.expectEqualStrings("one two", c.s.name.text());
}

test "text field: what is picked is handed on once it is over, with the pointer and with Shift" {
    var c: Scene = undefined;
    try c.init(.{}, small);
    defer c.deinit();
    const h = &c.h;
    try c.clickAt(0);
    _ = h.typeText("one two");
    try c.settle();
    try c.pressAt(0);
    const end = try c.spot(7);
    h.move(end[0], end[1]);
    try c.settle();
    try c.expect("one two", "one two");
    try testing.expectEqualStrings("", h.picked_words.items);
    h.release(end[0], end[1]);
    try c.settle();
    try testing.expectEqualStrings("one two", h.picked_words.items);

    h.tap(.home, .{});
    h.hold(.{ .shift = true });
    for (0..3) |_| h.tap(.right, .{ .shift = true });
    try c.settle();
    try c.expect("one two", "one");
    try testing.expectEqualStrings("one two", h.picked_words.items);
    h.hold(.{});
    try c.settle();
    try testing.expectEqualStrings("one", h.picked_words.items);
    // Shift alone, as for a capital letter, needs no frame.
    h.hold(.{ .shift = true });
    h.hold(.{});
    try testing.expect(!h.ui.needsFrame());
    h.tap(.select_all, .{ .ctrl = true });
    try c.settle();
    try testing.expectEqualStrings("one two", h.picked_words.items);

    // A click picks nothing and leaves what was picked elsewhere. So does coming with Tab, though all is marked then.
    try h.setPicked("elsewhere");
    try c.clickAt(7);
    try c.settle();
    h.tap(.tab, .{});
    try c.settle();
    h.tap(.tab, .{ .shift = true });
    try c.settle();
    try c.expect("one two", "one two");
    try testing.expectEqualStrings("elsewhere", h.picked_words.items);

    // Picked and copied in one frame: both are served.
    h.tap(.select_all, .{ .ctrl = true });
    h.tap(.copy, .{ .ctrl = true });
    try c.settle();
    try testing.expectEqualStrings("one two", h.picked_words.items);
    try testing.expectEqualStrings("one two", h.clipboard.items);
}

test "text field: switched off the middle button does nothing, and nothing picked is handed on" {
    var c: Scene = undefined;
    try c.init(.{}, small);
    defer c.deinit();
    const h = &c.h;
    h.ui.setMiddlePaste(false);
    try h.setPicked("elsewhere");
    const at = try c.spot(0);
    h.middleClick(at[0], at[1]);
    try c.settle();
    try testing.expect(!c.s.name.on);
    try c.clickAt(0);
    _ = h.typeText("one");
    h.tap(.select_all, .{ .ctrl = true });
    try c.settle();
    try c.expect("one", "one");
    try testing.expectEqualStrings("elsewhere", h.picked_words.items);
}

test "text field: Tab comes to it with everything picked, a click and a new window don't" {
    for (layouts) |flexible| {
        var c: Scene = undefined;
        try c.init(.{ .flexible = flexible }, small);
        defer c.deinit();
        c.s.name.set(testing.allocator, "Ada");
        c.h.tap(.tab, .{});
        try c.settle();
        try c.expect("Ada", "Ada");
        _ = c.h.typeText("Bo");
        try c.settle();
        try c.expect("Bo", "");
        _ = c.h.send(.{ .window_focus = false });
        try c.settle();
        _ = c.h.send(.{ .window_focus = true });
        try c.settle();
        try c.expect("Bo", "");
        // On to the next and back.
        c.h.tap(.tab, .{});
        _ = c.h.typeText("Rome");
        try c.settle();
        c.h.tap(.tab, .{ .shift = true });
        try c.settle();
        try testing.expectEqualStrings("Rome", c.s.city.text());
        try c.expect("Bo", "Bo");
    }
}

test "text field: Enter, Escape and Down are the app's, in order with what is typed" {
    var c: Scene = undefined;
    try c.init(.{}, small);
    defer c.deinit();
    try c.clickAt(0);
    try c.settle();
    _ = c.h.typeText("ab");
    c.h.tap(.enter, .{});
    c.h.repeat(.enter, .{});
    _ = c.h.typeText("c");
    c.h.tap(.down, .{});
    c.h.tap(.escape, .{});
    try c.settle();
    try c.expect("abc", "");
    try testing.expectEqualStrings("ab", c.s.at_enter[0..c.s.at_enter_len]);
    try testing.expectEqual([4]u32{ 1, 1, 1, 0 }, .{ c.s.entered, c.s.downs, c.s.escaped, c.s.sent });
}

test "text field: long text moves so that the caret is in sight, and a click finds the letter it is on" {
    for (layouts) |flexible| for ([_]u32{ 120, 150 }) |per120| {
        var options = small;
        options.scale = .{ .per120 = per120 };
        var c: Scene = undefined;
        try c.init(.{ .flexible = flexible }, options);
        defer c.deinit();
        const words = "The quick brown fox jumps over the lazy dog and runs away";
        c.s.name.set(testing.allocator, words);
        try c.clickAt(0);
        try c.settle();
        const n = try c.h.textTarget("Name");
        for ([_]root.event.Key{ .end, .home, .end }) |to| {
            c.h.tap(to, .{});
            try c.settle();
            try testing.expectEqual(to == .home, c.s.name.shift == 0);
        }
        // It lies on a whole device pixel.
        const px = options.scale.device(c.s.name.painted);
        try testing.expectApproxEqAbs(@round(px), px, 0.001);
        // Letter by letter to the start: never out of sight.
        while (c.s.name.field.caret > 0) {
            c.h.tap(.left, .{});
            try c.settle();
            const x = (try c.spot(c.s.name.field.caret))[0];
            try testing.expect(x >= n.rect.x + 9 and x <= n.rect.right() - 9);
        }
        c.h.tap(.end, .{});
        try c.settle();
        // Clicks into the moved text.
        for ([_]usize{ 50, 46, 53 }) |at| {
            c.h.advance(1000 * ms);
            const shift = c.s.name.shift;
            try c.clickAt(at);
            try c.settle();
            try testing.expectEqual(at, c.s.name.field.caret);
            try testing.expectEqual(shift, c.s.name.shift);
        }
        // What is taken away at the end leaves no empty room.
        c.h.tap(.end, .{});
        for (0..40) |_| c.h.tap(.backspace, .{});
        try c.settle();
        try testing.expectEqual(@as(f32, 0), c.s.name.shift);
        // Without typing it shows its start.
        c.s.name.set(testing.allocator, words);
        c.h.ui.refresh();
        try c.settle();
        try testing.expect(c.s.name.shift > 0);
        c.h.tap(.tab, .{});
        try c.settle();
        try testing.expectEqual(@as(f32, 0), c.s.name.shift);
    };
}

test "text field: a pointer held beyond the end pulls the text along, as fast at every frame rate, and then rests" {
    var went: [3]f32 = undefined;
    for ([_]u64{ 16, 8, 5 }, &went) |step, *to| {
        var c: Scene = undefined;
        try c.init(.{}, small);
        defer c.deinit();
        const words = "The quick brown fox jumps over the lazy dog and runs away";
        c.s.name.set(testing.allocator, words);
        const n = try c.h.textTarget("Name");
        try c.pressAt(4);
        c.h.move(n.rect.right() + 10, n.rect.y + 5);
        _ = try c.h.frame(Page.view, &c.s);
        try testing.expect(c.h.ui.needsFrame());
        for (0..400 / step) |_| {
            c.h.advance(step * ms);
            _ = try c.h.frame(Page.view, &c.s);
        }
        to.* = c.s.name.shift;
        try c.settle();
        try c.expect(words, words[4..]);
        // At the end it sleeps, though the pointer is still held.
        try testing.expect(!c.h.ui.needsFrame());
        c.h.move(n.rect.x - 30, n.rect.y + 5);
        try c.settle();
        try c.expect(words, words[0..4]);
        try testing.expectEqual(@as(f32, 0), c.s.name.shift);
        c.h.release(n.rect.x - 30, n.rect.y + 5);
        try c.settle();
        try c.expect(words, words[0..4]);
    }
    // 20 pixels beyond where the words end, for 400 ms: 200 a second.
    for (went) |w| try testing.expectApproxEqAbs(80, w, 1);
}

test "text field: pressed somewhere else before the button came up, it doesn't go on pulling its text along by itself" {
    var c: Scene = undefined;
    try c.init(.{}, small);
    defer c.deinit();
    const words = "The quick brown fox jumps over the lazy dog and runs away";
    c.s.name.set(testing.allocator, words);
    c.s.city.set(testing.allocator, words);
    const n = try c.h.textTarget("Name");
    const m = try c.h.textTarget("City");
    try c.pressAt(4);
    c.h.move(n.rect.right() + 10, n.rect.y + 5);
    _ = try c.h.frame(Page.view, &c.s);
    try testing.expect(c.h.ui.needsFrame());
    // No release comes.
    c.h.press(m.rect.x + 20, m.rect.y + 5);
    _ = try c.h.frame(Page.view, &c.s);
    try c.settle();
    try testing.expectEqual(@as(f32, 0), c.s.name.shift);
    c.h.release(m.rect.x + 20, m.rect.y + 5);
    try c.settle();
}

test "text field: narrower than its own margins it comes to rest too, with the pointer held beyond it" {
    var c: Scene = undefined;
    try c.init(.{}, small);
    defer c.deinit();
    c.s.name.set(testing.allocator, "The quick brown fox");
    c.s.width = .fixed(4);
    try c.settle();
    const n = try c.h.textTarget("Name");
    c.h.press(n.rect.x + 2, n.rect.y + 5);
    c.h.move(n.rect.right() + 40, n.rect.y + 5);
    try c.settle();
}

test "text field: disabled under a drag it lets go, takes nothing and keeps its words" {
    for (layouts) |flexible| {
        var c: Scene = undefined;
        try c.init(.{ .flexible = flexible }, small);
        defer c.deinit();
        c.s.name.set(testing.allocator, "Ada");
        try c.pressAt(1);
        try c.settle();
        c.s.enabled = false;
        c.h.ui.refresh();
        _ = c.h.typeText("x");
        try c.settle();
        try c.expect("Ada", "");
        const n = try c.h.textTarget("Name");
        try testing.expect(!n.enabled and !n.focused);
        try c.clickAt(2);
        _ = c.h.typeText("x");
        try c.settle();
        c.s.enabled = true;
        c.h.ui.refresh();
        try c.settle();
        try testing.expectEqual(@as(usize, 1), c.s.name.field.caret);
        try testing.expectEqual(@as(u32, 0), c.s.changes);
    }
}

test "text field: with autofocus typing goes there as soon as it appears, and what is picked stays" {
    for (layouts) |flexible| {
        var c: Scene = undefined;
        try c.init(.{ .flexible = flexible, .shown = false, .autofocus = true }, small);
        defer c.deinit();
        c.h.tap(.tab, .{});
        try c.settle();
        try testing.expect((try c.h.textTarget("City")).focused);
        c.s.name.field.set(testing.allocator, "trip.jpg", 4);
        c.s.shown = true;
        c.h.ui.refresh();
        try c.settle();
        try testing.expect(!(try c.h.textTarget("City")).focused);
        _ = c.h.typeText("home");
        try c.settle();
        try c.expect("home.jpg", "");
        // It doesn't take it back while it stays.
        c.h.tap(.tab, .{});
        try c.settle();
        try testing.expect((try c.h.textTarget("City")).focused);
    }
}

test "text field: gone while it is held, it lets go" {
    var c: Scene = undefined;
    try c.init(.{}, small);
    defer c.deinit();
    c.s.name.set(testing.allocator, "Ada Lovelace");
    try c.pressAt(3);
    try c.settle();
    c.s.shown = false;
    c.h.ui.refresh();
    try c.settle();
    c.s.shown = true;
    c.h.ui.refresh();
    try c.settle();
    c.h.move(200, 30);
    try c.settle();
    try c.expect("Ada Lovelace", "");
}

test "text field: a frame that fails loses nothing that was typed" {
    var c: Scene = undefined;
    try c.init(.{}, small);
    defer c.deinit();
    try c.clickAt(0);
    try c.settle();
    _ = c.h.typeText("Ada");
    c.s.fail = true;
    try testing.expectError(error.BadLayout, c.h.frame(Page.view, &c.s));
    c.s.fail = false;
    _ = c.h.typeText("!");
    try c.settle();
    try c.expect("Ada!", "");
}

test "text field: in a narrow place it gets narrower, and in no place nothing breaks" {
    for (layouts) |flexible| for ([_]u32{ 300, 120, 40, 14 }) |wide| {
        var c: Scene = undefined;
        try c.init(.{ .flexible = flexible }, .{ .size = .{ wide, 160 } });
        defer c.deinit();
        const n = try c.h.textTarget("Name");
        if (wide >= 120) try testing.expect(n.rect.right() <= @as(f32, @floatFromInt(wide)) - 12 + 0.01);
        c.s.name.set(testing.allocator, "Ada Lovelace");
        c.h.tap(.tab, .{});
        c.h.tap(.end, .{});
        _ = c.h.typeText("!");
        try c.settle();
        // Without any room it can't be seen, and typing goes elsewhere.
        if (wide >= 40) try testing.expectEqualStrings("Ada Lovelace!", c.s.name.text());
    };
    // Its own width.
    var c: Scene = undefined;
    try c.init(.{ .width = .grow }, .{ .size = .{ 500, 160 } });
    defer c.deinit();
    try testing.expectEqual(@as(f32, 476), (try c.h.textTarget("Name")).rect.w);
}

test "text field: an app places it itself, in its own colours" {
    const Own = struct {
        find: TextField = .{},
        fn view(ui: *Ui, s: *@This()) void {
            const ink: draw.Color = .hex(0xff8000);
            _ = ui.textFieldAt("Find", .{ .x = 20, .y = 10, .w = 100, .h = 20 }, &s.find, .{
                .look = .{ .text = ink, .hint = ink, .picked = ink.withAlpha(0.3) },
                .pad = 0,
                .hint = "Find",
                .style = .{ .size = 12 },
            });
        }
    };
    var h: Harness = undefined;
    try h.init(testing.allocator, .{ .size = .{ 140, 40 }, .motion = false });
    defer h.deinit();
    var s: Own = .{};
    defer s.find.deinit(testing.allocator);
    _ = try h.settle(Own.view, &s);
    // No box of its own.
    for (h.ui.list.commands.items) |*cmd| try testing.expect(cmd.* != .box);
    h.press(20, 20);
    h.release(20, 20);
    _ = h.typeText("me");
    _ = try h.settle(Own.view, &s);
    try testing.expectEqualStrings("me", s.find.text());
    try testing.expectEqual(draw.Rect{ .x = 20, .y = 10, .w = 100, .h = 20 }, (try h.textTarget("Find")).rect);
}

test "text field: the pointer is over text, on it and while it picks" {
    var c: Scene = undefined;
    try c.init(.{}, small);
    defer c.deinit();
    try testing.expect(!c.h.ui.overText());
    try c.pressAt(0);
    try testing.expect(c.h.ui.overText());
    c.h.move(250, 150);
    try testing.expect(c.h.ui.overText());
    c.h.release(250, 150);
    try testing.expect(!c.h.ui.overText());
    c.s.enabled = false;
    c.h.ui.refresh();
    try c.settle();
    const p = try c.spot(0);
    c.h.move(p[0], p[1]);
    try testing.expect(!c.h.ui.overText());
}

test "text field: without memory nothing breaks and nothing leaks" {
    const Run = struct {
        fn all(gpa: std.mem.Allocator) !void {
            var s: Page = .{};
            defer s.name.deinit(gpa);
            defer s.city.deinit(gpa);
            var h: Harness = undefined;
            try h.init(gpa, .{ .size = .{ 200, 140 }, .check_every_frame = false });
            defer h.deinit();
            for (layouts) |flexible| {
                s.flexible = flexible;
                h.ui.refresh();
                _ = try h.settle(Page.view, &s);
                h.tap(.tab, .{});
                _ = h.typeText("some words that are too long for the field");
                h.tap(.select_all, .{ .ctrl = true });
                h.tap(.cut, .{ .ctrl = true });
                h.tap(.paste, .{ .ctrl = true });
                _ = try h.settle(Page.view, &s);
                h.tap(.tab, .{ .shift = true });
            }
        }
    };
    for (0..400) |at| {
        var failing: testing.FailingAllocator = .init(testing.allocator, .{ .fail_index = at });
        Run.all(failing.allocator()) catch |e| {
            try testing.expectEqual(error.OutOfMemory, e);
            continue;
        };
        if (!failing.has_induced_failure) break;
    }
}

test "text field: words are readable on what is picked, in every theme" {
    for ([_]bool{ false, true }) |light| for ([_]bool{ false, true }) |strong| {
        const t = root.Theme.of(.{ .light = light, .strong = strong });
        const l: text_field.Look = .of(t);
        const box = l.fill.on(t.background);
        const picked = l.picked.on(box);
        for ([_]draw.Color{ box, picked }) |under| {
            try testing.expect(draw.color.contrast(l.text, under) >= 4.5);
            try testing.expect(draw.color.contrast(l.hint, under) >= 4.5 or std.meta.eql(under, picked));
        }
        // The box is found by its edge, and the one with the keys by its own.
        for ([_]draw.Border{ l.edge, l.edge_on }) |e| try testing.expect(draw.color.contrast(e.color, t.background) >= 3);
    };
}

test "text field: pictures in both themes" {
    for ([_]root.Theme{ .dark, .light }, [_][]const u8{ "text-field-dark-1x", "text-field-light-1.5x" }, [_]u32{ 120, 180 }) |theme, name, per120| {
        var c: Scene = undefined;
        try c.init(.{}, .{ .size = .{ 226, 148 }, .theme = theme, .motion = false, .scale = .{ .per120 = per120 } });
        defer c.deinit();
        c.s.city.set(testing.allocator, "São Paulo");
        c.h.tap(.tab, .{});
        c.h.tap(.tab, .{});
        c.h.tap(.end, .{});
        c.h.tap(.left, .{ .shift = true, .ctrl = true });
        try c.settle();
        try c.h.expectGolden(name);
    }
}

test "text field: in Hebrew the left key goes on, and what is picked is marked where it is seen" {
    var c: Scene = undefined;
    try c.init(.{}, small);
    defer c.deinit();
    try c.clickAt(0);
    try testing.expect(c.h.typeText("שלום"));
    try c.settle();
    // After the last letter, which is the leftmost.
    const end = try c.spot(8);
    const start = try c.spot(0);
    try testing.expect(end[0] < start[0]);
    c.h.tap(.right, .{ .shift = true });
    try c.settle();
    try c.expect("שלום", "ם");
    c.h.tap(.left, .{});
    c.h.tap(.right, .{});
    c.h.tap(.backspace, .{});
    try c.settle();
    try c.expect("שלם", "");
    // A press beside a letter's left edge goes after it.
    try c.clickAt(2);
    try c.settle();
    try testing.expectEqual(@as(usize, 2), c.s.name.field.caret);
}

/// A password between two other things, in both layouts.
const Login = struct {
    password: TextField = .{},
    name: TextField = .{},
    flexible: bool = false,
    enabled: bool = true,
    there: bool = true,
    entered: u32 = 0,

    fn deinit(s: *Login) void {
        s.password.deinit(testing.allocator);
        s.name.deinit(testing.allocator);
    }

    fn view(ui: *Ui, s: *Login) void {
        ui.column(.{ .pad = 12, .gap = 8 });
        defer ui.end();
        if (s.flexible) ui.flex(.{ .w = .grow, .gap = 8 });
        defer if (s.flexible) ui.end();
        _ = ui.textField("Name", &s.name, .{});
        if (s.there and ui.textField("Password", &s.password, .{ .secret = .{}, .hint = "Password", .enabled = s.enabled }).entered()) s.entered += 1;
        _ = ui.button("Log in", .{});
    }

    fn eye(h: *Harness) !root.Node {
        return h.ui.find(.toggle, "Show password") orelse error.NoEye;
    }
};

/// Whether the words of the picture on screen have `words` in them.
fn written(h: *const Harness, words: []const u8) bool {
    return std.mem.indexOf(u8, h.ui.list.bytes.items, words) != null;
}

test "a password is dots until the eye is pressed, and dots again after Enter and when typing goes elsewhere" {
    for (layouts) |flexible| {
        var s: Login = .{ .flexible = flexible };
        defer s.deinit();
        var h: Harness = undefined;
        try h.init(testing.allocator, .{});
        defer h.deinit();
        _ = try h.settle(Login.view, &s);
        h.clickNode(try h.textTarget("Password"));
        _ = try h.settle(Login.view, &s);
        _ = h.typeText("hunter");
        _ = try h.settle(Login.view, &s);
        try testing.expectEqualStrings("hunter", s.password.text());
        try testing.expect(!written(&h, "hunter"));
        for (0..3) |round| {
            // The eye leaves the typing where it is.
            h.clickNode(try Login.eye(&h));
            _ = try h.settle(Login.view, &s);
            try testing.expect((try Login.eye(&h)).checked and written(&h, "hunter"));
            try testing.expect(h.ui.find(.text, "Password").?.focused);
            switch (round) {
                // The eye again.
                0 => {
                    h.clickNode(try Login.eye(&h));
                },
                1 => h.tap(.enter, .{}),
                else => {
                    h.clickNode(try h.textTarget("Name"));
                },
            }
            _ = try h.settle(Login.view, &s);
            try testing.expect(!(try Login.eye(&h)).checked and !written(&h, "hunter"));
            try testing.expectEqualStrings("hunter", s.password.text());
        }
        try testing.expectEqual(1, s.entered);
        // Without a mouse: Tab goes from the field to the eye, and Space presses it.
        h.tap(.tab, .{});
        h.tap(.tab, .{});
        _ = try h.settle(Login.view, &s);
        try testing.expect((try Login.eye(&h)).focused);
        h.tap(.space, .{});
        _ = try h.settle(Login.view, &s);
        try testing.expect((try Login.eye(&h)).checked and written(&h, "hunter"));
        // A disabled one shows nothing.
        s.enabled = false;
        _ = try h.frame(Login.view, &s);
        try testing.expect(!written(&h, "hunter") and h.ui.find(.toggle, "Show password") == null);
    }
}

test "a password can't be copied, cut or pasted with the middle button elsewhere, and nothing of it is undone" {
    var s: Login = .{};
    defer s.deinit();
    var h: Harness = undefined;
    try h.init(testing.allocator, .{});
    defer h.deinit();
    _ = try h.settle(Login.view, &s);
    h.tap(.tab, .{});
    h.tap(.tab, .{});
    _ = try h.settle(Login.view, &s);
    _ = h.typeText("one two");
    _ = try h.settle(Login.view, &s);
    try h.setClipboard("from elsewhere");
    for ([_]bool{ false, true }) |shown| {
        s.password.shown = shown;
        for ([_]root.event.Key{ .select_all, .copy, .cut }) |key| {
            h.tap(key, .{ .ctrl = true });
            _ = try h.settle(Login.view, &s);
            try testing.expectEqualStrings("from elsewhere", h.clipboard.items);
            try testing.expectEqualStrings("", h.picked_words.items);
        }
        try testing.expectEqualStrings("one two", s.password.text());
    }
    h.tap(.backspace, .{});
    h.tap(.undo, .{ .ctrl = true });
    _ = try h.settle(Login.view, &s);
    try testing.expectEqualStrings("", s.password.text());
    // Pasting in works.
    h.tap(.paste, .{ .ctrl = true });
    _ = try h.settle(Login.view, &s);
    try testing.expectEqualStrings("from elsewhere", s.password.text());
    // And what was brought is wiped as soon as it is in.
    h.tap(.paste, .{ .ctrl = true });
    _ = try h.frame(Login.view, &s);
    try testing.expectEqualStrings("from elsewhere", h.ui.clip.pasted.items);
    _ = try h.frame(Login.view, &s);
    try testing.expectEqual(28, s.password.text().len);
    try testing.expect(std.mem.allEqual(u8, h.ui.clip.pasted.items, 0));
}

test "the pointer finds the place between two dots, and a double click picks all" {
    var s: Login = .{};
    defer s.deinit();
    var h: Harness = undefined;
    try h.init(testing.allocator, .{});
    defer h.deinit();
    // Letters of one, two and seven bytes.
    s.password.set(testing.allocator, "aé#\u{fe0f}\u{20e3}d");
    _ = try h.settle(Login.view, &s);
    const field = h.ui.find(.text, "Password").?.rect;
    const left = field.x + h.ui.theme.field_pad;
    const step = @round(h.ui.theme.body.size * 0.6);
    const y = field.y + field.h / 2;
    const starts = [_]usize{ 0, 1, 3, 10, 11 };
    for (starts, 0..) |at, i| {
        const x = left + step * @as(f32, @floatFromInt(i));
        for ([_]f32{ -0.3, 0.3 }) |off| {
            h.press(x + off * step, y);
            h.release(x + off * step, y);
            _ = try h.settle(Login.view, &s);
            h.advance(root.drag.Clicks.near_ns * 2);
            try testing.expectEqual(at, s.password.field.caret);
        }
    }
    h.press(left + step, y);
    h.release(left + step, y);
    h.press(left + step, y);
    h.release(left + step, y);
    _ = try h.settle(Login.view, &s);
    try testing.expectEqual([2]usize{ 0, 11 }, s.password.field.range());
}

test "Caps Lock is said while a password is typed, and only then" {
    for (layouts) |flexible| {
        var s: Login = .{ .flexible = flexible };
        defer s.deinit();
        var h: Harness = undefined;
        try h.init(testing.allocator, .{});
        defer h.deinit();
        _ = try h.settle(Login.view, &s);
        h.hold(.{ .caps = true });
        _ = try h.settle(Login.view, &s);
        try testing.expect(written(&h, "Password") and !written(&h, "Caps Lock is on"));
        h.tap(.tab, .{});
        h.tap(.tab, .{});
        _ = try h.settle(Login.view, &s);
        try testing.expect(written(&h, "Caps Lock is on"));
        h.hold(.{});
        _ = try h.settle(Login.view, &s);
        try testing.expect(!written(&h, "Caps Lock is on"));
    }
}

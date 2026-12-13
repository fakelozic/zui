//! Typing into text targets (`Ui.textTarget`, `typed`, `inputText`) through the headless harness:
//! focus, exactly-once delivery in order with clicks, editing keys, and what is refused or dropped.

const std = @import("std");
const draw = @import("draw");
const root = @import("root.zig");
const testing = std.testing;

const Ui = root.Ui;
const Harness = root.testing.Harness;

/// A form: two fields and a Send button. The fields keep what was typed; Enter in one submits.
const Form = struct {
    name: Field = .{},
    note: Field = .{},
    show_note: bool = true,
    /// What `name` held at each Send (click or Enter), joined with "|".
    sent: [512]u8 = undefined,
    sent_len: usize = 0,
    /// Escape seen by a field.
    escapes: u32 = 0,
    /// Build `note` as a target that never asks for its typing.
    deaf_note: bool = false,

    const Field = struct {
        buf: [5000]u8 = undefined,
        len: usize = 0,
        fn str(f: *const Field) []const u8 {
            return f.buf[0..f.len];
        }
    };

    fn send(s: *Form) void {
        const t = s.name.str();
        @memcpy(s.sent[s.sent_len..][0..t.len], t);
        s.sent[s.sent_len + t.len] = '|';
        s.sent_len += t.len + 1;
    }
};

fn edit(s: *Form, f: *Form.Field, t: root.Typed) void {
    switch (t) {
        .text => |words| {
            @memcpy(f.buf[f.len..][0..words.len], words);
            f.len += words.len;
        },
        .key => |k| switch (k.key) {
            .backspace => while (f.len > 0) {
                f.len -= 1;
                if (f.buf[f.len] & 0xc0 != 0x80) break;
            },
            .enter => s.send(),
            .escape => s.escapes += 1,
            else => {},
        },
    }
}

fn formView(ui: *Ui, s: *Form) void {
    ui.column(.{ .pad = 16, .gap = 8 });
    defer ui.end();
    const name = ui.textTarget("name", ui.place(200, 30));
    while (ui.typed(name)) |t| edit(s, &s.name, t);
    ui.label("{s}", .{s.name.str()});
    if (s.show_note) {
        const note = ui.textTarget("note", ui.place(200, 30));
        if (!s.deaf_note) while (ui.typed(note)) |t| edit(s, &s.note, t);
    }
    if (ui.button("Send", .{})) s.send();
}

fn start(h: *Harness, s: *Form) !void {
    try h.init(testing.allocator, .{});
    _ = try h.settle(formView, s);
}

/// Presses and releases at the middle of the text target `key`.
fn clickField(h: *Harness, key: []const u8) !void {
    const c = (try h.textTarget(key)).center();
    h.move(c[0], c[1]);
    h.press(c[0], c[1]);
    h.release(c[0], c[1]);
}

test "text goes to the focused target once; with none focused it is refused" {
    var h: Harness = undefined;
    var s: Form = .{};
    try start(&h, &s);
    defer h.deinit();
    try testing.expect(!h.typeText("lost"));
    try testing.expect(!h.ui.needsFrame());
    try clickField(&h, "name");
    try testing.expect(h.ui.focused().?.role == .text);
    try testing.expect(h.typeText("Zoë"));
    try testing.expect(h.typeText(" "));
    _ = try h.settle(formView, &s);
    try testing.expectEqualStrings("Zoë ", s.name.str());
    try testing.expectEqualStrings("", s.note.str());
    // A click on a field focuses it and is no click: nothing was sent.
    try testing.expectEqual(@as(usize, 0), s.sent_len);
    _ = try h.settle(formView, &s);
    try testing.expectEqualStrings("Zoë ", s.name.str());
}

test "text and editing keys come in the order they came" {
    var h: Harness = undefined;
    var s: Form = .{};
    try start(&h, &s);
    defer h.deinit();
    try clickField(&h, "name");
    _ = h.typeText("ab");
    h.tap(.backspace, .{});
    _ = h.typeText("é");
    h.tap(.backspace, .{});
    _ = h.typeText("c");
    // Held Backspace repeats.
    _ = h.send(.{ .key = .{ .key = .backspace, .down = true, .repeat = true } });
    _ = h.typeText("d");
    _ = try h.settle(formView, &s);
    try testing.expectEqualStrings("ad", s.name.str());
}

test "typing and clicks keep their order: Send sees exactly what was typed before it" {
    var h: Harness = undefined;
    var s: Form = .{};
    try start(&h, &s);
    defer h.deinit();
    try clickField(&h, "name");
    _ = try h.settle(formView, &s);
    _ = h.typeText("x");
    try h.click("Send");
    try clickField(&h, "name");
    _ = h.typeText("y");
    try h.click("Send");
    _ = try h.settle(formView, &s);
    try testing.expectEqualStrings("x|xy|", s.sent[0..s.sent_len]);
}

test "Enter in a field is the field's; Space types and presses nothing; Tab still moves on" {
    var h: Harness = undefined;
    var s: Form = .{};
    try start(&h, &s);
    defer h.deinit();
    try clickField(&h, "name");
    _ = h.typeText("hi");
    h.tap(.enter, .{});
    h.tap(.space, .{}); // the platform commits " " for it
    _ = try h.settle(formView, &s);
    try testing.expectEqualStrings("hi|", s.sent[0..s.sent_len]);
    // Tab, Tab: from name to note to Send; Enter there clicks it.
    h.tap(.tab, .{});
    h.tap(.tab, .{});
    _ = try h.settle(formView, &s);
    try testing.expectEqual(root.Role.button, h.ui.focused().?.role);
    try testing.expect(!h.typeText("nowhere")); // a button takes no text
    h.tap(.enter, .{});
    _ = try h.settle(formView, &s);
    try testing.expectEqualStrings("hi|hi|", s.sent[0..s.sent_len]);
    // Backspace on a button does nothing at all.
    h.tap(.backspace, .{});
    try testing.expect(!h.ui.needsFrame());
}

test "Escape in a field reaches it and still lets go of a press" {
    var h: Harness = undefined;
    var s: Form = .{};
    try start(&h, &s);
    defer h.deinit();
    try clickField(&h, "name");
    _ = try h.settle(formView, &s);
    const c = (try h.button("Send")).center();
    h.move(c[0], c[1]);
    h.press(c[0], c[1]);
    // The press on Send moved focus there; give it back to the field with Shift+Tab twice.
    h.tap(.tab, .{ .shift = true });
    h.tap(.tab, .{ .shift = true });
    _ = try h.settle(formView, &s);
    try testing.expect(h.ui.held() != null);
    h.tap(.escape, .{});
    h.release(c[0], c[1]);
    _ = try h.settle(formView, &s);
    try testing.expectEqual(@as(u32, 1), s.escapes);
    try testing.expectEqual(@as(usize, 0), s.sent_len);
}

test "typing belongs to the field focused when it came, even if focus moves before the frame" {
    var h: Harness = undefined;
    var s: Form = .{};
    try start(&h, &s);
    defer h.deinit();
    try clickField(&h, "name");
    _ = try h.settle(formView, &s);
    _ = h.typeText("for name");
    h.tap(.tab, .{});
    // Focus moved by Tab is in effect at once, in the frame on screen.
    _ = h.typeText("for note");
    _ = try h.settle(formView, &s);
    try testing.expectEqualStrings("for name", s.name.str());
    try testing.expectEqualStrings("for note", s.note.str());
}

test "a field that goes away takes its waiting text with it; one that never asks doesn't block" {
    var h: Harness = undefined;
    var s: Form = .{};
    try start(&h, &s);
    defer h.deinit();
    try clickField(&h, "note");
    _ = try h.settle(formView, &s);
    _ = h.typeText("gone");
    s.show_note = false;
    _ = try h.settle(formView, &s);
    try testing.expect(!h.ui.typing.waiting());
    try testing.expectEqualStrings("", s.note.str());
    // A target that doesn't take its typing: it is dropped, and a click after it still counts.
    s.show_note = true;
    s.deaf_note = true;
    h.ui.invalidate();
    _ = try h.settle(formView, &s);
    try clickField(&h, "note");
    _ = h.typeText("unheard");
    try h.click("Send");
    _ = try h.settle(formView, &s);
    try testing.expectEqualStrings("|", s.sent[0..s.sent_len]);
    try testing.expect(!h.ui.typing.waiting());
}

test "text is the Ui's own copy, any length a commit has, and never a control character" {
    var h: Harness = undefined;
    var s: Form = .{};
    try start(&h, &s);
    defer h.deinit();
    try clickField(&h, "name");
    var scratch: [255]u8 = @splat('w');
    try testing.expect(h.typeText(&scratch));
    @memset(&scratch, 'X'); // the platform reuses its buffer
    try testing.expect(!h.typeText("a\x08"));
    try testing.expect(!h.typeText("\r"));
    try testing.expect(!h.typeText("\xc3")); // cut UTF-8
    try testing.expect(!h.typeText("\u{85}")); // a C1 control
    try testing.expect(!h.typeText(""));
    try testing.expect(h.ui.buildLimit() >= 3);
    _ = try h.settle(formView, &s);
    try testing.expectEqual(@as(usize, 255), s.name.len);
    for (s.name.str()) |c| try testing.expectEqual(@as(u8, 'w'), c);
}

test "a full queue refuses more until a frame takes it, and nothing is taken twice" {
    var h: Harness = undefined;
    var s: Form = .{};
    try start(&h, &s);
    defer h.deinit();
    try clickField(&h, "name");
    var n: usize = 0;
    while (h.typeText("k")) n += 1;
    // Text after text for one target is one item, so the bytes ran out first.
    try testing.expectEqual(root.typing.Queue.max_bytes, n);
    const builds = try h.settle(formView, &s);
    try testing.expectEqual(root.typing.Queue.max_bytes, s.name.len);
    try testing.expect(builds <= 3);
    // Room again, and none of it comes a second time.
    try testing.expect(h.typeText("!"));
    _ = try h.settle(formView, &s);
    try testing.expectEqual(root.typing.Queue.max_bytes + 1, s.name.len);
    // Keys alone fill the items first.
    var keys: usize = 0;
    while (h.ui.inputAt(.{ .key = .{ .key = .left, .down = true } }, h.now) and keys < 1000) keys += 1;
    try testing.expectEqual(root.typing.Queue.capacity, h.ui.typing.len);
}

test "steady typing allocates nothing once warm, and the window goes idle after" {
    var failing = std.testing.FailingAllocator.init(testing.allocator, .{});
    var h: Harness = undefined;
    try h.init(failing.allocator(), .{ .check_every_frame = false });
    defer h.deinit();
    var s: Form = .{};
    _ = try h.settle(formView, &s);
    try clickField(&h, "name");
    _ = try h.settle(formView, &s);
    var marks: [2]usize = undefined;
    for (0..20) |i| {
        if (i == 10) marks = .{ failing.alloc_index, failing.resize_index };
        _ = h.typeText("a");
        h.tap(.backspace, .{});
        h.advance(16 * std.time.ns_per_ms);
        _ = try h.settle(formView, &s);
    }
    try testing.expectEqual(marks[0], failing.alloc_index);
    try testing.expectEqual(marks[1], failing.resize_index);
    try testing.expectEqualStrings("", s.name.str());
    try testing.expect(!h.ui.needsFrame() and h.ui.deadline() == null);
}

test "a text target is found by its key and draws nothing itself" {
    var h: Harness = undefined;
    var s: Form = .{};
    try start(&h, &s);
    defer h.deinit();
    const n = try h.textTarget("name");
    try testing.expectEqual(root.Role.text, n.role);
    try testing.expect(!n.focused);
    try testing.expectEqual(@as(f32, 200), n.rect.w);
    _ = draw;
}

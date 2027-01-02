//! form: a line and a note to type in. The line looks for a city as you type: Enter takes the first one found, Escape
//! empties it. The note has several lines, and gets higher as you write. Try a double click on a word, a drag beyond the
//! edge, Shift with a click, and copy and paste with another window.
//!
//! `zig build examples` builds it into zig-out/bin/form; run it inside a Wayland session (`ZUI_THEME=light`
//! for the light theme). Its tests drive the same view headless (docs/concepts/text-field.md).

const std = @import("std");
const zui = @import("zui");

/// Less memory in every thread (see `zui.os.signal_stack_size`).
pub const std_options: std.Options = .{ .signal_stack_size = zui.os.signal_stack_size };

const cities = [_][]const u8{ "Berlin", "Bergen", "Buenos Aires", "Kolkata", "Lagos", "Lisbon", "New Delhi", "New York", "Osaka", "Oslo", "São Paulo", "Zürich" };

// snippet: form
/// What the app keeps: the line, the note, and the city taken last.
pub const State = struct {
    gpa: std.mem.Allocator,
    city: zui.ui.TextField = .{},
    note: zui.ui.TextArea = .{},
    taken: ?[]const u8 = null,

    /// Gives their memory back.
    pub fn deinit(s: *State) void {
        s.city.deinit(s.gpa);
        s.note.deinit(s.gpa);
    }
};

/// The line, what it finds, and the note.
pub fn view(ui: *zui.Ui, s: *State) void {
    ui.column(.{ .pad = 20, .gap = 10 });
    defer ui.end();
    const city = ui.textField("City", &s.city, .{ .hint = "Search a city", .autofocus = true, .width = .grow });

    const question: zui.find.Question = .init(s.city.text());
    var shown: usize = 0;
    for (cities) |name| {
        if (!question.fits(&.{name})) continue;
        if (shown == 0 and city.entered()) s.taken = name;
        if (shown < 4) ui.label("{s}", .{name});
        shown += 1;
    }
    if (shown == 0) ui.label("No city like that", .{});
    if (city.pressed(.escape)) s.city.set(s.gpa, "");

    _ = ui.textArea("Note", &s.note, .{ .hint = "A note, as long as you like", .width = .grow, .rows = 3, .most_rows = 6 });
    if (s.taken) |name| ui.label("Taken: {s}", .{name});
}
// end-snippet

/// Opens the window; returns when it is closed.
pub fn main(init: std.process.Init) !void {
    var state: State = .{ .gpa = init.gpa };
    defer state.deinit();
    try zui.run(init, State, &state, .{
        .app_id = "io.github.fakelozic.form",
        .title = "Form",
        .size = .{ 360, 380 },
        .min_size = .{ 200, 240 },
        .view = view,
        .text = true, // typing and the clipboard
    });
}

const testing = std.testing;
const Harness = zui.ui.testing.Harness;

test "typing finds a city, Enter takes it, and a copy goes into the note" {
    // snippet: form-test
    var h: Harness = undefined;
    try h.init(testing.allocator, .{ .size = .{ 360, 380 } });
    defer h.deinit();
    var s: State = .{ .gpa = testing.allocator };
    defer s.deinit();
    _ = try h.settle(view, &s);

    _ = h.typeText("sao"); // it has the keys from the start
    h.tap(.enter, .{});
    _ = try h.settle(view, &s);
    try testing.expectEqualStrings("São Paulo", s.taken.?);

    h.tap(.select_all, .{ .ctrl = true });
    h.tap(.copy, .{ .ctrl = true });
    _ = try h.settle(view, &s);
    h.clickNode(try h.textTarget("Note"));
    h.tap(.paste, .{ .ctrl = true });
    _ = try h.settle(view, &s);
    try testing.expectEqualStrings("sao", s.note.text());
    // end-snippet
    h.clickNode(try h.textTarget("City"));
    _ = h.typeText("x");
    h.tap(.escape, .{});
    _ = try h.settle(view, &s);
    try testing.expectEqualStrings("", s.city.text());
}

test "the form in both themes" {
    for ([_]zui.ui.Theme{ .dark, .light }, [_][]const u8{ "example-form-dark-1x", "example-form-light-1x" }) |theme, name| {
        var h: Harness = undefined;
        try h.init(testing.allocator, .{ .size = .{ 360, 380 }, .theme = theme, .motion = false });
        defer h.deinit();
        var s: State = .{ .gpa = testing.allocator, .taken = "Oslo" };
        defer s.deinit();
        _ = try h.settle(view, &s);
        _ = h.typeText("os");
        s.note.set(testing.allocator, "Ask when the last boat goes, and whether it takes bicycles.\nBring the map.");
        _ = try h.settle(view, &s);
        try h.expectGolden(name);
    }
}

//! menus: a small window whose menus are larger than it. A button opens a menu with symbols, shortcuts and menus in
//! menus; the right button opens another anywhere on the page; every button says what it does when the pointer
//! rests on it. Each menu is a window of its own, so it goes past the edge of this one.
//!
//! `zig build examples` builds it into zig-out/bin/menus; run it inside a Wayland session (`ZUI_THEME=light` for the
//! light theme). Its tests drive the same view headless. See docs/concepts/menus.md.

const std = @import("std");
const zui = @import("zui");

const draw = zui.draw;
const Item = zui.ui.MenuItem;

/// Less memory in every thread (see `zui.os.signal_stack_size`).
pub const std_options: std.Options = .{ .signal_stack_size = zui.os.signal_stack_size };

/// What can be picked. A menu gives back a number, and an enum names it.
pub const Do = enum(u32) { open, open_text, open_picture, copy, cut, delete, name, date, size, small, large };

/// The page's state.
pub const State = struct {
    /// What was picked last.
    last: ?Do = null,
    sort: Do = .name,
    /// How often something was picked.
    count: u32 = 0,

    fn do(s: *State, id: u32) void {
        const what: Do = @fromBackingInt(@intCast(id));
        s.last = what;
        s.count += 1;
        switch (what) {
            .name, .date, .size => s.sort = what,
            else => {},
        }
    }
};

/// Opens the window; returns when it is closed.
pub fn main(init: std.process.Init) !void {
    var state: State = .{};
    try zui.run(init, State, &state, .{
        .app_id = "io.github.fakelozic.menus",
        .title = "Menus",
        .size = .{ 340, 180 },
        .view = view,
        .text = true, // for first letters in a menu
    });
}

// snippet: symbol
/// A symbol from a path as an SVG has it, on a field of 24.
fn symbol(comptime d: []const u8) zui.ui.menu.Symbol {
    return .{ .paint = struct {
        fn paint(_: ?*const anyopaque, list: *draw.List, box: draw.Rect, inks: zui.ui.menu.Inks) error{OutOfMemory}!void {
            try list.svg(box, .{ 24, 24 }, d, .{ .stroke = inks.line, .stroke_width = 1, .sharp = 1 });
        }
    }.paint };
}
// end-snippet

const folder = symbol("M2.25 18V6a2.25 2.25 0 0 1 2.25-2.25h4.3q1.2 0 1.9.9l1.6 2.1h7.2a2.25 2.25 0 0 1 2.25 2.25v9a2.25 2.25 0 0 1-2.25 2.25h-15a2.25 2.25 0 0 1-2.25-2.25");
const sheets = symbol("M10.5 8.25H18a2.25 2.25 0 0 1 2.25 2.25V18a2.25 2.25 0 0 1-2.25 2.25h-7.5a2.25 2.25 0 0 1-2.25-2.25v-7.5a2.25 2.25 0 0 1 2.25-2.25M15.75 8.25V6a2.25 2.25 0 0 0-2.25-2.25H6a2.25 2.25 0 0 0-2.25 2.25v7.5a2.25 2.25 0 0 0 2.25 2.25h2.25");
const cross = symbol("M6 6l12 12M18 6L6 18");

fn row(words: []const u8, what: Do) Item {
    return .{ .words = words, .id = @backingInt(what) };
}

// snippet: view
/// The page.
pub fn view(ui: *zui.Ui, s: *State) void {
    const with = [_]Item{ row("Text Editor", .open_text), row("Picture viewer", .open_picture) };
    const sizes = [_]Item{ row("Small", .small), row("Large", .large) };
    var sorts = [_]Item{ row("Name", .name), row("Date", .date), row("Size", .size), .line, .{ .words = "Icons", .items = &sizes } };
    for (sorts[0..3]) |*i| i.chosen = i.id == @backingInt(s.sort);
    const items = [_]Item{
        .{ .words = "Open", .hint = "Enter", .symbol = folder, .id = @backingInt(Do.open) },
        .{ .words = "Open with", .items = &with },
        .line,
        .{ .words = "Copy", .hint = "Ctrl+C", .symbol = sheets, .id = @backingInt(Do.copy) },
        .{ .words = "Cut", .hint = "Ctrl+X", .enabled = false, .id = @backingInt(Do.cut) },
        .{ .words = "Sort by", .items = &sorts },
        .line,
        .{ .words = "Delete", .hint = "Del", .symbol = cross, .id = @backingInt(Do.delete) },
    };

    ui.column(.{ .pad = 16, .gap = 12 });
    ui.row(.{ .gap = 8 });
    if (ui.menuButton("File", &items, .{})) |id| s.do(id);
    ui.tip("Everything one does with a file");
    if (ui.menuButton("Sort", &sorts, .{})) |id| s.do(id);
    ui.tip("The order of the list");
    if (ui.button("Again", .{ .enabled = s.last != null })) s.count += 1;
    ui.tip("Do the last thing once more");
    ui.end();
    ui.label("Picked: {s}", .{if (s.last) |l| @tagName(l) else "nothing"});
    ui.label("{d} times. Try the right button too.", .{s.count});
    ui.end();

    const page: draw.Rect = .{ .w = @floatFromInt(ui.info.size[0]), .h = @floatFromInt(ui.info.size[1]) };
    if (ui.contextMenu("page", page, &items)) |id| s.do(id);
}
// end-snippet

// snippet: test
test "a menu's row does what it says, also from the right button" {
    var state: State = .{};
    var h: zui.ui.testing.Harness = undefined;
    try h.init(std.testing.allocator, .{ .size = .{ 340, 180 } });
    defer h.deinit();
    _ = try h.settle(view, &state);

    try h.click("File");
    _ = try h.settle(view, &state);
    try h.pick("Sort by");
    try h.pick("Date");
    _ = try h.settle(view, &state);
    try std.testing.expectEqual(Do.date, state.sort);
    // end-snippet

    _ = h.send(.{ .pointer_press = .{ .x = 200, .y = 150, .button = .right } });
    _ = try h.settle(view, &state);
    try std.testing.expectError(error.NotFound, h.pick("Cut"));
    try h.pick("Copy");
    _ = try h.settle(view, &state);
    try std.testing.expectEqual(Do.copy, state.last.?);
    try std.testing.expectEqual(2, state.count);
}

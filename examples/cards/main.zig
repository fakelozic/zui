//! cards: a shelf of a thousand albums. Make the window wider or narrower: as many covers stand side by side as fit, and the one at
//! the top stays there. Type to look for one, go through them with the arrow keys, and press Enter or click to choose.
//!
//! `zig build examples` builds it into zig-out/bin/cards. See docs/concepts/cards.md.

const std = @import("std");
const zui = @import("zui");
const parts = zui.parts;
const draw = zui.draw;

/// Less memory in every thread (see `zui.os.signal_stack_size`).
pub const std_options: std.Options = .{ .signal_stack_size = zui.os.signal_stack_size };

const count = 1000;
const first_words = [_][]const u8{ "Quiet", "Blue", "Northern", "Paper", "Slow", "Golden", "Winter", "Open", "Little", "Far" };
const second_words = [_][]const u8{ "Rivers", "Rooms", "Lights", "Gardens", "Letters", "Hours", "Birds", "Streets", "Harbour", "Songs" };
const covers = [_]u24{ 0x5b7fa6, 0x7a9a7e, 0xb98a5e, 0x8f7aa8, 0xa86b6b, 0x5f9a9c, 0x9a9264 };

fn title(buf: []u8, n: usize) []const u8 {
    return std.fmt.bufPrint(buf, "{s} {s} {d}", .{ first_words[n % 10], second_words[n / 10 % 10], n + 1 }) catch unreachable; // 32 bytes hold it
}

/// What the app keeps.
pub const State = struct {
    gpa: std.mem.Allocator,
    search: zui.ui.TextField = .{},
    shelf: parts.Grid = .{},
    chosen: ?u16 = null,
    /// The albums the search finds.
    found: [count]u16 = undefined,
    len: usize = 0,

    /// Everything is found at the start.
    pub fn init(gpa: std.mem.Allocator) State {
        var s: State = .{ .gpa = gpa };
        s.look();
        return s;
    }

    /// Gives its memory back.
    pub fn deinit(s: *State) void {
        s.search.deinit(s.gpa);
    }

    fn look(s: *State) void {
        const question: zui.find.Question = .init(s.search.text());
        s.len = 0;
        for (0..count) |n| {
            var buf: [32]u8 = undefined;
            if (!question.fits(&.{title(&buf, n)})) continue;
            s.found[s.len] = @intCast(n);
            s.len += 1;
        }
    }
};

/// Opens the window; returns when it is closed.
pub fn main(init: std.process.Init) !void {
    var state: State = .init(init.gpa);
    defer state.deinit();
    try zui.run(init, State, &state, .{
        .app_id = "io.github.fakelozic.cards",
        .title = "Cards",
        .size = .{ 640, 480 },
        .min_size = .{ 200, 200 },
        .view = view,
        .text = true,
    });
}

/// The search, and the shelf below it.
pub fn view(ui: *zui.Ui, s: *State) void {
    ui.column(.{});
    defer ui.end();
    {
        ui.flex(.{ .dir = .row, .w = .grow, .pad_x = 16, .pad_y = 12, .gap = 12, .align_y = .center });
        defer ui.end();
        if (ui.textField("Search", &s.search, .{ .hint = "Search", .width = .grow }).changed) {
            s.look();
            s.shelf.show(ui, 0);
        }
        ui.label("{d} albums", .{s.len});
    }
    const size = ui.info.size;
    const top = ui.place(0, 0).y;
    shelf(ui, s, .{ .y = top, .w = @floatFromInt(size[0]), .h = @as(f32, @floatFromInt(size[1])) - top });
}

// snippet: shelf
fn shelf(ui: *zui.Ui, s: *State, box: draw.Rect) void {
    // Square covers, with a line of words under each.
    parts.grid(ui, "albums", box, &s.shelf, .{ .count = s.len, .least = 130, .shape = 1, .high = 18 });
    defer ui.end();
    for (s.shelf.first..s.shelf.end) |i| { // only those in sight
        const album = s.found[i];
        const card = parts.card(ui, &s.shelf, i, album, .{ .kind = .plain, .pad = 8, .chosen = s.chosen == album });
        defer ui.end();
        if (card.clicked) s.chosen = album;

        cover(ui, album);
        ui.flex(.{ .w = .grow });
        defer ui.end();
        var buf: [32]u8 = undefined;
        ui.label("{s}", .{title(&buf, album)});
    }
}
// end-snippet

/// A square in the album's colour, where a picture would be.
fn cover(ui: *zui.Ui, album: u16) void {
    const key = ui.placeKey();
    const wide = ui.available();
    const r = ui.place(wide, wide);
    const color: draw.Color = .hex(covers[album % covers.len]);
    ui.list.element(key) catch |e| return ui.fail(e);
    ui.list.box(r, .{ .radius = 6, .fill = color }, null) catch |e| return ui.fail(e);
    const dot = r.inset(wide * (0.2 + 0.02 * @as(f32, @floatFromInt(album % 8))));
    ui.list.box(dot, .{ .radius = dot.w / 2, .exponent = draw.circle_exponent, .fill = draw.Color.white.fade(0.16) }, null) catch |e| ui.fail(e);
}

const testing = std.testing;
const Harness = zui.ui.testing.Harness;

test "an album is found, and chosen with the keyboard" {
    // snippet: test
    var h: Harness = undefined;
    try h.init(testing.allocator, .{ .size = .{ 640, 480 } });
    defer h.deinit();
    var s: State = .init(testing.allocator);
    defer s.deinit();
    _ = try h.settle(view, &s);
    try testing.expectEqual(4, s.shelf.columns());

    h.tap(.tab, .{});
    _ = h.typeText("paper hours");
    _ = try h.settle(view, &s);
    try testing.expectEqual(10, s.len);
    h.tap(.tab, .{}); // to the shelf
    h.tap(.down, .{});
    h.tap(.enter, .{});
    _ = try h.settle(view, &s);
    try testing.expectEqual(s.found[4], s.chosen.?);
    // end-snippet
}

test "the shelf in both themes" {
    for ([_]zui.ui.Theme{ .dark, .light }, [_][]const u8{ "example-cards-dark-1x", "example-cards-light-1x" }) |theme, name| {
        var h: Harness = undefined;
        try h.init(testing.allocator, .{ .size = .{ 640, 480 }, .theme = theme, .motion = false });
        defer h.deinit();
        var s: State = .init(testing.allocator);
        defer s.deinit();
        s.chosen = 2;
        _ = try h.settle(view, &s);
        for (0..2) |_| h.tap(.tab, .{});
        h.tap(.right, .{});
        _ = try h.settle(view, &s);
        try h.expectGolden(name);
    }
}

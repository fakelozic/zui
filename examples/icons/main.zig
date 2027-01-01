//! icons: the same app icon at five sizes, small symbols in the colour of the words, and folders from the icon theme of this
//! desktop. Look closely: no edge is blurred, at any size and on any screen.
//!
//! `zig build examples` builds it into zig-out/bin/icons; run it inside a Wayland session. Its tests drive the same view
//! headless (docs/concepts/icons.md).

const std = @import("std");
const zui = @import("zui");

/// Less memory in every thread (see `zui.os.signal_stack_size`).
pub const std_options: std.Options = .{ .signal_stack_size = zui.os.signal_stack_size };

// snippet: state
/// What the app keeps: its icons, each painted once.
pub const State = struct {
    icons: zui.icon.Icons,
    likes: bool = false,
};
// end-snippet

const brick = @embedFile("app.svg");

/// The page.
pub fn view(ui: *zui.Ui, s: *State) void {
    ui.flex(.{ .w = .grow, .pad = 20, .gap = 16 });
    defer ui.end();
    app(ui, s);
    symbols(ui, s);
    fromTheme(ui, s);
}

// snippet: own
/// An icon the app brings with it, at five sizes.
fn app(ui: *zui.Ui, s: *State) void {
    ui.flex(.{ .dir = .row, .gap = 12, .align_y = .end });
    defer ui.end();
    for ([_]f32{ 16, 24, 32, 48, 96 }) |size| {
        if (s.icons.own("brick", brick, ui.px(size), .{})) |image| ui.image(image, .{});
    }
}
// end-snippet

// snippet: symbols
/// Small symbols: in a button, and alone in any colour.
fn symbols(ui: *zui.Ui, s: *State) void {
    ui.flex(.{ .dir = .row, .gap = 8, .align_y = .center });
    defer ui.end();
    const small = ui.px(16);
    _ = ui.button("Save", .{ .kind = .primary, .symbol = s.icons.symbol(.download, small) });
    // Only the symbol. Its name is for tests, and for who can't see it.
    _ = ui.button("Settings", .{ .symbol = s.icons.symbol(.gear, small), .shows = "" });
    const star: zui.icon.Symbol = if (s.likes) .star_on else .star;
    if (ui.button("Like", .{ .kind = .plain, .symbol = s.icons.symbol(star, small), .shows = "" })) s.likes = !s.likes;
    if (s.icons.symbol(.info, small)) |image| ui.image(image, .{ .ink = ui.theme.dim });
    ui.label("Saved a minute ago", .{});
}
// end-snippet

// snippet: theme
/// Icons of the theme the person chose for the desktop. Not every theme has every name.
fn fromTheme(ui: *zui.Ui, s: *State) void {
    ui.flex(.{ .dir = .row, .gap = 12 });
    defer ui.end();
    for ([_][]const u8{ "folder-music", "folder-pictures", "folder-download" }) |name| {
        if (s.icons.get(&.{ name, "folder" }, ui.px(48), .{})) |image| ui.image(image, .{});
    }
}
// end-snippet

/// Opens the window; returns when it is closed.
pub fn main(init: std.process.Init) !void {
    var state: State = .{ .icons = .init(init.gpa, .of(init.minimal.environ), .{}) };
    defer state.icons.deinit();
    try zui.run(init, State, &state, .{
        .app_id = "io.github.fakelozic.icons",
        .title = "Icons",
        .size = .{ 420, 300 },
        .view = view,
    });
}

const testing = std.testing;
const Harness = zui.ui.testing.Harness;
/// No theme, so the picture is the same on every computer.
const nowhere = [_:null]?[*:0]const u8{ "XDG_DATA_HOME=/nowhere", "XDG_DATA_DIRS=/nowhere" };

test "a click on the star fills it" {
    var h: Harness = undefined;
    try h.init(testing.allocator, .{ .size = .{ 420, 200 } });
    defer h.deinit();
    var s: State = .{ .icons = .init(testing.allocator, .{ .block = &nowhere }, .{}) };
    defer s.icons.deinit();
    _ = try h.settle(view, &s);
    try h.click("Like");
    _ = try h.settle(view, &s);
    try testing.expect(s.likes);
}

test "icons are sharp at each scale, in both themes" {
    for ([_]zui.ui.Theme{ .dark, .light }, [_][]const u8{ "example-icons-dark", "example-icons-light" }) |theme, name| {
        for ([_]u32{ 120, 150, 180 }, [_][]const u8{ "-1x", "-1.25x", "-1.5x" }) |scale, how| {
            var h: Harness = undefined;
            try h.init(testing.allocator, .{ .size = .{ 420, 200 }, .theme = theme, .motion = false, .scale = .{ .per120 = scale } });
            defer h.deinit();
            var s: State = .{ .icons = .init(testing.allocator, .{ .block = &nowhere }, .{}) };
            defer s.icons.deinit();
            _ = try h.settle(view, &s);
            var buf: [64]u8 = undefined;
            try h.expectGolden(try std.fmt.bufPrint(&buf, "{s}{s}", .{ name, how }));
        }
    }
}

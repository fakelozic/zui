//! about: what an app says about itself, in the middle of its window. One text in several looks, with links in it.
//!
//! `zig build examples` builds it into zig-out/bin/about. See docs/concepts/text.md, "Several looks, and links".

const std = @import("std");
const zui = @import("zui");

/// Less memory in every thread (see `zui.os.signal_stack_size`).
pub const std_options: std.Options = .{ .signal_stack_size = zui.os.signal_stack_size };

/// Which page shows.
pub const State = struct {
    page: enum { about, news, licence } = .about,
};

/// Opens the window; returns when it is closed.
pub fn main(init: std.process.Init) !void {
    var state: State = .{};
    try zui.run(init, State, &state, .{
        .app_id = "io.github.fakelozic.about",
        .title = "About",
        .size = .{ 420, 320 },
        .view = view,
    });
}

// snippet: view
/// The page.
pub fn view(ui: *zui.Ui, s: *State) void {
    ui.flex(.{ .w = .grow, .h = .grow, .pad = 32, .gap = 16, .align_x = .center, .align_y = .center });
    defer ui.end();
    if (s.page != .about) {
        ui.heading(if (s.page == .news) "What is new" else "Licence");
        if (ui.button("Back", .{})) s.page = .about;
        return;
    }
    const used = ui.richText(&.{
        .{ .words = "Notes\n", .size = 28, .weight = 700 },
        .{ .words = "Version 2.1\n\n", .color = ui.theme.dim },
        .{ .words = "For what you want to keep. It saves " },
        .{ .words = "by itself", .weight = 700 },
        .{ .words = ", on this computer only. Read " },
        .{ .words = "what is new in this version", .link = 1 },
        .{ .words = " or the " },
        .{ .words = "licence", .link = 2 },
        .{ .words = "." },
    }, .{ .@"align" = .center });
    if (used) |link| s.page = if (link == 1) .news else .licence;
}
// end-snippet

test "each link opens its page, and there is a way back" {
    const testing = std.testing;
    for ([_][]const u8{ "what is new in this version", "licence" }, [_]@FieldType(State, "page"){ .news, .licence }) |link, page| {
        var h: zui.ui.testing.Harness = undefined;
        try h.init(testing.allocator, .{ .size = .{ 420, 320 } });
        defer h.deinit();
        var s: State = .{};
        _ = try h.settle(view, &s);
        h.clickNode(h.ui.find(.link, link) orelse return error.NoLink);
        _ = try h.settle(view, &s);
        try testing.expectEqual(page, s.page);
        try h.click("Back");
        _ = try h.settle(view, &s);
        try testing.expectEqual(.about, s.page);
    }
}

test "the page in dark and light matches its pictures" {
    const testing = std.testing;
    for ([_]zui.ui.Theme{ .dark, .light }, [_][]const u8{ "dark", "light" }) |theme, name| for ([_]u32{ 120, 180 }) |per120| {
        var h: zui.ui.testing.Harness = undefined;
        try h.init(testing.allocator, .{ .size = .{ 420, 320 }, .theme = theme, .scale = .{ .per120 = per120 } });
        defer h.deinit();
        var s: State = .{};
        _ = try h.settle(view, &s);
        // The pointer is on a link, and the keyboard on the one that goes on below.
        const at = h.ui.find(.link, "licence").?.center();
        h.move(at[0], at[1]);
        h.tap(.tab, .{});
        _ = try h.settle(view, &s);
        var buf: [64]u8 = undefined;
        try h.expectGolden(try std.mem.print(&buf, "example-about-{s}-{s}", .{ name, if (per120 == 120) "1x" else "1.5x" }));
    };
}

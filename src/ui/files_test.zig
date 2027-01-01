//! Tests of asking for files: `Ui.chooseFiles` and `Ui.chosenIn`.

const std = @import("std");
const root = @import("root.zig");

const testing = std.testing;
const Ui = root.Ui;
const Harness = root.testing.Harness;

const Page = struct {
    shows: bool = true,
    got: [64]u8 = @splat(0),
    files: usize = 0,
    closed: usize = 0,
    failed: usize = 0,
    clicks: usize = 0,
    waits: bool = false,

    fn view(ui: *Ui, p: *Page) void {
        ui.column(.{ .pad = 10, .gap = 10 });
        defer ui.end();
        if (ui.button("Count", .{})) p.clicks += 1;
        if (!p.shows) return;
        // Words of this build only: the question must have its own.
        var name: [8]u8 = undefined;
        if (ui.button("Save", .{})) ui.chooseFiles("save", .{
            .what = .save,
            .name = std.fmt.bufPrint(&name, "{s}.png", .{"cat"}) catch unreachable,
            .types = &.{.{ .name = "Pictures", .endings = &.{"png"} }},
        });
        if (ui.button("Open", .{})) ui.chooseFiles("open", .{ .what = .files });
        if (ui.chosenIn("save")) |_| p.failed += 100;
        if (ui.chosenIn("open")) |c| switch (c) {
            .files => |files| {
                p.files += files.len;
                @memcpy(p.got[0..files[0].len], files[0]);
            },
            .none => p.closed += 1,
            .failed => p.failed += 1,
        };
        p.waits = ui.choosing();
    }
};

test "what was chosen comes to the one who asked, once, and there is one window at a time" {
    var h: Harness = undefined;
    try h.init(testing.allocator, .{ .size = .{ 200, 200 } });
    defer h.deinit();
    var p: Page = .{};
    _ = try h.settle(Page.view, &p);
    try testing.expectError(error.NothingAsked, h.chooseFiles(&.{}));

    _ = try h.click("Open");
    _ = try h.settle(Page.view, &p);
    try testing.expect(p.waits and h.asked.?.what == .files);
    // Another one is not asked for while this one is open, and the view goes on.
    _ = try h.click("Save");
    _ = try h.click("Count");
    _ = try h.settle(Page.view, &p);
    try testing.expect(h.asked.?.what == .files and p.clicks == 1);

    {
        // The paths are its own: these go.
        const path = try testing.allocator.dupeSentinel(u8, "/a b/ü", 0);
        defer testing.allocator.free(path);
        try h.chooseFiles(&.{ path, "/c" });
    }
    // A click that came first is seen first.
    _ = try h.click("Count");
    _ = try h.settle(Page.view, &p);
    try testing.expectEqualStrings("/a b/ü", std.mem.sliceTo(&p.got, 0));
    try testing.expect(p.files == 2 and p.clicks == 2 and p.failed == 0 and !p.waits);

    _ = try h.click("Open");
    _ = try h.settle(Page.view, &p);
    try h.chooseFiles(&.{});
    _ = try h.settle(Page.view, &p);
    try testing.expect(p.closed == 1 and p.files == 2);
}

test "the question keeps its own words" {
    var h: Harness = undefined;
    try h.init(testing.allocator, .{ .size = .{ 200, 200 } });
    defer h.deinit();
    var p: Page = .{};
    _ = try h.settle(Page.view, &p);
    _ = try h.click("Save");
    for (0..5) |_| _ = try h.frame(Page.view, &p);
    const ask = h.asked.?;
    try testing.expect(ask.what == .save);
    try testing.expectEqualStrings("cat.png", ask.name);
    try testing.expectEqualStrings("Pictures", ask.types[0].name);
    try testing.expectEqualStrings("png", ask.types[0].endings[0]);
}

test "an answer for a view that is gone is dropped, and the next question works" {
    var h: Harness = undefined;
    try h.init(testing.allocator, .{ .size = .{ 200, 200 } });
    defer h.deinit();
    var p: Page = .{};
    _ = try h.settle(Page.view, &p);
    _ = try h.click("Open");
    _ = try h.settle(Page.view, &p);
    p.shows = false;
    try h.chooseFiles(&.{"/a"});
    _ = try h.settle(Page.view, &p);
    try testing.expect(!h.ui.choosing());
    p.shows = true;
    _ = try h.frame(Page.view, &p);
    _ = try h.settle(Page.view, &p);
    try testing.expectEqual(0, p.files);
    _ = try h.click("Open");
    _ = try h.settle(Page.view, &p);
    try h.chooseFiles(&.{"/a"});
    _ = try h.settle(Page.view, &p);
    try testing.expectEqual(1, p.files);
}

test "where nothing takes the question, the view is told instead of waiting for ever" {
    var h: Harness = undefined;
    try h.init(testing.allocator, .{ .size = .{ 200, 200 } });
    defer h.deinit();
    var p: Page = .{};
    _ = try h.settle(Page.view, &p);
    _ = try h.click("Open");
    // An app's own loop that knows nothing of file windows.
    for (0..4) |_| {
        h.ui.beginFrame(.{ .size = h.size, .scale = h.scale, .now = h.now });
        Page.view(&h.ui, &p);
        _ = try h.ui.endFrame();
    }
    try testing.expect(p.failed == 1 and !p.waits);
}

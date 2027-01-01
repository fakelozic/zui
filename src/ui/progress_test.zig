//! Tests of the progress bar and of tabs.

const std = @import("std");
const root = @import("root.zig");
const progress = @import("progress.zig");

const testing = std.testing;
const Ui = root.Ui;
const Harness = root.testing.Harness;
const ms = std.time.ns_per_ms;

const Bar = struct {
    done: ?f32 = 0,
    in_flex: bool = false,
    there: bool = true,
    width: root.Size = .grow,
    enabled: bool = true,

    fn view(ui: *Ui, b: *Bar) void {
        if (b.in_flex) ui.flex(.{ .w = .grow, .pad = 10 }) else ui.column(.{ .pad = 10 });
        defer ui.end();
        if (b.there) ui.progressBar("Copying", b.done, .{ .width = b.width, .enabled = b.enabled });
        _ = ui.button("Under", .{});
    }
};

/// How much of the bar has the accent, 0 to 1.
fn filled(h: *Harness) f32 {
    const r = h.ui.find(.progress, "Copying").?.rect;
    const y: usize = @intFromFloat(r.y + r.h / 2);
    const accent = h.theme.chosen_edge.pixel() & 0xffffff;
    var n: f32 = 0;
    for (@intFromFloat(r.x)..@intFromFloat(r.right())) |x| {
        if (h.pixel(x, y) & 0xffffff == accent) n += 1;
    }
    return n / r.w;
}

test "a progress bar is filled as far as it is, in either layout" {
    for ([_]bool{ false, true }) |in_flex| {
        var b: Bar = .{ .in_flex = in_flex };
        var h: Harness = undefined;
        try h.init(testing.allocator, .{});
        defer h.deinit();
        for ([_]?f32{ 0.25, 0.5, 1, 7, -3 }) |v| {
            b.done = v;
            try h.calm(Bar.view, &b);
            const n = h.ui.find(.progress, "Copying").?;
            const want = std.math.clamp(v.?, 0, 1);
            try testing.expectEqual(want, n.value);
            try testing.expectEqual(300, n.rect.w);
            try testing.expectApproxEqAbs(want, filled(&h), 0.03);
        }
        b.width = .fit;
        try h.calm(Bar.view, &b);
        try testing.expectEqual(h.theme.slider_width, h.ui.find(.progress, "Copying").?.rect.w);
        b.width = .fixed(77);
        try h.calm(Bar.view, &b);
        try testing.expectEqual(77, h.ui.find(.progress, "Copying").?.rect.w);
    }
}

test "it slides to more, comes where it is, and begins again at once" {
    var b: Bar = .{ .done = 0.8 };
    var h: Harness = undefined;
    try h.init(testing.allocator, .{});
    defer h.deinit();
    _ = try h.frame(Bar.view, &b);
    try testing.expectApproxEqAbs(0.8, filled(&h), 0.03);
    try h.calm(Bar.view, &b);
    b.done = 1;
    try testing.expect((try h.frame(Bar.view, &b)).animating);
    h.advance(20 * ms);
    _ = try h.frame(Bar.view, &b);
    const half = filled(&h);
    try testing.expect(half > 0.82 and half < 0.98);
    try h.calm(Bar.view, &b);
    b.done = 0.1;
    _ = try h.frame(Bar.view, &b);
    try testing.expectApproxEqAbs(0.1, filled(&h), 0.03);
}

test "nobody knows: it moves as long as it is there, and rests with less motion, stopped or gone" {
    for ([_]?f32{ null, std.math.nan(f32) }) |v| {
        var b: Bar = .{ .done = v };
        var h: Harness = undefined;
        try h.init(testing.allocator, .{});
        defer h.deinit();
        for (0..40) |_| {
            try testing.expect((try h.frame(Bar.view, &b)).animating);
            h.advance(50 * ms);
        }
        try testing.expectEqual(-1, h.ui.find(.progress, "Copying").?.value);
        b.enabled = false;
        try testing.expect(!(try h.frame(Bar.view, &b)).animating);
        b.enabled = true;
        h.ui.setMotion(false);
        try testing.expect(!(try h.frame(Bar.view, &b)).animating);
        try testing.expectApproxEqAbs(0.4, filled(&h), 0.03);
        h.ui.setMotion(true);
        b.there = false;
        try testing.expect(!(try h.frame(Bar.view, &b)).animating);
    }
}

test "its piece stays in the bar, goes only forward, and is nowhere at both ends" {
    try testing.expectEqual([2]f32{ 0, 0 }, progress.pieceAt(0));
    try testing.expectEqual([2]f32{ 1, 1 }, progress.pieceAt(1));
    var last: [2]f32 = .{ 0, 0 };
    for (1..1000) |i| {
        const at = progress.pieceAt(@as(f32, @floatFromInt(i)) / 1000);
        try testing.expect(at[0] >= last[0] and at[1] >= last[1] and at[0] <= at[1] and at[1] <= 1);
        last = at;
    }
}

test "the pointer goes through a progress bar" {
    const View = struct {
        fn view(ui: *Ui, pressed: *bool) void {
            _ = ui.handle("row", .{ .w = 320, .h = 100 });
            ui.progressBar("Copying", 0.5, .{ .height = 40 });
            pressed.* = ui.active != null;
        }
    };
    var pressed = false;
    var h: Harness = undefined;
    try h.init(testing.allocator, .{});
    defer h.deinit();
    try h.calm(View.view, &pressed);
    h.move(50, 20);
    h.press(50, 20);
    _ = try h.frame(View.view, &pressed);
    try testing.expect((try h.handle("row")).pressed);
}

const pages = [_]root.Choice{ .{ .label = "General" }, .{ .label = "Sound and light" }, .{ .label = "Off", .enabled = false }, .{ .label = "About" } };

const Tabs = struct {
    at: usize = 0,
    changed: u32 = 0,
    in_flex: bool = false,

    fn view(ui: *Ui, t: *Tabs) void {
        if (t.in_flex) ui.flex(.{ .w = .grow, .pad = 10 }) else ui.column(.{ .pad = 10 });
        defer ui.end();
        if (ui.tabs("Pages", &t.at, &pages, .{})) t.changed += 1;
        _ = ui.button("Under", .{});
    }
};

test "each tab is as wide as its words, and they stay in a narrow window" {
    for ([_]bool{ false, true }) |in_flex| for ([_]u32{ 500, 300, 150 }) |width| {
        var t: Tabs = .{ .in_flex = in_flex };
        var h: Harness = undefined;
        try h.init(testing.allocator, .{ .size = .{ width, 120 } });
        defer h.deinit();
        try h.calm(Tabs.view, &t);
        var x: f32 = 10;
        for (pages) |p| {
            const r = (try h.choice("Pages", p.label)).rect;
            try testing.expectApproxEqAbs(x, r.x, 0.01);
            x = r.right();
        }
        try testing.expect(x <= @as(f32, @floatFromInt(width)) - 10 + 0.01);
        if (width == 500) {
            const wide = (try h.choice("Pages", "Sound and light")).rect.w;
            try testing.expect(wide > 1.5 * (try h.choice("Pages", "About")).rect.w);
        }
    };
}

test "tabs are picked with the pointer and with the arrows, past one that is off" {
    var t: Tabs = .{};
    var h: Harness = undefined;
    try h.init(testing.allocator, .{ .size = .{ 500, 120 } });
    defer h.deinit();
    try h.calm(Tabs.view, &t);
    try h.clickChoice("Pages", "Sound and light");
    try h.calm(Tabs.view, &t);
    try testing.expectEqual(1, t.at);
    h.tap(.right, .{});
    try h.calm(Tabs.view, &t);
    try testing.expectEqual(3, t.at);
    h.tap(.home, .{});
    try h.calm(Tabs.view, &t);
    try testing.expectEqual(0, t.at);
    try testing.expectEqual(3, t.changed);
    // One stop: Tab leaves them.
    h.tap(.tab, .{});
    try testing.expectEqual((try h.button("Under")).id, h.ui.focus.?);
}

test "an index past the last tab shows none picked" {
    var t: Tabs = .{ .at = 99 };
    var h: Harness = undefined;
    try h.init(testing.allocator, .{ .size = .{ 500, 120 } });
    defer h.deinit();
    try h.calm(Tabs.view, &t);
    try testing.expectEqual(null, h.ui.selectedChoice("Pages"));
    try testing.expectEqual(99, t.at);
}

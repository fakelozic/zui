//! The slider through the headless harness, in both layout paths: pointer, keyboard, cancelling, the
//! app's value never written by a redraw, order between two frames, resizes, clips, failed frames,
//! memory and pictures. Every frame is also checked byte for byte against a whole redraw
//! (`Harness.check_every_frame`). The numbers themselves are tested in slider_model_test.zig.

const std = @import("std");
const root = @import("root.zig");
const slider = @import("slider.zig");
const slider_model = @import("slider_model.zig");
const helpers = @import("test_helpers.zig");
const testing = std.testing;

const Ui = root.Ui;
const Harness = root.testing.Harness;
const ms = std.time.ns_per_ms;
const layouts = [_]bool{ false, true };

const Page = struct {
    volume: f32 = 0.5,
    corner: f32 = 12,
    on: bool = false,
    flexible: bool = false,
    enabled: bool = true,
    shown: bool = true,
    fail: bool = false,
    /// Space above, to move the sliders.
    above: f32 = 0,
    width: root.Size = .fit,
    volume_changes: u32 = 0,
    corner_changes: u32 = 0,
    toggles: u32 = 0,

    fn view(ui: *Ui, s: *Page) void {
        ui.column(.{ .pad = 12, .gap = 8 });
        defer ui.end();
        if (s.above > 0) _ = ui.place(1, s.above);
        if (s.flexible) ui.flex(.{ .w = .grow, .gap = 8 });
        defer if (s.flexible) ui.end();
        if (s.shown) if (ui.slider("Volume", &s.volume, .{ .enabled = s.enabled, .show = slider.percent, .width = s.width })) {
            s.volume_changes += 1;
        };
        if (ui.slider("Corner size", &s.corner, .{ .max = 24, .step = 1, .show = slider.whole })) s.corner_changes += 1;
        if (ui.toggle("Blur", &s.on)) s.toggles += 1;
        if (s.fail) ui.fail(error.OutOfMemory);
    }
};

fn start(h: *Harness, s: *Page) !void {
    try h.init(testing.allocator, .{ .size = .{ 420, 200 }, .motion = false });
    errdefer h.deinit();
    _ = try h.settle(Page.view, s);
}

fn again(h: *Harness, s: *Page) !void {
    h.ui.needs = true;
    _ = try h.settle(Page.view, s);
}

/// Where the thumb's centre of `label` would be at `fraction`.
fn point(h: *Harness, label: []const u8, fraction: f32) ![2]f32 {
    const n = try h.slider(label);
    const rail: slider_model.Rail = .inside(n.rect.x, n.rect.w, h.ui.theme.slider_thumb);
    return .{ rail.centre(fraction), n.rect.y + n.rect.h / 2 };
}

test "slider: a press on the rail brings the thumb there, the drag goes on outside, and the release ends it" {
    for (layouts) |flexible| {
        var h: Harness = undefined;
        var s: Page = .{ .flexible = flexible };
        try start(&h, &s);
        defer h.deinit();
        const n = try h.slider("Volume");
        try testing.expectEqual(root.Role.slider, n.role);
        try testing.expectEqual(@as(f32, 0.5), n.value);
        try testing.expectEqual(@as(f32, 0.5), n.fraction);
        try testing.expectEqual(@as(f32, 160), n.rect.w);

        const quarter = try point(&h, "Volume", 0.25);
        h.move(quarter[0], quarter[1]);
        h.press(quarter[0], quarter[1]);
        _ = try h.settle(Page.view, &s);
        try testing.expectApproxEqAbs(@as(f32, 0.25), s.volume, 1e-6);
        try testing.expect((try h.slider("Volume")).pressed);
        const far = try point(&h, "Volume", 0.8);
        h.move(far[0], 900);
        _ = try h.settle(Page.view, &s);
        try testing.expectApproxEqAbs(@as(f32, 0.8), s.volume, 1e-6);
        try testing.expect((try h.slider("Volume")).pressed);
        h.move(-500, -500);
        _ = try h.settle(Page.view, &s);
        try testing.expectEqual(@as(f32, 0), s.volume);
        h.release(5000, 0);
        _ = try h.settle(Page.view, &s);
        try testing.expectEqual(@as(f32, 1), s.volume);
        try testing.expectEqual(@as(u32, 4), s.volume_changes);
        // Let go: the pointer moves on alone.
        h.move(quarter[0], quarter[1]);
        _ = try h.settle(Page.view, &s);
        try testing.expectEqual(@as(f32, 1), s.volume);
        try testing.expect(!(try h.slider("Volume")).pressed);
        try testing.expectEqual(@as(u32, 0), s.corner_changes + s.toggles);
    }
}

test "slider: a thumb taken at its edge doesn't jump, and a press on the label or the value does nothing" {
    for (layouts) |flexible| {
        var h: Harness = undefined;
        var s: Page = .{ .flexible = flexible };
        try start(&h, &s);
        defer h.deinit();
        const at = try point(&h, "Volume", 0.5);
        h.move(at[0] + 6, at[1]);
        h.press(at[0] + 6, at[1]);
        _ = try h.settle(Page.view, &s);
        try testing.expectEqual(@as(f32, 0.5), s.volume);
        const further = try point(&h, "Volume", 0.75);
        h.move(further[0] + 6, at[1]);
        h.release(further[0] + 6, at[1]);
        _ = try h.settle(Page.view, &s);
        try testing.expectApproxEqAbs(@as(f32, 0.75), s.volume, 1e-6);
        const n = try h.slider("Volume");
        helpers.clickAt(&h, .{ n.rect.x - 14, at[1] });
        helpers.clickAt(&h, .{ n.rect.right() + 14, at[1] });
        _ = try h.settle(Page.view, &s);
        try testing.expectEqual(@as(u32, 1), s.volume_changes);
    }
}

test "slider: a redraw never writes the value, and one outside the range waits for the person" {
    for (layouts) |flexible| {
        var h: Harness = undefined;
        var s: Page = .{ .flexible = flexible, .volume = 5, .corner = std.math.nan(f32) };
        try start(&h, &s);
        defer h.deinit();
        for (0..5) |_| try again(&h, &s);
        try testing.expectEqual(@as(f32, 5), s.volume);
        try testing.expect(std.math.isNan(s.corner));
        try testing.expectEqual(@as(f32, 1), (try h.slider("Volume")).fraction);
        try testing.expectEqual(@as(f32, 0), (try h.slider("Corner size")).fraction);
        // The app changes it: shown, not reported.
        s.volume = 0.2;
        try again(&h, &s);
        try testing.expectEqual(@as(f32, 0.2), (try h.slider("Volume")).value);
        try testing.expect(helpers.textCommand(&h, "20%") != null);
        try testing.expectEqual(@as(u32, 0), s.volume_changes + s.corner_changes);
        try h.slide("Corner size", 0.5);
        _ = try h.settle(Page.view, &s);
        try testing.expectEqual(@as(f32, 12), s.corner);
        try testing.expect(helpers.textCommand(&h, "12") != null);
    }
}

test "slider: the keyboard alone, with one Tab stop each, steps, repeats and both ends" {
    for (layouts) |flexible| {
        var h: Harness = undefined;
        var s: Page = .{ .flexible = flexible };
        try start(&h, &s);
        defer h.deinit();
        h.tap(.tab, .{});
        h.tap(.right, .{});
        h.tap(.up, .{});
        h.repeat(.up, .{});
        _ = try h.settle(Page.view, &s);
        try testing.expectApproxEqAbs(@as(f32, 0.53), s.volume, 1e-6);
        try testing.expect(h.ui.focus_visible and (try h.slider("Volume")).focused);
        h.tap(.tab, .{});
        h.tap(.left, .{});
        h.tap(.down, .{});
        _ = try h.settle(Page.view, &s);
        try testing.expectEqual(@as(f32, 10), s.corner);
        h.tap(.end, .{});
        h.tap(.right, .{});
        _ = try h.settle(Page.view, &s);
        try testing.expectEqual(@as(f32, 24), s.corner);
        h.tap(.home, .{});
        _ = try h.settle(Page.view, &s);
        try testing.expectEqual(@as(f32, 0), s.corner);
        // Enter and Space press nothing, and keys meant for the app go by.
        const before = s.corner_changes;
        h.tap(.enter, .{});
        h.tap(.space, .{});
        h.tap(.right, .{ .ctrl = true });
        h.tap(.right, .{ .shift = true });
        _ = try h.settle(Page.view, &s);
        try testing.expectEqual(before, s.corner_changes);
        h.tap(.tab, .{});
        h.tap(.space, .{});
        _ = try h.settle(Page.view, &s);
        try testing.expectEqual(@as(u32, 1), s.toggles);
        h.tap(.tab, .{ .shift = true });
        try testing.expect((try h.slider("Corner size")).focused);
    }
}

test "slider: Escape, a cancel or being disabled puts back the value from before the press" {
    const How = enum { escape, cancel, disabled };
    for (layouts) |flexible| for ([_]How{ .escape, .cancel, .disabled }) |how| for ([_]bool{ false, true }) |between| {
        var h: Harness = undefined;
        var s: Page = .{ .flexible = flexible };
        try start(&h, &s);
        defer h.deinit();
        const at = try point(&h, "Volume", 0.9);
        h.move(at[0], at[1]);
        h.press(at[0], at[1]);
        if (between) {
            _ = try h.settle(Page.view, &s);
            try testing.expectApproxEqAbs(@as(f32, 0.9), s.volume, 1e-6);
        }
        switch (how) {
            .escape => h.tap(.escape, .{}),
            .cancel => _ = h.send(.pointer_cancel),
            .disabled => s.enabled = false,
        }
        try again(&h, &s);
        try testing.expectEqual(@as(f32, 0.5), s.volume);
        // The rest of that press does nothing, also once it is enabled again.
        s.enabled = true;
        try again(&h, &s);
        h.move(at[0] - 30, at[1]);
        h.release(at[0] - 30, at[1]);
        _ = try h.settle(Page.view, &s);
        try testing.expectEqual(@as(f32, 0.5), s.volume);
        try testing.expect(h.ui.sliding == null and h.ui.held() == null);
    };
}

test "slider: Escape leaves a value the app set during the drag" {
    var h: Harness = undefined;
    var s: Page = .{};
    try start(&h, &s);
    defer h.deinit();
    const at = try point(&h, "Volume", 0.9);
    h.move(at[0], at[1]);
    h.press(at[0], at[1]);
    _ = try h.settle(Page.view, &s);
    s.volume = 0.3;
    h.tap(.escape, .{});
    try again(&h, &s);
    try testing.expectEqual(@as(f32, 0.3), s.volume);
}

test "slider: gone under the drag, nothing is written, then or when it is back" {
    var h: Harness = undefined;
    var s: Page = .{};
    try start(&h, &s);
    defer h.deinit();
    const at = try point(&h, "Volume", 0.9);
    h.move(at[0], at[1]);
    h.press(at[0], at[1]);
    _ = try h.settle(Page.view, &s);
    const left = s.volume;
    s.shown = false;
    h.move(at[0] - 40, at[1]);
    try again(&h, &s);
    try testing.expect(h.ui.sliding == null and !h.ui.drags.waiting());
    s.shown = true;
    try again(&h, &s);
    h.move(at[0] - 60, at[1]);
    h.release(at[0] - 60, at[1]);
    _ = try h.settle(Page.view, &s);
    try testing.expectEqual(left, s.volume);
}

test "slider: a whole drag and keys between two frames count once each, in the order they came" {
    for (layouts) |flexible| {
        var h: Harness = undefined;
        var s: Page = .{ .flexible = flexible };
        try start(&h, &s);
        defer h.deinit();
        // A key after a press and release: from where the press put it.
        const at = try point(&h, "Corner size", 0.25);
        h.move(at[0], at[1]);
        h.press(at[0], at[1]);
        h.release(at[0], at[1]);
        h.tap(.right, .{});
        _ = try h.settle(Page.view, &s);
        try testing.expectEqual(@as(f32, 7), s.corner);
        // A key before a press: the press has the last word.
        h.tap(.end, .{});
        h.press(at[0], at[1]);
        h.release(at[0], at[1]);
        _ = try h.settle(Page.view, &s);
        try testing.expectEqual(@as(f32, 6), s.corner);
        // Two sliders and a toggle, all in one go.
        try h.slide("Corner size", 1);
        try h.clickToggle("Blur");
        try h.slide("Volume", 0);
        try h.clickToggle("Blur");
        _ = try h.settle(Page.view, &s);
        try testing.expectEqual(@as(f32, 24), s.corner);
        try testing.expectEqual(@as(f32, 0), s.volume);
        try testing.expectEqual(@as(u32, 2), s.toggles);
        try testing.expect(!s.on);
    }
}

test "slider: keys while the pointer holds it change nothing" {
    var h: Harness = undefined;
    var s: Page = .{};
    try start(&h, &s);
    defer h.deinit();
    const at = try point(&h, "Volume", 0.25);
    h.move(at[0], at[1]);
    h.press(at[0], at[1]);
    _ = try h.settle(Page.view, &s);
    h.tap(.end, .{});
    _ = try h.settle(Page.view, &s);
    try testing.expectApproxEqAbs(@as(f32, 0.25), s.volume, 1e-6);
}

test "slider: a frame that fails takes nothing twice and lets go of nothing" {
    for (layouts) |flexible| {
        var h: Harness = undefined;
        var s: Page = .{ .flexible = flexible };
        try start(&h, &s);
        defer h.deinit();
        const at = try point(&h, "Volume", 0.25);
        h.move(at[0], at[1]);
        h.press(at[0], at[1]);
        s.fail = true;
        try testing.expectError(error.OutOfMemory, h.frame(Page.view, &s));
        try testing.expectApproxEqAbs(@as(f32, 0.25), s.volume, 1e-6);
        try testing.expectEqual(@as(u32, 1), s.volume_changes);
        s.fail = false;
        const to = try point(&h, "Volume", 0.75);
        h.move(to[0], to[1]);
        h.release(to[0], to[1]);
        _ = try h.settle(Page.view, &s);
        try testing.expectApproxEqAbs(@as(f32, 0.75), s.volume, 1e-6);
        try testing.expectEqual(@as(u32, 2), s.volume_changes);
    }
}

test "slider: a drag goes on over a resize, with the rail as it is now" {
    for (layouts) |flexible| {
        var h: Harness = undefined;
        var s: Page = .{ .flexible = flexible, .width = .grow };
        try start(&h, &s);
        defer h.deinit();
        const wide = (try h.slider("Volume")).rect.w;
        const at = try point(&h, "Volume", 0.5);
        h.move(at[0], at[1]);
        h.press(at[0], at[1]);
        _ = try h.settle(Page.view, &s);
        try helpers.resize(&h, .{ 300, 200 }, Page.view, &s);
        try testing.expectEqual(@as(f32, 0.5), s.volume);
        try testing.expectApproxEqAbs(wide - 120, (try h.slider("Volume")).rect.w, 0.01);
        const to = try point(&h, "Volume", 0.75);
        h.release(to[0], to[1]);
        _ = try h.settle(Page.view, &s);
        try testing.expectApproxEqAbs(@as(f32, 0.75), s.volume, 1e-5);
    }
}

test "slider: only the part a clip lets show takes a press" {
    const Clipped = struct {
        v: f32 = 0,
        fn view(ui: *Ui, s: *@This()) void {
            ui.list.pushClip(.{ .x = 0, .y = 0, .w = 100, .h = 100 }) catch return ui.fail(error.OutOfMemory);
            _ = ui.slider("Volume", &s.v, .{ .show_label = false, .width = .fixed(200) });
            ui.list.popClip() catch return ui.fail(error.OutOfMemory);
        }
    };
    var h: Harness = undefined;
    try h.init(testing.allocator, .{ .size = .{ 300, 60 }, .motion = false });
    defer h.deinit();
    var s: Clipped = .{};
    _ = try h.settle(Clipped.view, &s);
    helpers.clickAt(&h, .{ 150, 18 });
    _ = try h.settle(Clipped.view, &s);
    try testing.expectEqual(@as(f32, 0), s.v);
    helpers.clickAt(&h, .{ 60, 18 });
    _ = try h.settle(Clipped.view, &s);
    try testing.expectApproxEqAbs(@as(f32, 53.0 / 186.0), s.v, 1e-6);
}

test "slider: in a narrow place the rail gives way, then the label, and the thumb stays reachable" {
    const t = &root.Theme.dark;
    const label: f32 = 80;
    var last: f32 = 0;
    for (0..60) |i| {
        const w: f32 = @floatFromInt(i * 6);
        const a = slider.arrange(t, .{ .x = 10, .y = 0, .w = w, .h = 36 }, label, 10, 30);
        try testing.expect(a.rail.x >= 10 and a.rail.right() <= 10 + w + 0.01);
        try testing.expect(a.rail.w >= @min(w, t.slider_thumb));
        if (a.label_room > 0) try testing.expect(a.label_room >= 10 and a.label_room >= last);
        if (a.label_room > 0 and a.label_room < label) try testing.expect(a.rail.w <= t.slider_width / 2 + 0.01);
        last = a.label_room;
    }
    for (layouts) |flexible| for ([_]u32{ 1, 30, 60, 90, 140, 200, 260 }) |w| {
        var h: Harness = undefined;
        var s: Page = .{ .flexible = flexible };
        try h.init(testing.allocator, .{ .size = .{ w, 200 }, .motion = false });
        defer h.deinit();
        _ = try h.settle(Page.view, &s);
        // In a region it asks for room for a short rail beside its cut label and its value.
        if (w < @as(u32, if (flexible) 140 else 60)) continue;
        try h.slide("Volume", 1);
        _ = try h.settle(Page.view, &s);
        try testing.expectEqual(@as(f32, 1), s.volume);
    };
}

test "slider: the rail stays still while the value's words change" {
    for (layouts) |flexible| {
        var h: Harness = undefined;
        var s: Page = .{ .flexible = flexible, .width = .fixed(300) };
        try start(&h, &s);
        defer h.deinit();
        const rail = (try h.slider("Volume")).rect;
        for (0..101) |i| {
            s.volume = @as(f32, @floatFromInt(i)) / 100;
            try again(&h, &s);
            try testing.expectEqual(rail, (try h.slider("Volume")).rect);
        }
    }
}

test "slider: placed at once and in a region it is drawn the same" {
    var a: Harness = undefined;
    var s1: Page = .{};
    try start(&a, &s1);
    defer a.deinit();
    var b: Harness = undefined;
    var s2: Page = .{ .flexible = true };
    try start(&b, &s2);
    defer b.deinit();
    try testing.expectEqual((try a.slider("Volume")).rect, (try b.slider("Volume")).rect);
    try testing.expectEqualSlices(u32, a.pixels, b.pixels);
}

test "slider: a drag allocates nothing, redraws only the slider, and then the window sleeps" {
    for (layouts) |flexible| {
        var failing = testing.FailingAllocator.init(testing.allocator, .{});
        var h: Harness = undefined;
        try h.init(failing.allocator(), .{ .size = .{ 420, 200 }, .check_every_frame = false });
        defer h.deinit();
        var s: Page = .{ .flexible = flexible };
        _ = try h.settle(Page.view, &s);
        const from = try point(&h, "Volume", 0);
        const to = try point(&h, "Volume", 1);
        h.move(from[0], from[1]);
        h.press(from[0], from[1]);
        // The same way twice: the first time the digits are new.
        var marks: [2]usize = undefined;
        for (0..22) |n| {
            const i = n % 11;
            if (n == 11) {
                marks = .{ failing.alloc_index, failing.resize_index };
                h.forget();
            }
            h.advance(8 * ms);
            h.move(to[0] - @as(f32, @floatFromInt(i)) * 14, from[1] + 50);
            _ = try h.frame(Page.view, &s);
        }
        try testing.expectEqual(marks[0], failing.alloc_index);
        try testing.expectEqual(marks[1], failing.resize_index);
        try h.expectFullRedraw();
        const n = try h.slider("Volume");
        for (h.damage_total.items()) |r| {
            try testing.expect(r.y0 >= @as(i32, @intFromFloat(n.rect.y)) and r.y1 <= @as(i32, @intFromFloat(n.rect.bottom())));
        }
        h.release(to[0], to[1]);
        _ = try h.settle(Page.view, &s);
        try testing.expect(!h.ui.needsFrame() and h.ui.deadline() == null);
    }
}

test "slider: numbers and words that make no sense draw something and break nothing" {
    const inf = std.math.inf(f32);
    const nan = std.math.nan(f32);
    const Odd = struct {
        v: f32,
        o: root.SliderOptions,
        fn silly(buf: []u8, v: f32) []const u8 {
            return if (v > 0.5) buf[0..0] else "no value at all, and at great length";
        }
        fn view(ui: *Ui, s: *@This()) void {
            _ = ui.slider("Odd", &s.v, s.o);
        }
    };
    for ([_]f32{ 0, 1, -1, 0.5, nan, inf, -inf, 3.4e38 }) |v| for ([_][2]f32{ .{ 0, 1 }, .{ 1, 0 }, .{ nan, 1 }, .{ -inf, inf }, .{ -3.4e38, 3.4e38 }, .{ 2, 2 } }) |ends| for ([_]?*const slider.Words{ null, slider.percent, slider.whole, Odd.silly }) |show| {
        var h: Harness = undefined;
        try h.init(testing.allocator, .{ .size = .{ 260, 60 }, .motion = false });
        defer h.deinit();
        var s: Odd = .{ .v = v, .o = .{ .min = ends[0], .max = ends[1], .show = show, .step = if (v == 1) nan else null } };
        _ = try h.settle(Odd.view, &s);
        try h.slide("Odd", 0.7);
        h.tap(.left, .{});
        _ = try h.settle(Odd.view, &s);
        const n = try h.slider("Odd");
        try testing.expect(n.fraction >= 0 and n.fraction <= 1);
    };
}

test "slider: the words of a value" {
    var buf: [slider.max_words]u8 = undefined;
    try testing.expectEqualStrings("0%", slider.percent(&buf, -0.001));
    try testing.expectEqualStrings("38%", slider.percent(&buf, 0.376));
    try testing.expectEqualStrings("100%", slider.percent(&buf, 1));
    try testing.expectEqualStrings("12", slider.whole(&buf, 12.4));
    try testing.expectEqualStrings("-3", slider.whole(&buf, -3));
}

const Pictures = struct {
    volume: f32 = 0.62,
    corner: f32 = 9,
    balance: f32 = 0,
    locked: f32 = 0.4,

    fn view(ui: *Ui, s: *Pictures) void {
        ui.column(.{ .pad = 16, .gap = 8 });
        defer ui.end();
        _ = ui.slider("Volume", &s.volume, .{ .show = slider.percent });
        _ = ui.slider("Corner size", &s.corner, .{ .max = 24, .step = 1, .show = slider.whole });
        _ = ui.slider("Balance", &s.balance, .{ .min = -1, .width = .grow });
        _ = ui.slider("Locked", &s.locked, .{ .show = slider.percent, .enabled = false });
        _ = ui.slider("Start", &s.locked, .{ .key = "start", .show_label = false, .min = 0.4 });
    }
};

test "slider: pictures in both themes: at rest, held, with the keyboard on it, disabled, at its end" {
    inline for (.{ "dark", "light" }) |name| {
        const theme = if (comptime std.mem.eql(u8, name, "dark")) root.Theme.dark else root.Theme.light;
        inline for (.{ .{ 120, "1x" }, .{ 150, "1.25x" }, .{ 180, "1.5x" }, .{ 240, "2x" } }) |scale| {
            var h: Harness = undefined;
            try h.init(testing.allocator, .{ .size = .{ 360, 248 }, .scale = .{ .per120 = scale[0] }, .theme = theme, .motion = false });
            defer h.deinit();
            var s: Pictures = .{};
            _ = try h.settle(Pictures.view, &s);
            const at = try point(&h, "Volume", s.volume);
            h.move(at[0], at[1]);
            h.press(at[0], at[1]);
            _ = try h.settle(Pictures.view, &s);
            h.tap(.tab, .{});
            _ = try h.settle(Pictures.view, &s);
            try testing.expect((try h.slider("Volume")).pressed and (try h.slider("Corner size")).focused);
            try h.expectGolden("ui-slider-" ++ name ++ "-" ++ scale[1]);
        }
    }
}

test "slider: with no thumb it is a bar that fills up, and is dragged and used with keys as ever" {
    for (layouts) |flexible| inline for (.{ "dark", "light" }) |name| {
        var theme = if (comptime std.mem.eql(u8, name, "dark")) root.Theme.dark else root.Theme.light;
        theme.slider_thumb = 0;
        theme.slider_rail = 20;
        var h: Harness = undefined;
        try h.init(testing.allocator, .{ .size = .{ 420, 140 }, .theme = theme, .motion = false });
        defer h.deinit();
        var s: Page = .{ .flexible = flexible, .volume = 0, .corner = 24 };
        _ = try h.settle(Page.view, &s);
        // Full, empty and half: each pixel of the bar is a different value, out to its ends.
        const n = try h.slider("Volume");
        h.move(n.rect.x + n.rect.w / 4, n.rect.y + n.rect.h / 2);
        h.press(n.rect.x + n.rect.w / 4, n.rect.y + n.rect.h / 2);
        _ = try h.settle(Page.view, &s);
        try testing.expectApproxEqAbs(@as(f32, 0.25), s.volume, 1e-4);
        h.release(n.rect.x + n.rect.w / 2, n.rect.y);
        _ = try h.settle(Page.view, &s);
        try testing.expectApproxEqAbs(@as(f32, 0.5), s.volume, 1e-4);
        h.tap(.tab, .{});
        h.tap(.left, .{});
        _ = try h.settle(Page.view, &s);
        try testing.expect(s.corner == 23 or s.volume < 0.5);
        if (!flexible) try h.expectGolden("ui-slider-bar-" ++ name);
    };
}

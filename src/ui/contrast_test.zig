//! Whether controls can be read and found in every state they pass through, measured on the pixels, at each scale and
//! in every theme. Ratios are WCAG 2's: 4.5 for letters, 3 for what tells a control or its state. It asks that only of
//! what stands still; here it is asked of what moves, too.

const std = @import("std");
const draw = @import("draw");
const root = @import("root.zig");

const testing = std.testing;
const Harness = root.testing.Harness;
const Theme = root.Theme;
const Ui = root.Ui;
const ms = std.time.ns_per_ms;

const themes = [_]Theme{ .dark, .light, Theme.dark.stronger(), Theme.light.stronger() };
const scales = [_]draw.Scale{ .one, .{ .per120 = 150 }, .{ .per120 = 180 }, .{ .per120 = 240 } };

fn ratio(a: u32, b: u32) f32 {
    return draw.color.contrast(draw.color.Premul.fromPixel(a).straight(), draw.color.Premul.fromPixel(b).straight());
}

/// Checks that `labels` (how they begin) read: every pixel a letter covers nearly whole is 4.5:1 or more from what is
/// there without letters. Where the edge of a selection on its way crosses a word it may be less: a line has a colour of
/// its own, so in at most two strips no wider than it. Not once it is `settled`.
fn read(h: *Harness, labels: []const []const u8, settled: bool) !void {
    const gpa = testing.allocator;
    const bare = try gpa.alloc(u32, h.pixels.len);
    defer gpa.free(bare);
    const mask = try gpa.alloc(u32, h.pixels.len);
    defer gpa.free(mask);
    @memset(bare, 0);
    @memset(mask, 0);
    var under: draw.Canvas = .init(bare, h.width, h.height, .xrgb8888, h.scale);
    draw.replayAll(&under, &h.ui.list, .{ .background = h.theme.background });
    var letters: draw.Canvas = .init(mask, h.width, h.height, .argb8888, h.scale);
    var done: [8]bool = @splat(false);
    for (h.ui.list.commands.items) |*cmd| if (cmd.* == .text) {
        const words = h.ui.list.textOf(&cmd.text);
        for (labels, 0..) |l, i| if (!done[i] and std.mem.startsWith(u8, words, l)) {
            done[i] = true; // Where a word is drawn in two inks, both lie on the same pixels.
            var run = cmd.text;
            run.color = .white;
            h.renderer.drawRun(&letters, &run, words);
        };
    };
    var pixels: usize = 0;
    var strips: usize = 0;
    var first: usize = 0;
    var last: ?usize = null;
    for (0..h.width) |x| for (0..h.height) |y| {
        const i = y * h.width + x;
        if (mask[i] >> 24 < 250) continue;
        pixels += 1;
        if (ratio(h.pixels[i], bare[i]) >= 4.5) continue;
        if (last == null or x > last.? + 2) {
            strips += 1;
            first = x;
        }
        last = x;
        try testing.expect(x - first <= @as(usize, @intFromFloat(@ceil(h.scale.factor()))) + 1);
    };
    try testing.expect(pixels > 50 and strips <= @as(usize, if (settled) 0 else 2));
}

const Settings = struct {
    blur: bool = true,
    follows: bool = false,
    panel: usize = 0,
    middle: bool = true,
    flexible: bool = false,

    fn view(ui: *Ui, s: *Settings) void {
        ui.column(.{ .pad = 12, .gap = 8 });
        defer ui.end();
        if (s.flexible) ui.flex(.{ .w = .grow, .gap = 8 });
        defer if (s.flexible) ui.end();
        _ = ui.toggle("Blur behind", &s.blur);
        _ = ui.segmented("Panel position", &s.panel, &.{ .{ .label = "Left" }, .{ .label = "Bottom", .enabled = s.middle }, .{ .label = "Right" } }, .{});
        _ = ui.toggle("Focus follows the mouse", &s.follows);
    }
};

test "both labels read while the selection slides from one to the other" {
    const times = [_]u64{ 0, 16, 24, 30, 31, 32, 40, 48, 64, 80, 96, 112, 128, 144, 160, 200 };
    const all = [_][]const u8{ "Left", "Bottom", "Right" };
    for (themes) |theme| for (scales) |scale| for ([_]bool{ false, true }) |flexible| {
        var h: Harness = undefined;
        var s: Settings = .{ .flexible = flexible };
        try h.init(testing.allocator, .{ .size = .{ 420, 160 }, .theme = theme, .scale = scale });
        defer h.deinit();
        _ = try h.settle(Settings.view, &s);
        try read(&h, &all, true);
        // To the next, to the last, and all the way back.
        for ([_][]const u8{ "Bottom", "Right", "Left" }) |to| {
            try h.clickChoice("Panel position", to);
            var last: u64 = 0;
            for (times) |at| {
                h.advance((at - last) * ms);
                last = at;
                _ = try h.frame(Settings.view, &s);
                try read(&h, &all, at >= 160);
            }
        }
        // Turned round on its way.
        for ([_][]const u8{ "Right", "Left", "Bottom", "Left" }, [_]u64{ 24, 31, 16, 200 }) |to, on| {
            try h.clickChoice("Panel position", to);
            _ = try h.frame(Settings.view, &s);
            try read(&h, &all, false);
            h.advance(on * ms);
            _ = try h.frame(Settings.view, &s);
            try read(&h, &all, on == 200);
        }
        // Over one that can't be picked, whose words may be quiet.
        s.middle = false;
        _ = try h.settle(Settings.view, &s);
        try h.clickChoice("Panel position", "Right");
        for (0..12) |_| {
            _ = try h.frame(Settings.view, &s);
            try read(&h, &.{ "Left", "Right" }, false);
            h.advance(16 * ms);
        }
        // Cut short, and at once.
        s = .{ .flexible = flexible };
        try h.resize(.{ 150, 160 });
        _ = try h.settle(Settings.view, &s);
        try h.clickChoice("Panel position", "Bottom");
        for (0..12) |_| {
            _ = try h.frame(Settings.view, &s);
            try read(&h, &.{ "L", "B", "R" }, false);
            h.advance(16 * ms);
        }
        h.ui.setMotion(false);
        try h.clickChoice("Panel position", "Right");
        _ = try h.frame(Settings.view, &s);
        try read(&h, &.{ "L", "B", "R" }, true);
    };
}

test "a switch's knob stands out from its track all the way, and the track from the window" {
    for (themes) |t| for (0..5) |hover| for (0..5) |press| {
        const shown: root.feel.Shown = .{ .hover = @as(f32, @floatFromInt(hover)) / 4, .press = @as(f32, @floatFromInt(press)) / 4 };
        for (0..201) |i| {
            const l = root.toggle.look(&t, true, @as(f32, @floatFromInt(i)) / 200, shown);
            try testing.expect(ratio(l.knob.pixel(), l.track.pixel()) >= 3);
            try testing.expect(ratio(l.border.pixel(), t.background.pixel()) >= 3);
        }
    };
}

test "a switch's knob is seen in every frame of a slide, turned round on its way too" {
    for (themes) |theme| for (scales) |scale| {
        var h: Harness = undefined;
        var s: Settings = .{};
        try h.init(testing.allocator, .{ .size = .{ 420, 160 }, .theme = theme, .scale = scale });
        defer h.deinit();
        _ = try h.settle(Settings.view, &s);
        const whole = (try h.toggle("Focus follows the mouse")).rect;
        const sw: [2]f32 = .{ whole.right() - theme.switch_size[0] / 2, whole.y + whole.h / 2 };
        const px = h.scale.factor();
        const y: usize = @intFromFloat(sw[1] * px);
        // On, off again halfway, on again near where the colours change, then to rest; the pointer comes and goes.
        for (0..60) |n| {
            switch (n) {
                0, 3, 5, 20, 24 => s.follows = !s.follows,
                8 => h.move(sw[0], sw[1]),
                22 => h.move(0, 0),
                else => {},
            }
            h.ui.refresh();
            _ = try h.frame(Settings.view, &s);
            h.advance(7 * ms);
            // Some 16 pixels in a row that the track at one of its ends is told from.
            const row = h.pixels[y * h.width ..][0..h.width];
            var most: f32 = 0;
            for ([_]f32{ sw[0] - 19, sw[0] + 19 }) |end| {
                var run: f32 = 0;
                for (row[@intFromFloat((sw[0] - 20) * px)..@intFromFloat((sw[0] + 20) * px)]) |c| {
                    run = if (ratio(c, row[@intFromFloat(end * px)]) >= 3) run + 1 else 0;
                    most = @max(most, run);
                }
            }
            try testing.expect(most >= 16 * px);
        }
    };
}

test "the picked choice stands out from its track without its colour" {
    for (themes) |theme| for (scales) |scale| {
        var h: Harness = undefined;
        var s: Settings = .{ .panel = 1 };
        try h.init(testing.allocator, .{ .size = .{ 420, 160 }, .theme = theme, .scale = scale });
        defer h.deinit();
        _ = try h.settle(Settings.view, &s);
        const at = (try h.choice("Panel position", "Bottom"));
        for (0..3) |step| {
            const c = at.center();
            if (step == 1) h.move(c[0], c[1]);
            if (step == 2) h.press(c[0], c[1]);
            _ = try h.settle(Settings.view, &s);
            const px = scale.factor();
            const row = h.pixels[@as(usize, @intFromFloat(c[1] * px)) * h.width ..][0..h.width];
            const track = row[@intFromFloat((at.rect.x + 1.5) * px)];
            try testing.expectEqual(theme.track.fill.pixel(), track);
            var least: f32 = 1;
            for (row[@intFromFloat(at.rect.x * px)..][0..@intFromFloat(6 * px)]) |p| least = @max(least, ratio(p, track));
            try testing.expect(least >= 3);
        }
    };
}

/// One control, `pad` from the window's edges, or in a clip that is exactly it.
const One = struct {
    what: enum { primary, normal, plain, toggle, segmented } = .normal,
    pad: f32 = 0,
    clip: bool = false,
    on: bool = false,
    pick: usize = 1,
    rect: draw.Rect = .{},

    fn view(ui: *Ui, s: *One) void {
        ui.column(.{ .pad = s.pad });
        defer ui.end();
        if (s.clip) ui.list.pushClip(s.rect) catch |e| return ui.fail(e);
        switch (s.what) {
            .toggle => _ = ui.toggle("On", &s.on),
            .segmented => _ = ui.segmented("Side", &s.pick, &.{ .{ .label = "Left" }, .{ .label = "Right" } }, .{ .show_label = false }),
            else => |k| _ = ui.button("OK", .{ .kind = switch (k) {
                .primary => .primary,
                .plain => .plain,
                else => .normal,
            } }),
        }
        if (s.clip) ui.list.popClip() catch |e| ui.fail(e);
    }
};

/// How much of the straight part of each side of `rect` has the ring: a line of its colour with something 3:1 away
/// from it right inside. 0 to 1, of the side that has least and the one that has most. `straight` is how much of the
/// left and right sides that is.
fn ringed(h: *Harness, rect: draw.Rect, straight: f32) [2]f32 {
    const px = h.scale.factor();
    const ring = h.theme.focus.pixel();
    const w: i32 = @intCast(h.width);
    var out: [2]f32 = .{ 1, 0 };
    for ([_][2]i32{ .{ 1, 0 }, .{ -1, 0 }, .{ 0, 1 }, .{ 0, -1 } }) |in| {
        const across = in[0] == 0;
        const long = if (across) rect.w else rect.h;
        // The middle: past the corners.
        const part: f32 = if (across) 0.4 else straight;
        const from: i32 = @intFromFloat(((if (across) rect.x else rect.y) + long * (1 - part) / 2) * px);
        const count: i32 = @intFromFloat(long * part * px);
        var has: f32 = 0;
        var n: i32 = 0;
        while (n < count) : (n += 1) {
            const edge: f32 = if (in[0] + in[1] > 0) (if (across) rect.y else rect.x) * px - 5 * px else (if (across) rect.bottom() else rect.right()) * px + 5 * px;
            var at: i32 = @intFromFloat(edge);
            var seen = false;
            for (0..@intFromFloat(12 * px)) |_| {
                defer at += in[0] + in[1];
                const x = if (across) from + n else at;
                const y = if (across) at else from + n;
                if (x < 0 or y < 0 or x >= w or y >= h.height) continue;
                const p = h.pixels[@intCast(y * w + x)];
                if (p == ring) seen = true else if (seen) {
                    if (ratio(p, ring) >= 3) has += 1;
                    break;
                }
            }
        }
        const share = has / @as(f32, @floatFromInt(count));
        out = .{ @min(out[0], share), @max(out[1], share) };
    }
    return out;
}

test "the focus ring is seen on all four sides, however little room there is, and only for the keyboard" {
    for (themes) |theme| for (scales) |scale| for (std.enums.values(@FieldType(One, "what"))) |what| for ([_]f32{ 0, 1, 2, 3, 4, 8 }) |pad| for ([_]bool{ false, true }) |clip| {
        var h: Harness = undefined;
        var s: One = .{ .what = what, .pad = pad };
        // The window ends where the control's padding does.
        try h.init(testing.allocator, .{ .size = .{ 300, 100 }, .theme = theme, .scale = scale, .motion = false });
        defer h.deinit();
        _ = try h.settle(One.view, &s);
        const role: root.Role = switch (what) {
            .toggle => .toggle,
            .segmented => .segmented,
            else => .button,
        };
        s.rect = h.ui.find(role, switch (what) {
            .toggle => "On",
            .segmented => "Side",
            else => "OK",
        }).?.rect;
        s.clip = clip;
        try h.resize(.{ @intFromFloat(@ceil(s.rect.right() + pad)), @intFromFloat(@ceil(s.rect.bottom() + pad)) });
        _ = try h.settle(One.view, &s);
        try testing.expectEqual(@as(f32, 0), ringed(&h, s.rect, 0.5)[1]);
        // A click gives it the focus without a ring, which shows once a key is pressed.
        h.move(s.rect.x + s.rect.w / 4, s.rect.y + s.rect.h / 2);
        h.press(s.rect.x + s.rect.w / 4, s.rect.y + s.rect.h / 2);
        h.release(s.rect.x + s.rect.w / 4, s.rect.y + s.rect.h / 2);
        _ = try h.settle(One.view, &s);
        try testing.expect(h.ui.focused() != null and !h.ui.focus_visible);
        try testing.expectEqual(@as(f32, 0), ringed(&h, s.rect, 0.5)[1]);
        _ = h.send(.pointer_leave);
        h.tap(.tab, .{});
        h.tap(.tab, .{ .shift = true });
        for ([_]bool{ true, false, true }) |here| {
            _ = h.send(.{ .window_focus = here });
            _ = try h.settle(One.view, &s);
            const at = h.ui.focused().?.rect;
            const size = theme.switch_size;
            // The track's corners begin 6 pixels from the middle.
            const straight: f32 = if (what == .segmented) 0.3 else 0.5;
            const got = if (what != .toggle) ringed(&h, at, straight) else ringed(&h, .{ .x = at.right() - size[0], .y = at.y + (at.h - size[1]) / 2, .w = size[0], .h = size[1] }, 0.1);
            if (here) try testing.expect(got[0] == 1) else try testing.expect(got[1] == 0);
        }
    };
}

test "a ring that has no room is drawn in what is seen of the control, and nowhere else" {
    for (scales) |scale| {
        var h: Harness = undefined;
        var s: One = .{ .pad = 20 };
        try h.init(testing.allocator, .{ .size = .{ 120, 80 }, .scale = scale, .motion = false });
        defer h.deinit();
        _ = try h.settle(One.view, &s);
        // Scrolled half out of a list: its left is cut away, and its bottom.
        const whole = (try h.button("OK")).rect;
        s.rect = .{ .x = whole.x + 10, .y = whole.y - 10, .w = whole.w, .h = whole.h };
        s.clip = true;
        h.ui.refresh();
        _ = try h.settle(One.view, &s);
        const before = try testing.allocator.dupe(u32, h.pixels);
        defer testing.allocator.free(before);
        h.tap(.tab, .{});
        _ = try h.settle(One.view, &s);
        const room = s.rect.snap(scale);
        for (h.pixels, before, 0..) |now, then, i| if (now != then) {
            const x: i32 = @intCast(i % h.width);
            const y: i32 = @intCast(i / h.width);
            try testing.expect(x >= room.x0 and x < room.x1 and y >= room.y0 and y < room.y1);
        };
        const seen: draw.Rect = .{ .x = s.rect.x, .y = whole.y, .w = whole.right() - s.rect.x, .h = s.rect.bottom() - whole.y };
        try testing.expectEqual(@as(f32, 1), ringed(&h, seen, 0.4)[0]);
    }
}

test "another theme is drawn whole in the next frame, one that differs in the background only too, and then it rests" {
    var h: Harness = undefined;
    var s: Settings = .{};
    try h.init(testing.allocator, .{ .size = .{ 420, 160 } });
    defer h.deinit();
    _ = try h.settle(Settings.view, &s);
    var other: Theme = .dark;
    other.background = .hex(0x101418);
    for ([_]*const Theme{ &other, .of(.{ .light = true }), .of(.{ .light = true, .strong = true }), .of(.{ .strong = true }), .of(.{}) }) |t| {
        h.ui.setTheme(t);
        try testing.expect(h.ui.needsFrame());
        const out = try h.frame(Settings.view, &s);
        try testing.expect(out.damage.items().len == 1);
        for ([_]usize{ 0, h.pixels.len - 1 }) |i| try testing.expectEqual(t.background.pixel(), h.pixels[i]);
        _ = try h.settle(Settings.view, &s);
        h.ui.setTheme(t);
        try testing.expect(!h.ui.needsFrame());
    }
}

test "pictures: the themes for more contrast" {
    for ([_]Theme{ Theme.dark.stronger(), Theme.light.stronger() }, [_][]const u8{ "ui-stronger-dark-1x", "ui-stronger-light-1x" }) |theme, file| {
        var h: Harness = undefined;
        var s: Strong = .{};
        try h.init(testing.allocator, .{ .size = .{ 420, 250 }, .theme = theme, .motion = false });
        defer h.deinit();
        _ = try h.settle(Strong.view, &s);
        h.tap(.tab, .{});
        _ = try h.settle(Strong.view, &s);
        try h.expectGolden(file);
    }
}

const Strong = struct {
    blur: bool = true,
    follows: bool = false,
    panel: usize = 1,

    fn view(ui: *Ui, s: *Strong) void {
        ui.column(.{ .pad = 16, .gap = 10 });
        defer ui.end();
        {
            ui.row(.{ .gap = 8 });
            defer ui.end();
            _ = ui.button("Save", .{ .kind = .primary });
            _ = ui.button("Open", .{});
            _ = ui.button("Cancel", .{ .kind = .plain });
            _ = ui.button("Delete", .{ .enabled = false });
        }
        _ = ui.toggle("Blur behind", &s.blur);
        _ = ui.toggle("Focus follows the mouse", &s.follows);
        _ = ui.segmented("Panel", &s.panel, &.{ .{ .label = "Left" }, .{ .label = "Bottom" }, .{ .label = "Right", .enabled = false } }, .{});
        _ = ui.segmented("Corners", &s.panel, &.{ .{ .label = "Round" }, .{ .label = "Square" } }, .{ .enabled = false });
    }
};

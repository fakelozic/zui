//! Words in one line (rich.zig has those that wrap).

const std = @import("std");
const draw = @import("draw");
const text = @import("text");
const Ui = @import("ui.zig").Ui;
const types = @import("types.zig");
const theme_mod = @import("theme.zig");
const flex_mod = @import("flex.zig");
const rich_mod = @import("rich.zig");
const layout = @import("layout.zig");

const Align = types.Align;

/// See `Ui.label`.
pub fn label(ui: *Ui, comptime fmt: []const u8, args: anytype) void {
    const limit = 256;
    var buf: [limit + 4]u8 = undefined; // Look ahead one code point at the byte limit.
    var w: std.Io.Writer = .fixed(&buf);
    w.print(fmt, args) catch {};
    const words = text.graphemePrefix(rich_mod.utf8Prefix(w.buffered()), limit);
    ui.line(ui.theme.body, ui.faces.body, ui.theme.text, words);
}

/// See `Ui.line`.
pub fn line(ui: *Ui, style: theme_mod.TextStyle, face: text.FaceId, color: draw.Color, words: []const u8) void {
    const ts: text.Style = .{ .face = face, .size = style.size };
    if (ui.flexible()) {
        // Kept whole until the region is placed; cut with "…" if it gets less than its width.
        const full = text.measure(ui.fonts, ts, words);
        const f = ui.fonts.get(face);
        const dots = @min(full, text.measure(ui.fonts, ts, text.ellipsis));
        const span = ui.region.copy(ui.gpa, words) orelse return ui.fail(error.OutOfMemory);
        const box: layout.Node = .{ .content = .{ .w = full, .min_w = dots, .h = f.lineHeight(style.size), .baseline = f.ascent(style.size) } };
        return flex_mod.record(ui, box, .{ .line = .{ .style = ts, .color = color, .bytes = span, .width = full } });
    }
    const most = ui.available();
    // Measured once: the same width places the line and, where it fits, draws it.
    const full = text.measure(ui.fonts, ts, words);
    const w = @min(full, most);
    const place_key = ui.placeKey();
    const r = ui.place(w, ui.fonts.get(face).lineHeight(style.size));
    ui.list.element(place_key) catch return ui.fail(error.OutOfMemory);
    _ = text.render.addMeasured(&ui.list, ui.fonts, ts, r.x, r.y, color, words, full, most) catch return ui.fail(error.OutOfMemory);
}

test "a formatted label keeps a whole cluster at the byte limit" {
    const harness = @import("testing.zig");
    const View = struct {
        fn view(ui: *Ui, words: []const u8) void {
            ui.label("{s}", .{words});
        }
    };
    var h: harness.Harness = undefined;
    try h.init(std.testing.allocator, .{ .size = .{ 1800, 40 } });
    defer h.deinit();
    const prefix: [255]u8 = @splat('i');
    const short = prefix[0..252];
    for ([_][2][]const u8{
        .{ prefix ++ "e", prefix ++ "e" },
        .{ prefix ++ "ex", prefix ++ "e" },
        .{ prefix ++ "e\u{301}xyz", &prefix },
        .{ prefix ++ "1\u{fe0f}\u{20e3}", &prefix },
        .{ short ++ "👋🏽!", short },
    }) |pair| {
        const out = try h.frame(View.view, pair[0]);
        try std.testing.expectEqual(@as(usize, 1), out.list.commands.items.len);
        try std.testing.expectEqualStrings(pair[1], out.list.textOf(&out.list.commands.items[0].text));
    }
}

test "a line measured once is placed, cut, drawn and damaged as one measured, then fitted" {
    const harness = @import("testing.zig");
    const fonts_mod = @import("fonts.zig");
    const Lines = struct {
        once: bool,
        n: usize,

        /// `line` in as many words: measured to place it, then fitted from the start to draw it.
        fn twice(ui: *Ui, style: theme_mod.TextStyle, words: []const u8) void {
            const ts: text.Style = .{ .face = ui.faces.body, .size = style.size };
            const most = ui.available();
            const key = ui.placeKey();
            const r = ui.place(@min(text.measure(ui.fonts, ts, words), most), ui.fonts.get(ts.face).lineHeight(ts.size));
            ui.list.element(key) catch return ui.fail(error.OutOfMemory);
            _ = text.addText(&ui.list, ui.fonts, ts, r.x, r.y, ui.theme.text, words, most) catch return ui.fail(error.OutOfMemory);
        }

        fn view(ui: *Ui, s: @This()) void {
            for ([_]Align{ .start, .center, .end }) |how| {
                ui.column(.{ .pad = 5, .gap = 3, .@"align" = how });
                defer ui.end();
                ui.row(.{ .gap = 4 });
                for ([_]usize{ 0, s.n }) |n| {
                    var buf: [64]u8 = undefined;
                    const words = std.mem.print(&buf, "AV To {d} “Wävy”", .{n}) catch unreachable;
                    if (s.once) ui.label("{s}", .{words}) else twice(ui, ui.theme.body, words);
                }
                ui.end();
                for ([_][]const u8{ "", "Notification settings", "Focus follows the mouse pointer" }) |words|
                    if (s.once) ui.heading(words) else twice(ui, ui.theme.heading, words);
            }
        }
    };
    var cut: usize = 0;
    var shown_whole: usize = 0;
    for ([_]u32{ 12, 60, 150, 190, 420 }) |width| for ([_]draw.Scale{ .one, .{ .per120 = 180 } }) |scale| {
        var fonts: text.Fonts = .{};
        _ = try fonts.addVariable(fonts_mod.inter_variable, &.{.wght(400)});
        var one: harness.Harness = undefined;
        try one.init(std.testing.allocator, .{ .size = .{ width, 330 }, .scale = scale, .fonts = &fonts });
        defer one.deinit();
        var two: harness.Harness = undefined;
        try two.init(std.testing.allocator, .{ .size = .{ width, 330 }, .scale = scale, .fonts = &fonts });
        defer two.deinit();
        // The text changes, then the weight under the same text, then it goes back.
        for ([_]usize{ 1, 1, 99, 99, 99, 1 }, [_]f32{ 400, 400, 400, 800, 400, 437 }) |n, weight| {
            try fonts.vary(0, &.{.wght(weight)});
            const a = try one.frame(Lines.view, Lines{ .once = true, .n = n });
            const b = try two.frame(Lines.view, Lines{ .once = false, .n = n });
            try std.testing.expectEqualSlices(draw.DeviceRect, b.damage.items(), a.damage.items());
            try std.testing.expectEqualSlices(u32, two.pixels, one.pixels);
            try std.testing.expectEqual(b.list.commands.items.len, a.list.commands.items.len);
            for (b.list.commands.items, a.list.commands.items) |*want, *got| {
                try std.testing.expectEqual(want.*, got.*);
                const words = a.list.textOf(&got.text);
                try std.testing.expectEqualStrings(b.list.textOf(&want.text), words);
                if (std.mem.endsWith(u8, words, text.ellipsis)) cut += 1 else shown_whole += 1;
            }
        }
    };
    try std.testing.expect(cut > 100 and shown_whole > 100);
}

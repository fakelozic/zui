//! Words in the layout: a line, and a paragraph that wraps.

const std = @import("std");
const draw = @import("draw");
const text = @import("text");
const Ui = @import("ui.zig").Ui;
const types = @import("types.zig");
const theme_mod = @import("theme.zig");
const flex_mod = @import("flex.zig");
const layout = @import("layout.zig");

const Align = types.Align;

/// A paragraph in any style (`Ui.paragraph`, `note`, `lines`).
pub fn wrapped(ui: *Ui, style: text.Style, color: draw.Color, comptime fmt: []const u8, args: anytype) void {
    const r = &ui.region;
    const span = formatInto(ui, types.max_paragraph, fmt, args) orelse return;
    const words = r.bytesOf(span);
    const face = ui.fonts.get(style.face);
    const lh = face.lineHeight(style.size);
    if (ui.flexible()) {
        const e = flex_mod.extent(ui.fonts, style, words);
        const box: layout.Node = .{ .w = .grow, .content = .{ .w = e[0], .min_w = e[1], .h = lh, .baseline = face.ascent(style.size) } };
        return flex_mod.record(ui, box, .{ .paragraph = .{ .style = style, .color = color, .bytes = span } });
    }
    // Not kept: drawn now, so the bytes go back once they are in the list.
    defer r.bytes.items.len = span.start;
    const most = ui.available();
    const n = flex_mod.wrapParagraph(ui.fonts, style, words, most, &r.wrapped);
    var widths: [flex_mod.max_lines]f32 = undefined;
    var widest: f32 = 0;
    for (r.wrapped[0..n], widths[0..n]) |ln, *w| {
        w.* = text.measure(ui.fonts, style, ln);
        widest = @max(widest, w.*);
    }
    const key = ui.placeKey();
    const rect = ui.place(@min(widest, most), @as(f32, @floatFromInt(@max(n, 1))) * lh);
    ui.list.element(key) catch return ui.fail(error.OutOfMemory);
    for (r.wrapped[0..n], widths[0..n], 0..) |ln, w, k| {
        flex_mod.addLine(ui, style, rect, rect.y + @as(f32, @floatFromInt(k)) * lh, color, ln, w, flex_mod.runsLeft(words, ln));
    }
}

/// Formats into the region's bytes, at most `limit`, whole clusters.
fn formatInto(ui: *Ui, limit: usize, comptime fmt: []const u8, args: anytype) ?flex_mod.Span {
    const r = &ui.region;
    // Four more bytes: the code point after the limit decides where the last cluster ends.
    r.bytes.ensureUnusedCapacity(ui.gpa, limit + 4) catch {
        ui.fail(error.OutOfMemory);
        return null;
    };
    var w: std.Io.Writer = .fixed(r.bytes.unusedCapacitySlice()[0 .. limit + 4]);
    w.print(fmt, args) catch {};
    const words = text.graphemePrefix(utf8Prefix(w.buffered()), limit);
    const start = r.bytes.items.len;
    r.bytes.items.len += words.len;
    return .{ .start = @intCast(start), .len = @intCast(words.len) };
}

/// See `Ui.label`.
pub fn label(ui: *Ui, comptime fmt: []const u8, args: anytype) void {
    const limit = 256;
    var buf: [limit + 4]u8 = undefined; // Look ahead one code point at the byte limit.
    var w: std.Io.Writer = .fixed(&buf);
    w.print(fmt, args) catch {};
    const words = text.graphemePrefix(utf8Prefix(w.buffered()), limit);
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

/// The longest prefix of `bytes` that doesn't end inside a UTF-8 character.
fn utf8Prefix(bytes: []const u8) []const u8 {
    var end = bytes.len;
    var back: usize = 0;
    while (end > 0 and back < 4) : (back += 1) {
        const b = bytes[end - 1];
        if (b & 0x80 == 0) return bytes[0..end]; // ASCII: complete
        if (b & 0xc0 == 0xc0) {
            // A lead byte: complete only if all its continuation bytes are there.
            const need: usize = if (b & 0xe0 == 0xc0) 2 else if (b & 0xf0 == 0xe0) 3 else 4;
            return if (bytes.len - (end - 1) >= need) bytes else bytes[0 .. end - 1];
        }
        end -= 1;
    }
    return bytes[0..end];
}

test "a formatted label cut at its buffer stays whole UTF-8" {
    try std.testing.expectEqualStrings("ab", utf8Prefix("ab"));
    try std.testing.expectEqualStrings("a", utf8Prefix("a\xc3"));
    try std.testing.expectEqualStrings("a\xc3\xa9", utf8Prefix("a\xc3\xa9"));
    try std.testing.expectEqualStrings("a", utf8Prefix("a\xe2\x80"));
    try std.testing.expectEqualStrings("", utf8Prefix(""));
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
                    const words = std.fmt.bufPrint(&buf, "AV To {d} “Wävy”", .{n}) catch unreachable;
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

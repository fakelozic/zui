//! Tests of emoji: which characters are one, their widths, drawing them through a replay, the cache of
//! painted pictures, the goldens, and the fuzz test for damaged colour fonts.
//!
//! The fonts are made by `testing/emoji_fonts.py`: some 30 of Noto's emoji, a few of them as small PNG files, and
//! squares painted with every kind of paint and blend mode the format has.

const std = @import("std");
const testing = std.testing;
const draw = @import("draw");
const os = @import("os");
const font_mod = @import("font.zig");
const layout = @import("layout.zig");
const face_mod = @import("face.zig");
const fonts_mod = @import("fonts.zig");
const pen_mod = @import("pen.zig");
const cache_mod = @import("cache.zig");
const render = @import("render.zig");
const colr = @import("colr.zig");
const emoji = @import("emoji.zig");

const Color = draw.Color;
const EmojiFont = emoji.EmojiFont;
const inter_medium = @embedFile("inter_medium");
const noto = @embedFile("testing/NotoEmoji-subset.ttf");
const strikes = @embedFile("testing/NotoStrikes-subset.ttf");
const paints = @embedFile("testing/ColorPaints.ttf");

const family = "👨\u{200d}👩\u{200d}👧";
const scotland = "🏴\u{e0067}\u{e0062}\u{e0073}\u{e0063}\u{e0074}\u{e007f}";

/// Inter with every letter as wide as the first: a monospace font.
var mono_bytes: [inter_medium.len]u8 = undefined;

fn monoFont() ![]const u8 {
    @memcpy(&mono_bytes, inter_medium);
    // hhea's last field: how many glyphs have a width of their own.
    const at = try @import("bytes.zig").table(&mono_bytes, "hhea") + 34;
    std.mem.writeInt(u16, mono_bytes[at..][0..2], 1, .big);
    return &mono_bytes;
}

/// What pens make of `words`: "E" for a picture and "t" for a letter, with how many bytes each is.
fn pieces(fonts: *const fonts_mod.Fonts, words: []const u8, buf: []u8) ![]const u8 {
    var w: std.Io.Writer = .fixed(buf);
    var pen: pen_mod.Pen = .init(fonts, .{ .size = 14 }, words);
    var at: usize = 0;
    var start: usize = 0;
    while (pen.next()) |p| {
        // A mark on a letter shares its bytes.
        if (p.char.end == at and p.char.start == start and at > 0) continue;
        try testing.expectEqual(at, p.char.start);
        start = at;
        at = p.char.end;
        try w.print("{s}{s}{d}", .{ if (w.end > 0) " " else "", if (p.emoji) "E" else "t", p.char.end - p.char.start });
    }
    try testing.expectEqual(words.len, at);
    return w.buffered();
}

test "emoji: which characters are one picture, and what stays text" {
    var font: EmojiFont = .init(noto);
    var fonts: fonts_mod.Fonts = .{};
    _ = try fonts.add(inter_medium);
    fonts.emoji = &font;
    // The premises: Inter has a letter for these, and none for those.
    for ([_]u21{ '©', '™', '❤' }) |c| try testing.expect(fonts.get(0).letter(c).glyph != 0);
    for ([_]u21{ '☠', '✌', '😀' }) |c| try testing.expectEqual(0, fonts.get(0).letter(c).glyph);
    for ([_][2][]const u8{
        .{ "a😀b", "t1 E4 t1" },
        .{ "😀😂", "E4 E4" },
        // Letters stay letters, whatever Unicode says they could be.
        .{ "1#*", "t1 t1 t1" },
        .{ "©®™", "t2 t2 t3" },
        .{ "1 \u{20e3}", "t1 t1 t3" },
        // A character that is text by itself, and with each of the selectors.
        .{ "❤", "t3" },
        .{ "❤\u{fe0f}", "E6" },
        .{ "❤\u{fe0e}", "t3 t3" },
        // Inter has no letter for these: better a picture than a box.
        .{ "☠", "E3" },
        .{ "☠\u{fe0e}", "E3 t3" },
        .{ "😀\u{fe0f}", "E7" },
        // Keycaps, with the selector and without it. A selector alone changes nothing.
        .{ "1\u{fe0f}\u{20e3}", "E7" },
        .{ "#\u{20e3}", "E4" },
        .{ "1\u{fe0f}", "t1 t3" },
        .{ "2\u{fe0f}\u{20e3}", "t1 t3 t3" },
        // Skin tones.
        .{ "👍🏽", "E8" },
        .{ "👍🏿👍", "E8 E4" },
        .{ "✌🏽", "E7" },
        // A tone the font hasn't got for this one is a picture of its own.
        .{ "🔥🏽", "E4 E4" },
        // Joined ones.
        .{ family, "E18" },
        .{ "👩\u{200d}🔬", "E11" },
        .{ "👩🏽\u{200d}🚀", "E15" },
        .{ "🏃🏿\u{200d}♂\u{fe0f}", "E17" },
        .{ "🏃🏿\u{200d}♂", "E14" },
        .{ "🏳\u{fe0f}\u{200d}🌈", "E14" },
        // One no font has: its parts, side by side, and those that are text by themselves too.
        .{ "👧\u{200d}👧\u{200d}👨", "E4 t3 E4 t3 E4" },
        .{ "🍕\u{200d}❤", "E4 t3 E3" },
        // Flags take letters two by two, and a pair that is no flag is its letters.
        .{ "🇫🇷", "E8" },
        .{ "🇫🇷🇩🇪", "E8 E8" },
        .{ "🇫🇷🇩", "E8 E4" },
        .{ "🇫🇩", "E4 E4" },
        .{ scotland, "E28" },
        .{ "🏴\u{e0067}\u{e0062}\u{e007f}", "E4 t4 t4 t4" },
        // The font has none: what it was without one.
        .{ "🦊", "t4" },
        .{ "🦊\u{200d}😀", "t4 t3 E4" },
        // Cut off or damaged.
        .{ "👩\u{200d}", "E4 t3" },
        .{ "👩\u{200d}\xf0", "E4 t3 t1" },
        .{ "\u{fe0f}\u{200d}\u{1f3fd}", "t3 t3 E4" },
        // An accent on a letter before one.
        .{ "e\u{301}😀", "t3 E4" },
    }) |case| {
        var buf: [128]u8 = undefined;
        testing.expectEqualStrings(case[1], pieces(&fonts, case[0], &buf) catch |err| return err) catch |err| {
            std.debug.print("in \"{s}\"\n", .{case[0]});
            return err;
        };
        // And the same once it is remembered.
        try testing.expectEqualStrings(case[1], try pieces(&fonts, case[0], &buf));
    }
}

test "emoji: any order of the characters that make them is read whole, in pieces that are never empty" {
    var font: EmojiFont = .init(noto);
    var fonts: fonts_mod.Fonts = .{};
    _ = try fonts.add(inter_medium);
    fonts.emoji = &font;
    const some = [_][]const u8{ "😀", "❤", "👩", "👨", "👧", "🏴", "🏳", "🌈", "1", "#", "a", " ", "🇫", "🇷", "🇩", "\u{200d}", "\u{200d}", "\u{fe0f}", "\u{fe0e}", "\u{20e3}", "🏽", "🏿", "\u{e0067}", "\u{e0062}", "\u{e007f}", "♂", "\u{301}", "\xf0\x9f" };
    var prng: std.Random.DefaultPrng = .init(20261223);
    const rnd = prng.random();
    for (0..3000) |_| {
        var words: [160]u8 = undefined;
        var len: usize = 0;
        for (0..1 + rnd.uintLessThan(usize, 30)) |_| {
            const s = some[rnd.uintLessThan(usize, some.len)];
            @memcpy(words[len..][0..s.len], s);
            len += s.len;
        }
        var buf: [1024]u8 = undefined;
        // Checks that each piece starts where the one before it ended.
        _ = try pieces(&fonts, words[0..len], &buf);
        // A cut is never inside one, and what is before it is as wide as it was.
        const whole = layout.measure(&fonts, .{ .size = 14 }, words[0..len]);
        const cut = layout.fit(&fonts, .{ .size = 14 }, words[0..len], whole * 0.6);
        try testing.expect(cut.width <= whole * 0.6 + 0.01 or cut.text.len == 0);
    }
}

test "emoji: widths, cuts and lines take each as one" {
    var font: EmojiFont = .init(noto);
    var fonts: fonts_mod.Fonts = .{};
    _ = try fonts.add(inter_medium);
    fonts.emoji = &font;
    const style: face_mod.Style = .{ .size = 20 };
    const one = layout.measure(&fonts, style, "😀");
    try testing.expect(one > 20 and one < 30);
    for ([_][]const u8{ family, "👍🏽", "🇫🇷", scotland, "1\u{fe0f}\u{20e3}", "❤\u{fe0f}" }) |s|
        try testing.expectApproxEqAbs(one, layout.measure(&fonts, style, s), 0.01);
    const a = layout.measure(&fonts, style, "a");
    try testing.expectApproxEqAbs(2 * a + one, layout.measure(&fonts, style, "a" ++ family ++ "a"), 0.01);
    // Spacing goes after each, once.
    try testing.expectApproxEqAbs(2 * (one + 3), layout.measure(&fonts, .{ .size = 20, .spacing = 3 }, family ++ scotland), 0.01);

    // Three, in room for two and a "…".
    const dots = layout.measure(&fonts, style, layout.ellipsis);
    const cut = layout.fit(&fonts, style, family ++ family ++ family, 2.1 * one + dots);
    try testing.expectEqualStrings(family ++ family, cut.text);
    try testing.expect(cut.cut);

    // A word of them too long for a line is broken between two.
    var lines: [4][]const u8 = undefined;
    const got = layout.wrap(&fonts, style, family ++ family ++ family ++ " 😀", 2.5 * one, &lines);
    try testing.expectEqual(2, got);
    try testing.expectEqualStrings(family ++ family, lines[0]);
    try testing.expectEqualStrings(family ++ " 😀", lines[1]);
}

test "emoji: two cells of a monospace font, and never outside the line's box" {
    var font: EmojiFont = .init(noto);
    const f = font.open().?;
    var fonts: fonts_mod.Fonts = .{};
    _ = try fonts.add(inter_medium);
    _ = try fonts.add(try monoFont());
    fonts.emoji = &font;
    for ([_]face_mod.FaceId{ 0, 1 }) |id| for ([_]f32{ 9, 13, 16, 40 }) |size| {
        const face = fonts.get(id);
        const glyph = f.find(face, "😀", .{ .code = 0x1f600, .start = 0, .end = 4 }, false).?.glyph;
        const place = f.place(face, size, glyph);
        const em = f.font.units_per_em;
        const above = f.font.ascender / em * place.size - place.down;
        const below = -f.font.descender / em * place.size + place.down;
        try testing.expect(above <= face.ascent(size) + 0.001);
        try testing.expect(above + below <= face.lineHeight(size) + 0.001);
        const wide = f.font.advance(glyph) / em * place.size;
        try testing.expect(place.left >= -0.001 and place.left + wide <= place.advance + 0.001);
        if (id == 1) {
            const cells = layout.measure(&fonts, .{ .face = 1, .size = size }, "MM");
            try testing.expectApproxEqAbs(cells, layout.measure(&fonts, .{ .face = 1, .size = size }, "😀"), 0.001);
            try testing.expectApproxEqAbs(cells, layout.measure(&fonts, .{ .face = 1, .size = size }, scotland), 0.001);
        }
    };
}

test "emoji: a glyph's x is where its cells start, so a line may be drawn in parts" {
    var font: EmojiFont = .init(noto);
    var fonts: fonts_mod.Fonts = .{};
    _ = try fonts.add(try monoFont());
    fonts.emoji = &font;
    const style: face_mod.Style = .{ .size = 20 };
    const words = "ab😀" ++ family ++ "c";
    // A cell wide enough that a picture in two of them has room beside it.
    const place = font.open().?.place(fonts.get(0), 20, font.open().?.font.glyphIndex(0x1f600));
    try testing.expect(place.left > 0);
    const cell = layout.measure(&fonts, style, "a");
    var pen: pen_mod.Pen = .init(&fonts, style, words);
    var cache: cache_mod.GlyphCache = try .init(testing.allocator, .{});
    defer cache.deinit();
    var r: render.Renderer = .{ .fonts = &fonts, .cache = &cache };
    var whole: [240 * 40]u32 = @splat(0);
    var parts: [240 * 40]u32 = @splat(0);
    var a: draw.Canvas = .init(&whole, 240, 40, .argb8888, .one);
    var b: draw.Canvas = .init(&parts, 240, 40, .argb8888, .one);
    _ = r.drawText(&a, style, 3, 5, .white, words, null);
    for ([_]f32{ 0, 1, 2, 4, 6 }) |cells| {
        const p = pen.next().?;
        try testing.expectApproxEqAbs(cells * cell, p.x, 0.001);
        _ = r.drawText(&b, style, 3 + p.x, 5, .white, words[p.char.start..p.char.end], null);
    }
    try testing.expectEqualSlices(u32, &whole, &parts);
}

test "emoji: ink is where the picture is" {
    var font: EmojiFont = .init(noto);
    var fonts: fonts_mod.Fonts = .{};
    _ = try fonts.add(inter_medium);
    fonts.emoji = &font;
    const style: face_mod.Style = .{ .size = 100 };
    const alone = layout.ink(&fonts, style, "😀").?;
    const wide = layout.measure(&fonts, style, "😀");
    try testing.expect(alone.left > 0 and alone.right < wide and alone.right - alone.left > 80);
    try testing.expect(alone.top < -60 and alone.bottom > 0 and alone.bottom < 40);
    const after = layout.ink(&fonts, style, "H😀").?;
    try testing.expectApproxEqAbs(alone.right + layout.measure(&fonts, style, "H"), after.right, 0.01);
}

// ── The font: found late, damaged, or not one ───────────────────────────────────────────────

var asked: std.atomic.Value(usize) = .init(0);

fn askNoto() ?[]const u8 {
    _ = asked.fetchAdd(1, .monotonic);
    return noto;
}

test "emoji: nothing is looked for until there is one, and then once, whatever thread meets it" {
    var font: EmojiFont = .{ .data = null, .ask = askNoto };
    var fonts: fonts_mod.Fonts = .{};
    _ = try fonts.add(inter_medium);
    fonts.emoji = &font;
    asked.store(0, .monotonic);
    for ([_][]const u8{ "Hafen 12:07", "“Möwe” – 5 × 3 → 15 © …", "日本語", "1 # *", "e\u{301}", "©™ ❤ “5”…", "❤ – 3\u{301}", "ก็ x\u{200d}y" }) |s|
        _ = layout.measure(&fonts, .{ .size = 13 }, s);
    try testing.expectEqual(0, asked.load(.monotonic));
    const Meet = struct {
        fn run(f: *const fonts_mod.Fonts, out: *f32) void {
            out.* = layout.measure(f, .{ .size = 13 }, "a " ++ family);
        }
    };
    var threads: [4]std.Thread = undefined;
    var widths: [4]f32 = undefined;
    for (&threads, &widths) |*t, *w| t.* = try .spawn(.{}, Meet.run, .{ &fonts, w });
    for (threads) |t| t.join();
    try testing.expectEqual(1, asked.load(.monotonic));
    for (widths) |w| try testing.expectEqual(widths[0], w);
}

fn askNothing() ?[]const u8 {
    _ = asked.fetchAdd(1, .monotonic);
    return null;
}

test "emoji: with no font to use, all is as if none was asked for" {
    var none: fonts_mod.Fonts = .{};
    _ = try none.add(inter_medium);
    const words = "a 😀 " ++ family ++ " 1\u{fe0f}\u{20e3} ❤\u{fe0f}";
    var buf: [128]u8 = undefined;
    var want_buf: [128]u8 = undefined;
    const want = try pieces(&none, words, &want_buf);
    asked.store(0, .monotonic);
    var bad = [_]EmojiFont{
        .{ .data = null, .ask = askNothing },
        .init(""),
        .init("not a font at all, but long enough to look at"),
        // No pictures in it.
        .init(inter_medium),
        .init(noto[0 .. noto.len / 2]),
    };
    for (&bad) |*b| {
        var fonts = none;
        fonts.emoji = b;
        for (0..2) |_| try testing.expectEqualStrings(want, try pieces(&fonts, words, &buf));
        try testing.expectEqual(layout.measure(&none, .{ .size = 13 }, words), layout.measure(&fonts, .{ .size = 13 }, words));
    }
    try testing.expectEqual(1, asked.load(.monotonic));
    try testing.expect(EmojiFont.usable(noto) and EmojiFont.usable(strikes) and !EmojiFont.usable(inter_medium));
}

test "emoji: a font of small pictures has the same ones, in the same places" {
    var fonts: [2]fonts_mod.Fonts = @splat(.{});
    var font = [_]EmojiFont{ .init(noto), .init(strikes) };
    for (&fonts, &font) |*f, *e| {
        _ = try f.add(inter_medium);
        f.emoji = e;
    }
    // It has no outlines, so it is no font for letters.
    try testing.expectError(error.BadFont, font_mod.Font.init(strikes));
    var buf: [2][256]u8 = undefined;
    const words = "Hey 😀 ❤ ❤\u{fe0f} 👍🏽 👩\u{200d}👧 🇫🇷 1\u{fe0f}\u{20e3} 1";
    try testing.expectEqualStrings(try pieces(&fonts[0], words, &buf[0]), try pieces(&fonts[1], words, &buf[1]));
    var cache: cache_mod.GlyphCache = try .init(testing.allocator, .{});
    defer cache.deinit();
    for ([_]f32{ 11, 14, 28, 109, 160 }) |px| for ([_]u21{ '😀', '🔥', '🍕' }) |c| {
        var at: [2][4]f32 = undefined;
        var color: [2][4]f32 = undefined;
        for (&font, &at, &color) |*e, *a, *mean| {
            const f = e.open().?;
            const p = cache.picture(f, px, f.font.glyphIndex(c), .black).?;
            a.* = .{ @floatFromInt(p.left), @floatFromInt(p.top), @floatFromInt(p.left + @as(i32, @intCast(p.w))), @floatFromInt(p.top + @as(i32, @intCast(p.h))) };
            var sum: @Vector(4, f32) = @splat(0);
            for (p.pixels) |v| {
                const b: @Vector(4, u8) = @bitCast(v);
                // Premultiplied: no colour is brighter than it is solid.
                try testing.expect(@reduce(.Max, b) == b[3]);
                sum += @floatFromInt(b);
            }
            mean.* = sum / @as(@Vector(4, f32), @splat(px * px));
        }
        // Drawn by the same people twice, not to the pixel.
        for (at[0], at[1]) |a, b| try testing.expectApproxEqAbs(a, b, 1.5 + px * 0.04);
        for (color[0], color[1]) |a, b| try testing.expectApproxEqAbs(a, b, 14);
    };
}

// ── Drawing ─────────────────────────────────────────────────────────────────────────────────

fn scene(l: *draw.List, fonts: *const fonts_mod.Fonts, clock: []const u8) !void {
    l.reset();
    try l.element(1);
    _ = try render.addText(l, fonts, .{ .size = 20 }, 10, 6, Color.hex(0xf2f2f5), "Hey 😀 " ++ family ++ " 🇫🇷", null);
    try l.element(2);
    _ = try render.addText(l, fonts, .{ .size = 13 }, 10, 36, Color.hex(0xc8c8d0), "👍🏽 1\u{fe0f}\u{20e3} ❤\u{fe0f} ❤ then cut 🔥 off", 150);
    try l.element(3);
    _ = try render.addText(l, fonts, .{ .size = 13 }, 10, 56, Color.hex(0x7c9cff).withAlpha(0.6), clock, null);
}

test "emoji: damaged parts match a full redraw, and steady frames allocate nothing" {
    var counting: testing.FailingAllocator = .init(testing.allocator, .{});
    const gpa = counting.allocator();
    var font: EmojiFont = .init(noto);
    var fonts: fonts_mod.Fonts = .{};
    _ = try fonts.add(inter_medium);
    fonts.emoji = &font;
    var cache: cache_mod.GlyphCache = try .init(gpa, .{});
    defer cache.deinit();
    var renderer: render.Renderer = .{ .fonts = &fonts, .cache = &cache };
    var l: draw.List = .init(gpa);
    defer l.deinit();
    var d: draw.Damage = .init(gpa);
    defer d.deinit();
    const s: draw.Scale = .{ .per120 = 150 };
    const size = s.bufferSize(200, 84);
    const a_px = try testing.allocator.alloc(u32, size[0] * size[1]);
    defer testing.allocator.free(a_px);
    const b_px = try testing.allocator.alloc(u32, size[0] * size[1]);
    defer testing.allocator.free(b_px);
    var a: draw.Canvas = .init(a_px, size[0], size[1], .argb8888, s);
    var b: draw.Canvas = .init(b_px, size[0], size[1], .argb8888, s);
    const opts: draw.ReplayOptions = .{ .text = renderer.textRenderer() };
    const clocks = [_][]const u8{ "12:00 🔥", "12:01 🔥", "12:02 🎉", "12:03 🍕" };
    var at_ten: usize = 0;
    var painted: u64 = 0;
    for (0..21) |frame| {
        if (frame == 10) {
            at_ten = counting.allocations;
            painted = cache.pictures.painted;
        }
        try scene(&l, &fonts, clocks[frame % clocks.len]);
        const dirty = try d.compute(&l, s, size[0], size[1]);
        if (frame > 0) {
            try testing.expectEqual(1, dirty.len);
            try testing.expect(dirty.rects[0].height() < size[1] / 2);
        }
        draw.replay(&a, &l, dirty.items(), opts);
        draw.replayAll(&b, &l, opts);
        try testing.expectEqualSlices(u32, b_px, a_px);
    }
    try testing.expectEqual(at_ten, counting.allocations);
    try testing.expectEqual(painted, cache.pictures.painted);
}

test "emoji: a line without one has the same pixels with a font for them and without" {
    var font: EmojiFont = .init(noto);
    var fonts: fonts_mod.Fonts = .{};
    _ = try fonts.add(inter_medium);
    var px: [2][300 * 30]u32 = @splat(@splat(0));
    for (&px, 0..) |*p, i| {
        fonts.emoji = if (i == 0) null else &font;
        var cache: cache_mod.GlyphCache = try .init(testing.allocator, .{});
        defer cache.deinit();
        var r: render.Renderer = .{ .fonts = &fonts, .cache = &cache };
        var c: draw.Canvas = .init(p, 300, 30, .argb8888, .one);
        const words = "AV “Möwe” e\u{301} 12:07 © 5\u{fe0f} → ❤ a\u{200d}b";
        _ = r.drawText(&c, .{ .size = 15, .tabular = true }, 4.3, 5, .white, words, null);
        try testing.expectEqual(0, cache.pictures.entries.len + cache.pictures.block.len);
    }
    try testing.expectEqualSlices(u32, &px[0], &px[1]);
}

const Drawn = struct { px: [90 * 60]u32 = @splat(0) };

fn drawAt(r: *render.Renderer, baseline: f32, color: Color, moving: bool) Drawn {
    var out: Drawn = .{};
    var c: draw.Canvas = .init(&out.px, 90, 60, .argb8888, .{ .per120 = 180 });
    const run: draw.list.Text = .{ .bounds = .{ .w = 60, .h = 40 }, .x = 3.4, .baseline = baseline, .face = 0, .size = 16, .color = color, .moving = moving };
    r.drawRun(&c, &run, "g😀🇫🇷");
    return out;
}

test "emoji: the same pixels at any row, between rows, and paler with the text" {
    var font: EmojiFont = .init(noto);
    var fonts: fonts_mod.Fonts = .{};
    _ = try fonts.add(inter_medium);
    fonts.emoji = &font;
    var cache: cache_mod.GlyphCache = try .init(testing.allocator, .{});
    defer cache.deinit();
    var r: render.Renderer = .{ .fonts = &fonts, .cache = &cache };
    // 30 rows down is 20 logical pixels at 1.5×, and so on for each row.
    const top = drawAt(&r, 20, .white, false);
    for (1..12) |rows| {
        const there = drawAt(&r, 20 + @as(f32, @floatFromInt(rows)) / 1.5, .white, false);
        try testing.expectEqualSlices(u32, top.px[0 .. (60 - rows) * 90], there.px[rows * 90 ..]);
    }
    try testing.expectEqual(2, cache.pictures.painted);
    // Gliding a third of a pixel on: as much of it as before, and lower.
    const Weigh = struct {
        fn of(d: *const Drawn) [2]f64 {
            var sum: f64 = 0;
            var down: f64 = 0;
            for (d.px, 0..) |p, i| {
                const a: f64 = @floatFromInt(p >> 24);
                sum += a;
                down += a * @as(f64, @floatFromInt(i / 90));
            }
            return .{ sum, down / sum };
        }
    };
    const still = Weigh.of(&top);
    const glide = drawAt(&r, 20 + 0.5 / 1.5, .white, true);
    const moved = Weigh.of(&glide);
    try testing.expectApproxEqRel(still[0], moved[0], 0.01);
    try testing.expectApproxEqAbs(still[1] + 0.5, moved[1], 0.02);
    // Half as strong; another colour changes only the letter.
    const pale = drawAt(&r, 20, Color.white.withAlpha(0.5), false);
    try testing.expectApproxEqRel(still[0] / 2, Weigh.of(&pale)[0], 0.02);
    const red = drawAt(&r, 20, .hex(0xff0000), false);
    for (0..60) |y| try testing.expectEqualSlices(u32, top.px[y * 90 + 20 ..][0..70], red.px[y * 90 + 20 ..][0..70]);
    try testing.expectEqual(2, cache.pictures.painted);
}

test "emoji: threads draw from the cache only what is in it, and the same" {
    var font: EmojiFont = .init(noto);
    var fonts: fonts_mod.Fonts = .{};
    _ = try fonts.add(inter_medium);
    fonts.emoji = &font;
    var cache: cache_mod.GlyphCache = try .init(testing.allocator, .{});
    defer cache.deinit();
    var r: render.Renderer = .{ .fonts = &fonts, .cache = &cache };
    const words = "a😀 " ++ family;
    const run: draw.list.Text = .{ .bounds = .{ .w = 120, .h = 30 }, .x = 4.3, .baseline = 20, .face = 0, .size = 15, .color = .white };
    var want: [120 * 30]u32 = @splat(0);
    var got: [120 * 30]u32 = @splat(0);
    var a: draw.Canvas = .init(&want, 120, 30, .argb8888, .one);
    var b: draw.Canvas = .init(&got, 120, 30, .argb8888, .one);
    try testing.expect(!r.drawKnown(&b, &run, words));
    try testing.expectEqual(0, cache.pictures.count);
    r.drawRun(&a, &run, words);
    @memset(&got, 0);
    try testing.expect(r.drawKnown(&b, &run, words));
    try testing.expectEqualSlices(u32, &want, &got);
    try testing.expect(!r.drawKnown(&b, &run, words ++ "🔥"));

    // A screen of them, drawn by several threads and by one.
    var l: draw.List = .init(testing.allocator);
    defer l.deinit();
    try l.box(.{ .w = 500, .h = 400 }, .{ .fill = .hex(0x202630) }, null);
    for (0..20) |i| _ = try render.addText(&l, &fonts, .{ .size = 12 + @as(f32, @floatFromInt(i % 3)) }, 5, @floatFromInt(i * 19), .white, "Hafen 😀😂🔥 and " ++ family ++ " 🇫🇷🇩🇪 with 1\u{fe0f}\u{20e3}", null);
    var crew: os.Crew = .{};
    defer crew.deinit();
    crew.most = 3;
    crew.cores = 3;
    var one: cache_mod.GlyphCache = try .init(testing.allocator, .{});
    defer one.deinit();
    var plain: render.Renderer = .{ .fonts = &fonts, .cache = &one };
    const px = try testing.allocator.alloc(u32, 2 * 500 * 400);
    defer testing.allocator.free(px);
    @memset(px, 0);
    var first: draw.Canvas = .init(px[0 .. 500 * 400], 500, 400, .xrgb8888, .one);
    var second: draw.Canvas = .init(px[500 * 400 ..], 500, 400, .xrgb8888, .one);
    for (0..2) |_| {
        draw.replayAll(&first, &l, .{ .background = .black, .text = plain.textRenderer() });
        draw.replayAll(&second, &l, .{ .background = .black, .text = r.textRenderer(), .helpers = .of(&crew) });
        try testing.expectEqualSlices(u32, first.pixels, second.pixels);
    }
}

test "emoji: what can't be drawn is tried once, and threads that only look don't wait for it" {
    var font: EmojiFont = .init(noto);
    var fonts: fonts_mod.Fonts = .{};
    _ = try fonts.add(inter_medium);
    fonts.emoji = &font;
    const f = font.open().?;
    // Too big for the cache's sides: the letters and the emoji.
    var cache: cache_mod.GlyphCache = try .init(testing.allocator, .{ .max_side = 48 });
    defer cache.deinit();
    var r: render.Renderer = .{ .fonts = &fonts, .cache = &cache };
    var px: [200 * 100]u32 = @splat(0);
    var c: draw.Canvas = .init(&px, 200, 100, .argb8888, .one);
    const words = "W😀";
    const run: draw.list.Text = .{ .bounds = .{ .w = 200, .h = 100 }, .x = 0, .baseline = 90, .face = 0, .size = 90, .color = .white };
    try testing.expect(!r.drawKnown(&c, &run, words));
    r.drawRun(&c, &run, words);
    const tried = cache.rasterised;
    try testing.expect(r.drawKnown(&c, &run, words));
    r.drawRun(&c, &run, words);
    try testing.expectEqual(tried, cache.rasterised);
    try testing.expect(std.mem.allEqual(u32, &px, 0));
    // Nor is one the font hasn't got, one bigger than the cache may be, or one at no size.
    const smile = f.font.glyphIndex(0x1f600);
    for ([_]struct { f32, u16 }{ .{ 20, 0xffff }, .{ 200, smile }, .{ 5000, smile }, .{ 0, smile } }) |ask| {
        for (0..2) |_| try testing.expectEqual(null, cache.picture(f, ask[0], ask[1], .white));
        try testing.expectEqual(0, cache.pictures.find(f, ask[0], ask[1], .black).?.w);
    }
    try testing.expectEqual(0, cache.pictures.painted);
    try testing.expect(cache.picture(f, 20, smile, .white) != null);
    // More of them than the table holds push nothing out.
    for (0..20_000) |i| _ = cache.picture(f, 200 + @as(f32, @floatFromInt(i)) / 16, smile, .white);
    try testing.expect(cache.pictures.find(f, 20, smile, .white).?.w > 0);
    cache.clear();
    try testing.expectEqual(null, cache.pictures.find(f, 200, smile, .white));
}

// ── The cache of painted pictures ───────────────────────────────────────────────────────────

test "emoji: the cache keeps to its limit, and forgets what it must" {
    var font: EmojiFont = .init(noto);
    var fonts: fonts_mod.Fonts = .{};
    _ = try fonts.add(inter_medium);
    fonts.emoji = &font;
    const f = font.open().?;
    var cache: cache_mod.GlyphCache = try .init(testing.allocator, .{ .picture_bytes = 200_000 });
    defer cache.deinit();
    const smile = f.font.glyphIndex(0x1f600);
    const fire = f.font.glyphIndex(0x1f525);
    const first = cache.picture(f, 40, smile, .white).?;
    try testing.expect(first.w > 30 and first.h > 30 and first.pixels.len == first.w * first.h);
    const copy = try testing.allocator.dupe(u32, first.pixels);
    defer testing.allocator.free(copy);
    // The same one again, and a size too close to be another.
    _ = cache.picture(f, 40, smile, .black).?;
    _ = cache.picture(f, 40.01, smile, .white).?;
    try testing.expectEqual(1, cache.pictures.painted);
    for (0..60) |i| {
        try testing.expect(cache.picture(f, 40 + @as(f32, @floatFromInt(i)), fire, .white) != null);
        try testing.expect(cache.pictures.block.len * 4 <= 200_000);
    }
    // It went with the others, and comes back the same.
    try testing.expectEqual(null, cache.pictures.find(f, 40, smile, .white));
    try testing.expectEqualSlices(u32, copy, cache.picture(f, 40, smile, .white).?.pixels);
    // Too big for the cache, too big for a side, and no size at all: nothing.
    for ([_]f32{ 400, 3000, 1e30, 0, -1, std.math.nan(f32), std.math.inf(f32) }) |size|
        try testing.expectEqual(null, cache.picture(f, size, fire, .white));
    cache.clear();
    try testing.expectEqual(0, cache.pictures.count);
    // A character that isn't a picture.
    try testing.expectEqual(null, cache.picture(f, 40, 0xffff, .white));
}

test "emoji: when memory runs out they are left out, and come when there is some" {
    var font: EmojiFont = .init(noto);
    var fonts: fonts_mod.Fonts = .{};
    _ = try fonts.add(inter_medium);
    fonts.emoji = &font;
    var full: Drawn = undefined;
    for (0..64) |n| {
        var failing: testing.FailingAllocator = .init(testing.allocator, .{ .fail_index = n });
        var cache = cache_mod.GlyphCache.init(failing.allocator(), .{}) catch continue;
        defer cache.deinit();
        var r: render.Renderer = .{ .fonts = &fonts, .cache = &cache };
        _ = drawAt(&r, 20, .white, false);
        const had_enough = !failing.has_induced_failure;
        failing.fail_index = std.math.maxInt(usize);
        const then = drawAt(&r, 20, .white, false);
        if (n > 1) try testing.expectEqualSlices(u32, &full.px, &then.px);
        full = then;
        if (had_enough) return;
    }
    return error.TestUnexpectedResult;
}

// ── Pictures ────────────────────────────────────────────────────────────────────────────────

fn golden(name: []const u8, l: *const draw.List, r: *render.Renderer, w: u32, h: u32, s: draw.Scale) !void {
    const size = s.bufferSize(w, h);
    const px = try testing.allocator.alloc(u32, size[0] * size[1]);
    defer testing.allocator.free(px);
    var c: draw.Canvas = .init(px, size[0], size[1], .xrgb8888, s);
    draw.replayAll(&c, l, .{ .background = .black, .text = r.textRenderer() });
    try draw.golden.expect(testing.allocator, name, &c);
}

test "golden: emoji among letters at 1×, 1.5× and 2×" {
    var font: EmojiFont = .init(noto);
    var fonts: fonts_mod.Fonts = .{};
    _ = try fonts.add(inter_medium);
    _ = try fonts.add(try monoFont());
    fonts.emoji = &font;
    var cache: cache_mod.GlyphCache = try .init(testing.allocator, .{});
    defer cache.deinit();
    var r: render.Renderer = .{ .fonts = &fonts, .cache = &cache };
    var l: draw.List = .init(testing.allocator);
    defer l.deinit();
    try l.box(.{ .w = 300, .h = 150 }, .{ .fill = .hex(0x1b1b21) }, null);
    try l.box(.{ .w = 300, .h = 60 }, .{ .fill = .hex(0xf4f4f0) }, null);
    const dark: Color = .hex(0x22222a);
    const light: Color = .hex(0xe8e8ee);
    _ = try render.addText(&l, &fonts, .{ .size = 20 }, 8, 4, dark, "Pizza 🍕 at 8 😀😂🥹 " ++ family ++ " 🎉", null);
    _ = try render.addText(&l, &fonts, .{ .size = 13 }, 8, 34, dark, "👍👍🏽👍🏿 👩\u{200d}🔬👩🏽\u{200d}🚀🏃🏿\u{200d}♂\u{fe0f} 🇫🇷🇩🇪" ++ scotland ++ "🏳\u{fe0f}\u{200d}🌈 1\u{fe0f}\u{20e3}#\u{20e3} ❤ ❤\u{fe0f} ☀ ⚠", null);
    _ = try render.addText(&l, &fonts, .{ .size = 14 }, 8, 68, light, "Fades with its text 🔥🌊👓☠", null);
    _ = try render.addText(&l, &fonts, .{ .size = 14 }, 8, 88, light.withAlpha(0.4), "Fades with its text 🔥🌊👓☠", null);
    // Two cells each, and pairs the font has no picture for.
    _ = try render.addText(&l, &fonts, .{ .face = 1, .size = 12 }, 8, 110, light, "|MM|ii|MM|ii|MM|", null);
    _ = try render.addText(&l, &fonts, .{ .face = 1, .size = 12 }, 8, 126, light, "|😀|🇫🇩|👧\u{200d}👨|🔥|", 125);
    for ([_]struct { draw.Scale, []const u8 }{ .{ .one, "1x" }, .{ .{ .per120 = 180 }, "1.5x" }, .{ .whole(2), "2x" } }) |entry| {
        var name: [32]u8 = undefined;
        try golden(try std.fmt.bufPrint(&name, "text-emoji-{s}", .{entry[1]}), &l, &r, 300, 150, entry[0]);
    }
}

test "golden: emoji from a font of small pictures, smaller, as large as they are, and larger" {
    var font: EmojiFont = .init(strikes);
    var fonts: fonts_mod.Fonts = .{};
    _ = try fonts.add(inter_medium);
    fonts.emoji = &font;
    var cache: cache_mod.GlyphCache = try .init(testing.allocator, .{});
    defer cache.deinit();
    var r: render.Renderer = .{ .fonts = &fonts, .cache = &cache };
    var l: draw.List = .init(testing.allocator);
    defer l.deinit();
    try l.element(1);
    const words = "Hey 😀 ❤\u{fe0f} 👍🏽 🔥 🍕 🇫🇷 1\u{fe0f}\u{20e3}";
    var y: f32 = 6;
    for ([_]f32{ 13, 20, 32 }) |size| {
        _ = try render.addText(&l, &fonts, .{ .size = size }, 10, y, Color.hex(0xf2f2f5), words, null);
        y += size * 1.6;
    }
    _ = try render.addText(&l, &fonts, .{ .size = 109 }, 10, 116, .white, "😀", null);
    _ = try render.addText(&l, &fonts, .{ .size = 170 }, 160, 100, .white, "🔥", null);
    try golden("text-emoji-strikes", &l, &r, 400, 310, .one);
}

test "golden: every kind of paint and every blend mode" {
    var font: EmojiFont = .init(paints);
    var fonts: fonts_mod.Fonts = .{};
    _ = try fonts.add(inter_medium);
    fonts.emoji = &font;
    var cache: cache_mod.GlyphCache = try .init(testing.allocator, .{});
    defer cache.deinit();
    var r: render.Renderer = .{ .fonts = &fonts, .cache = &cache };
    var l: draw.List = .init(testing.allocator);
    defer l.deinit();
    try l.box(.{ .w = 480, .h = 400 }, .{ .fill = .white }, null);
    for (0..63) |i| {
        var word: [4]u8 = undefined;
        const n = try std.unicode.utf8Encode(@intCast(0x1f600 + i), &word);
        _ = try render.addText(&l, &fonts, .{ .size = 44 }, @floatFromInt(i % 9 * 53 + 4), @floatFromInt(i / 9 * 56 + 4), .hex(0x203a70), word[0..n], null);
    }
    try golden("text-emoji-paints", &l, &r, 480, 400, .one);
}

test "a picture that takes the text's colour is kept once for each, others once" {
    var font: EmojiFont = .init(paints);
    const f = font.open().?;
    var cache: cache_mod.GlyphCache = try .init(testing.allocator, .{});
    defer cache.deinit();
    const plain = f.font.glyphIndex(0x1f600);
    const inked = f.font.glyphIndex(0x1f600 + 31);
    for ([_]Color{ .white, .black, .hex(0xff0000), .white, Color.black.withAlpha(0.3) }) |c| {
        _ = cache.picture(f, 30, plain, c).?;
        _ = cache.picture(f, 30, inked, c).?;
    }
    try testing.expectEqual(1 + 3, cache.pictures.painted);
}

test "thousands of colours of one picture are found again, beside others" {
    var font: EmojiFont = .init(paints);
    const f = font.open().?;
    var cache: cache_mod.GlyphCache = try .init(testing.allocator, .{});
    defer cache.deinit();
    const plain = f.font.glyphIndex(0x1f600);
    const inked = f.font.glyphIndex(0x1f600 + 31);
    const n = 3000;
    for (0..2) |_| for (0..n) |i| {
        const c: Color = .hex(@intCast(i * 4099 & 0xffffff));
        _ = cache.picture(f, 8, inked, c).?;
        _ = cache.picture(f, 8, plain, c).?;
    };
    try testing.expectEqual(n + 1, cache.pictures.painted);
    // One more place says that it comes in colours.
    try testing.expectEqual(n + 2, cache.pictures.count);
}

/// The offset of the only place in `data` that holds `what`.
fn only(data: []const u8, what: []const u8) !usize {
    const at = std.mem.find(u8, data, what) orelse return error.TestUnexpectedResult;
    try testing.expectEqual(null, std.mem.findPos(u8, data, at + 1, what));
    return at;
}

test "a picture that holds itself ends" {
    var data = paints.*;
    const f: font_mod.Font = try .init(&data);
    const holder = f.glyphIndex(0x1f600 + 30);
    const held = f.glyphIndex(0x1f600);
    // PaintColrGlyph is a 11 and the glyph.
    const at = try only(&data, &.{ 11, @intCast(held >> 8), @truncate(held) });
    std.mem.writeInt(u16, data[at + 1 ..][0..2], holder, .big);
    var font: EmojiFont = .init(&data);
    var cache: cache_mod.GlyphCache = try .init(testing.allocator, .{});
    defer cache.deinit();
    // Each time round is moved on by a tenth, until it is outside or too deep.
    _ = cache.picture(font.open().?, 30, holder, .white);
    try testing.expect(cache.picture(font.open().?, 30, held, .white) != null);
}

test "a paint too deep to be painted is still counted as work" {
    // Found in a review (2026-12-23): in a font that runs in circles these are most of what there is.
    var data = paints.*;
    const f: font_mod.Font = try .init(&data);
    const c: colr.Colr = try .init(&data);
    const glyph = f.glyphIndex(0x1f600);
    // The glyph's own paint becomes "paint this glyph": one inside the other, until it is too deep.
    for (0..c.base_count) |i| {
        const rec = c.bases + 4 + i * 6;
        if (std.mem.readInt(u16, data[rec..][0..2], .big) != glyph) continue;
        const at = c.bases + std.mem.readInt(u32, data[rec + 2 ..][0..4], .big);
        data[at] = 11;
        std.mem.writeInt(u16, data[at + 1 ..][0..2], glyph, .big);
        break;
    } else return error.TestUnexpectedResult;
    var px: [16]u32 = undefined;
    var job: colr.Colr.Job = .{ .scale = 0.01, .left = 0, .top = 0, .w = 4, .h = 4 };
    try c.paint(testing.allocator, &f, glyph, &job, &px);
    // From 0 to 48 deep, and the one after them.
    try testing.expectEqual(50 * 60, job.work);
}

// ── Fuzzing ─────────────────────────────────────────────────────────────────────────────────

/// Passes memory on, and stops the program when more than a few pictures' worth is in use: a damaged
/// font must not make this ask for more.
const Guard = struct {
    used: usize = 0,
    peak: usize = 0,

    const most = 64 << 20;

    fn allocator(g: *Guard) std.mem.Allocator {
        return .{ .ptr = g, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free } };
    }
    fn count(g: *Guard, old: usize, new: usize) void {
        g.used = g.used - old + new;
        g.peak = @max(g.peak, g.used);
        if (g.used > most) @panic("a damaged font took too much memory");
    }
    fn alloc(ctx: *anyopaque, len: usize, a: std.mem.Alignment, ra: usize) ?[*]u8 {
        const g: *Guard = @ptrCast(@alignCast(ctx));
        g.count(0, len);
        return testing.allocator.rawAlloc(len, a, ra);
    }
    fn resize(ctx: *anyopaque, m: []u8, a: std.mem.Alignment, len: usize, ra: usize) bool {
        const g: *Guard = @ptrCast(@alignCast(ctx));
        if (!testing.allocator.rawResize(m, a, len, ra)) return false;
        g.count(m.len, len);
        return true;
    }
    fn remap(ctx: *anyopaque, m: []u8, a: std.mem.Alignment, len: usize, ra: usize) ?[*]u8 {
        const g: *Guard = @ptrCast(@alignCast(ctx));
        const p = testing.allocator.rawRemap(m, a, len, ra) orelse return null;
        g.count(m.len, len);
        return p;
    }
    fn free(ctx: *anyopaque, m: []u8, a: std.mem.Alignment, ra: usize) void {
        const g: *Guard = @ptrCast(@alignCast(ctx));
        g.count(m.len, 0);
        testing.allocator.rawFree(m, a, ra);
    }
};

var fuzz_font: [@max(noto.len, strikes.len, paints.len)]u8 = undefined;

/// Everything emoji do with a font: read it, find the sequences, measure, and paint some of it.
fn exercise(data: []const u8, glyphs: []const u16) !void {
    var guard: Guard = .{};
    var font: EmojiFont = .init(data);
    const f = font.open() orelse return;
    var fonts: fonts_mod.Fonts = .{};
    _ = try fonts.add(inter_medium);
    fonts.emoji = &font;
    const style: face_mod.Style = .{ .size = 12 };
    const words = "a😀 " ++ family ++ "🇫🇷" ++ scotland ++ "1\u{fe0f}\u{20e3}👩🏽\u{200d}🚀😎";
    _ = layout.measure(&fonts, style, words);
    _ = layout.ink(&fonts, style, words);
    var lines: [3][]const u8 = undefined;
    _ = layout.wrap(&fonts, style, words, 40, &lines);
    var cache: cache_mod.GlyphCache = try .init(guard.allocator(), .{ .picture_bytes = 1 << 20 });
    defer cache.deinit();
    var r: render.Renderer = .{ .fonts = &fonts, .cache = &cache };
    var px: [200 * 24]u32 = @splat(0);
    var c: draw.Canvas = .init(&px, 200, 24, .argb8888, .one);
    _ = r.drawText(&c, style, 2, 2, .white, words, null);
    for (glyphs) |g| _ = cache.picture(f, 24, g, .white);
}

fn mutate(rnd: std.Random, data: []u8) void {
    // Mostly in the tables that say what to paint, and near the start of them.
    const tags = [_]*const [4]u8{ "COLR", "COLR", "COLR", "CPAL", "GSUB", "cmap", "glyf", "loca", "CBLC", "CBLC", "CBDT" };
    for (0..1 + rnd.uintLessThan(usize, 12)) |_| {
        const table = @import("bytes.zig").table(data, tags[rnd.uintLessThan(usize, tags.len)]) catch 0;
        const reach: usize = switch (rnd.uintLessThan(u8, 3)) {
            0 => 64,
            1 => 2048,
            else => data.len,
        };
        const where = @min(table + rnd.uintLessThan(usize, reach), data.len - 1);
        data[where] = switch (rnd.uintLessThan(u8, 6)) {
            0 => 0,
            1 => 0xff,
            2 => 0x80,
            3 => 0x7f,
            // A kind of paint.
            4 => rnd.uintLessThan(u8, 34),
            else => rnd.int(u8),
        };
    }
}

test "fuzz: damaged emoji fonts never crash, hang or fill the memory (deterministic rounds)" {
    var prng: std.Random.DefaultPrng = .init(0x656d_6f6a);
    const rnd = prng.random();
    for (0..@import("build_options").fuzz_rounds) |i| {
        // The small one is the one where a hit counts.
        const from: []const u8 = if (i % 4 == 0) noto else if (i % 4 == 1) strikes else paints;
        const data = fuzz_font[0..from.len];
        @memcpy(data, from);
        mutate(rnd, data);
        const len = if (rnd.uintLessThan(u8, 8) == 0) rnd.uintLessThan(usize, data.len) else data.len;
        var glyphs: [6]u16 = undefined;
        for (&glyphs) |*g| g.* = rnd.uintLessThan(u16, 80);
        try exercise(data[0..len], &glyphs);
    }
}

fn fuzzOne(_: void, smith: *testing.Smith) anyerror!void {
    const data = fuzz_font[0..paints.len];
    @memcpy(data, paints);
    var n: usize = 0;
    while (n < 32 and !smith.eos()) : (n += 1) {
        const where = smith.value(u32) % data.len;
        data[where] = smith.value(u8);
    }
    var glyphs: [4]u16 = undefined;
    for (&glyphs) |*g| g.* = smith.value(u16) % 80;
    try exercise(data[0 .. data.len - smith.value(u16) % 512], &glyphs);
}

test "fuzz: emoji font tables (zig build test --fuzz)" {
    try testing.fuzz({}, fuzzOne, .{});
}

test "a glyph drawn by another, its own box moved out of the picture, paints nothing" {
    // Found in a review (2026-12-23): the box was empty but its left edge lay past the end of the last row.
    var data: [paints.len]u8 = undefined;
    @memcpy(&data, paints);
    const f = try font_mod.Font.init(&data);
    const c = try colr.Colr.init(&data);
    const p0 = f.glyphIndex(0x1f600);
    // p0, which has a box of its own, becomes one plain colour.
    var changed: usize = 0;
    for (0..c.base_count) |i| {
        const rec = c.bases + 4 + i * 6;
        if (std.mem.readInt(u16, data[rec..][0..2], .big) != p0) continue;
        const at = c.bases + std.mem.readInt(u32, data[rec + 2 ..][0..4], .big);
        data[at..][0..5].* = .{ 2, 0, 0, 0x40, 0 };
        changed += 1;
    }
    // Whoever draws p0 moved by (100, 100) moves it far to the right instead.
    for (4..data.len - 4) |i| if (data[i - 4] == 14 and std.mem.eql(u8, data[i..][0..4], &.{ 0, 100, 0, 100 })) {
        std.mem.writeInt(i16, data[i..][0..2], 1500, .big);
        std.mem.writeInt(i16, data[i + 2 ..][0..2], 0, .big);
        changed += 1;
    };
    try testing.expect(changed >= 2);
    var font: EmojiFont = .init(&data);
    var cache: cache_mod.GlyphCache = try .init(testing.allocator, .{});
    defer cache.deinit();
    for ([_]f32{ 14, 30, 64 }) |px| for (0..40) |k| {
        const glyph = f.glyphIndex(@intCast(0x1f600 + k));
        if (glyph != 0) _ = cache.picture(font.open().?, px, glyph, .white);
    };
}

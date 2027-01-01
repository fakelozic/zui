//! Whole characters in layout, from Unicode's own test file to the pixels: where text is cut, how a
//! letter and its marks are drawn, and that what is never drawn isn't.

const std = @import("std");
const draw = @import("draw");
const cache_mod = @import("cache.zig");
const layout = @import("layout.zig");
const chars_mod = @import("chars.zig");
const face_mod = @import("face.zig");
const fonts_mod = @import("fonts.zig");
const pen_mod = @import("pen.zig");
const render = @import("render.zig");
const tables = @import("unicode_tables.zig");
const unicode = @import("unicode.zig");

const testing = std.testing;
const Fonts = fonts_mod.Fonts;
const Style = face_mod.Style;

/// Inter Medium and Bold, and Inter Variable between two weights.
fn testFonts() !Fonts {
    var fonts: Fonts = .{};
    _ = try fonts.add(@embedFile("inter_medium"));
    _ = try fonts.add(@embedFile("inter_bold"));
    _ = try fonts.addVariable(@embedFile("inter_variable"), &.{ .wght(437), .opsz(19.5) });
    return fonts;
}

// ── Where clusters end ──────────────────────────────────────────────────────────────────────

test "every line of Unicode's GraphemeBreakTest.txt" {
    const file = @embedFile("testing/GraphemeBreakTest.txt");
    var lines = std.mem.splitScalar(u8, file, '\n');
    var tried: usize = 0;
    while (lines.next()) |whole| {
        const line = std.mem.trim(u8, whole[0 .. std.mem.findScalar(u8, whole, '#') orelse whole.len], " \t\r");
        if (line.len == 0) continue;
        tried += 1;
        var breaker: unicode.Breaker = .{};
        var parts = std.mem.tokenizeAny(u8, line, " \t");
        while (parts.next()) |sign| {
            const cut = std.mem.eql(u8, sign, "÷");
            try testing.expect(cut or std.mem.eql(u8, sign, "×"));
            const code = parts.next() orelse break;
            testing.expectEqual(cut, breaker.next(try std.fmt.parseInt(u21, code, 16))) catch |err| {
                std.debug.print("before U+{s} in {s}\n", .{ code, line });
                return err;
            };
        }
    }
    // The file says so itself: "# Lines: 853".
    try testing.expectEqual(@as(usize, 853), tried);
}

/// Where each cluster of `words` ends, in bytes.
fn ends(words: []const u8, out: []usize) []usize {
    var breaker: unicode.Breaker = .{};
    var chars: chars_mod.Chars = .{ .bytes = words };
    var n: usize = 0;
    while (chars.next()) |c| if (breaker.next(c.code) and c.start > 0) {
        out[n] = c.start;
        n += 1;
    };
    if (words.len > 0) {
        out[n] = words.len;
        n += 1;
    }
    return out[0..n];
}

test "clusters Unicode's file doesn't try: repeated joiners, long flags, marks on spaces" {
    // The ends are what the `\X` of Python's regex 2026.9.10 finds, not what zui does.
    const cases = [_]struct { []const u8, []const usize }{
        .{ "\u{1f469}\u{200d}\u{1f469}", &.{11} },
        .{ "\u{1f469}\u{200d}\u{200d}\u{1f469}", &.{ 10, 14 } },
        .{ "\u{1f469}\u{200d}\u{200d}\u{200d}\u{1f469}", &.{ 13, 17 } },
        .{ "\u{1f469}\u{200d}\u{301}\u{1f469}", &.{ 9, 13 } },
        .{ "\u{1f469}\u{200d}\u{301}\u{200d}\u{1f469}", &.{ 12, 16 } },
        .{ "\u{1f469}\u{fe0f}\u{200d}\u{1f469}\u{200d}\u{1f469}", &.{21} },
        .{ "a\u{200d}\u{1f469}", &.{ 4, 8 } },
        .{ "\u{1f1eb}\u{1f1f7}\u{1f1ef}\u{1f1f5}\u{1f1eb}", &.{ 8, 16, 20 } },
        .{ "A \u{301}B", &.{ 1, 4, 5 } },
        .{ "\u{600} B", &.{ 3, 4 } },
        .{ "1\u{fe0f}\u{20e3}2", &.{ 7, 8 } },
        .{ "\r\n\u{301}", &.{ 2, 4 } },
    };
    var buf: [16]usize = undefined;
    for (cases) |case| try testing.expectEqualSlices(usize, case[1], ends(case[0], &buf));
}

// ── Drawing ─────────────────────────────────────────────────────────────────────────────────

/// Writes `code` in its parts (NFD, for the marks zui joins).
fn apart(code: u21, out: []u8) !usize {
    for (tables.pairs) |pair| if (pair.whole == code) {
        const n = try apart(pair.base, out);
        return n + try std.unicode.utf8Encode(pair.mark, out[n..]);
    };
    return try std.unicode.utf8Encode(code, out);
}

test "a letter written with its marks apart is the letter: same glyph, place and width" {
    const fonts = try testFonts();
    for (0..fonts.count) |id| {
        const font = &fonts.get(@intCast(id)).font;
        var tried: usize = 0;
        for (tables.pairs) |pair| {
            if (font.glyphIndex(pair.whole) == 0) continue;
            tried += 1;
            // Between letters, so its kerning counts on both sides.
            var one: [16]u8 = undefined;
            var parts: [24]u8 = undefined;
            one[0] = 'T';
            parts[0] = 'T';
            var a = 1 + try std.unicode.utf8Encode(pair.whole, one[1..]);
            var b = 1 + try apart(pair.whole, parts[1..]);
            const end = b;
            one[a] = 'V';
            parts[b] = 'V';
            a += 1;
            b += 1;
            for ([_]Style{ .{}, .{ .size = 13.3, .spacing = -0.4, .tabular = true } }) |plain| {
                var style = plain;
                style.face = @intCast(id);
                var want: pen_mod.Pen = .init(&fonts, style, one[0..a]);
                var got: pen_mod.Pen = .init(&fonts, style, parts[0..b]);
                for (0..3) |i| {
                    const x = want.next().?;
                    const y = got.next().?;
                    try testing.expectEqual(x.glyph, y.glyph);
                    try testing.expectEqual(x.x, y.x);
                    try testing.expectEqual(x.char.code, y.char.code);
                    if (i == 1) {
                        // The glyph stands for all the bytes, the marks' too.
                        try testing.expectEqual(@as(usize, 1), y.char.start);
                        try testing.expectEqual(end, y.char.end);
                    }
                }
                try testing.expect(want.next() == null and got.next() == null);
                try testing.expectEqual(want.x, got.x);
            }
        }
        try testing.expect(tried > 700);
    }
}

test "a mark the font has no letter for stays a glyph of its own" {
    const fonts = try testFonts();
    const face = fonts.get(0);
    for ([_]struct { []const u8, u21, u21 }{ .{ "x\u{323}", 'x', 0x323 }, .{ "\u{430}\u{301}", 0x430, 0x301 }, .{ " \u{301}", ' ', 0x301 } }) |case| {
        var pen: pen_mod.Pen = .init(&fonts, .{}, case[0]);
        try testing.expectEqual(face.letter(case[1]).glyph, pen.next().?.glyph);
        try testing.expectEqual(face.letter(case[2]).glyph, pen.next().?.glyph);
        try testing.expect(pen.next() == null);
    }
}

const hidden = [_][]const u8{ "\u{ad}", "\u{34f}", "\u{61c}", "\u{200b}", "\u{200c}", "\u{200d}", "\u{200e}", "\u{202a}", "\u{2060}", "\u{2068}", "\u{feff}", "\u{fe0f}", "\u{3164}", "\u{e0067}" };

/// A small black canvas that text is drawn on, straight or through a draw list.
const Paper = struct {
    const w = 200;
    const h = 40;
    const Pixels = [w * h]u32;

    fonts: Fonts,
    cache: cache_mod.GlyphCache,

    fn init() !Paper {
        return .{ .fonts = try testFonts(), .cache = try .init(testing.allocator, .{}) };
    }

    fn deinit(p: *Paper) void {
        p.cache.deinit();
    }

    /// Draws `words` both ways, checks they agree to the pixel, and returns the width.
    fn paint(p: *Paper, px: *Pixels, scale: u32, style: Style, words: []const u8, max: ?f32) !f32 {
        var renderer: render.Renderer = .{ .fonts = &p.fonts, .cache = &p.cache };
        var canvas: draw.Canvas = .init(px, w, h, .xrgb8888, .{ .per120 = scale });
        @memset(px, 0xff000000);
        const width = renderer.drawText(&canvas, style, 8.3, 4.2, .white, words, max);
        var list: draw.List = .init(testing.allocator);
        defer list.deinit();
        try testing.expectEqual(width, try render.addText(&list, &p.fonts, style, 8.3, 4.2, .white, words, max));
        var replayed: Pixels = undefined;
        var other: draw.Canvas = .init(&replayed, w, h, .xrgb8888, .{ .per120 = scale });
        draw.replayAll(&other, &list, .{ .background = .black, .text = renderer.textRenderer() });
        try testing.expectEqualSlices(u32, px, &replayed);
        return width;
    }
};

test "the pixels don't tell a letter in parts, or hidden characters, from the plain text" {
    var paper: Paper = try .init();
    defer paper.deinit();
    const cases = [_][2][]const u8{
        .{ "Café noir, Hạ Tế", "Cafe\u{301} noir, Ha\u{323} Te\u{302}\u{301}" },
        .{ "ệ ǖ Й ά", "e\u{323}\u{302} u\u{308}\u{304} И\u{306} α\u{301}" },
        .{ "AVATAR To", "\u{feff}A\u{200d}V\u{ad}A\u{fe0f}T\u{2060}A\u{200b}R \u{2068}T\u{200e}o\u{2069}" },
    };
    var want: Paper.Pixels = undefined;
    var got: Paper.Pixels = undefined;
    for (cases) |case| for ([_]u32{ 120, 150, 180 }) |scale| for (0..paper.fonts.count) |id| {
        const style: Style = .{ .face = @intCast(id), .size = 15, .spacing = 0.2 };
        // Whole, and cut to "…" at some widths.
        for ([_]?f32{ null, 70, 40.5, 17 }) |max| {
            const width = try paper.paint(&want, scale, style, case[0], max);
            try testing.expectEqual(width, try paper.paint(&got, scale, style, case[1], max));
            try testing.expectEqualSlices(u32, &want, &got);
        }
        var ink: usize = 0;
        for (want) |v| ink += @intFromBool(v != 0xff000000);
        try testing.expect(ink > 0);
    };
}

test "a character that is never drawn has no width and no ink, with letter spacing too" {
    var paper: Paper = try .init();
    defer paper.deinit();
    var px: Paper.Pixels = undefined;
    for (hidden) |words| {
        try testing.expectEqual(@as(f32, 0), try paper.paint(&px, 120, .{ .size = 16, .spacing = 2 }, words, null));
        try testing.expect(std.mem.allEqual(u32, &px, 0xff000000));
    }
}

/// Inter Medium with a character map of a test's own after it.
var mapped_font: [@embedFile("inter_medium").len + 16 + 12 * 256]u8 = undefined;

/// Inter Medium, with only the characters in `chars` mapped, each to the glyph `with` names (0 for
/// the glyph Inter has for it).
fn interWith(chars: []const struct { u21, u21 }) !Fonts {
    const inter = @embedFile("inter_medium");
    var fonts: Fonts = .{};
    _ = try fonts.add(inter);
    const real = &fonts.faces[0].font;
    @memcpy(mapped_font[0..inter.len], inter);
    // A format 12 subtable: a group for each character, in order.
    const at = inter.len;
    const d = &mapped_font;
    std.mem.writeInt(u16, d[at..][0..2], 12, .big);
    std.mem.writeInt(u32, d[at + 12 ..][0..4], @intCast(chars.len), .big);
    var last: i32 = -1;
    for (chars, 0..) |char, i| {
        std.debug.assert(char[0] > last);
        last = char[0];
        const g = at + 16 + i * 12;
        std.mem.writeInt(u32, d[g..][0..4], char[0], .big);
        std.mem.writeInt(u32, d[g + 4 ..][0..4], char[0], .big);
        std.mem.writeInt(u32, d[g + 8 ..][0..4], real.glyphIndex(if (char[1] != 0) char[1] else char[0]), .big);
    }
    fonts.faces[0] = try .init(&mapped_font);
    fonts.faces[0].font.cmap = at;
    fonts.faces[0].font.cmap_format = 12;
    return fonts;
}

test "a font without a space hides hidden characters too, not as its missing box" {
    const fonts = try interWith(&.{ .{ 'a', 0 }, .{ 0xad, 0 }, .{ 0x200d, 0 }, .{ 0xfe0f, 0 } });
    const font = &fonts.get(0).font;
    try testing.expectEqual(@as(u16, 0), font.glyphIndex(' '));
    try testing.expect(font.glyphIndex('a') != 0);
    var cache: cache_mod.GlyphCache = try .init(testing.allocator, .{});
    defer cache.deinit();
    for (hidden) |words| {
        var pen: pen_mod.Pen = .init(&fonts, .{}, words);
        const placed = pen.next().?;
        try testing.expect(placed.glyph != 0);
        const glyph = cache.get(0, fonts.get(0), 16, placed.glyph, 0);
        try testing.expect(glyph == null or glyph.?.w == 0);
        try testing.expectEqual(@as(f32, 0), pen.x);
    }
}

test "a Hangul filler the font has is drawn as the font has it; one it lacks is hidden" {
    // Mapped to "a" to see it.
    const fonts = try interWith(&.{ .{ ' ', 0 }, .{ 'a', 0 }, .{ 0x3164, 'a' } });
    try testing.expectEqual(measure(&fonts, "a"), measure(&fonts, "\u{3164}"));
    try testing.expect(measure(&fonts, "a") > 0);
    try testing.expectEqual(@as(f32, 0), measure(&fonts, "\u{ffa0}\u{115f}\u{1160}"));
}

test "a letter with two marks finds the font's one character for all three past one it lacks" {
    // "ệ" is "ẹ" and a circumflex, and "ẹ" is "e" and a dot below. The font has no "ẹ".
    const fonts = try interWith(&.{ .{ 'e', 0 }, .{ 0x1ec7, 0 } });
    var pen: pen_mod.Pen = .init(&fonts, .{}, "e\u{323}\u{302}e\u{323}");
    const whole = pen.next().?;
    try testing.expectEqual(@as(u21, 0x1ec7), whole.char.code);
    try testing.expectEqual(fonts.get(0).font.glyphIndex(0x1ec7), whole.glyph);
    try testing.expectEqual(@as(usize, 5), whole.char.end);
    // Without the circumflex there is nothing to find: the letter and its mark apart.
    try testing.expectEqual(@as(u21, 'e'), pen.next().?.char.code);
    try testing.expectEqual(@as(u21, 0x323), pen.next().?.char.code);
    try testing.expect(pen.next() == null);
}

fn measure(fonts: *const Fonts, words: []const u8) f32 {
    return layout.measure(fonts, .{}, words);
}

// ── Cutting ─────────────────────────────────────────────────────────────────────────────────

/// `wrap` as it is meant to be, done slowly: one list of clusters, made once from the start of the
/// text, and every candidate measured on its own.
fn wrapSlowly(fonts: *const Fonts, style: Style, words: []const u8, max: f32, lines: [][]const u8) usize {
    var buf: [1024]usize = undefined;
    const all = ends(words, buf[1..]);
    buf[0] = 0;
    // Cluster i is words[at[i]..at[i + 1]].
    const at = buf[0 .. all.len + 1];
    const Spaces = struct {
        fn is(w: []const u8, a: []const usize, i: usize) bool {
            return std.mem.eql(u8, w[a[i]..a[i + 1]], " ");
        }
    };
    var first: usize = 0;
    var last = all.len;
    while (first < last and Spaces.is(words, at, first)) first += 1;
    while (last > first and Spaces.is(words, at, last - 1)) last -= 1;
    var n: usize = 0;
    while (first < last and n < lines.len) {
        const rest = words[at[first]..at[last]];
        if (n == lines.len - 1 or layout.measure(fonts, style, rest) <= max) {
            lines[n] = rest;
            return n + 1;
        }
        var end = first;
        for (first + 1..last + 1) |i| {
            if (i < last and !Spaces.is(words, at, i) and !unicode.mayBreak(codeAt(words, at[i - 1]), codeAt(words, at[i]))) continue;
            if (!(layout.measure(fonts, style, words[at[first]..at[i]]) <= max)) break;
            end = i;
        }
        if (end == first) for (first + 1..last + 1) |i| {
            if (!(layout.measure(fonts, style, words[at[first]..at[i]]) <= max)) break;
            end = i;
        };
        if (end == first) end = first + 1;
        var trimmed = end;
        while (trimmed > first and Spaces.is(words, at, trimmed - 1)) trimmed -= 1;
        lines[n] = words[at[first]..at[trimmed]];
        n += 1;
        first = end;
        while (first < last and Spaces.is(words, at, first)) first += 1;
    }
    return n;
}

fn codeAt(words: []const u8, at: usize) u21 {
    var chars: chars_mod.Chars = .{ .bytes = words, .at = at };
    return chars.next().?.code;
}

fn expectWrap(fonts: *const Fonts, style: Style, words: []const u8, max: f32, count: usize) !void {
    var want: [40][]const u8 = undefined;
    var got: [40][]const u8 = undefined;
    const a = wrapSlowly(fonts, style, words, max, want[0..count]);
    const b = layout.wrap(fonts, style, words, max, got[0..count]);
    errdefer std.debug.print("wrap {f} at {d}, {any}\n", .{ std.ascii.hexEscape(words, .lower), max, style });
    try testing.expectEqual(a, b);
    for (want[0..a], got[0..b]) |x, y| {
        try testing.expectEqual(x.ptr, y.ptr);
        try testing.expectEqual(x.len, y.len);
    }
    // `Breaks` has the same lines and leaves no byte out. Blanks at the very start it keeps, and then they take room.
    const same = words.len > 0 and words[0] != ' ' and b < count;
    var it: layout.Breaks = .{ .fonts = fonts, .style = style, .words = words, .most = max };
    var at: usize = 0;
    var i: usize = 0;
    while (it.next()) |piece| : (i += 1) {
        try testing.expectEqual(at, piece[0]);
        try testing.expect(piece[1] > at or words.len == 0);
        at = piece[1];
        if (same and i < b) try testing.expectEqualStrings(std.mem.trimEnd(u8, got[i], " "), std.mem.trimEnd(u8, words[piece[0]..piece[1]], " "));
    }
    try testing.expectEqual(words.len, at);
    if (same) try testing.expectEqual(b, i);
}

/// `fit` keeps the most whole characters that fit, up to the first that doesn't, and says how wide
/// they are.
fn expectFit(fonts: *const Fonts, style: Style, words: []const u8, max: f32) !void {
    const got = layout.fit(fonts, style, words, max);
    errdefer std.debug.print("fit {f} at {d}, {any}\n", .{ std.ascii.hexEscape(words, .lower), max, style });
    const full = layout.measure(fonts, style, words);
    if (full <= max) {
        try testing.expect(!got.cut and !got.dots and got.text.len == words.len);
        try testing.expectEqual(full, got.total);
        return;
    }
    try testing.expect(got.cut);
    var joined: [1024]u8 = undefined;
    var buf: [1024]usize = undefined;
    var end: usize = 0;
    const dots = layout.measure(fonts, style, layout.ellipsis);
    try testing.expectEqual(dots <= max, got.dots);
    if (got.dots) for (ends(words, &buf)) |at| {
        @memcpy(joined[0..at], words[0..at]);
        @memcpy(joined[at..][0..layout.ellipsis.len], layout.ellipsis);
        const with = layout.measure(fonts, style, joined[0 .. at + layout.ellipsis.len]);
        // The two sums round differently: near the edge either answer is right.
        if (@abs(with - max) < 1e-3) return;
        if (with > max) break;
        end = at;
    };
    try testing.expectEqual(end, got.text.len);
    try testing.expectEqual(layout.measure(fonts, style, got.text), got.width);
    // A max below zero isn't met even by nothing.
    if (got.dots) try testing.expect(got.total <= max);
}

test "a space that carries a mark, or belongs to a number sign, is no word break and isn't trimmed" {
    const fonts = try testFonts();
    const style: Style = .{};
    var lines: [8][]const u8 = undefined;
    // The two cases of the review of the first prototype (2026-12-13), at the width of an "A".
    const narrow = layout.measure(&fonts, style, "A");
    for ([_]struct { []const u8, []const []const u8 }{
        .{ "A \u{301}B", &.{ "A", " \u{301}", "B" } },
        .{ "\u{600} B", &.{ "\u{600} ", "B" } },
    }) |case| {
        const n = layout.wrap(&fonts, style, case[0], narrow, &lines);
        try testing.expectEqual(case[1].len, n);
        for (case[1], lines[0..n]) |want, got| try testing.expectEqualStrings(want, got);
    }
    // At the ends of the text, with plain spaces around them that do go.
    for ([_][2][]const u8{
        .{ "   \u{301}a  ", " \u{301}a" },
        .{ "  a\u{600}   ", "a\u{600} " },
        .{ "  \u{301}", " \u{301}" },
        .{ "\u{600} ", "\u{600} " },
        .{ "  a  ", "a" },
        .{ "\u{600}\u{301}  ", "\u{600}\u{301}" },
        .{ "\xd8  ", "\xd8" },
        .{ "\u{600}\x80  ", "\u{600}\x80" },
    }) |case| {
        for ([_]usize{ 1, 8 }) |count| {
            try testing.expectEqual(@as(usize, 1), layout.wrap(&fonts, style, case[0], 1000, lines[0..count]));
            try testing.expectEqualStrings(case[1], lines[0]);
        }
    }
    try testing.expectEqual(@as(usize, 0), layout.wrap(&fonts, style, "   ", 10, &lines));
    // Every place a plain space can be next to one that isn't.
    for ([_][]const u8{ "ab  \u{301} cd", "ab \u{600}  cd", "ab \u{600} \u{301} cd", " \u{301} \u{301}", "\u{600} \u{600} ", "ab \u{200d} cd", "ab\u{301} cd\u{301}", "ab \u{200b} cd" }) |words| {
        var max: f32 = 0;
        while (max < 60) : (max += 0.25) try expectWrap(&fonts, style, words, max, 8);
    }
}

test "fit and wrap never cut a character in two, at any width" {
    const fonts = try testFonts();
    for ([_][]const u8{
        "Ha\u{323} Long Bay",
        "\u{2764}\u{fe0f} Rain",
        "1\u{fe0f}\u{20e3}2\u{fe0f}\u{20e3}",
        "xx\u{323}\u{301}x\u{323}y",
        "\u{1f469}\u{200d}\u{1f467}\u{1f1eb}\u{1f1f7}\u{1f1ef}\u{1f1f5}",
        "\u{301}a",
        "\u{200d}",
        "\u{e01}\u{e34}\u{e48}\u{e01}",
        "\u{1100}\u{1161}\u{11a8}\u{ac00}\u{11a8}",
        "a\r\nb",
    }) |words| {
        var max: f32 = 0;
        while (max < 160) : (max += 0.25) {
            try expectFit(&fonts, .{ .size = 16 }, words, max);
            try expectWrap(&fonts, .{ .size = 16 }, words, max, 40);
        }
    }
}

test "fit and wrap agree with the slow way on random text, bad bytes and spacing" {
    const fonts = try testFonts();
    var rng: std.Random.DefaultPrng = .init(0x636c_7573_7465_7273);
    const r = rng.random();
    const pieces = [_][]const u8{
        "AV",       "To",      "r",         "W",         "i",              "0",        "7",        ".",
        " ",        " ",       " ",         "  ",
        "é",
        "\u{2014}", "\u{301}", "\u{323}",   "\u{302}",   "e",              "\u{200b}", "\u{200d}", "\u{fe0f}",
        "\u{ad}",   "\u{600}", "\u{1f469}", "\u{1f1eb}", "\u{1f3fb}",      "\u{1100}", "\u{1161}", "\u{ac00}",
        "\u{11a8}", "\u{915}", "\u{94d}",   "\u{93f}",   "\u{e33}",        "\u{feff}", "\u{3164}", "\r",
        "\n",       "\xff",    "\xe2\x80",  "\xcc",      "\u{430}\u{301}", "x\u{323}", "\u{600} ", " \u{301}",
    };
    var buf: [200]u8 = undefined;
    // Each text costs the slow way a few hundred measurements.
    const rounds: usize = @import("build_options").fuzz_rounds;
    for (0..rounds) |_| {
        var len: usize = 0;
        const want = r.uintLessThan(usize, 120);
        while (len < want) {
            const piece = pieces[r.uintLessThan(usize, pieces.len)];
            @memcpy(buf[len..][0..piece.len], piece);
            len += piece.len;
        }
        // Now and then a byte that was never UTF-8.
        if (len > 0 and r.uintLessThan(u8, 4) == 0) buf[r.uintLessThan(usize, len)] = r.int(u8);
        const style: Style = .{
            .face = r.uintLessThan(u8, 3),
            .size = 6 + r.float(f32) * 30,
            .spacing = switch (r.uintLessThan(u8, 6)) {
                0 => -8 * r.float(f32),
                1 => -0.5 * r.float(f32),
                2 => r.float(f32) * 2,
                else => 0,
            },
            .tabular = r.boolean(),
        };
        const max = switch (r.uintLessThan(u8, 5)) {
            0 => r.float(f32) * 10 - 2,
            else => r.float(f32) * 300,
        };
        try expectWrap(&fonts, style, buf[0..len], max, 1 + r.uintLessThan(usize, 40));
        if (style.spacing >= 0) try expectFit(&fonts, style, buf[0..len], max);
    }
}

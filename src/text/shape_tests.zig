//! Tests of letters that change with their neighbours and of lines that run from the right, from the glyphs to where
//! the caret stands.
//!
//! The fonts are made by `testing/joined_fonts.py`, which also wrote down what HarfBuzz's own tool says of some words.
//! Without HarfBuzz on the computer the tests that need it are skipped.

const std = @import("std");
const testing = std.testing;
const builtin = @import("builtin");
const bidi = @import("bidi.zig");
const caret = @import("caret.zig");
const facts = @import("testing/joined_fonts.zig");
const layout = @import("layout.zig");
const face_mod = @import("face.zig");
const fonts_mod = @import("fonts.zig");
const line_mod = @import("line.zig");
const pen_mod = @import("pen.zig");
const Others = @import("others.zig").Others;
const shape = @import("shape.zig");

const arabic = @embedFile("testing/NotoArabic-subset.ttf");
const hebrew = @embedFile("testing/NotoHebrew-subset.ttf");
const hindi = @embedFile("testing/NotoDevanagari-subset.ttf");

const Kit = struct {
    others: Others,
    fonts: fonts_mod.Fonts = .{},

    fn init(k: *Kit) !void {
        k.* = .{ .others = .init(&.{ arabic, hebrew, hindi }) };
        _ = try k.fonts.add(@embedFile("inter_medium"));
        k.fonts.others = &k.others;
    }
};

/// `s` that many times over.
fn times(comptime s: []const u8, comptime n: usize) *const [s.len * n]u8 {
    const parts: [n][s.len]u8 = @splat(s[0..s.len].*);
    const all: [s.len * n]u8 = @bitCast(parts);
    return &all;
}

fn needHarfBuzz() !void {
    _ = shape.Library.get() catch return error.SkipZigTest;
}

/// What the pen gives for a word against what `hb-shape` says: each glyph, where it is and how wide it all is.
fn expectWords(words: []const facts.Word, font: *const fn (*fonts_mod.Fonts) anyerror!face_mod.FaceId) !void {
    try needHarfBuzz();
    for (words) |want| {
        // Once as the app's own font, and once as another.
        for ([_]bool{ true, false }) |own| {
            var fonts: fonts_mod.Fonts = .{};
            const face = try font(&fonts);
            const size = fonts.get(face).font.units_per_em;
            var others: Others = .init(&.{switch (want.text[0]) {
                0xd7 => hebrew,
                0xe0 => hindi,
                else => arabic,
            }});
            var app: fonts_mod.Fonts = .{ .others = &others };
            _ = try app.add(@embedFile("inter_bold"));
            // The bold one of a font with weights comes out at the weight of the text beside it.
            if (!own and fonts.get(face).font.weight != 700) continue;
            // At the font's own size one pixel is one unit. A word that runs from the right is checked from its left.
            var line: line_mod.Line = undefined;
            line.start(if (own) &fonts else &app, .{ .face = face, .size = size }, want.text);
            var n: usize = 0;
            var found: [64]bool = @splat(false);
            while (line.next()) |p| : (n += 1) {
                var x: f32 = 0;
                var there = false;
                for (want.glyphs, 0..) |g, i| {
                    if (!found[i] and !there and g.id == p.glyph and @abs(x + g.x - p.x) <= 1.5 and @abs(g.y - p.y) <= 1.5 and g.at == p.char.start) {
                        found[i] = true;
                        there = true;
                    }
                    x += g.advance;
                }
                testing.expect(there) catch |err| {
                    std.debug.print("{s}: glyph {d} of byte {d} at {d}, {d}\n", .{ want.text, p.glyph, p.char.start, p.x, p.y });
                    return err;
                };
            }
            try testing.expectEqual(want.glyphs.len, n);
            var wide: f32 = 0;
            for (want.glyphs) |g| wide += g.advance;
            try testing.expectApproxEqAbs(wide, line.pen.x, 3);
        }
    }
}

test "words are as HarfBuzz's own tool has them: Arabic at two weights, Hebrew with its points, Hindi" {
    try expectWords(&facts.arabic, struct {
        fn f(fonts: *fonts_mod.Fonts) !face_mod.FaceId {
            return fonts.addVariable(arabic, &.{.wght(400)});
        }
    }.f);
    try expectWords(&facts.arabic_bold, struct {
        fn f(fonts: *fonts_mod.Fonts) !face_mod.FaceId {
            return fonts.addVariable(arabic, &.{.wght(700)});
        }
    }.f);
    try expectWords(&facts.hebrew, struct {
        fn f(fonts: *fonts_mod.Fonts) !face_mod.FaceId {
            return fonts.add(hebrew);
        }
    }.f);
    try expectWords(&facts.hindi, struct {
        fn f(fonts: *fonts_mod.Fonts) !face_mod.FaceId {
            return fonts.add(hindi);
        }
    }.f);
}

/// The letters of a line as they are seen from the left.
fn seen(k: *const Kit, style: face_mod.Style, words: []const u8, buf: []u8) ![]const u8 {
    var line: line_mod.Line = undefined;
    line.start(&k.fonts, style, words);
    var at: [100]struct { x: f32, from: usize, to: usize } = undefined;
    var n: usize = 0;
    while (line.next()) |_| {
        if (n > 0 and at[n - 1].from == line.at.start) {
            at[n - 1].to = line.at.end;
            continue;
        }
        at[n] = .{ .x = line.at.left, .from = line.at.start, .to = line.at.end };
        n += 1;
    }
    std.mem.sort(@TypeOf(at[0]), at[0..n], {}, struct {
        fn less(_: void, a: @TypeOf(at[0]), b: @TypeOf(at[0])) bool {
            return a.x < b.x;
        }
    }.less);
    var w: std.Io.Writer = .fixed(buf);
    for (at[0..n]) |a| try w.writeAll(words[a.from..a.to]);
    return w.buffered();
}

test "letters are seen where a reader of their language looks for them" {
    var k: Kit = undefined;
    try k.init();
    var buf: [300]u8 = undefined;
    for ([_]struct { face_mod.Style, []const u8, []const u8 }{
        .{ .{}, "abc", "abc" },
        .{ .{}, "שלום", "םולש" },
        // An English line with a Hebrew word, and a Hebrew line with an English one.
        .{ .{}, "a שלום b", "a םולש b" },
        .{ .{}, "שלום abc עולם", "םלוע abc םולש" },
        // The brackets by what they are. How they look is the next test's.
        .{ .{}, "שלום (12)", ")12( םולש" },
        .{ .{}, "מ 2027.", ".2027 מ" },
        // The same words in a text of the other direction.
        .{ .{ .direction = .ltr }, "שלום abc", "םולש abc" },
        .{ .{ .direction = .rtl }, "abc שלום!", "!םולש abc" },
        .{ .{ .direction = .rtl }, "abc", "abc" },
        // Arabic numbers run from the left too.
        .{ .{}, "ב ٢٠٢٧", "٢٠٢٧ ב" },
        // A name that hides what kind of file it is.
        .{ .{}, "a\u{202e}gpj.exe", "a\u{202e}exe.jpg" },
    }) |case| {
        try testing.expectEqualStrings(case[2], try seen(&k, case[0], case[1], &buf));
    }
}

test "a bracket opens the other way where the line runs from the right" {
    var k: Kit = undefined;
    try k.init();
    const face = k.fonts.get(0);
    var line: line_mod.Line = undefined;
    line.start(&k.fonts, .{}, "ש(ל)");
    var glyphs: [4]u16 = undefined;
    for (&glyphs) |*g| g.* = line.next().?.glyph;
    try testing.expectEqual(face.letter(')').glyph, glyphs[1]);
    try testing.expectEqual(face.letter('(').glyph, glyphs[3]);
}

/// Words of all kinds, at random, `most` at most.
fn mixed(r: std.Random, most: usize, buf: []u8) []const u8 {
    const some = [_][]const u8{ "السلام", "عليكم", "لا", "بِسْمِ", "٢٠٢٧", "،", "שלום", "עולם", "בְּרֵאשִׁית", "नमस्ते", "हिन्दी", "कि", "क्षत्रिय", "वर्क", "AV", "To", "é", "e\u{301}", "\u{1ecd}\u{300}", "x\u{323}\u{301}", "(", ")", "12", ".", " ", " ", " ", " ", "\u{200f}", "\u{200d}", "\u{202b}", "\u{202c}", "\u{2067}", "\u{2069}", "\u{5b0}", "\u{94d}", "\xff" };
    var w: std.Io.Writer = .fixed(buf);
    for (0..r.uintLessThan(usize, most)) |_| w.writeAll(some[r.uintLessThan(usize, some.len)]) catch break;
    return w.buffered();
}

test "every letter of a mixed line has its own place, and together they are as wide as the line" {
    var k: Kit = undefined;
    try k.init();
    var prng: std.Random.DefaultPrng = .init(testing.random_seed);
    const r = prng.random();
    var buf: [16_000]u8 = undefined;
    for (0..if (builtin.mode == .debug) 1500 else 30_000) |round| {
        // Some are longer than what is turned at a time (`bidi.most`).
        const long = round % 50 == 49;
        const words = mixed(r, if (long) 600 else 14, &buf);
        const style: face_mod.Style = .{
            .size = 10 + r.float(f32) * 20,
            .spacing = if (round % 3 == 0) 0.7 else 0,
            .direction = r.enumValue(bidi.Base),
        };
        errdefer std.debug.print("in \"{s}\" ({any})\n", .{ words, style });
        const all = layout.measure(&k.fonts, style, words);
        const close: f32 = 0.02 + all * 1e-4;
        // Each place once: what they cover adds up, and none reaches out.
        var line: line_mod.Line = undefined;
        line.start(&k.fonts, style, words);
        var covered: f32 = 0;
        var last: usize = 0;
        var began: ?usize = null;
        while (line.next()) |p| {
            try testing.expect(p.char.end >= last);
            last = p.char.end;
            if (line.at.start != began) covered += line.at.right - line.at.left;
            began = line.at.start;
            try testing.expect(line.at.left > -close and line.at.right < all + close);
        }
        try testing.expectEqual(words.len, line.pen.chars.at);
        try testing.expectApproxEqAbs(all, covered, 2 * close);

        // The caret: each place between letters once, in the line, and back from there to the same place.
        var stops: caret.Stops = .init(&k.fonts, style, words);
        var at: usize = 0;
        while (stops.next()) |s| {
            try testing.expect(s.at == 0 or s.at > at);
            at = s.at;
            try testing.expect(s.x > -close and s.x < all + close);
        }
        try testing.expectEqual(words.len, at);
        try testing.expectEqual(all, stops.width());
        // What is picked is as wide as its letters, and all of them are the whole line.
        var marks: caret.Marks = .init(&k.fonts, style, words, .{ 0, words.len });
        var picked: f32 = 0;
        while (marks.next()) |m| picked += m[1] - m[0];
        try testing.expectApproxEqAbs(all, picked, 2 * close);
        // A press on any point picks a letter that is there.
        const x = r.float(f32) * all;
        const under = caret.under(&k.fonts, style, words, x);
        const near = caret.near(&k.fonts, style, words, x);
        try testing.expect(under <= words.len and near >= under);
    }
}

test "cutting and wrapping mixed text: nothing is ever wider than it may be" {
    var k: Kit = undefined;
    try k.init();
    var prng: std.Random.DefaultPrng = .init(testing.random_seed);
    const r = prng.random();
    var buf: [400]u8 = undefined;
    var joined: [500]u8 = undefined;
    for (0..if (builtin.mode == .debug) 1500 else 30_000) |round| {
        const words = mixed(r, 14, &buf);
        const style: face_mod.Style = .{ .size = 14, .spacing = if (round % 3 == 0) 0.4 else 0 };
        errdefer std.debug.print("in \"{s}\"\n", .{words});
        const most = r.float(f32) * 120;
        const got = layout.fit(&k.fonts, style, words, most);
        try testing.expect(got.total <= most or !got.dots);
        try testing.expectApproxEqAbs(layout.measure(&k.fonts, style, got.text), got.width, 1e-3);
        if (got.dots) {
            const drawn = try std.fmt.bufPrint(&joined, "{s}{s}", .{ got.text, layout.ellipsis });
            try testing.expectApproxEqAbs(layout.measure(&k.fonts, style, drawn), got.total, 1e-2);
        }
        var lines: [60][]const u8 = undefined;
        const n = layout.wrap(&k.fonts, style, words, most, &lines);
        for (lines[0..n]) |l| {
            const wide = layout.measure(&k.fonts, style, l);
            // One letter stays, however narrow the place.
            if (wide > most and n < lines.len) {
                var stops: caret.Stops = .init(&k.fonts, style, l);
                _ = stops.next();
                try testing.expectEqual(l.len, stops.next().?.at);
            }
        }
    }
}

test "an accent without a ready letter stands above its letter, as in Yoruba" {
    try needHarfBuzz();
    var fonts: fonts_mod.Fonts = .{};
    _ = try fonts.add(@embedFile("inter_medium"));
    const style: face_mod.Style = .{ .size = 40 };
    try testing.expectEqual(layout.measure(&fonts, style, "\u{1ecd}"), layout.measure(&fonts, style, "\u{1ecd}\u{300}"));
    const bare = layout.ink(&fonts, style, "\u{1ecd}").?;
    // Typed in parts, or in the other order, it is the same.
    for ([_][]const u8{ "\u{1ecd}\u{300}", "o\u{323}\u{300}" }) |words| {
        const ink = layout.ink(&fonts, style, words).?;
        try testing.expectEqual(bare.left, ink.left);
        try testing.expectEqual(bare.right, ink.right);
        try testing.expect(ink.top < bare.top - 3);
        var pen: pen_mod.Pen = .init(&fonts, style, words);
        while (pen.next()) |p| try testing.expectEqual(words.len, p.char.end);
    }
}

test "a long word goes in pieces that still join" {
    try needHarfBuzz();
    var fonts: fonts_mod.Fonts = .{};
    _ = try fonts.addVariable(arabic, &.{.wght(400)});
    const long = comptime times("س", 200);
    var pen: pen_mod.Pen = .init(&fonts, .{}, long);
    const first = pen.next().?.glyph;
    const middle = pen.next().?.glyph;
    try testing.expect(first != middle);
    for (2..199) |_| try testing.expectEqual(middle, pen.next().?.glyph);
    const last = pen.next().?.glyph;
    try testing.expect(last != middle and last != first);
    try testing.expectEqual(null, pen.next());
}

test "marks without end on one letter, and words without end, take no more than their time" {
    var k: Kit = undefined;
    try k.init();
    const style: face_mod.Style = .{ .size = 14 };
    var lines: [4][]const u8 = undefined;
    for ([_][]const u8{ comptime "ש" ++ times("\u{5b0}", 3000), comptime times("ش", 3000), comptime times("क\u{94d}", 1500), comptime times("\u{5b0}", 1000), comptime "ש" ++ times("\u{301}", 2000), comptime times("\u{200d}", 1000) ++ "ש", comptime times("\u{2067}ש", 700) }) |words| {
        try testing.expect(layout.measure(&k.fonts, style, words) >= 0);
        _ = layout.fit(&k.fonts, style, words, 50);
        _ = layout.wrap(&k.fonts, style, words, 50, &lines);
        var line: line_mod.Line = undefined;
        line.start(&k.fonts, style, words);
        while (line.next()) |_| {}
        try testing.expectEqual(words.len, line.pen.chars.at);
    }
}

test "what was laid out is remembered, and is the same when it had to be laid out again" {
    try needHarfBuzz();
    var k: Kit = undefined;
    try k.init();
    const style: face_mod.Style = .{ .size = 20 };
    var wide: [facts.arabic.len]f32 = undefined;
    for (facts.arabic, &wide) |w, *to| to.* = layout.measure(&k.fonts, style, w.text);
    const before = shape.laid_in_tests;
    for (0..50) |_| for (facts.arabic, wide) |w, want| {
        // Another size is the same word.
        _ = layout.measure(&k.fonts, .{ .size = 31 }, w.text);
        try testing.expectEqual(want, layout.measure(&k.fonts, style, w.text));
    };
    try testing.expectEqual(before, shape.laid_in_tests);
    // More words than there is room for, with a pen on one of them all the while.
    // The second has more glyphs than a pen keeps.
    for ([_][]const u8{ facts.hindi[3].text, comptime times("س", 40) }) |words| {
        var pen: pen_mod.Pen = .init(&k.fonts, style, words);
        var ids: [40]u16 = undefined;
        var n: usize = 0;
        while (pen.next()) |p| : (n += 1) {
            ids[n] = p.glyph;
            var i: u32 = 0;
            while (i < 1500) : (i += 1) {
                // Letters in the order the number says.
                var word: [24]u8 = undefined;
                var v = i;
                for (0..12) |at| {
                    const c: [2]u8 = (if (v & 1 == 0) "ש" else "ל").*;
                    word[2 * at ..][0..2].* = c;
                    v >>= 1;
                }
                _ = layout.measure(&k.fonts, style, &word);
            }
        }
        pen = .init(&k.fonts, style, words);
        for (ids[0..n]) |id| try testing.expectEqual(id, pen.next().?.glyph);
    }
    for (facts.arabic, wide) |w, want| try testing.expectEqual(want, layout.measure(&k.fonts, style, w.text));
}

test "several threads lay out the same words, each right" {
    var k: Kit = undefined;
    try k.init();
    const Job = struct {
        fn run(fonts: *const fonts_mod.Fonts, seed: u64, wrong: *std.atomic.Value(u32)) void {
            var prng: std.Random.DefaultPrng = .init(seed);
            const r = prng.random();
            var buf: [400]u8 = undefined;
            for (0..400) |_| {
                const words = mixed(r, 14, &buf);
                const style: face_mod.Style = .{ .size = 14 };
                var line: line_mod.Line = undefined;
                line.start(fonts, style, words);
                while (line.next()) |_| {}
                if (line.pen.x != layout.measure(fonts, style, words)) _ = wrong.fetchAdd(1, .monotonic);
            }
        }
    };
    var wrong: std.atomic.Value(u32) = .init(0);
    var threads: [3]std.Thread = undefined;
    for (&threads, 0..) |*t, i| t.* = try std.Thread.spawn(.{}, Job.run, .{ &k.fonts, i, &wrong });
    Job.run(&k.fonts, 9, &wrong);
    for (threads) |t| t.join();
    try testing.expectEqual(0, wrong.load(.monotonic));
}

test "while one thread waits for a font to be found, another has the words that are known" {
    const Slow = struct {
        var asked: std.atomic.Value(bool) = .init(false);
        var go: std.atomic.Value(bool) = .init(false);

        /// Like a program that is asked and takes its time.
        fn ask(_: u21, _: bool, nth: usize) ?@import("others.zig").File {
            if (nth > 0) return null;
            asked.store(true, .release);
            while (!go.load(.acquire)) std.Thread.yield() catch {};
            return .{ .data = hindi };
        }
        fn run(fonts: *const fonts_mod.Fonts, wide: *f32) void {
            wide.* = layout.measure(fonts, .{}, facts.hindi[0].text);
        }
    };
    var k: Kit = undefined;
    try k.init();
    k.others.files = &.{arabic};
    k.others.ask = Slow.ask;
    const known = layout.measure(&k.fonts, .{}, facts.arabic[0].text);
    var wide: f32 = 0;
    const t: std.Thread = try .spawn(.{}, Slow.run, .{ &k.fonts, &wide });
    while (!Slow.asked.load(.acquire)) std.Thread.yield() catch {};
    // Were the lock held meanwhile, this would never come back.
    const again = layout.measure(&k.fonts, .{}, facts.arabic[0].text);
    Slow.go.store(true, .release);
    t.join();
    try testing.expectEqual(known, again);
    try testing.expect(wide > 0);
}

test "without HarfBuzz the letters are there unjoined, in the right order and with their places" {
    shape.absent_in_tests = true;
    defer shape.absent_in_tests = false;
    // Its own fonts, so that nothing is remembered from before.
    var k: Kit = undefined;
    try k.init();
    var buf: [300]u8 = undefined;
    try testing.expectEqualStrings("b مالسلا a", try seen(&k, .{ .direction = .rtl }, "a السلام b", &buf));
    const style: face_mod.Style = .{ .size = 20 };
    const all = layout.measure(&k.fonts, style, "السلام");
    var sum: f32 = 0;
    for ([_][]const u8{ "ا", "ل", "س", "ل", "ا", "م" }) |c| sum += layout.measure(&k.fonts, style, c);
    try testing.expectApproxEqAbs(sum, all, 0.01);
}

test "caret: in a word from the right it goes left, and at an English word it stays with the letter typed" {
    var k: Kit = undefined;
    try k.init();
    const style: face_mod.Style = .{ .size = 20 };
    const words = "ab של";
    const ab = layout.measure(&k.fonts, style, "ab ");
    const all = layout.measure(&k.fonts, style, words);
    const shin = layout.measure(&k.fonts, style, "ש");
    try testing.expectApproxEqAbs(ab, caret.xOf(&k.fonts, style, words, 3), 0.01);
    try testing.expectApproxEqAbs(all - shin, caret.xOf(&k.fonts, style, words, 5), 0.01);
    try testing.expectApproxEqAbs(ab, caret.xOf(&k.fonts, style, words, 7), 0.01);
    // A press on the right half of the first letter goes before it, on the left half after it.
    try testing.expectEqual(3, caret.near(&k.fonts, style, words, all - 1));
    try testing.expectEqual(5, caret.near(&k.fonts, style, words, all - shin + 1));
    try testing.expectEqual(3, caret.near(&k.fonts, style, words, all + 50));
    try testing.expectEqual(0, caret.near(&k.fonts, style, words, -50));
    // Picking from an English letter into the Hebrew word is two pieces.
    var marks: caret.Marks = .init(&k.fonts, style, words, .{ 1, 5 });
    const one = marks.next().?;
    const two = marks.next().?;
    try testing.expectEqual(null, marks.next());
    try testing.expectApproxEqAbs(ab, one[1], 0.01);
    try testing.expectApproxEqAbs(all - shin, two[0], 0.01);
    try testing.expectApproxEqAbs(all, two[1], 0.01);
}

test "caret: two letters drawn as one share its width" {
    try needHarfBuzz();
    var fonts: fonts_mod.Fonts = .{};
    _ = try fonts.add(hindi);
    // A syllable of several signs is one letter to a reader, and one place.
    const style: face_mod.Style = .{ .size = 30 };
    const words = "क्षत्रिय";
    var stops: caret.Stops = .init(&fonts, style, words);
    var n: usize = 0;
    var last: f32 = -1;
    while (stops.next()) |s| : (n += 1) {
        try testing.expect(s.x > last);
        last = s.x;
    }
    try testing.expectEqual(4, n);
}

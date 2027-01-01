//! Tests of letters from other fonts than the app's, and of the PostScript outlines most of those fonts have.
//!
//! The fonts are made by `testing/other_fonts.py`, which also wrote down what fontTools says of their glyphs.

const std = @import("std");
const testing = std.testing;
const draw = @import("draw");
const font_mod = @import("font.zig");
const cff = @import("cff.zig");
const layout = @import("layout.zig");
const face_mod = @import("face.zig");
const fonts_mod = @import("fonts.zig");
const others_mod = @import("others.zig");
const pen_mod = @import("pen.zig");
const cache_mod = @import("cache.zig");
const render = @import("render.zig");
const unicode = @import("unicode.zig");
const facts = @import("testing/other_fonts.zig");
const collection = @import("collection_tests.zig");

const Font = font_mod.Font;
const Others = others_mod.Others;
const inter_medium = @embedFile("inter_medium");
const inter_bold = @embedFile("inter_bold");
const steps = @embedFile("testing/CffSteps.otf");
const han = @embedFile("testing/NotoHan-subset.otf");
const han_static = @embedFile("testing/NotoHanStatic-subset.otf");
const thai = @embedFile("testing/NotoThai-subset.ttf");

/// Adds up an outline: the area inside, and the box round every point.
const Sum = struct {
    area: f64 = 0,
    lo: [2]f32 = @splat(std.math.inf(f32)),
    hi: [2]f32 = @splat(-std.math.inf(f32)),
    pen: [2]f32 = .{ 0, 0 },
    start: [2]f32 = .{ 0, 0 },
    contours: usize = 0,

    fn sink(s: *Sum) cff.Sink {
        return .{ .to = s, .move = move, .line = line, .curve = curve, .close = close };
    }
    fn of(to: *anyopaque) *Sum {
        return @ptrCast(@alignCast(to));
    }
    fn reach(s: *Sum, p: [2]f32) void {
        for (&s.lo, &s.hi, p) |*lo, *hi, v| {
            lo.* = @min(lo.*, v);
            hi.* = @max(hi.*, v);
        }
    }
    fn cross(a: [2]f32, b: [2]f32) f64 {
        return @as(f64, a[0]) * b[1] - @as(f64, b[0]) * a[1];
    }
    fn move(to: *anyopaque, p: [2]f32) void {
        const s = of(to);
        s.reach(p);
        s.pen = p;
        s.start = p;
        s.contours += 1;
    }
    fn line(to: *anyopaque, p: [2]f32) void {
        const s = of(to);
        s.reach(p);
        s.area += cross(s.pen, p) / 2;
        s.pen = p;
    }
    fn curve(to: *anyopaque, a: [2]f32, b: [2]f32, p: [2]f32) void {
        const s = of(to);
        s.reach(a);
        s.reach(b);
        s.reach(p);
        s.area += (6 * cross(s.pen, a) + 3 * cross(s.pen, b) + cross(s.pen, p) + 3 * cross(a, b) + 3 * cross(a, p) + 6 * cross(b, p)) / 20;
        s.pen = p;
    }
    fn close(to: *anyopaque) void {
        const s = of(to);
        s.area += cross(s.pen, s.start) / 2;
        s.pen = s.start;
    }
};

fn expectFacts(font: *const Font, want: []const facts.Glyph) !void {
    const outlines = try font.postScript();
    for (want) |g| {
        errdefer std.debug.print("character {x}\n", .{g.code});
        const glyph = font.glyphIndex(g.code);
        try testing.expect(glyph != 0);
        try testing.expectApproxEqAbs(g.advance, font.advance(glyph), 0.01);
        var sum: Sum = .{};
        try outlines.outline(font.data, if (font.variation) |*v| v else null, glyph, sum.sink());
        if (sum.contours == 0) {
            try testing.expectEqual(0, g.area);
            continue;
        }
        try testing.expectApproxEqAbs(g.area, sum.area, 2 + @abs(g.area) * 1e-4);
        for (g.box, [4]f32{ sum.lo[0], sum.lo[1], sum.hi[0], sum.hi[1] }) |a, b| try testing.expectApproxEqAbs(a, b, 0.02);
    }
}

test "PostScript outlines are what fontTools says: every kind of step, one weight, and three of a variable font" {
    try expectFacts(&try .init(steps), &facts.steps);
    try expectFacts(&try .init(han_static), &facts.static);
    // Drawn at its defaults, the variable font is at its thinnest.
    try expectFacts(&try .init(han), &facts.thin);
    try expectFacts(&try .initVariable(han, &.{.wght(100)}), &facts.thin);
    try expectFacts(&try .initVariable(han, &.{.wght(400)}), &facts.regular);
    try expectFacts(&try .initVariable(han, &.{.wght(700)}), &facts.bold);
}

test "a variable font with PostScript outlines in a collection takes a weight" {
    const both = try collection.make(testing.allocator, &.{ steps, han });
    defer testing.allocator.free(both);
    try expectFacts(&try .initFaceVariable(both, 1, &.{.wght(700)}), &facts.bold);
    try testing.expectError(error.NotVariable, Font.initFaceVariable(both, 0, &.{.wght(700)}));
}

test "quadratic curves in place of a cubic one are never seen beside it" {
    const Far = struct {
        curve: [4][2]f32,
        pen: [2]f32,
        most: f32 = 0,
        parts: usize = 0,
        pub fn quadTo(f: *@This(), cx: f32, cy: f32, x: f32, y: f32) void {
            // Each of some points of it against the nearest of many of the curve.
            for (0..9) |i| {
                const t = @as(f32, @floatFromInt(i)) / 8;
                const u = 1 - t;
                const px = u * u * f.pen[0] + 2 * u * t * cx + t * t * x;
                const py = u * u * f.pen[1] + 2 * u * t * cy + t * t * y;
                var near = std.math.inf(f32);
                for (0..2001) |k| {
                    const s = @as(f32, @floatFromInt(k)) / 2000;
                    const v = 1 - s;
                    const c = f.curve;
                    const qx = v * v * v * c[0][0] + 3 * v * v * s * c[1][0] + 3 * v * s * s * c[2][0] + s * s * s * c[3][0];
                    const qy = v * v * v * c[0][1] + 3 * v * v * s * c[1][1] + 3 * v * s * s * c[2][1] + s * s * s * c[3][1];
                    near = @min(near, std.math.hypot(px - qx, py - qy));
                }
                f.most = @max(f.most, near);
            }
            f.pen = .{ x, y };
            f.parts += 1;
        }
    };
    var prng: std.Random.DefaultPrng = .init(7);
    const r = prng.random();
    for (0..40) |_| {
        // As curved as those of letters are.
        var c: [4][2]f32 = undefined;
        for (&c) |*p| p.* = .{ r.float(f32) * 300, r.float(f32) * 300 };
        var far: Far = .{ .curve = c, .pen = c[0] };
        cff.quads(c[0], c[1], c[2], c[3], 1000, &far);
        try testing.expectEqual(c[3], far.pen);
        try testing.expect(far.most < 0.75);
    }
    // One that is quadratic takes one.
    var one: Far = .{ .curve = .{ .{ 0, 0 }, .{ 20, 40 }, .{ 40, 40 }, .{ 60, 0 } }, .pen = .{ 0, 0 } };
    cff.quads(one.curve[0], one.curve[1], one.curve[2], one.curve[3], 1000, &one);
    try testing.expectEqual(1, one.parts);
}

const Kit = struct {
    others: Others,
    fonts: fonts_mod.Fonts = .{},

    fn init(k: *Kit, files: []const []const u8) !void {
        k.* = .{ .others = .init(files) };
        _ = try k.fonts.add(inter_medium);
        k.fonts.others = &k.others;
    }
};

/// What a pen makes of `words`: the font each glyph is of ("." for the app's own, "?" for its box), and how many bytes
/// it stands for. One more mark drawn for the same bytes isn't counted.
fn pieces(fonts: *const fonts_mod.Fonts, words: []const u8, buf: []u8) ![]const u8 {
    var w: std.Io.Writer = .fixed(buf);
    var pen: pen_mod.Pen = .init(fonts, .{ .size = 14 }, words);
    var at: usize = 0;
    while (pen.next()) |p| {
        if (at > 0 and p.char.end == at) continue;
        try testing.expectEqual(at, p.char.start);
        at = p.char.end;
        if (w.end > 0) try w.writeByte(' ');
        if (p.other != 0) try w.print("{d}", .{p.other}) else try w.writeByte(if (p.glyph == 0) '?' else '.');
        try w.print(":{d}", .{p.char.end - p.char.start});
    }
    try testing.expectEqual(words.len, at);
    return w.buffered();
}

test "a letter the font lacks comes from the first other font that has it, and no other letter does" {
    var k: Kit = undefined;
    try k.init(&.{ thai, han });
    var buf: [200]u8 = undefined;
    try testing.expectEqualStrings(".:1 1:3 .:1 2:3 .:1", try pieces(&k.fonts, "a漢 สb", &buf));
    // Both have "x", but so has the app's own. No font has a snowman, and a control character is no letter.
    try testing.expectEqualStrings(".:1 ?:3 ?:1", try pieces(&k.fonts, "x☃\n", &buf));
    k.fonts.others = null;
    try testing.expectEqualStrings(".:1 ?:3 .:1 ?:3 .:1", try pieces(&k.fonts, "a漢 สb", &buf));
}

test "a width that another font had a part in is not remembered: the font may come later, or go" {
    var k: Kit = undefined;
    try k.init(&.{ thai, han });
    const others = k.fonts.others;
    for ([_][]const u8{ "a漢 สb", "x☃", "漢 漢 漢 漢", "e\u{0301} 漢" }) |words| {
        var wide: [2]f32 = undefined;
        for ([_]usize{ 0, 1, 0, 1, 1 }) |with| {
            k.fonts.others = if (with == 1) others else null;
            const style: face_mod.Style = .{ .size = 21 };
            var pen: pen_mod.Pen = .init(&k.fonts, style, words);
            while (pen.next()) |_| {}
            wide[with] = layout.measure(&k.fonts, style, words);
            try testing.expectEqual(pen.x, wide[with]);
            var lines: [8][]const u8 = undefined;
            const n = layout.wrap(&k.fonts, style, words, pen.x / 2, &lines);
            for (lines[0..n], 1..) |line, i| if (i < n) try testing.expect(layout.measure(&k.fonts, style, line) <= pen.x / 2 or std.mem.indexOfScalar(u8, line, ' ') == null);
        }
        if (words[0] != 'x') try testing.expect(wide[0] != wide[1]);
    }
}

test "a character is of one font with all its marks" {
    var k: Kit = undefined;
    try k.init(&.{ han, thai });
    var buf: [200]u8 = undefined;
    // Two letters, each with a vowel above it.
    try testing.expectEqualStrings("1:6 1:6", try pieces(&k.fonts, "วัดี", &buf));
    // Its marks have no width of their own.
    try testing.expectEqual(layout.measure(&k.fonts, .{}, "ว"), layout.measure(&k.fonts, .{}, "วั"));
    // Letter spacing goes after the whole of it: the mark stays over its letter.
    var pen: pen_mod.Pen = .init(&k.fonts, .{ .size = 20, .spacing = 5 }, "วั");
    const letter = pen.next().?;
    const end = pen.x;
    const mark = pen.next().?;
    try testing.expectApproxEqAbs(end - 5, mark.x, 1e-4);
    try testing.expectEqual(end, pen.x);
    try testing.expect(letter.other == mark.other);
}

test "Korean written in parts, as a Mac names files, is whole syllables" {
    var k: Kit = undefined;
    try k.init(&.{han});
    var buf: [200]u8 = undefined;
    // "한각나": the font has the syllables and none of the parts.
    const parts = "\u{1112}\u{1161}\u{11ab}\u{1100}\u{1161}\u{11a8}\u{1102}\u{1161}";
    try testing.expectEqualStrings("1:9 1:9 1:6", try pieces(&k.fonts, parts, &buf));
    try testing.expectEqual(layout.measure(&k.fonts, .{}, "한각나"), layout.measure(&k.fonts, .{}, parts));
    try testing.expectEqual(@as(?u21, 0xd7a3), unicode.composeAny(0xd788, 0x11c2));
    try testing.expectEqual(@as(?u21, null), unicode.composeAny(0xd7a3, 0x11c2));
    try testing.expectEqual(@as(?u21, null), unicode.composeAny(0xac00, 0x11a7));
    try testing.expectEqual(@as(?u21, 'é'), unicode.composeAny('e', 0x301));
}

test "bold text gets bold letters, and a font of one weight is taken as it is" {
    var others: Others = .init(&.{han});
    var fonts: fonts_mod.Fonts = .{ .others = &others };
    const medium = try fonts.add(inter_medium);
    const bold = try fonts.add(inter_bold);
    var weights: [2]u16 = undefined;
    for ([_]face_mod.FaceId{ medium, bold }, &weights) |face, *w| {
        var pen: pen_mod.Pen = .init(&fonts, .{ .face = face }, "漢");
        w.* = others.face(pen.next().?.other).font.weight;
    }
    try testing.expectEqual([2]u16{ 500, 700 }, weights);
    var one: Others = .init(&.{han_static});
    fonts.others = &one;
    var pen: pen_mod.Pen = .init(&fonts, .{ .face = bold }, "漢");
    try testing.expectEqual(1, pen.next().?.other);
}

test "measure, fit and wrap agree with the pen in mixed text" {
    var k: Kit = undefined;
    try k.init(&.{ han, thai });
    var joined: [200]u8 = undefined;
    const words = "AV漢字 Toひらがな。한국 วัดี \u{fffd}夹";
    for ([_]face_mod.Style{ .{ .size = 14 }, .{ .size = 13.3, .spacing = 0.4, .tabular = true } }) |style| {
        const full = layout.measure(&k.fonts, style, words);
        var most: f32 = 0;
        while (most < full + 9) : (most += 1.7) {
            const got = layout.fit(&k.fonts, style, words, most);
            try testing.expectEqual(layout.measure(&k.fonts, style, got.text), got.width);
            try testing.expect(got.total <= most);
            if (!got.dots) continue;
            const drawn = try std.fmt.bufPrint(&joined, "{s}{s}", .{ got.text, layout.ellipsis });
            try testing.expectApproxEqAbs(layout.measure(&k.fonts, style, drawn), got.total, 1e-3);
        }
        var lines: [20][]const u8 = undefined;
        for (lines[0..layout.wrap(&k.fonts, style, words, 40, &lines)]) |l| try testing.expect(layout.measure(&k.fonts, style, l) <= 40);
        const ink = layout.ink(&k.fonts, style, "漢").?;
        try testing.expect(ink.top < -9 and ink.bottom > 0 and ink.right > 11 and ink.right < 14);
    }
}

fn expectLines(k: *const Kit, words: []const u8, like: []const u8, want: []const []const u8) !void {
    var lines: [8][]const u8 = undefined;
    const n = layout.wrap(&k.fonts, .{ .size = 20 }, words, layout.measure(&k.fonts, .{ .size = 20 }, like) + 0.5, &lines);
    for (want, 0..) |line, i| try testing.expectEqualStrings(line, if (i < n) lines[i] else "");
    try testing.expectEqual(want.len, n);
}

test "a line of Chinese or Japanese ends between any two characters, but not before a full stop or after a bracket" {
    var k: Kit = undefined;
    try k.init(&.{han});
    try expectLines(&k, "漢字文件夹报告", "漢字文", &.{ "漢字文", "件夹报", "告" });
    try expectLines(&k, "漢字文。件夹", "漢字文", &.{ "漢字", "文。件", "夹" });
    try expectLines(&k, "漢字「文件」", "漢字「", &.{ "漢字", "「文", "件」" });
    // Not in the middle of an English word beside them.
    try expectLines(&k, "漢字 write漢字", "漢字 writ", &.{ "漢字", "write漢", "字" });
    // Only at spaces elsewhere.
    try expectLines(&k, "ab cdefg hi", "ab cde", &.{ "ab", "cdefg", "hi" });
    try testing.expect(!unicode.mayBreak('a', 'b') and !unicode.mayBreak('5', '%'));
    try testing.expect(unicode.mayBreak('a', 0x6f22) and unicode.mayBreak(0x6f22, 'a') and unicode.mayBreak(0xd55c, 0xad6d));
    for ([_]u21{ 0x3001, 0x3002, 0xff0c, 0x300d, 0x30fc, 0x3063, ')', 0x2026 }) |c| try testing.expect(!unicode.mayBreak(0x6f22, c));
    for ([_]u21{ 0x300c, 0xff08, '(', 0x201c }) |c| try testing.expect(!unicode.mayBreak(c, 0x6f22) and unicode.mayBreak(0x6f22, c));
}

test "a letter and a mark the font lacks go to another font together, if one has both" {
    // Inter without its accents: "x" with a caron above is no single character, so the mark is asked for.
    var bare: [inter_medium.len]u8 = undefined;
    @memcpy(&bare, inter_medium);
    try hide(&bare, 0x302);
    var others: Others = .init(&.{ han, inter_bold });
    var fonts: fonts_mod.Fonts = .{ .others = &others };
    _ = try fonts.add(&bare);
    try testing.expectEqual(0, fonts.get(0).font.glyphIndex(0x302));
    var buf: [100]u8 = undefined;
    try testing.expectEqualStrings(".:1 1:1 1:2 .:1", try pieces(&fonts, "ax\u{302}b", &buf));
    // The letter stays where it is when no other font has both.
    others = .init(&.{han});
    try testing.expectEqualStrings(".:1 ?:2", try pieces(&fonts, "x\u{302}", &buf));
}

/// Makes a font say it has no letter for `code`.
fn hide(data: []u8, code: u16) !void {
    const font: Font = try .init(data);
    try testing.expect(font.cmap_format == 12);
    const groups = std.mem.readInt(u32, data[font.cmap + 12 ..][0..4], .big);
    for (0..groups) |i| {
        const at = font.cmap + 16 + i * 12;
        const first = std.mem.readInt(u32, data[at..][0..4], .big);
        const last = std.mem.readInt(u32, data[at + 4 ..][0..4], .big);
        if (code < first or code > last) continue;
        // The whole group, as far as its first character: the others in it aren't used here.
        std.mem.writeInt(u32, data[at + 4 ..][0..4], first, .big);
        std.mem.writeInt(u32, data[at + 8 ..][0..4], if (first == code) 0 else std.mem.readInt(u32, data[at + 8 ..][0..4], .big), .big);
    }
}

test "threads that ask for the same letters get the same ones" {
    var k: Kit = undefined;
    try k.init(&.{ han, thai });
    const words = "漢字文件夹报告วัดี한국x";
    const Job = struct {
        fn run(fonts: *const fonts_mod.Fonts, wide: *f32) void {
            for (0..50) |_| wide.* = layout.measure(fonts, .{ .size = 17 }, words);
        }
    };
    var wide: [4]f32 = @splat(0);
    var threads: [3]std.Thread = undefined;
    for (&threads, wide[1..]) |*t, *w| t.* = try .spawn(.{}, Job.run, .{ &k.fonts, w });
    Job.run(&k.fonts, &wide[0]);
    for (threads) |t| t.join();
    for (wide) |w| try testing.expectEqual(wide[0], w);
    try testing.expect(wide[0] > 17 * 9);
    try testing.expectEqual(2, k.others.count);
}

test "a replay paints them, whole and in parts, and nothing outside the line's box" {
    var k: Kit = undefined;
    try k.init(&.{ han, thai });
    var cache: cache_mod.GlyphCache = try .init(testing.allocator, .{});
    defer cache.deinit();
    var r: render.Renderer = .{ .fonts = &k.fonts, .cache = &cache };
    var l: draw.List = .init(testing.allocator);
    defer l.deinit();
    _ = try render.addText(&l, &k.fonts, .{ .size = 20 }, 4, 6, .black, "漢字 วัดี Ag", null);
    const w = 200;
    const h = 40;
    var whole: [w * h]u32 = @splat(0xffffffff);
    var parts: [w * h]u32 = @splat(0xffffffff);
    var a: draw.Canvas = .init(&whole, w, h, .argb8888, .one);
    draw.replay(&a, &l, &.{.sized(0, 0, w, h)}, .{ .text = r.textRenderer() });
    var b: draw.Canvas = .init(&parts, w, h, .argb8888, .one);
    for (0..10) |i| draw.replay(&b, &l, &.{.sized(@intCast(i * 20), 0, 20, h)}, .{ .text = r.textRenderer() });
    try testing.expectEqualSlices(u32, &whole, &parts);
    var inked: usize = 0;
    for (whole) |p| inked += @intFromBool(p != 0xffffffff);
    try testing.expect(inked > 300);
}

test "golden: letters from other fonts beside Inter, regular and bold, at 1× and 2×" {
    for ([_]u32{ 1, 2 }) |s| {
        var others: Others = .init(&.{ han, thai });
        var fonts: fonts_mod.Fonts = .{ .others = &others };
        _ = try fonts.add(inter_medium);
        _ = try fonts.add(inter_bold);
        var cache: cache_mod.GlyphCache = try .init(testing.allocator, .{});
        defer cache.deinit();
        var r: render.Renderer = .{ .fonts = &fonts, .cache = &cache };
        const w = 260 * s;
        const h = 96 * s;
        const px = try testing.allocator.alloc(u32, w * h);
        defer testing.allocator.free(px);
        @memset(px, 0xffffffff);
        var c: draw.Canvas = .init(px, w, h, .argb8888, .whole(s));
        for (0..2) |i| {
            const y: f32 = @floatFromInt(4 + i * 46);
            const face: face_mod.FaceId = @intCast(i);
            _ = r.drawText(&c, .{ .face = face, .size = 16 }, 8, y, .black, "Report 报告 漢字文件夹 한국어", null);
            _ = r.drawText(&c, .{ .face = face, .size = 13 }, 8, y + 22, .black, "ひらがな、カタっー。 วัดี 写真", null);
        }
        var name: [40]u8 = undefined;
        try draw.golden.expect(testing.allocator, try std.fmt.bufPrint(&name, "text-others-{d}x", .{s}), &c);
    }
}

var fuzz_font: [han.len]u8 = undefined;

/// Everything the text layer does with a font whose outlines are PostScript ones.
fn exercise(data: []const u8) !void {
    var k: Kit = undefined;
    try k.init(&.{data});
    const style: face_mod.Style = .{ .size = 12 };
    const words = "abcdefghijklmnop漢字、한각";
    _ = layout.measure(&k.fonts, style, words);
    _ = layout.ink(&k.fonts, style, words);
    var cache: cache_mod.GlyphCache = try .init(testing.allocator, .{ .slots = 64, .bytes = 1 << 16, .max_side = 256 });
    defer cache.deinit();
    for ([_]?face_mod.Face{ face_mod.Face.init(data) catch null, face_mod.Face.initVariable(data, &.{.wght(600)}) catch null }) |maybe| {
        const face = maybe orelse continue;
        for (0..@min(face.font.glyph_count, 24)) |g| _ = cache.get(1, &face, 20, @intCast(g), 1);
    }
}

test "fuzz: damaged PostScript outlines never crash or hang (deterministic rounds)" {
    var prng: std.Random.DefaultPrng = .init(0x636666);
    const rnd = prng.random();
    for (0..@import("build_options").fuzz_rounds) |i| {
        const from: []const u8 = switch (i % 3) {
            0 => steps,
            1 => han_static,
            else => han,
        };
        const data = fuzz_font[0..from.len];
        @memcpy(data, from);
        const read = @import("bytes.zig");
        const table = read.table(data, "CFF2") catch read.table(data, "CFF ") catch unreachable;
        for (0..1 + rnd.uintLessThan(usize, 10)) |_| {
            const reach: usize = if (rnd.boolean()) 120 else data.len;
            data[@min(table + rnd.uintLessThan(usize, reach), data.len - 1)] = switch (rnd.uintLessThan(u8, 5)) {
                0 => 0,
                1 => 0xff,
                // A step, not a number.
                2 => rnd.uintLessThan(u8, 32),
                3 => 29,
                else => rnd.int(u8),
            };
        }
        try exercise(data[0..if (rnd.uintLessThan(u8, 8) == 0) rnd.uintLessThan(usize, data.len) else data.len]);
    }
}

fn fuzzOne(_: void, smith: *testing.Smith) anyerror!void {
    const data = fuzz_font[0..han_static.len];
    @memcpy(data, han_static);
    var n: usize = 0;
    while (n < 32 and !smith.eos()) : (n += 1) data[smith.value(u32) % data.len] = smith.value(u8);
    try exercise(data[0 .. data.len - smith.value(u16) % 512]);
}

test "fuzz: PostScript outlines (zig build fuzz-text --fuzz)" {
    try testing.fuzz({}, fuzzOne, .{});
}

var late_again: u64 = 1;

fn lateAsk(_: u21, _: bool, nth: usize) ?others_mod.File {
    late_kit.others.again.store(late_again, .monotonic);
    return if (late_again == 0 and nth == 0) .{ .data = han } else null;
}

var late_kit: Kit = undefined;

test "a font that is still looked for isn't taken for one that there isn't" {
    const k = &late_kit;
    try k.init(&.{});
    k.others.ask = &lateAsk;
    var buf: [100]u8 = undefined;
    try testing.expectEqualStrings("?:3", try pieces(&k.fonts, "漢", &buf));
    late_again = 0;
    try testing.expectEqualStrings("1:3", try pieces(&k.fonts, "漢", &buf));
    const before = k.fonts.othersNumber();
    k.others.renew();
    try testing.expect(k.fonts.othersNumber() != before);
    try testing.expectEqualStrings("1:3", try pieces(&k.fonts, "漢", &buf));
}

//! Tests across the text layer: drawing through a draw-list replay (damage and full redraws agree,
//! steady frames allocate nothing), the text goldens, and the fuzz tests for the TrueType parser.

const std = @import("std");
const testing = std.testing;
const draw = @import("draw");
const font_mod = @import("font.zig");
const layout = @import("layout.zig");
const chars_mod = @import("chars.zig");
const face_mod = @import("face.zig");
const fonts_mod = @import("fonts.zig");
const cache_mod = @import("cache.zig");
const render = @import("render.zig");

const Color = draw.Color;
const inter_medium = @embedFile("inter_medium");
const inter_bold = @embedFile("inter_bold");

fn testFonts() !fonts_mod.Fonts {
    var f: fonts_mod.Fonts = .{};
    _ = try f.add(inter_medium);
    _ = try f.add(inter_bold);
    return f;
}

/// A settings row and a clock: the kinds of text zui's first screens show.
fn textScene(l: *draw.List, fonts: *const fonts_mod.Fonts, clock: []const u8) !void {
    l.reset();
    try l.element(1);
    _ = try render.addText(l, fonts, .{ .face = 1, .size = 20 }, 10, 6, Color.hex(0xf2f2f5), "Settings", null);
    try l.element(2);
    _ = try render.addText(l, fonts, .{ .size = 13 }, 10, 36, Color.hex(0xc8c8d0), "Focus follows the mouse pointer", 150);
    try l.element(3);
    _ = try render.addText(l, fonts, .{ .size = 13, .tabular = true }, 10, 56, Color.hex(0x7c9cff), clock, null);
    try l.element(4);
    _ = try render.addText(l, fonts, .{ .size = 11, .spacing = 0.5 }, 110, 58, Color.white.withAlpha(0.55), "AV Wa Ünï 01", null);
}

test "text: dirty-rect replays with text match a full redraw, and steady frames allocate nothing" {
    var counting: std.testing.FailingAllocator = .init(testing.allocator, .{});
    const gpa = counting.allocator();
    const fonts = try testFonts();
    var cache: cache_mod.GlyphCache = try .init(gpa, .{});
    defer cache.deinit();
    var renderer: render.Renderer = .{ .fonts = &fonts, .cache = &cache };
    var l: draw.List = .init(gpa);
    defer l.deinit();
    var d: draw.Damage = .init(gpa);
    defer d.deinit();
    const s: draw.Scale = .{ .per120 = 150 };
    const size = s.bufferSize(200, 84);
    const w = size[0];
    const h = size[1];
    const a_px = try testing.allocator.alloc(u32, w * h);
    defer testing.allocator.free(a_px);
    const b_px = try testing.allocator.alloc(u32, w * h);
    defer testing.allocator.free(b_px);
    var a: draw.Canvas = .init(a_px, w, h, .argb8888, s);
    var b: draw.Canvas = .init(b_px, w, h, .argb8888, s);
    const opts: draw.ReplayOptions = .{ .text = renderer.textRenderer() };
    const clocks = [_][]const u8{ "12:00", "12:01", "12:02", "12:03", "12:04", "12:05" };
    var at_ten: usize = 0;
    for (0..21) |frame| {
        if (frame == 10) at_ten = counting.allocations;
        try textScene(&l, &fonts, clocks[frame % clocks.len]);
        const dirty = try d.compute(&l, s, w, h);
        if (frame > 0) {
            // Only the clock changes: one dirty rectangle, about the clock's size.
            try testing.expectEqual(@as(usize, 1), dirty.len);
            try testing.expect(dirty.rects[0].width() < w / 2);
        }
        draw.replay(&a, &l, dirty.items(), opts);
        draw.replay(&a, &l, dirty.items(), opts);
        draw.replayAll(&b, &l, opts);
        try testing.expectEqualSlices(u32, b_px, a_px);
    }
    try testing.expectEqual(at_ten, counting.allocations);
}

test "text: the baseline lands on a whole device pixel at 1.5×" {
    const fonts = try testFonts();
    var l: draw.List = .init(testing.allocator);
    defer l.deinit();
    _ = try render.addText(&l, &fonts, .{ .size = 13 }, 0, 0.3, Color.white, "x", null);
    const run = l.commands.items[0].text;
    const s: f32 = 1.5;
    // The command keeps the exact baseline, between two rows here; the renderer rounds it, so ink starts on a row.
    try testing.expect(@round(run.baseline * s) != run.baseline * s);
    var cache: cache_mod.GlyphCache = try .init(testing.allocator, .{});
    defer cache.deinit();
    var renderer: render.Renderer = .{ .fonts = &fonts, .cache = &cache };
    var px: [40 * 40]u32 = undefined;
    var c: draw.Canvas = .init(&px, 40, 40, .xrgb8888, .{ .per120 = 180 });
    draw.replayAll(&c, &l, .{ .background = Color.black, .text = renderer.textRenderer() });
    // The x's bottom sits on the baseline: the row just above it is ink, the baseline row is not.
    const base: usize = @trunc(@round(run.baseline * s));
    var ink_above: u32 = 0;
    var ink_on: u32 = 0;
    for (0..40) |x| {
        ink_above = @max(ink_above, px[(base - 1) * 40 + x] & 0xff);
        ink_on = @max(ink_on, px[base * 40 + x] & 0xff);
    }
    try testing.expect(ink_above > 200);
    try testing.expect(ink_on < 60);
}

test "text: drawText paints what addText and a replay paint, cut or not" {
    const fonts = try testFonts();
    var cache: cache_mod.GlyphCache = try .init(testing.allocator, .{});
    defer cache.deinit();
    var renderer: render.Renderer = .{ .fonts = &fonts, .cache = &cache };
    var l: draw.List = .init(testing.allocator);
    defer l.deinit();
    const s: draw.Scale = .{ .per120 = 150 };
    const size = s.bufferSize(160, 40);
    const a_px = try testing.allocator.alloc(u32, size[0] * size[1]);
    defer testing.allocator.free(a_px);
    const b_px = try testing.allocator.alloc(u32, size[0] * size[1]);
    defer testing.allocator.free(b_px);
    const style: face_mod.Style = .{ .size = 13, .spacing = 0.3 };
    // Compare a title drawn directly, as in Lull, against the spelling a widget might receive.
    // Exercise clipping with a decomposed accent and an invisible selector as well.
    const titles = [_][2][]const u8{
        .{ "Focus follows the mouse", "Focus follows the mouse" },
        .{ "Café noir", "Cafe\u{301} noir" },
        .{ "Hạ Long Bay", "Ha\u{323} Long Bay" },
        .{ "❤ Rain", "❤\u{fe0f} Rain" },
    };
    for (titles) |pair| for ([_]?f32{ null, 150, 60, 35.75 }) |most| {
        @memset(a_px, 0xff000000);
        @memset(b_px, 0xff000000);
        var a: draw.Canvas = .init(a_px, size[0], size[1], .xrgb8888, s);
        var b: draw.Canvas = .init(b_px, size[0], size[1], .xrgb8888, s);
        l.reset();
        const listed = try render.addText(&l, &fonts, style, 4.3, 7.6, Color.white, pair[1], most);
        draw.replayAll(&a, &l, .{ .text = renderer.textRenderer() });
        const drawn = renderer.drawText(&b, style, 4.3, 7.6, Color.white, pair[0], most);
        try testing.expectEqual(listed, drawn);
        try testing.expectEqualSlices(u32, a_px, b_px);
    };
}

test "text: a 78 px face draws at 5x (the glyph cache's box limit)" {
    var fonts: fonts_mod.Fonts = .{};
    _ = try fonts.add(inter_medium);
    var cache: cache_mod.GlyphCache = try .init(testing.allocator, .{});
    defer cache.deinit();
    const px_size: f32 = 78 * 5;
    const g = cache.get(0, fonts.get(0), px_size, fonts.get(0).font.glyphIndex('8'), 0) orelse return error.TestUnexpectedResult;
    // An 8 is most of the cap height tall: about 0.7 em.
    try testing.expect(@as(f32, @floatFromInt(g.h)) > px_size * 0.6);
}

fn drawTextGolden(l: *draw.List, fonts: *const fonts_mod.Fonts) !void {
    l.reset();
    try l.box(.{ .x = 0, .y = 0, .w = 200, .h = 84 }, .{ .fill = Color.hex(0x1b1b21) }, null);
    try textScene(l, fonts, "12:34");
}

test "golden: a line of text at 1×, 1.5× and 2×" {
    const fonts = try testFonts();
    var cache: cache_mod.GlyphCache = try .init(testing.allocator, .{});
    defer cache.deinit();
    var renderer: render.Renderer = .{ .fonts = &fonts, .cache = &cache };
    var l: draw.List = .init(testing.allocator);
    defer l.deinit();
    try drawTextGolden(&l, &fonts);
    for ([_]struct { draw.Scale, []const u8 }{ .{ .one, "1x" }, .{ .{ .per120 = 180 }, "1.5x" }, .{ .whole(2), "2x" } }) |entry| {
        const size = entry[0].bufferSize(200, 84);
        const px = try testing.allocator.alloc(u32, size[0] * size[1]);
        defer testing.allocator.free(px);
        var c: draw.Canvas = .init(px, size[0], size[1], .xrgb8888, entry[0]);
        draw.replayAll(&c, &l, .{ .background = Color.black, .text = renderer.textRenderer() });
        var name: [32]u8 = undefined;
        try draw.golden.expect(testing.allocator, try std.mem.print(&name, "text-{s}", .{entry[1]}), &c);
    }
}

// ── Fuzzing ─────────────────────────────────────────────────────────────────────────────────

/// Rounds of the deterministic fuzz test; `-Dfuzz-rounds=100000` runs it in earnest.
const rounds: usize = @import("build_options").fuzz_rounds;

/// The font being mutated. A static, so a 400 KB copy doesn't sit on the stack.
var fuzz_font: [inter_medium.len]u8 = undefined;

/// Everything the parser does with a font: open it, map characters, outline and rasterise
/// glyphs, kern, measure. Must never crash, whatever the bytes.
fn exercise(data: []const u8, extra_glyphs: []const u16) void {
    var fonts: fonts_mod.Fonts = .{};
    _ = fonts.add(data) catch return;
    const face = fonts.get(0);
    const f = &face.font;
    var acc: [66 * 64]f32 = undefined;
    var mask: [64 * 64]f32 = undefined;
    const sample = "AVaW0123456789…é€ €";
    var chars: chars_mod.Chars = .{ .bytes = sample };
    var prev: u16 = 0;
    while (chars.next()) |ch| {
        const id = f.glyphIndex(ch.code);
        rasterise(f, id, &acc, &mask);
        if (face.kerning) |k| _ = k.pair(prev, id);
        prev = id;
    }
    for (extra_glyphs) |id| {
        rasterise(f, id, &acc, &mask);
        if (face.kerning) |k| _ = k.pair(id, prev);
    }
    _ = f.glyphIndex(0x1f600);
    _ = layout.measure(&fonts, .{ .size = 13, .tabular = true }, sample);
    var lines: [3][]const u8 = undefined;
    _ = layout.wrap(&fonts, .{ .size = 13 }, "Focus follows the mouse", 40, &lines);
}

fn rasterise(f: *const font_mod.Font, id: u16, acc: []f32, mask: []f32) void {
    @memset(mask, 0);
    var r: draw.Raster = .init(acc, 64, 64);
    r.scale = 48 / f.units_per_em;
    r.origin_x = 8;
    r.origin_y = 52;
    f.outline(id, &r, .identity) catch return;
    r.finish(mask);
}

/// The byte offsets of the font's tables, where a mutation does the most damage.
fn tableOffsets(data: []const u8, out: []usize) []usize {
    const count = std.mem.readInt(u16, data[4..6], .big);
    var n: usize = 0;
    for (0..@min(count, out.len)) |i| {
        out[n] = std.mem.readInt(u32, data[12 + i * 16 + 8 ..][0..4], .big);
        n += 1;
    }
    return out[0..n];
}

test "fuzz: mutated fonts never crash the parser (deterministic rounds)" {
    var prng: std.Random.DefaultPrng = .init(0x666f_6e74);
    const rnd = prng.random();
    var tables_buf: [32]usize = undefined;
    const tables = tableOffsets(inter_medium, &tables_buf);
    for (0..rounds) |_| {
        @memcpy(&fuzz_font, inter_medium);
        const mutations = 1 + rnd.uintLessThan(usize, 16);
        for (0..mutations) |_| {
            const where: usize = switch (rnd.uintLessThan(u8, 4)) {
                // The table directory and the first tables' headers.
                0 => rnd.uintLessThan(usize, 12 + 17 * 16),
                // Near the start of a table: headers, counts, offsets.
                1, 2 => @min(tables[rnd.uintLessThan(usize, tables.len)] + rnd.uintLessThan(usize, 64), fuzz_font.len - 1),
                else => rnd.uintLessThan(usize, fuzz_font.len),
            };
            fuzz_font[where] = switch (rnd.uintLessThan(u8, 5)) {
                0 => 0,
                1 => 0xff,
                2 => 0x80,
                3 => 0x7f,
                else => rnd.int(u8),
            };
        }
        // Sometimes cut the file short.
        const len = if (rnd.uintLessThan(u8, 8) == 0) rnd.uintLessThan(usize, fuzz_font.len) else fuzz_font.len;
        var extra: [8]u16 = undefined;
        for (&extra) |*g| g.* = rnd.int(u16) % 3000;
        exercise(fuzz_font[0..len], &extra);
    }
}

/// One input for `zig build test --fuzz`: up to 32 (offset, byte) changes to Inter, then the parser.
fn fuzzOne(_: void, smith: *std.testing.Smith) anyerror!void {
    @memcpy(&fuzz_font, inter_medium);
    var n: usize = 0;
    while (n < 32 and !smith.eos()) : (n += 1) {
        const where = smith.value(u32) % fuzz_font.len;
        fuzz_font[where] = smith.value(u8);
    }
    const len = fuzz_font.len - smith.value(u16) % 4096;
    var extra: [4]u16 = undefined;
    for (&extra) |*g| g.* = smith.value(u16);
    exercise(fuzz_font[0..len], &extra);
}

test "fuzz: TrueType parser (zig build test --fuzz)" {
    // Without --fuzz, each corpus input runs once, then an empty one (the font as it is). The
    // input here zeroes a byte of the first table offset (Smith reads 8-byte little-endian values).
    const zero_offset = [_]u8{0} ++ std.mem.toBytes(@as(u64, 20)) ++ std.mem.toBytes(@as(u64, 0));
    try std.testing.fuzz({}, fuzzOne, .{ .corpus = &.{&zero_offset} });
}

test "text: ink boxes a symbol by what shows, below the middle of the line box" {
    const fonts = try testFonts();
    const style: face_mod.Style = .{ .size = 100 };
    const face = fonts.get(0);
    // "=" sits on the maths axis: its ink is above the baseline and its middle lower than the
    // middle of the line box (ascender to descender) that labels are usually centred by.
    const eq = layout.ink(&fonts, style, "=").?;
    try testing.expect(eq.left > 0 and eq.right <= layout.measure(&fonts, style, "="));
    try testing.expect(eq.top < eq.bottom and eq.bottom < 0);
    const line_middle = face.ascent(100) - face.lineHeight(100) / 2;
    try testing.expect(-(eq.top + eq.bottom) / 2 < line_middle - 5);
    // "H" fills the cap height from the baseline; two of them reach twice as far.
    const h = layout.ink(&fonts, style, "H").?;
    try testing.expectApproxEqAbs(@as(f32, 0), h.bottom, 0.01);
    const hh = layout.ink(&fonts, style, "HH").?;
    try testing.expect(hh.right > h.right + 50);
    try testing.expectEqual(@as(?layout.Ink, null), layout.ink(&fonts, style, "  "));
}

fn neverDrawn(_: *anyopaque, _: *draw.Canvas, _: *const draw.list.Text, _: []const u8) void {
    @panic("drawn on one thread");
}

test "helpers paint the same pixels as one thread: cold, warm, clipped, with too many shadows, and whatever their number" {
    const t = testing;
    const w = 1100;
    const h = 700;
    const os = @import("os");
    var fonts: fonts_mod.Fonts = .{};
    _ = try fonts.add(@embedFile("inter_medium"));
    const varied = try fonts.addVariable(@embedFile("inter_variable"), &.{.wght(430)});
    const want = try t.allocator.alloc(u32, w * h);
    defer t.allocator.free(want);
    const got = try t.allocator.alloc(u32, w * h);
    defer t.allocator.free(got);
    const picture = try t.allocator.alloc(u32, 90 * 70);
    defer t.allocator.free(picture);
    for (picture, 0..) |*p, i| p.* = 0xff000000 | @as(u32, @truncate(i *% 2654435761)) >> 8;
    const paint_cache = try t.allocator.create(draw.canvas.PaintCache);
    defer t.allocator.destroy(paint_cache);

    var l: draw.List = .init(t.allocator);
    defer l.deinit();
    var crew: os.Crew = .{};
    defer crew.deinit();
    const real_cores = crew.workers();
    // Each `workers` with few shadows and with more than the cache keeps.
    for ([_]u8{ 1, 2, 3 }, 0..) |most, i_most| for ([_]usize{ 5, 60 }) |shadows| {
        if (most == 1 and shadows == 60) continue;
        const format: draw.Format = if (i_most % 2 == 0) .argb8888 else .xrgb8888;
        crew.deinit();
        crew.most = most;
        // The number is what is tested, not the machine's.
        crew.cores = @intCast(@max(real_cores, 3));
        var prng: std.Random.DefaultPrng = .init(@as(u64, most) * 100 + shadows);
        const rng = prng.random();
        l.reset();
        try l.box(.{ .w = w, .h = h }, .{ .fill = if (format == .argb8888) .hexAlpha(0x202630, 0.7) else .hex(0x202630) }, null);
        var g: draw.canvas.Gradient = .{ .rect = .{ .x = 30, .y = 20, .w = 700, .h = 400 }, .radius = 13, .angle = 47, .stop_count = 2 };
        g.stops[0] = .{ .at = 0, .color = .hex(0x2a3052) };
        g.stops[1] = .{ .at = 1, .color = .hexAlpha(0xfa4161, 0.8) };
        try l.gradient(g);
        for (0..shadows) |i| {
            const rect: draw.Rect = .{ .x = rng.float(f32) * 700, .y = rng.float(f32) * 480, .w = 30 + rng.float(f32) * 150, .h = 20 + rng.float(f32) * 100 };
            if (i % 4 == 1) try l.pushClip(.{ .x = rect.x + 9, .y = rect.y - 5, .w = 60, .h = 70 });
            try l.box(rect, .{ .radius = @floatFromInt(i % 14), .fill = .hexAlpha(0x447755, 0.5), .border = .{ .width = 1, .color = .white } }, .{ .dy = 2, .blur = 8 + rng.float(f32) * 9, .color = .hexAlpha(0x123456, 0.4) });
            _ = try render.addText(&l, &fonts, .{ .face = if (i % 2 == 0) 0 else varied, .size = 12 + rng.float(f32) * 20 }, rect.x, rect.y, .white, "Hafen, Möwe and 12:07", null);
            if (i % 3 == 0) try l.path(rect, .{ 24, 24 }, &.{&.{ .{ 2, 3 }, .{ 22, 6 }, .{ 9, 21 } }}, .{ .fill = .hexAlpha(0xffaa33, 0.6), .stroke = .black, .stroke_width = 1.5 });
            if (i % 3 == 1) try l.image(.{ .rect = rect, .image = .{ .pixels = picture, .width = 90, .height = 70 }, .radius = 9, .opacity = 0.8 });
            if (i % 5 == 2) try l.dithered(rect, .{ .burst = .{ .radius = 9, .exponent = 4, .light = .{ .from = .{ 20, 15 }, .t = 0.2, .color = .white } } });
            if (i % 4 == 1) try l.popClip();
        }
        // Some of it glides.
        for (l.commands.items[1..], 0..) |*cmd, i| if (i % 3 == 0) switch (cmd.*) {
            .box => |*b| b.moving = true,
            .text => |*x| x.moving = true,
            else => {},
        };
        var plain_glyphs: cache_mod.GlyphCache = try .init(t.allocator, .{});
        defer plain_glyphs.deinit();
        var glyphs: cache_mod.GlyphCache = try .init(t.allocator, .{});
        defer glyphs.deinit();
        var plain: render.Renderer = .{ .fonts = &fonts, .cache = &plain_glyphs };
        var shared: render.Renderer = .{ .fonts = &fonts, .cache = &glyphs };
        paint_cache.* = .{};
        var a: draw.Canvas = .init(want, w, h, format, .{ .per120 = 150 });
        a.cache = null;
        var b: draw.Canvas = .init(got, w, h, format, .{ .per120 = 150 });
        b.cache = paint_cache;
        const bg: draw.Color = .hexAlpha(0x334455, 0.5);
        // All of it cold, then warm, then a large part of it.
        for ([_]draw.DeviceRect{ a.whole(), a.whole(), .sized(13, 9, 1080, 681) }, 0..) |area, pass| {
            @memset(want, 0x80123456);
            @memset(got, 0x80123456);
            draw.replay(&a, &l, &.{area}, .{ .background = bg, .text = plain.textRenderer() });
            var words = shared.textRenderer();
            // Once everything is known, the helpers do it all: nothing is drawn the usual way.
            if (pass > 0 and most > 1 and shadows == 5) words.drawRun = neverDrawn;
            draw.replay(&b, &l, &.{area}, .{ .background = bg, .text = words, .helpers = .of(&crew) });
            try t.expect(std.mem.eql(u32, want, got));
        }
        try t.expectEqual(plain_glyphs.rasterised, glyphs.rasterised);
        try t.expect(b.cache.?.busy.tryLock());
        b.cache.?.busy.unlock();
        // What they used went back, and it is all there again when it is needed.
        draw.replay_mod.giveBack();
        draw.replay(&b, &l, &.{b.whole()}, .{ .background = bg, .text = shared.textRenderer(), .helpers = .of(&crew) });
        draw.replay(&a, &l, &.{a.whole()}, .{ .background = bg, .text = plain.textRenderer() });
        try t.expect(std.mem.eql(u32, want, got));
    };
}

test "drawKnown draws only what the cache has, and leaves it as it was" {
    var fonts: fonts_mod.Fonts = .{};
    _ = try fonts.add(@embedFile("inter_medium"));
    var cache: cache_mod.GlyphCache = try .init(testing.allocator, .{});
    defer cache.deinit();
    var r: render.Renderer = .{ .fonts = &fonts, .cache = &cache };
    var want: [120 * 30]u32 = @splat(0);
    var got: [120 * 30]u32 = @splat(0);
    var a: draw.Canvas = .init(&want, 120, 30, .argb8888, .one);
    var b: draw.Canvas = .init(&got, 120, 30, .argb8888, .one);
    const run: draw.list.Text = .{ .bounds = .{ .w = 120, .h = 30 }, .x = 4.3, .baseline = 20, .face = 0, .size = 15, .color = .white };
    try testing.expect(!r.drawKnown(&b, &run, "Hafen"));
    try testing.expectEqual(0, cache.count);
    r.drawRun(&a, &run, "Hafen");
    const n = cache.rasterised;
    try testing.expect(r.drawKnown(&b, &run, "Hafen"));
    try testing.expectEqualSlices(u32, &want, &got);
    try testing.expect(!r.drawKnown(&b, &run, "Hafenx"));
    try testing.expectEqual(n, cache.rasterised);
}

test "a glyph cache at rest holds no letters, and the next picture is the same" {
    var fonts: fonts_mod.Fonts = .{};
    _ = try fonts.add(@embedFile("inter_medium"));
    var counting: std.testing.FailingAllocator = .init(testing.allocator, .{});
    var cache: cache_mod.GlyphCache = try .init(counting.allocator(), .{});
    defer cache.deinit();
    const held = counting.allocated_bytes - counting.freed_bytes;
    var r: render.Renderer = .{ .fonts = &fonts, .cache = &cache };
    var px: [2][400 * 120]u32 = @splat(@splat(0));
    const run: draw.list.Text = .{ .bounds = .{ .w = 400, .h = 120 }, .x = 4.3, .baseline = 90, .face = 0, .size = 90, .color = .white };
    cache.pictures.painted = 7; // A count that goes on.
    for (&px) |*p| {
        var canvas: draw.Canvas = .init(p, 400, 120, .argb8888, .one);
        r.drawRun(&canvas, &run, "Hafen");
        try testing.expect(counting.allocated_bytes - counting.freed_bytes > held);
        cache.rest();
        try testing.expectEqual(held, counting.allocated_bytes - counting.freed_bytes);
        cache.rest(); // Twice is as good as once.
        try testing.expectEqual(7, cache.pictures.painted);
    }
    try testing.expect(std.mem.findNone(u32, &px[0], &.{0}) != null);
    try testing.expectEqualSlices(u32, &px[0], &px[1]);
}

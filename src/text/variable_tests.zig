//! Tests of variable fonts on the real Inter Variable: every number is held to what fontTools and
//! HarfBuzz say (testing/inter_variable.zig), then instances are taken through layout, the glyph
//! cache, drawing, damage and allocation, and broken fonts through all of it.

const std = @import("std");
const testing = std.testing;
const draw = @import("draw");
const font_mod = @import("font.zig");
const variable = @import("variable.zig");
const layout = @import("layout.zig");
const chars_mod = @import("chars.zig");
const face_mod = @import("face.zig");
const fonts_mod = @import("fonts.zig");
const render = @import("render.zig");
const GlyphCache = @import("cache.zig").GlyphCache;
const reference = @import("testing/inter_variable.zig");

const Coordinate = variable.Coordinate;
const Color = draw.Color;
const inter = @embedFile("inter_variable");
const inter_medium = @embedFile("inter_medium");

fn faceAt(i: usize) !face_mod.Face {
    const at = reference.instances[i];
    return .initVariable(inter, &.{ .wght(at.wght), .opsz(at.opsz) });
}

fn glyphOf(face: *const face_mod.Face, char: []const u8) u16 {
    return face.font.glyphIndex(std.unicode.utf8Decode(char) catch unreachable);
}

/// Takes an outline's signed area, centroid, control-point box and points.
const Shape = struct {
    pen: [2]f64 = .{ 0, 0 },
    start: [2]f64 = .{ 0, 0 },
    area: f64 = 0,
    moment: [2]f64 = .{ 0, 0 },
    box: [4]f32 = .{ std.math.inf(f32), std.math.inf(f32), -std.math.inf(f32), -std.math.inf(f32) },
    points: [512][2]f32 = undefined,
    len: usize = 0,

    fn point(s: *Shape, x: f32, y: f32) [2]f64 {
        s.box = .{ @min(s.box[0], x), @min(s.box[1], y), @max(s.box[2], x), @max(s.box[3], y) };
        s.points[s.len] = .{ x, y };
        s.len += 1;
        return .{ x, y };
    }

    fn line(s: *Shape, to: [2]f64) void {
        const cross = s.pen[0] * to[1] - to[0] * s.pen[1];
        s.area += cross / 2;
        for (&s.moment, s.pen, to) |*m, a, b| m.* += cross * (a + b) / 6;
        s.pen = to;
    }

    pub fn moveTo(s: *Shape, x: f32, y: f32) void {
        s.pen = s.point(x, y);
        s.start = s.pen;
    }

    pub fn lineTo(s: *Shape, x: f32, y: f32) void {
        s.line(s.point(x, y));
    }

    pub fn quadTo(s: *Shape, cx: f32, cy: f32, x: f32, y: f32) void {
        const a = s.pen;
        const c = s.point(cx, cy);
        const b = s.point(x, y);
        for (1..17) |i| {
            const t = @as(f64, @floatFromInt(i)) / 16;
            const u = 1 - t;
            s.line(.{ u * u * a[0] + 2 * u * t * c[0] + t * t * b[0], u * u * a[1] + 2 * u * t * c[1] + t * t * b[1] });
        }
    }

    pub fn close(s: *Shape) void {
        s.line(s.start);
    }
};

test "a variable font says what it can vary" {
    const found = try variable.axes(inter);
    try testing.expectEqual(@as(usize, 2), found.slice().len);
    try testing.expectEqualDeep(variable.Axis{ .tag = "opsz".*, .min = 14, .default = 14, .max = 32 }, found.slice()[0]);
    try testing.expectEqualDeep(variable.Axis{ .tag = "wght".*, .min = 100, .default = 400, .max = 900 }, found.find("wght").?);
    try testing.expect(found.find("slnt") == null);
    // A static font, and bytes that aren't one.
    try testing.expectError(error.NotVariable, variable.axes(inter_medium));
    try testing.expectError(error.BadFont, variable.axes("not a font at all"));
}

test "coordinates land where avar puts them, not on a straight line" {
    for (reference.instances) |at| {
        const v: variable.Variation = try .init(inter, &.{ .wght(at.wght), .opsz(at.opsz) });
        // One step of 2.14 fixed point: which way a tie rounds differs between engines.
        for (at.coords, v.coords[0..2]) |want, got| try testing.expect(@abs(@as(i32, want) - got) <= 1);
    }
    // 650 is half of the way from 400 to 900; Inter draws it 45% of the way.
    const v: variable.Variation = try .init(inter, &.{.wght(650)});
    try testing.expectApproxEqAbs(@as(f32, 0.45), @as(f32, @floatFromInt(v.coords[1])) / 16384, 1e-3);
}

test "outlines and advances are what fontTools makes of them, composites and the space too" {
    var composites: usize = 0;
    for (reference.glyphs) |want| {
        const face = try faceAt(want.in);
        const id = glyphOf(&face, want.char);
        errdefer std.debug.print("'{s}' in instance {d}\n", .{ want.char, want.in });
        try testing.expectApproxEqAbs(want.advance, face.font.advance(id), 0.002);
        var got: Shape = .{};
        try face.font.outline(id, &got, .identity);
        if (want.area == 0) {
            try testing.expectEqual(@as(usize, 0), got.len);
            continue;
        }
        try testing.expectApproxEqAbs(want.area, got.area, 2);
        for (want.centre, got.moment) |c, m| try testing.expectApproxEqAbs(c, m / got.area, 0.005);
        for (want.box, got.box) |a, b| try testing.expectApproxEqAbs(a, b, 0.002);
        if (std.mem.find(u8, "éÅếŵ", want.char) != null) composites += 1;
    }
    try testing.expectEqual(@as(usize, 4 * reference.instances.len), composites);
}

test "every point of an in-between outline is where fontTools has it" {
    for (reference.outlines) |want| {
        const face = try faceAt(want.in);
        var got: Shape = .{};
        try face.font.outline(glyphOf(&face, want.char), &got, .identity);
        // The same set of points, whichever one each side starts at.
        for (got.points[0..got.len]) |p| try testing.expect(near(want.points, p));
        for (want.points) |p| try testing.expect(near(got.points[0..got.len], p));
    }
}

fn near(points: []const [2]f32, p: [2]f32) bool {
    for (points) |q| if (@abs(p[0] - q[0]) < 0.003 and @abs(p[1] - q[1]) < 0.003) return true;
    return false;
}

test "kerning varies as fontTools says, over every lookup of the feature" {
    var kerned: usize = 0;
    for (reference.pairs) |want| {
        const face = try faceAt(want.in);
        const left = face.font.glyphIndex(want.chars[0]);
        const right = glyphOf(&face, want.chars[1..]);
        errdefer std.debug.print("{s} in instance {d}\n", .{ want.chars, want.in });
        try testing.expectApproxEqAbs(want.kern, face.kern(left, right), 0.002);
        if (want.kern != 0) kerned += 1;
    }
    try testing.expect(kerned > reference.pairs.len / 2);
}

test "a line is as wide as HarfBuzz lays it out" {
    var fonts: fonts_mod.Fonts = .{};
    for (reference.instances) |at| _ = try fonts.addVariable(inter, &.{ .wght(at.wght), .opsz(at.opsz) });
    for (reference.lines) |want| {
        const style: face_mod.Style = .{ .face = @intCast(want.in), .size = 2048 };
        const got = layout.measure(&fonts, style, want.words);
        // HarfBuzz rounds each advance and each kern to a whole unit of 2048.
        const glyphs: f32 = @floatFromInt(try std.unicode.utf8CountCodepoints(want.words));
        try testing.expectApproxEqAbs(want.width, got, glyphs);
    }
}

test "without HVAR the advances come from the outlines' phantom points, and are the same" {
    const gpa = testing.allocator;
    const bytes = try gpa.dupe(u8, inter);
    defer gpa.free(bytes);
    @memcpy(bytes[std.mem.find(u8, bytes[0..512], "HVAR").?..][0..4], "xVAR");
    for (reference.instances) |at| {
        const settings = [_]Coordinate{ .wght(at.wght), .opsz(at.opsz) };
        const with: font_mod.Font = try .initVariable(inter, &settings);
        const without: font_mod.Font = try .initVariable(bytes, &settings);
        try testing.expect(without.variation.?.advances == null);
        var id: u16 = 0;
        while (id < with.glyph_count) : (id += 7) {
            // Inter's HVAR was made from the same deltas, each rounded once more.
            try testing.expectApproxEqAbs(with.advance(id), without.advance(id), 1.5);
        }
    }
}

/// Inter with some bytes changed, to make a font it isn't.
fn altered(gpa: std.mem.Allocator, changes: []const struct { tag: *const [4]u8, at: usize, to: []const u8 }) ![]u8 {
    const bytes = try gpa.dupe(u8, inter);
    for (changes) |c| {
        const record = std.mem.find(u8, inter[0..512], c.tag).?;
        const table = std.mem.readInt(u32, inter[record + 8 ..][0..4], .big);
        @memcpy(bytes[table + c.at ..][0..c.to.len], c.to);
    }
    return bytes;
}

test "a font whose line height varies gets its ascender and descender from MVAR" {
    // Inter's doesn't, so two of its other metrics stand in: the strikeout's offset as the
    // ascender, its size as the descender. fontTools gives their deltas at 650, 24.
    const bytes = try altered(testing.allocator, &.{
        .{ .tag = "MVAR", .at = 12, .to = "hasc" },
        .{ .tag = "MVAR", .at = 20, .to = "hdsc" },
    });
    defer testing.allocator.free(bytes);
    const face: face_mod.Face = try .initVariable(bytes, &.{ .wght(650), .opsz(24) });
    try testing.expectApproxEqAbs(@as(f32, 1984 - 20.555), face.font.ascender, 0.01);
    try testing.expectApproxEqAbs(@as(f32, -494 + 48.401), face.font.descender, 0.01);
    try testing.expectApproxEqAbs((1984 - 20.555 + 494 - 48.401) / 2048.0 * 20, face.lineHeight(20), 0.001);
    // Inter's own line height is the same at every weight, so text set in two lines up.
    try testing.expectEqual((try faceAt(1)).lineHeight(20), (try faceAt(2)).lineHeight(20));
}

test "a font that varies in ways zui can't follow is refused, not drawn wrong" {
    const gpa = testing.allocator;
    const avar2 = try altered(gpa, &.{.{ .tag = "avar", .at = 0, .to = &.{ 0, 2 } }});
    defer gpa.free(avar2);
    try testing.expectError(error.UnsupportedFont, face_mod.Face.initVariable(avar2, &.{.wght(500)}));
    const many = try altered(gpa, &.{.{ .tag = "fvar", .at = 8, .to = &.{ 0, variable.max_axes + 1 } }});
    defer gpa.free(many);
    try testing.expectError(error.UnsupportedFont, variable.axes(many));
    // Axes and deltas that disagree about how many there are.
    const uneven = try altered(gpa, &.{.{ .tag = "gvar", .at = 4, .to = &.{ 0, 3 } }});
    defer gpa.free(uneven);
    try testing.expectError(error.BadFont, face_mod.Face.initVariable(uneven, &.{.wght(500)}));
    // The static API still reads all three at their defaults.
    for ([_][]const u8{ avar2, many, uneven }) |bytes| _ = try face_mod.Face.init(bytes);
}

test "a value past an axis's end is at the end; anything else wrong is an error" {
    const end = [_]Coordinate{ .wght(5000), .opsz(-3) };
    const v: variable.Variation = try .init(inter, &end);
    try testing.expectEqualSlices(i16, &.{ 0, 16384 }, v.coords[0..2]);
    try testing.expectEqual(@as(?f32, 900), v.weight);

    const nan = std.math.nan(f32);
    try testing.expectError(error.BadCoordinate, variable.Variation.init(inter, &.{.wght(nan)}));
    try testing.expectError(error.BadCoordinate, variable.Variation.init(inter, &.{.wght(std.math.inf(f32))}));
    try testing.expectError(error.BadCoordinate, variable.Variation.init(inter, &.{ .wght(400), .wght(500) }));
    try testing.expectError(error.UnknownAxis, variable.Variation.init(inter, &.{.wdth(80)}));
    try testing.expectError(error.UnknownAxis, variable.Variation.init(inter, &.{.of("GRAD", 0)}));
    try testing.expectError(error.NotVariable, variable.Variation.init(inter_medium, &.{.wght(400)}));
    try testing.expectError(error.BadFont, face_mod.Face.initVariable(inter[0..4000], &.{.wght(400)}));

    // Nothing is added, and a face that can't move stays where it was.
    var fonts: fonts_mod.Fonts = .{};
    try testing.expectError(error.NotVariable, fonts.addVariable(inter_medium, &.{}));
    try testing.expectEqual(@as(u8, 0), fonts.count);
    const face = try fonts.addVariable(inter, &.{.wght(321)});
    const before = fonts.get(face).*;
    try testing.expectError(error.UnknownAxis, fonts.vary(face, &.{ .wght(700), .slnt(-8) }));
    try testing.expectEqual(before.variationKey(), fonts.get(face).variationKey());
    try testing.expectEqual(before.digit_advance, fonts.get(face).digit_advance);
    while (fonts.count < fonts_mod.Fonts.max_faces) _ = try fonts.addVariable(inter, &.{});
    try testing.expectError(error.TooManyFaces, fonts.addVariable(inter, &.{}));
}

test "instances share the font's bytes, and add and byWeight still mean what they did" {
    var fonts: fonts_mod.Fonts = .{};
    // A variable font added the old way is drawn at its defaults, as before.
    const plain = try fonts.add(inter);
    const regular = try fonts.addVariable(inter, &.{});
    const body = try fonts.addVariable(inter, &.{ .wght(437), .opsz(15) });
    const title = try fonts.addVariable(inter, &.{ .wght(690), .opsz(32) });
    const medium = try fonts.add(inter_medium);
    for ([_]face_mod.FaceId{ plain, regular, body, title }) |id| try testing.expectEqual(inter.ptr, fonts.get(id).font.data.ptr);
    try testing.expectEqual(@as(u32, 0), fonts.get(plain).variationKey());
    try testing.expectEqual(@as(u32, 0), fonts.get(regular).variationKey());
    try testing.expectEqual(@as(u16, 437), fonts.get(body).font.weight);
    try testing.expectEqual(body, fonts.byWeight(450));
    try testing.expectEqual(title, fonts.byWeight(700));
    try testing.expectEqual(medium, fonts.byWeight(500));
    // The default instance has the default outlines, point for point.
    for ("Ag&j.%") |c| {
        var a: Shape = .{};
        var b: Shape = .{};
        const id = fonts.get(plain).font.glyphIndex(c);
        try fonts.get(plain).font.outline(id, &a, .identity);
        try fonts.get(regular).font.outline(id, &b, .identity);
        try testing.expectEqualSlices([2]f32, a.points[0..a.len], b.points[0..b.len]);
    }
    // Cheap enough to hold 16 of by value.
    try testing.expect(@sizeOf(face_mod.Face) <= 640);
}

test "a weight between two named ones is between them, and each step shows" {
    var fonts: fonts_mod.Fonts = .{};
    const id = try fonts.addVariable(inter, &.{});
    var before: f32 = 0;
    var ink_before: f64 = 0;
    var w: f32 = 400;
    while (w <= 700) : (w += 12.5) {
        try fonts.vary(id, &.{.wght(w)});
        const width = layout.measure(&fonts, .{ .size = 16 }, "Handgloves 0123");
        var shape: Shape = .{};
        try fonts.get(id).font.outline(fonts.get(id).font.glyphIndex('n'), &shape, .identity);
        try testing.expect(width > before);
        try testing.expect(-shape.area > ink_before);
        before = width;
        ink_before = -shape.area;
    }
}

/// Three instances of one font, at a size between the axis's ends.
fn instances() !fonts_mod.Fonts {
    var fonts: fonts_mod.Fonts = .{};
    _ = try fonts.addVariable(inter, &.{ .wght(437), .opsz(15) });
    _ = try fonts.addVariable(inter, &.{ .wght(662.5), .opsz(26) });
    _ = try fonts.addVariable(inter, &.{ .wght(180), .opsz(32) });
    return fonts;
}

test "measure, fit, wrap, a direct draw and a replay all agree on an instance" {
    const gpa = testing.allocator;
    const fonts = try instances();
    var cache: GlyphCache = try .init(gpa, .{});
    defer cache.deinit();
    var renderer: render.Renderer = .{ .fonts = &fonts, .cache = &cache };
    var list: draw.List = .init(gpa);
    defer list.deinit();
    const words = "AVATAR To 12:07 “Wävy” Tế end";
    for ([_]draw.Scale{ .one, .{ .per120 = 150 }, .{ .per120 = 180 } }) |scale| for (0..fonts.count) |id| {
        const style: face_mod.Style = .{ .face = @intCast(id), .size = 15, .tabular = id == 1 };
        const full = layout.measure(&fonts, style, words);
        const size = scale.bufferSize(@intFromFloat(@ceil(full) + 20), 34);
        const pixels = try gpa.alloc(u32, @as(usize, size[0]) * size[1] * 2);
        defer gpa.free(pixels);
        for ([_]?f32{ null, full + 1, full * 0.7, full * 0.31 }) |most| {
            @memset(pixels, 0xff000000);
            var a: draw.Canvas = .init(pixels[0 .. pixels.len / 2], size[0], size[1], .xrgb8888, scale);
            var b: draw.Canvas = .init(pixels[pixels.len / 2 ..], size[0], size[1], .xrgb8888, scale);
            list.reset();
            const listed = try render.addText(&list, &fonts, style, 4.3, 5.6, .white, words, most);
            draw.replayAll(&a, &list, .{ .text = renderer.textRenderer() });
            const drawn = renderer.drawText(&b, style, 4.3, 5.6, .white, words, most);
            try testing.expectEqual(listed, drawn);
            try testing.expectEqualSlices(u32, a.pixels, b.pixels);
            // What was drawn is as wide as the bytes drawn measure, "…" and its kerning included.
            const shown = list.textOf(&list.commands.items[0].text);
            try testing.expectApproxEqAbs(layout.measure(&fonts, style, shown), drawn, 1e-3);
            if (most) |m| try testing.expect(drawn <= m);
        }
        var lines: [8][]const u8 = undefined;
        const count = layout.wrap(&fonts, style, words, full * 0.4, &lines);
        try testing.expect(count >= 3 and count < lines.len);
        for (lines[0..count]) |l| try testing.expect(layout.measure(&fonts, style, l) <= full * 0.4);
        if (style.tabular) try testing.expectApproxEqAbs(layout.measure(&fonts, style, "11:11"), layout.measure(&fonts, style, "00:00"), 1e-3);
    };
    // Digits that aren't tabular differ, so the test above means something.
    try testing.expect(layout.measure(&fonts, .{}, "11:11") < layout.measure(&fonts, .{}, "00:00") - 1);
}

test "an instance's ink is where it was laid out, at 1x, 1.25x and 1.5x" {
    const gpa = testing.allocator;
    const fonts = try instances();
    var cache: GlyphCache = try .init(gpa, .{});
    defer cache.deinit();
    var still: GlyphCache = try .init(gpa, .{ .grid = .off });
    defer still.deinit();
    var pixels: [96 * 48]u32 = undefined;
    for ([_]*GlyphCache{ &still, &cache }) |by| for ([_]draw.Scale{ .one, .{ .per120 = 150 }, .{ .per120 = 180 } }) |scale| for (0..fonts.count) |id| {
        var renderer: render.Renderer = .{ .fonts = &fonts, .cache = by };
        const face = fonts.get(@intCast(id));
        const s = scale.factor();
        const size: f32 = 22;
        var shape: Shape = .{};
        try face.font.outline(face.font.glyphIndex('H'), &shape, .identity);
        for ([_]f32{ 6, 6.2, 6.45, 6.8 }) |x| {
            @memset(&pixels, 0xff000000);
            var canvas: draw.Canvas = .init(&pixels, 96, 48, .xrgb8888, scale);
            canvas.tone = .plain; // so that numbers are coverage
            _ = renderer.drawText(&canvas, .{ .face = @intCast(id), .size = size }, x, 1.3, .white, "H", null);
            const baseline: usize = @intFromFloat(@round((1.3 + face.ascent(size)) * s));
            var ink: f64 = 0;
            var centre: f64 = 0;
            var above: u32 = 0;
            for (0..48) |row| for (0..96) |col| {
                const v = pixels[row * 96 + col] & 0xff;
                ink += @floatFromInt(v);
                centre += @as(f64, @floatFromInt(v)) * (@as(f64, @floatFromInt(col)) + 0.5);
                // The H stands on a whole pixel row: full ink right above it, none on it.
                if (row == baseline - 1) above = @max(above, v);
                if (row >= baseline) try testing.expectEqual(@as(u32, 0), v);
            };
            try testing.expect(above > 120); // a hairline at weight 180 is under a pixel wide
            // Its centre is within the quarter pixel glyphs are placed to, and the quarter its strokes may move.
            const want = (x + shape.moment[0] / shape.area * face.perUnit(size)) * s;
            const off = want - centre / ink;
            const most: f64 = if (by == &still) 0 else by.grid.sideways;
            try testing.expect(off > -0.03 - most and off < 0.28 + most);
        }
    };
}

test "the cache keeps instances apart, finds them again, and allocates nothing once warm" {
    var counting: testing.FailingAllocator = .init(testing.allocator, .{});
    var fonts = try instances();
    var cache: GlyphCache = try .init(counting.allocator(), .{});
    defer cache.deinit();
    const words = "Sphinx of black quartz";
    const draws = struct {
        fn all(c: *GlyphCache, f: *const fonts_mod.Fonts, id: face_mod.FaceId, sum: *u64) !u64 {
            const before = c.rasterised;
            sum.* = 0;
            for (words) |ch| {
                const g = c.get(id, f.get(id), 20, f.get(id).font.glyphIndex(ch), 1) orelse return error.Missing;
                for (g.coverage) |v| sum.* += v;
            }
            return c.rasterised - before;
        }
    }.all;
    const different = blk: { // the characters that differ
        var seen: [256]bool = @splat(false);
        var n: u64 = 0;
        for (words) |c| {
            if (!seen[c]) n += 1;
            seen[c] = true;
        }
        break :blk n;
    };
    var light: u64 = 0;
    var again: u64 = 0;
    var heavy: u64 = 0;
    // Each instance draws its own glyphs, once.
    try testing.expectEqual(different, try draws(&cache, &fonts, 0, &light));
    try testing.expectEqual(different, try draws(&cache, &fonts, 1, &heavy));
    try testing.expect(heavy > light);
    // One face moved to another instance finds nothing of its old self, and all of it on return.
    try fonts.vary(0, &.{ .wght(880), .opsz(15) });
    try testing.expectEqual(different, try draws(&cache, &fonts, 0, &heavy));
    try testing.expect(heavy > light);
    try fonts.vary(0, &.{ .wght(437), .opsz(15) });
    const allocations = counting.allocations;
    try testing.expectEqual(@as(u64, 0), try draws(&cache, &fonts, 0, &again));
    try testing.expectEqual(light, again);
    // Weights a hair apart are different glyphs: nothing is rounded to a named weight.
    try fonts.vary(0, &.{ .wght(438), .opsz(15) });
    try testing.expectEqual(different, try draws(&cache, &fonts, 0, &again));
    _ = try draws(&cache, &fonts, 2, &again);
    const warm = counting.allocations;
    for (0..3) |_| for (0..fonts.count) |id| {
        _ = layout.measure(&fonts, .{ .face = @intCast(id) }, words);
        try testing.expectEqual(@as(u64, 0), try draws(&cache, &fonts, @intCast(id), &again));
    };
    try testing.expectEqual(warm, counting.allocations);
    // Moving a face took none either: what there was is the arena growing with the new glyphs.
    try testing.expect(warm <= allocations + 1);
}

test "a face that moves to another instance damages its text, and only that" {
    const gpa = testing.allocator;
    var counting: testing.FailingAllocator = .init(gpa, .{});
    var fonts = try instances();
    var cache: GlyphCache = try .init(counting.allocator(), .{});
    defer cache.deinit();
    var renderer: render.Renderer = .{ .fonts = &fonts, .cache = &cache };
    var list: draw.List = .init(counting.allocator());
    defer list.deinit();
    var damage: draw.Damage = .init(counting.allocator());
    defer damage.deinit();
    const scale: draw.Scale = .{ .per120 = 150 };
    const size = scale.bufferSize(240, 90);
    const pixels = try gpa.alloc(u32, @as(usize, size[0]) * size[1] * 2);
    defer gpa.free(pixels);
    var partial: draw.Canvas = .init(pixels[0 .. pixels.len / 2], size[0], size[1], .xrgb8888, scale);
    var whole: draw.Canvas = .init(pixels[pixels.len / 2 ..], size[0], size[1], .xrgb8888, scale);
    const options: draw.ReplayOptions = .{ .background = .hex(0x14161a), .text = renderer.textRenderer() };
    const weights = [_]f32{ 400, 423.5, 447, 447, 400 };
    var warm: usize = 0;
    for (0..3 * weights.len) |frame| {
        if (frame == 2 * weights.len) warm = counting.allocations;
        try fonts.vary(1, &.{ .wght(weights[frame % weights.len]), .opsz(26) });
        list.reset();
        try list.element(1);
        _ = try render.addText(&list, &fonts, .{ .size = 14 }, 8, 4, .white, "Stays as it is", null);
        try list.element(2);
        _ = try render.addText(&list, &fonts, .{ .face = 1, .size = 34 }, 8, 34, .white, "Moves", null);
        const dirty = try damage.compute(&list, scale, size[0], size[1]);
        if (frame > 0) {
            const still = weights[frame % weights.len] == weights[(frame - 1) % weights.len];
            try testing.expectEqual(@as(usize, if (still) 0 else 1), dirty.len);
            if (!still) try testing.expect(dirty.rects[0].y0 > 28);
        }
        draw.replay(&partial, &list, dirty.items(), options);
        draw.replayAll(&whole, &list, options);
        try testing.expectEqualSlices(u32, whole.pixels, partial.pixels);
    }
    // Once each weight has been drawn, going round them again allocates nothing.
    try testing.expectEqual(warm, counting.allocations);
}

/// Weights down one side, optical sizes down the other: what a variable font is for.
fn typeScene(list: *draw.List, fonts: *const fonts_mod.Fonts) !void {
    list.reset();
    const paper: Color = .hex(0xf7f5f0);
    const ink: Color = .hex(0x1c1b19);
    const quiet: Color = .hex(0x6b675f);
    try list.box(.{ .w = 460, .h = 236 }, .{ .fill = paper }, null);
    var y: f32 = 12;
    for (0..7) |i| {
        _ = try render.addText(list, fonts, .{ .face = @intCast(i), .size = 22 }, 16, y, ink, "Ångström & 1,204", null);
        y += 30;
    }
    const size: f32 = 15;
    _ = try render.addText(list, fonts, .{ .face = 7, .size = size }, 244, 14, ink, "AVATAR To “Wave” 7.1", null);
    _ = try render.addText(list, fonts, .{ .face = 8, .size = size }, 244, 36, ink, "AVATAR To “Wave” 7.1", null);
    _ = try render.addText(list, fonts, .{ .face = 7, .size = size, .tabular = true }, 244, 58, quiet, "12:07:11  €1,117.40", null);
    _ = try render.addText(list, fonts, .{ .face = 7, .size = size, .tabular = true }, 244, 78, quiet, "20:48:56  €9,862.05", null);
    _ = try render.addText(list, fonts, .{ .face = 9, .size = 44 }, 242, 102, ink, "Tế âge", null);
    _ = try render.addText(list, fonts, .{ .face = 10, .size = 44 }, 242, 158, ink, "Tế âge", null);
    _ = try render.addText(list, fonts, .{ .face = 7, .size = 12 }, 244, 212, quiet, "Cut where the space runs out, as ever", 190);
}

test "golden: weights, optical sizes, accents, kerning and tabular digits at 1x, 1.25x and 1.5x" {
    const gpa = testing.allocator;
    var fonts: fonts_mod.Fonts = .{};
    for ([_]f32{ 100, 233, 367, 437, 583, 741, 900 }) |w| _ = try fonts.addVariable(inter, &.{ .wght(w), .opsz(22) });
    _ = try fonts.addVariable(inter, &.{ .wght(420), .opsz(15) });
    _ = try fonts.addVariable(inter, &.{ .wght(420), .opsz(32) });
    _ = try fonts.addVariable(inter, &.{ .wght(560), .opsz(14) });
    _ = try fonts.addVariable(inter, &.{ .wght(560), .opsz(32) });
    var cache: GlyphCache = try .init(gpa, .{});
    defer cache.deinit();
    var renderer: render.Renderer = .{ .fonts = &fonts, .cache = &cache };
    var list: draw.List = .init(gpa);
    defer list.deinit();
    try typeScene(&list, &fonts);
    for ([_]struct { draw.Scale, []const u8 }{ .{ .one, "1x" }, .{ .{ .per120 = 150 }, "1.25x" }, .{ .{ .per120 = 180 }, "1.5x" } }) |entry| {
        const size = entry[0].bufferSize(460, 236);
        const pixels = try gpa.alloc(u32, @as(usize, size[0]) * size[1]);
        defer gpa.free(pixels);
        var canvas: draw.Canvas = .init(pixels, size[0], size[1], .xrgb8888, entry[0]);
        draw.replayAll(&canvas, &list, .{ .text = renderer.textRenderer() });
        var name: [40]u8 = undefined;
        try draw.golden.expect(gpa, try std.fmt.bufPrint(&name, "text-variable-{s}", .{entry[1]}), &canvas);
    }
}

// ── Fuzzing ─────────────────────────────────────────────────────────────────────────────────

const rounds: usize = @import("build_options").fuzz_rounds;

/// The font being damaged. A static, so it isn't on the stack.
var broken: [inter.len]u8 = undefined;

/// The tables that only a variable font has or only an instance reads, and where they are.
const Tables = struct {
    const tags = [_]*const [4]u8{ "fvar", "avar", "gvar", "HVAR", "MVAR", "GDEF", "GPOS", "glyf", "head" };
    at: [tags.len]usize,
    len: [tags.len]usize,

    fn find() Tables {
        var t: Tables = undefined;
        for (tags, &t.at, &t.len) |tag, *at, *len| {
            const record = std.mem.find(u8, inter[0..512], tag).?;
            at.* = std.mem.readInt(u32, inter[record + 8 ..][0..4], .big);
            len.* = std.mem.readInt(u32, inter[record + 12 ..][0..4], .big);
        }
        return t;
    }
};

/// All that an instance does with a font. Must never crash or hang, whatever the bytes; and what
/// comes out must be a number, so that layout stays finite.
fn exercise(data: []const u8, settings: []const Coordinate, extra: []const u16) !void {
    if (variable.axes(data)) |found| {
        for (found.slice()) |axis| try testing.expect(axis.min <= axis.max);
    } else |_| {}
    var fonts: fonts_mod.Fonts = .{};
    const id = fonts.addVariable(data, settings) catch return;
    const face = fonts.get(id);
    var acc: [66 * 64]f32 = undefined;
    const sample = "AVaW éếÅ0179…½@";
    var chars: chars_mod.Chars = .{ .bytes = sample };
    var prev: u16 = 0;
    while (chars.next()) |c| {
        const glyph = face.font.glyphIndex(c.code);
        rasterise(&face.font, glyph, &acc);
        try testing.expect(std.math.isFinite(face.kern(prev, glyph)));
        prev = glyph;
    }
    for (extra) |glyph| {
        rasterise(&face.font, glyph, &acc);
        const a = face.font.advance(glyph);
        try testing.expect(std.math.isFinite(a) and a >= 0);
    }
    try testing.expect(!std.math.isNan(layout.measure(&fonts, .{ .size = 13, .tabular = true }, sample)));
    var lines: [3][]const u8 = undefined;
    _ = layout.wrap(&fonts, .{ .size = 13 }, "Focus follows the mouse", 40, &lines);
    fonts.vary(id, &.{.wght(812)}) catch {};
}

fn rasterise(f: *const font_mod.Font, glyph: u16, acc: []f32) void {
    var r: draw.Raster = .init(acc, 64, 64);
    r.scale = 48 / f.units_per_em;
    r.origin_x = 8;
    r.origin_y = 52;
    f.outline(glyph, &r, .identity) catch return;
}

test "fuzz: damaged variable fonts never crash an instance (deterministic rounds)" {
    var prng: std.Random.DefaultPrng = .init(0x6776_6172);
    const rnd = prng.random();
    const tables: Tables = .find();
    var still_made: usize = 0;
    @memcpy(&broken, inter);
    for (0..rounds) |round| {
        var touched: [24]usize = undefined;
        const mutations = 1 + rnd.uintLessThan(usize, touched.len);
        for (touched[0..mutations]) |*where| {
            const t = rnd.uintLessThan(usize, Tables.tags.len);
            where.* = switch (rnd.uintLessThan(u8, 8)) {
                0 => rnd.uintLessThan(usize, 12 + 20 * 16),
                // A table's start: versions, counts, offsets.
                1, 2, 3 => tables.at[t] + rnd.uintLessThan(usize, @min(tables.len[t], 64)),
                // Anywhere in a table: for gvar, tuple headers, point lists and packed deltas.
                else => tables.at[t] + rnd.uintLessThan(usize, tables.len[t]),
            };
            broken[where.*] = switch (rnd.uintLessThan(u8, 5)) {
                0 => 0,
                1 => 0xff,
                2 => 0x80,
                3 => 0x7f,
                else => rnd.int(u8),
            };
        }
        defer for (touched[0..mutations]) |where| {
            broken[where] = inter[where];
        };
        const len = if (rnd.uintLessThan(u8, 10) == 0) rnd.uintLessThan(usize, broken.len) else broken.len;
        var extra: [8]u16 = undefined;
        for (&extra) |*g| g.* = rnd.uintLessThan(u16, 3000);
        const settings = [_]Coordinate{ .wght(rnd.float(f32) * 1000), .opsz(10 + rnd.float(f32) * 24) };
        errdefer std.debug.print("round {d}\n", .{round});
        try exercise(broken[0..len], &settings, &extra);
        if (variable.Variation.init(broken[0..len], &settings)) |_| still_made += 1 else |_| {}
    }
    // Enough survive the headers for the damage to reach the deltas.
    try testing.expect(still_made * 3 > rounds);
}

/// One input for `zig build fuzz-text --fuzz`: changes to Inter's variation tables, then an
/// instance of it.
fn fuzzOne(tables: Tables, smith: *testing.Smith) anyerror!void {
    @memcpy(&broken, inter);
    const settings = [_]Coordinate{ .wght(@floatFromInt(smith.value(u10))), .opsz(@floatFromInt(smith.value(u6))) };
    var n: usize = 0;
    while (n < 32 and !smith.eos()) : (n += 1) {
        const t = smith.value(u8) % Tables.tags.len;
        broken[tables.at[t] + smith.value(u32) % tables.len[t]] = smith.value(u8);
    }
    var extra: [4]u16 = undefined;
    for (&extra) |*g| g.* = smith.value(u16) % 3000;
    try exercise(broken[0 .. broken.len - smith.value(u16) % 4096], &settings, &extra);
}

test "fuzz: variable font tables (zig build fuzz-text --fuzz)" {
    try testing.fuzz(Tables.find(), fuzzOne, .{});
}

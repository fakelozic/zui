//! poster: a picture with words, made with the engine alone. It has `draw` and `text` and nothing else of zui: no window, no
//! widgets, no desktop. A server could make the pictures for its pages with it.
//!
//!   poster "What it says" poster.png

const std = @import("std");
const draw = @import("draw");
const text = @import("text");

const wide = 600;
const high = 315;
const margin = 48;
const most_lines = 4;

/// Paints `words` on a card, `scale` device pixels for each of its own, and gives back a PNG file's bytes.
// snippet: poster
pub fn poster(gpa: std.mem.Allocator, words: []const u8, scale: draw.Scale) ![]u8 {
    var fonts: text.Fonts = .{};
    const face = try fonts.add(@embedFile("font"));
    var glyphs: text.GlyphCache = try .init(gpa, .{});
    defer glyphs.deinit();
    var letters: text.Renderer = .{ .fonts = &fonts, .cache = &glyphs };

    // What is to be drawn, in logical pixels.
    var list: draw.List = .init(gpa);
    defer list.deinit();
    try list.box(.{ .x = 24, .y = 24, .w = wide - 48, .h = high - 48 }, .{ .radius = 20, .fill = .hex(0x262a33) }, .{ .dy = 8, .blur = 24, .color = .hexAlpha(0x000000, 0.5) });
    const style: text.Style = .{ .face = face, .size = 40 };
    var lines: [most_lines][]const u8 = undefined;
    const count = text.wrap(&fonts, style, words, wide - 2 * margin, &lines);
    const step = fonts.get(face).lineHeight(style.size);
    var top = (high - step * @as(f32, @floatFromInt(count))) / 2;
    for (lines[0..count]) |line| {
        _ = try text.addText(&list, &fonts, style, margin, top, .hex(0xf2f4f8), line, wide - 2 * margin);
        top += step;
    }

    // And the pixels of it.
    const size = scale.bufferSize(wide, high);
    const pixels = try gpa.alloc(u32, @as(usize, size[0]) * size[1]);
    defer gpa.free(pixels);
    var canvas: draw.Canvas = .init(pixels, size[0], size[1], .xrgb8888, scale);
    draw.replayAll(&canvas, &list, .{ .background = .hex(0x15171c), .text = letters.textRenderer() });
    return draw.png.of(gpa, &canvas);
}
// end-snippet

/// Writes the picture.
pub fn main(init: std.process.Init) !u8 {
    var args = init.minimal.args.iterate();
    _ = args.next();
    const words = args.next() orelse "The engine, all by itself";
    const path = args.next() orelse "poster.png";
    const bytes = try poster(init.gpa, words, .{ .per120 = 240 });
    defer init.gpa.free(bytes);
    try std.Io.Dir.cwd().writeFile(init.io, .{ .sub_path = path, .data = bytes });
    return 0;
}

test "the picture has the size asked for, and the words are in it" {
    const gpa = std.testing.allocator;
    for ([_]u32{ 120, 150, 240 }) |per120| {
        const scale: draw.Scale = .{ .per120 = per120 };
        var bright: [3]usize = @splat(0);
        for (&bright, [_][]const u8{ "", "Hi", "Words that go on and on until they need more than one line" }) |*count, words| {
            const bytes = try poster(gpa, words, scale);
            defer gpa.free(bytes);
            var picture = try draw.png.decode(gpa, bytes);
            defer picture.deinit(gpa);
            try std.testing.expectEqual(scale.bufferSize(wide, high), [2]u32{ picture.width, picture.height });
            for (0..picture.rgba.len / 4) |i| count.* += @intFromBool(picture.rgba[i * 4] > 0xe0);
        }
        try std.testing.expectEqual(0, bright[0]);
        try std.testing.expect(bright[1] > 0 and bright[2] > 5 * bright[1]);
    }
}

test "words that are too long, broken or empty make a picture too" {
    const gpa = std.testing.allocator;
    const one: [4000]u8 = @splat('x');
    var many: [6000]u8 = @splat('a');
    for (0..many.len / 6) |i| many[i * 6] = ' ';
    for ([_][]const u8{ "\xff\xfe\x80", "\n\n\n", &one, &many }) |words| gpa.free(try poster(gpa, words, .{ .per120 = 120 }));
}

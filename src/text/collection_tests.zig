//! Collections (`.ttc`): several fonts in one file, as Arch ships Inter and most systems ship Noto CJK.

const std = @import("std");
const font_mod = @import("font.zig");
const face_mod = @import("face.zig");
const fonts_mod = @import("fonts.zig");
const read = @import("bytes.zig");

const testing = std.testing;
const medium = @embedFile("inter_medium");
const bold = @embedFile("inter_bold");

/// A collection of `fonts`: the header, where each font is, and the fonts one after another with their
/// tables counted from the start of the file.
pub fn make(gpa: std.mem.Allocator, fonts: []const []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    try out.appendSlice(gpa, "ttcf\x00\x01\x00\x00");
    try number(gpa, &out, @intCast(fonts.len));
    var at: usize = 12 + fonts.len * 4;
    for (fonts) |f| {
        try number(gpa, &out, @intCast(at));
        at += f.len;
    }
    for (fonts) |f| {
        const start = out.items.len;
        try out.appendSlice(gpa, f);
        const own = out.items[start..];
        for (0..try read.u16At(f, 4)) |i| {
            const place = 12 + i * 16 + 8;
            std.mem.writeInt(u32, own[place..][0..4], @intCast(try read.u32At(f, place) + start), .big);
        }
    }
    return out.toOwnedSlice(gpa);
}

fn number(gpa: std.mem.Allocator, out: *std.ArrayList(u8), n: u32) !void {
    var bytes: [4]u8 = undefined;
    std.mem.writeInt(u32, &bytes, n, .big);
    try out.appendSlice(gpa, &bytes);
}

test "each face of a collection is what the font is alone: letters, widths, kerning, weight" {
    const both = try make(testing.allocator, &.{ medium, bold });
    defer testing.allocator.free(both);
    var fonts: fonts_mod.Fonts = .{};
    try testing.expectEqual(0, try fonts.add(both));
    try testing.expectEqual(1, try fonts.addFace(both, 1));
    try testing.expectEqual(2, try fonts.add(medium));
    try testing.expectEqual(3, try fonts.addFace(bold, 0));
    try testing.expectEqual(500, fonts.get(0).font.weight);
    try testing.expectEqual(700, fonts.get(1).font.weight);
    var kerned: usize = 0;
    for (0..2) |i| {
        const got = fonts.get(@intCast(i));
        const alone = fonts.get(@intCast(i + 2));
        try testing.expectEqual(alone.lineHeight(20), got.lineHeight(20));
        for ("AVTo.7") |a| {
            const left = got.font.glyphIndex(a);
            try testing.expectEqual(alone.font.glyphIndex(a), left);
            try testing.expectEqual(alone.font.advance(left), got.font.advance(left));
            for ("AVTo.7") |b| {
                const right = got.font.glyphIndex(b);
                try testing.expectEqual(alone.kern(left, right), got.kern(left, right));
                if (got.kern(left, right) != 0) kerned += 1;
            }
        }
    }
    try testing.expect(kerned > 0);
    // Neither has a third.
    try testing.expectError(error.BadFont, fonts.addFace(both, 2));
    try testing.expectError(error.BadFont, fonts.addFace(both, 65535));
    try testing.expectError(error.BadFont, fonts.addFace(bold, 1));
    try testing.expectEqual(4, fonts.count);
}

test "a damaged collection is an error or a font, never a crash" {
    const both = try make(testing.allocator, &.{ medium, bold });
    defer testing.allocator.free(both);
    var prng: std.Random.DefaultPrng = .init(7);
    const rnd = prng.random();
    // The header and both lists of tables are what is new here.
    const second = try read.faceAt(both, 1);
    for (0..3000) |_| {
        const at = if (rnd.boolean()) rnd.uintLessThan(usize, 300) else second + rnd.uintLessThan(usize, 300);
        const old = both[at];
        defer both[at] = old;
        both[at] = rnd.int(u8);
        const len = if (rnd.uintLessThan(u8, 4) == 0) rnd.uintLessThan(usize, both.len) else both.len;
        const face = face_mod.Face.initFace(both[0..len], rnd.uintLessThan(u16, 3)) catch continue;
        const a = face.font.glyphIndex('A');
        _ = face.font.advance(a);
        _ = face.kern(a, face.font.glyphIndex('V'));
    }
    for (0..24) |len| try testing.expectError(error.BadFont, font_mod.Font.initFace(both[0..len], 1));
}

test "the first face of a collection says its name and its axes, and takes a weight" {
    const variable = @embedFile("inter_variable");
    const name = @import("name.zig");
    const both = try make(testing.allocator, &.{ variable, medium });
    defer testing.allocator.free(both);
    var buf: [2][64]u8 = undefined;
    try testing.expectEqualStrings(name.family(variable, &buf[0]).?, name.family(both, &buf[1]).?);
    const axes = @import("variable.zig").axes;
    const one = try axes(variable);
    const first = try axes(both);
    try testing.expectEqualDeep(one.slice(), first.slice());
    var fonts: fonts_mod.Fonts = .{};
    _ = try fonts.addVariable(both, &.{.wght(650)});
    _ = try fonts.addVariable(variable, &.{.wght(650)});
    _ = try fonts.addFace(both, 1);
    const got = fonts.get(0);
    const alone = fonts.get(1);
    try testing.expectEqual(650, got.font.weight);
    for ("AVTo.7") |a| {
        const g = got.font.glyphIndex(a);
        try testing.expectEqual(alone.font.advance(g), got.font.advance(g));
    }
    // The second has no axes, and must not become the first.
    try testing.expectError(error.NotVariable, fonts.vary(2, &.{.wght(650)}));
    try testing.expectEqual(500, fonts.get(2).font.weight);
    // Nor has the first of two that don't vary.
    const plain = try make(testing.allocator, &.{ medium, variable });
    defer testing.allocator.free(plain);
    try testing.expectError(error.NotVariable, fonts.addVariable(plain, &.{.wght(650)}));
}

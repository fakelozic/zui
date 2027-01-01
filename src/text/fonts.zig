//! An app's faces: weights are separate faces, so regular, medium and bold are three.

const std = @import("std");
const font_mod = @import("font.zig");
const variable = @import("variable.zig");
const read = @import("bytes.zig");
const memo = @import("memo.zig");
const face_mod = @import("face.zig");
const emoji_mod = @import("emoji.zig");
const others_mod = @import("others.zig");

const Font = font_mod.Font;
const Face = face_mod.Face;
const FaceId = face_mod.FaceId;

/// An app's faces. Never allocates; holds up to `max_faces`.
pub const Fonts = struct {
    /// The most faces.
    pub const max_faces = 16;
    faces: [max_faces]Face = undefined,
    count: u8 = 0,
    /// The colour font emoji are drawn from, whatever the face: `text.desktop.emoji(environ)` for the
    /// desktop's. Null: an emoji is a character like any other, and the face has no letter for it.
    emoji: ?*emoji_mod.EmojiFont = null,
    /// Where letters come from that the face lacks: `text.desktop.others(environ)` for the desktop's fonts.
    /// Null: they are the face's own "missing" box.
    others: ?*others_mod.Others = null,

    /// Adds a face from font bytes (which must outlive `Fonts`) and returns its id.
    /// Of a collection (`.ttc`), the first face.
    pub fn add(f: *Fonts, data: []const u8) (font_mod.Error || error{TooManyFaces})!FaceId {
        return f.addFace(data, 0);
    }

    /// Adds face `index` of a collection, a file with several fonts in it, such as a family with all
    /// its weights. fontconfig's `%{index}` is this number.
    pub fn addFace(f: *Fonts, data: []const u8, index: u16) (font_mod.Error || error{TooManyFaces})!FaceId {
        if (f.count == max_faces) return error.TooManyFaces;
        f.faces[f.count] = try Face.initFace(data, index);
        f.count += 1;
        return f.count - 1;
    }

    /// Adds one instance of a variable font and returns its id, to use like any other face:
    ///
    /// ```zig
    /// const body = try fonts.addVariable(bytes, &.{ .wght(430), .opsz(15) });
    /// ```
    ///
    /// `bytes` must outlive `Fonts` and can be shared by any number of instances: each costs its
    /// slot here and nothing else. An axis not named is at its default, and a value past an axis's
    /// end is at that end. An axis the font doesn't have, a coordinate that isn't a number and a
    /// font that doesn't vary are errors (`variable.Error`), and add nothing.
    pub fn addVariable(f: *Fonts, data: []const u8, settings: []const variable.Coordinate) (variable.Error || error{TooManyFaces})!FaceId {
        if (f.count == max_faces) return error.TooManyFaces;
        f.faces[f.count] = try Face.initVariable(data, settings);
        f.count += 1;
        return f.count - 1;
    }

    /// Moves a face to another instance of its own font, for a weight that follows a control or
    /// the pointer. On an error the face stays as it was. `settings` is the whole setting, as in
    /// `addVariable`: an axis not named goes back to its default.
    ///
    /// Do it before laying out a frame's text, not halfway: a draw list names its face by id, so
    /// text already in it would be drawn with the new outlines in the old places. The glyph cache
    /// and the damage tracker tell instances apart by themselves: nothing needs clearing.
    pub fn vary(f: *Fonts, id: FaceId, settings: []const variable.Coordinate) variable.Error!void {
        const face = &f.faces[if (id < f.count) id else 0];
        std.debug.assert(f.count > 0);
        // Only the first face of a collection can be made to vary.
        if (face.font.face != try read.faceAt(face.font.data, 0)) return error.NotVariable;
        // The kerning tables are where they were: only the instance changes.
        const font: Font = try .initVariable(face.font.data, settings);
        // What is remembered of an instance goes with it. Asked for again each frame, it hasn't
        // moved, and nothing is forgotten.
        const same = std.meta.eql(face.font.variation, font.variation);
        face.font = font;
        if (same) return;
        face.digit_advance = Face.widestDigit(&font);
        face.serial = memo.serial();
    }

    /// Another number each time the letters of `others` may come from other fonts than before, and be as wide as those are: for whoever
    /// remembers where words end. 0 without any.
    pub fn othersNumber(f: *const Fonts) u32 {
        return if (f.others) |o| o.numbered() else 0;
    }

    /// A face by id. An id that was never added gives face 0.
    pub fn get(f: *const Fonts, id: FaceId) *const Face {
        std.debug.assert(f.count > 0);
        return &f.faces[if (id < f.count) id else 0];
    }

    /// The face whose weight (400 regular, 500 medium, 700 bold) is nearest `weight`.
    pub fn byWeight(f: *const Fonts, weight: u16) FaceId {
        var best: FaceId = 0;
        var best_gap: u32 = std.math.maxInt(u32);
        for (f.faces[0..f.count], 0..) |*face, i| {
            const gap = @abs(@as(i32, face.font.weight) - weight);
            if (gap < best_gap) {
                best = @intCast(i);
                best_gap = gap;
            }
        }
        return best;
    }
};

const testing = std.testing;

test "what is remembered is what the font says, again and again, for every face and weight" {
    var fonts: Fonts = .{};
    _ = try fonts.add(@embedFile("inter_medium"));
    _ = try fonts.add(@embedFile("inter_bold"));
    const varied = try fonts.addVariable(@embedFile("inter_variable"), &.{.wght(400)});
    for ([_]f32{ 400, 640, 400, 555.5 }) |weight| {
        try fonts.vary(varied, &.{.wght(weight)});
        // More characters than the table holds, so they push each other out; twice, so that most
        // answers come from the table.
        for (0..2) |_| for (0..fonts.count) |id| {
            const face = fonts.get(@intCast(id));
            var left: u16 = 0;
            for (32..1300) |ch| {
                const code: u21 = @intCast(ch);
                const glyph = face.font.glyphIndex(code);
                for (0..2) |_| {
                    const l = face.letter(code);
                    try testing.expectEqual(glyph, l.glyph);
                    try testing.expectEqual(face.font.advance(glyph), l.advance);
                    const kerning = if (face.kerning) |*k| if (face.font.variation) |*v| k.pairVaried(left, glyph, v) else @as(f32, @floatFromInt(k.pair(left, glyph))) else 0;
                    try testing.expectEqual(kerning, face.kern(left, glyph));
                }
                left = glyph;
            }
        };
    }
}

test "a face keeps its number until its instance changes, and no two have the same" {
    var fonts: Fonts = .{};
    const a = try fonts.addVariable(@embedFile("inter_variable"), &.{.wght(400)});
    const b = try fonts.addVariable(@embedFile("inter_variable"), &.{.wght(400)});
    const first = fonts.get(a).serial;
    try testing.expect(first != 0 and first != fonts.get(b).serial);
    try fonts.vary(a, &.{.wght(400)});
    try testing.expectEqual(first, fonts.get(a).serial);
    try fonts.vary(a, &.{.wght(401)});
    const second = fonts.get(a).serial;
    try testing.expect(second != first and second != fonts.get(b).serial);
    try fonts.vary(a, &.{.wght(400)});
    try testing.expect(fonts.get(a).serial != first and fonts.get(a).serial != second);
}

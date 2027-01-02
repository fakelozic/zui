//! One font at one weight, and how a run of text looks.

const font_mod = @import("font.zig");
const variable = @import("variable.zig");
const memo = @import("memo.zig");
const bidi = @import("bidi.zig");

const Font = font_mod.Font;
const Kerning = font_mod.Kerning;

/// Which face in `Fonts`.
pub const FaceId = u8;

/// How a run of text looks, apart from its colour.
pub const Style = struct {
    face: FaceId = 0,
    /// The em size in logical pixels.
    size: f32 = 14,
    /// Extra space after each character, in logical pixels.
    spacing: f32 = 0,
    /// Every digit as wide as the widest digit, centred in that width, so changing numbers
    /// (clocks, counters) don't shift. Done by spacing, not by the font's `tnum` glyphs.
    tabular: bool = false,
    /// Which way a whole line runs. `auto` is as its first letter does, which is right for any text that stands by
    /// itself. A line of a longer text needs the direction of that text (`text.direction`).
    direction: bidi.Base = .auto,
};

/// One font at one weight, ready to lay out.
pub const Face = struct {
    font: Font,
    kerning: ?Kerning,
    /// The widest advance of the digits 0 to 9, in font units: the tabular digit width.
    digit_advance: f32,
    /// What its answers are remembered under (memo.zig). 0: they aren't.
    serial: memo.Serial = 0,

    /// Reads a font from bytes that must outlive the face (`@embedFile` or a mapped file).
    pub fn init(data: []const u8) font_mod.Error!Face {
        return .of(try .init(data));
    }

    /// Face `index` of a collection (`Font.initFace`), from bytes that must outlive the face.
    pub fn initFace(data: []const u8, index: u16) font_mod.Error!Face {
        return .of(try .initFace(data, index));
    }

    /// One instance of a variable font (`Font.initVariable`), from bytes that must outlive the
    /// face. Any number of faces can share the same bytes.
    pub fn initVariable(data: []const u8, settings: []const variable.Coordinate) variable.Error!Face {
        return .of(try .initVariable(data, settings));
    }

    /// `initVariable`, for face `index` of a collection.
    pub fn initFaceVariable(data: []const u8, index: u16, settings: []const variable.Coordinate) variable.Error!Face {
        return .of(try .initFaceVariable(data, index, settings));
    }

    fn of(font: Font) Face {
        return .{ .font = font, .kerning = Kerning.of(&font), .digit_advance = widestDigit(&font), .serial = memo.serial() };
    }

    /// The widest advance of 0 to 9, in font units.
    pub fn widestDigit(font: *const Font) f32 {
        var widest: f32 = 0;
        for ("0123456789") |c| widest = @max(widest, font.advance(font.glyphIndex(c)));
        return widest;
    }

    /// The instance's key (`Variation.key`): 0 for a static font and for an instance at its
    /// defaults.
    pub fn variationKey(f: *const Face) u32 {
        return if (f.font.variation) |*v| v.key else 0;
    }

    /// The kerning between two glyphs, in font units.
    pub inline fn kern(f: *const Face, left: u16, right: u16) f32 {
        if (f.kerning == null) return 0;
        return memo.pair(f.serial, left, right) orelse f.askKern(left, right);
    }

    noinline fn askKern(f: *const Face, left: u16, right: u16) f32 {
        if (memo.pairElsewhere(f.serial, left, right)) |known| return known;
        const k = &f.kerning.?;
        const found = if (f.font.variation) |*v| k.pairVaried(left, right, v) else @as(f32, @floatFromInt(k.pair(left, right)));
        memo.putPair(f.serial, left, right, found);
        return found;
    }

    /// The glyph for `code` and how far the pen moves after it, in font units: what
    /// `font.glyphIndex` and `font.advance` give, remembered.
    pub inline fn letter(f: *const Face, code: u21) memo.Letter {
        return memo.letter(f.serial, code) orelse f.askLetter(code);
    }

    /// `letter` where it isn't remembered: asks the font.
    pub noinline fn askLetter(f: *const Face, code: u21) memo.Letter {
        if (memo.letterElsewhere(f.serial, code)) |known| return known;
        if (memo.lacks(f.serial, code)) |known| return known;
        const glyph = f.font.glyphIndex(code);
        const found: memo.Letter = .{ .glyph = glyph, .advance = f.font.advance(glyph) };
        memo.putLetter(f.serial, code, found);
        return found;
    }

    /// Font units to logical pixels at `size`.
    pub fn perUnit(f: *const Face, size: f32) f32 {
        return size / f.font.units_per_em;
    }

    /// The line box height at `size`, as Slint sizes a Text element (lull): ascender to descender.
    pub fn lineHeight(f: *const Face, size: f32) f32 {
        return (f.font.ascender - f.font.descender) * f.perUnit(size);
    }

    /// The line under words at `size`, in logical pixels: how far its top is below the baseline, and how thick it is.
    pub fn underline(f: *const Face, size: f32) Font.Underline {
        const line = f.font.underline();
        return .{ .down = line.down * f.perUnit(size), .thick = line.thick * f.perUnit(size) };
    }

    /// From the top of the line box to the baseline at `size`.
    pub fn ascent(f: *const Face, size: f32) f32 {
        return f.font.ascender * f.perUnit(size);
    }
};

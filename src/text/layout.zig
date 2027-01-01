//! Faces, styles and laying out one line: measuring, the "…" cut and word wrap.
//!
//! A `Face` is one font at one weight: a file of its own, or one instance of a variable font.
//! `Fonts` holds an app's faces (weights are separate faces: regular, medium and bold are three).
//! `Pen` walks a string glyph by glyph, with kerning, letter spacing and tabular digits. Measuring,
//! cutting, wrapping and drawing all use it, so a measured width is exactly the drawn one.
//!
//! The cut and wrap come from ryos's `ui.fit` and `ui.wrap`. They cut between the characters a
//! reader sees (grapheme clusters, unicode.zig): a letter keeps its marks, and an emoji its parts.
//! Bytes that aren't valid UTF-8 are read as U+FFFD one byte at a time (tape's lesson), so bad
//! text still lays out instead of vanishing.

const meter = @import("metrics");
const std = @import("std");
const builtin = @import("builtin");
const font_mod = @import("font.zig");
const variable = @import("variable.zig");
const read = @import("bytes.zig");
const unicode = @import("unicode.zig");
const memo = @import("memo.zig");
const emoji_mod = @import("emoji.zig");
const others_mod = @import("others.zig");
const bidi = @import("bidi.zig");
const shape = @import("shape.zig");

const Font = font_mod.Font;
const Kerning = font_mod.Kerning;

/// The "…" put after cut text.
pub const ellipsis = "\u{2026}";

/// A colour font for emoji.
pub const EmojiFont = emoji_mod.EmojiFont;

/// Other fonts, for letters the app's lacks.
pub const Others = others_mod.Others;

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

    fn widestDigit(font: *const Font) f32 {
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

    noinline fn askLetter(f: *const Face, code: u21) memo.Letter {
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

    /// From the top of the line box to the baseline at `size`.
    pub fn ascent(f: *const Face, size: f32) f32 {
        return f.font.ascender * f.perUnit(size);
    }
};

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

/// One character of a string: its code point and where it sits in the bytes.
pub const Char = struct { code: u21, start: usize, end: usize };

/// Walks UTF-8, reading each bad byte as U+FFFD.
pub const Chars = struct {
    bytes: []const u8,
    at: usize = 0,

    /// The next character, or null at the end.
    ///
    /// Part of the loop it is called in, and put together here even for a character of more bytes: from a call, a
    /// `Char` comes back through memory, written in other pieces than it is read in, and the processor waits for
    /// that, also for the characters that never took the call. It was a third of what measuring a line took.
    pub inline fn next(it: *Chars) ?Char {
        const start = it.at;
        if (start >= it.bytes.len) return null;
        const first = it.bytes[start];
        if (first >= 0x80) {
            const code = it.wide(start);
            return .{ .code = code, .start = start, .end = it.at };
        }
        it.at = start + 1;
        return .{ .code = first, .start = start, .end = start + 1 };
    }

    /// The code point of one of more than one byte, stepping past it.
    noinline fn wide(it: *Chars, start: usize) u21 {
        const len = std.unicode.utf8ByteSequenceLength(it.bytes[start]) catch return it.bad(start);
        if (len > it.bytes.len - start) return it.bad(start);
        const code = std.unicode.utf8Decode(it.bytes[start..][0..len]) catch return it.bad(start);
        it.at = start + len;
        return code;
    }

    fn bad(it: *Chars, start: usize) u21 {
        it.at = start + 1;
        return 0xfffd;
    }
};

/// A glyph placed by `Pen`: draw `glyph` with its origin `x` logical pixels from the run's start.
/// `char` spans all the bytes the glyph stands for. For a letter drawn as one with its marks, its
/// `code` is the one character for them all ("é" for "e" and U+0301), which the bytes don't hold.
pub const Placed = struct {
    glyph: u16,
    x: f32,
    char: Char,
    /// `glyph` is a picture of `Fonts.emoji`, not a letter of the face. How it is drawn at `x` is
    /// `EmojiFont.place`.
    emoji: bool = false,
    /// Above 0, `glyph` is of another font, or of a word whose letters change with their neighbours: `Pen.faceOf` has
    /// its face, and `y` counts.
    other: u8 = 0,
    /// How far up from the baseline its origin is, in logical pixels: a mark above a letter.
    y: f32 = 0,
};

/// How many glyphs pens have placed on this thread. Tests count `wrap`'s work with it, which says
/// the same on every machine.
threadlocal var placed_in_tests: if (builtin.is_test) usize else void = if (builtin.is_test) 0 else {};

/// Lays out a string glyph by glyph: kerning, spacing and tabular digits.
///
/// A letter and the marks after it are one glyph when the font has the one character for them.
/// Characters that are never drawn (joiners, selectors, soft hyphens) are a space with no width,
/// and the letters on either side kern as if they weren't there, as HarfBuzz has it. With
/// `Fonts.emoji`, all the characters of an emoji are one glyph too, and nothing kerns with it.
///
/// Words of Arabic, Hindi and other scripts whose letters change with their neighbours are laid out by shape.zig, and
/// any letter with marks that the font has no one glyph for.
/// Then several glyphs may stand for the same bytes: the pen is past all of them with the first.
///
/// It goes through the text in the order it is read, always to the right. Arabic and Hebrew run to the left: where
/// their letters are seen is `Line`'s business. How wide a text is, is the same either way.
pub const Pen = struct {
    face: *const Face,
    style: Style,
    per_unit: f32,
    chars: Chars,
    /// How far the pen has moved, in logical pixels.
    x: f32 = 0,
    prev: ?u16 = null,
    prev_tabular: bool = false,
    emoji: ?*emoji_mod.EmojiFont = null,
    /// Where the last emoji ended, and where what is joined to it starts: byte offsets.
    emoji_end: usize = std.math.maxInt(usize),
    joined_at: usize = std.math.maxInt(usize),
    others: ?*others_mod.Others = null,
    /// The other font the last character came from, and where that character ends: marks up to there are of it too.
    other: u8 = 0,
    other_end: usize = 0,
    /// The last glyph from another font, and where what kerns with it starts.
    other_prev: u16 = 0,
    other_at: usize = std.math.maxInt(usize),
    /// The face's own glyph for a letter whose mark it lacks, if no other font has both.
    bare: ?memo.Letter = null,
    /// Where the word shape.zig laid out ends: a byte offset, 0 before the first. Then the word itself, where it
    /// starts, its next glyph, and where the letter that is of is.
    word_end: usize = 0,
    word: shape.Laid = undefined,
    word_start: usize = undefined,
    word_glyph: u32 = undefined,
    /// Some of its glyphs, among them the next: most words have fewer.
    word_some: [16]shape.Glyph = undefined,
    word_x: f32 = undefined,

    /// A pen at the start of `words`.
    pub fn init(fonts: *const Fonts, style: Style, words: []const u8) Pen {
        const face = fonts.get(style.face);
        return .{ .face = face, .style = style, .per_unit = face.perUnit(style.size), .chars = .{ .bytes = words }, .emoji = fonts.emoji, .others = fonts.others };
    }

    /// How far glyph `id` would move by kerning against the glyph before it, in logical pixels.
    /// Tabular digits aren't kerned, on either side of the pair.
    pub fn kern(p: *const Pen, id: u16, tabular: bool) f32 {
        const before = p.prev orelse return 0;
        if (tabular or p.prev_tabular) return 0;
        return p.face.kern(before, id) * p.per_unit;
    }

    /// The next glyph, moving the pen past it.
    pub inline fn next(p: *Pen) ?Placed {
        return (p.move() orelse return null).placed;
    }

    /// A glyph, and the two steps the pen took for it, in logical pixels.
    pub const Move = struct { placed: Placed, kerning: f32, advance: f32 };

    /// `next`, with the steps, and made part of the loop it is called in: for the loops that walk every
    /// character of a window.
    pub inline fn move(p: *Pen) ?Move {
        const c = p.chars.next() orelse return null;
        if (builtin.is_test) placed_in_tests += 1;
        const at = p.chars.at;
        // Nothing before "©" is an emoji by itself or never drawn.
        if (c.code >= 0xa9) {
            // A word's letters stay ahead of `chars` until their last glyph is out, so each of them comes by here.
            if (c.start < p.word_end or shape.needs(c.code)) if (p.spell(c.code, c.start)) |m| return m;
            if (p.emoji) |font| if (unicode.maybeEmoji(c.code)) if (p.picture(font, c.code, c.start)) |m| return m;
            if (unicode.ignorable(c.code)) if (p.hidden(c.code, c.start)) |placed| {
                if (c.code == 0x200d and c.start == p.emoji_end) p.joined_at = c.end;
                return .{ .placed = placed, .kerning = 0, .advance = 0 };
            };
            if (c.start < p.other_end) return p.more(c.code, c.start);
        }
        // What may change a letter starts with a byte from 0xcc up: a mark (U+0300 to U+037F), or after ASCII a
        // selector or a keycap, as in "1" and U+FE0F, U+20E3.
        if (at < p.chars.bytes.len and p.chars.bytes[at] >= 0xcc) {
            const then = p.chars.bytes[at];
            if (then & 0xfe == 0xcc or (c.code < 0x80 and (then == 0xef or then == 0xe2))) return p.careful(c.code, c.start);
        }
        // One the face lacks is never known at once, so the letters it has don't pay for the question.
        const known = memo.letter(p.face.serial, c.code) orelse asked: {
            const l = p.face.askLetter(c.code);
            if (l.glyph == 0) return p.careful(c.code, c.start);
            break :asked l;
        };
        return p.set(c, known);
    }

    /// The face of a glyph whose `Placed.other` is above 0.
    pub fn faceOf(p: *const Pen, other: u8) *const Face {
        return if (other == shape.own) p.face else p.others.?.face(other);
    }

    /// What that face is numbered in the glyph cache.
    pub fn idOf(p: *const Pen, other: u8) FaceId {
        return if (other == shape.own) p.style.face else others_mod.Others.id(other);
    }

    /// The next glyph of a word laid out by shape.zig, or the first of the one that starts at `start`. Null when no font
    /// has it.
    noinline fn spell(p: *Pen, code: u21, start: usize) ?Move {
        const ask: shape.Ask = .{ .face = p.face, .others = p.others, .text = p.chars.bytes, .start = if (start < p.word_end) p.word_start else start };
        if (start >= p.word_end) {
            p.word = shape.word(&ask, &p.word_some) orelse return null;
            p.word_start = start;
            p.word_end = start + p.word.len;
            p.word_glyph = 0;
        }
        const nth = p.word_glyph % p.word_some.len;
        if (nth == 0 and p.word_glyph > 0) shape.more(&ask, &p.word, p.word_glyph, &p.word_some);
        const g = p.word_some[nth];
        p.word_glyph += 1;
        var placed: Placed = .{
            .glyph = g.id,
            .x = undefined,
            .char = .{ .code = code, .start = p.word_start + g.start, .end = p.word_start + g.end },
            .other = p.word.other,
        };
        const per_unit = p.faceOf(placed.other).perUnit(p.style.size);
        var advance: f32 = 0;
        if (g.first) {
            p.word_x = p.x;
            advance = g.advance * per_unit;
            // No space inside a word whose letters touch.
            if (advance != 0 and (!p.word.joined or placed.char.end == p.word_end)) advance += p.style.spacing;
            p.x += advance;
            p.prev = null;
            p.prev_tabular = false;
            p.other_at = std.math.maxInt(usize);
        }
        placed.x = p.word_x + g.x * per_unit;
        placed.y = g.y * per_unit;
        p.chars.at = if (g.last) placed.char.end else placed.char.start;
        return .{ .placed = placed, .kerning = 0, .advance = advance };
    }

    /// The character just read. `move` hands on its parts, never the address of its own: with that it would keep
    /// every character in memory (see `Chars.next`).
    fn just(p: *const Pen, code: u21, start: usize) Char {
        return .{ .code = code, .start = start, .end = p.chars.at };
    }

    /// The face's own glyph for `c`, and the pen past it.
    inline fn set(p: *Pen, c: Char, known: memo.Letter) Move {
        const tab = p.style.tabular and c.code >= '0' and c.code <= '9';
        const id = known.glyph;
        const kerning = p.kern(id, tab);
        p.x += kerning;
        const own = known.advance;
        const wide = if (tab) p.face.digit_advance else own;
        const placed: Placed = .{ .glyph = id, .x = p.x + (wide - own) / 2 * p.per_unit, .char = c };
        const advance = wide * p.per_unit + p.style.spacing;
        p.x += advance;
        p.prev = id;
        p.prev_tabular = tab;
        return .{ .placed = placed, .kerning = kerning, .advance = advance };
    }

    /// `move` from `first` on, for a letter the face lacks, and one that what follows may change.
    noinline fn careful(p: *Pen, code: u21, start: usize) Move {
        var c = p.just(code, start);
        var known = p.face.letter(c.code);
        const at = p.chars.at;
        if (at < p.chars.bytes.len) {
            const then = p.chars.bytes[at];
            if (then & 0xfe == 0xcc) {
                c, known = p.join(c, known);
                // No letter of the font has all its marks, as in Yoruba: where they go is for shape.zig to say.
                if (known.glyph != 0 and code != ' ' and p.marked()) if (p.spell(code, start)) |m| return m;
            } else if (c.code < 0x80 and (then == 0xef or then == 0xe2)) {
                if (p.emoji) |font| if (p.picture(font, c.code, c.start)) |m| return m;
            }
        }
        if (known.glyph == 0) if (p.others) |others| {
            if (p.borrow(others, c)) |m| return m;
            if (p.bare) |own| known = own;
            p.bare = null;
        };
        return p.set(c, known);
    }

    /// Whether the next character is a mark that the face has.
    fn marked(p: *const Pen) bool {
        var chars = p.chars;
        const c = chars.next() orelse return false;
        return c.code >= 0x300 and c.code < 0x370 and !unicode.ignorable(c.code) and p.face.letter(c.code).glyph != 0;
    }

    /// The emoji that starts at `start`, if one does and the font has it.
    noinline fn picture(p: *Pen, font: *emoji_mod.EmojiFont, code: u21, start: usize) ?Move {
        const c = p.just(code, start);
        const joined = c.start == p.joined_at;
        if (!emoji_mod.maybe(p.face, p.chars.bytes, c, joined)) return null;
        const open = font.open() orelse return null;
        const found = open.find(p.face, p.chars.bytes, c, joined) orelse return null;
        const place = open.place(p.face, p.style.size, found.glyph);
        const placed: Placed = .{
            .glyph = found.glyph,
            .x = p.x,
            .char = .{ .code = c.code, .start = c.start, .end = found.end },
            .emoji = true,
        };
        p.chars.at = found.end;
        p.emoji_end = found.end;
        const advance = place.advance + p.style.spacing;
        p.x += advance;
        p.prev = null;
        p.prev_tabular = false;
        return .{ .placed = placed, .kerning = 0, .advance = advance };
    }

    /// The character that starts at `first`, which the face lacks, from another font. Null when none has it.
    noinline fn borrow(p: *Pen, others: *others_mod.Others, first: Char) ?Move {
        // Control characters have no letter in any font.
        if (first.code < 0xa0 and p.bare == null) return null;
        const words = p.chars.bytes;
        const end = clusterEnd(words, first.start);
        // Its code points as they are written, and as few as they can be: a font has "é", but not always the accent.
        var codes: [16]u21 = undefined;
        var n: usize = 1;
        codes[0] = first.code;
        var whole = first;
        var composing = true;
        var chars: Chars = .{ .bytes = words, .at = first.end };
        while (chars.at < end) {
            const c = chars.next() orelse break;
            if (composing) if (unicode.composeAny(whole.code, c.code)) |code| {
                whole = .{ .code = code, .start = first.start, .end = c.end };
                n = 1;
                codes[0] = code;
                continue;
            };
            composing = false;
            if (unicode.ignorable(c.code) or n == codes.len) continue;
            codes[n] = c.code;
            n += 1;
        }
        var c = whole;
        const found = others.find(p.face, codes[0..n]) orelse blk: {
            // Not as one: letter by letter.
            if (p.bare != null) return null;
            c = first;
            break :blk others.find(p.face, &.{first.code}) orelse return null;
        };
        p.bare = null;
        p.other = found.slot;
        p.other_end = end;
        p.chars.at = c.end;
        return p.put(others.face(found.slot), c, found.letter);
    }

    /// A mark on a character from another font.
    noinline fn more(p: *Pen, code: u21, start: usize) Move {
        const c = p.just(code, start);
        const face = p.others.?.face(p.other);
        return p.put(face, c, face.letter(c.code));
    }

    /// Places a glyph of the other font `p.other`.
    fn put(p: *Pen, face: *const Face, c: Char, letter: memo.Letter) Move {
        const per_unit = face.perUnit(p.style.size);
        // The kerning of Chinese and Japanese is for text set tight, which this isn't.
        const kerning = if (c.start == p.other_at and c.code < 0x1100) face.kern(p.other_prev, letter.glyph) * per_unit else 0;
        p.x += kerning;
        var placed: Placed = .{ .glyph = letter.glyph, .x = p.x, .char = c, .other = p.other };
        var advance = letter.advance * per_unit;
        // A mark goes back over its letter, not over the space after it.
        if (advance == 0) placed.x -= p.style.spacing else advance += p.style.spacing;
        p.x += advance;
        p.prev = null;
        p.prev_tabular = false;
        p.other_prev = letter.glyph;
        p.other_at = c.end;
        return .{ .placed = placed, .kerning = kerning, .advance = advance };
    }

    /// What stands for a character that is never drawn: a space where the pen is. Null for a
    /// Hangul filler the font has a blank for.
    fn hidden(p: *const Pen, code: u21, start: usize) ?Placed {
        const c = p.just(code, start);
        if (unicode.filler(c.code) and p.face.letter(c.code).glyph != 0) return null;
        const space = p.face.letter(' ').glyph;
        // A font without a space would draw its "missing" box. No font has a glyph 0xffff, as the
        // count is 16 bits, so that draws nothing.
        return .{ .glyph = if (space != 0) space else 0xffff, .x = p.x, .char = c };
    }

    /// Takes the marks after `c` into it, as many as one character of the font stands for.
    noinline fn join(p: *Pen, first: Char, alone: memo.Letter) struct { Char, memo.Letter } {
        var c = first;
        var known = alone;
        var whole = c.code;
        var taken = p.chars.at;
        while (p.chars.next()) |mark| {
            whole = unicode.compose(whole, mark.code) orelse break;
            // The font may lack "ẹ" and still have "ệ": look on.
            const letter = p.face.letter(whole);
            if (letter.glyph == 0) continue;
            c = .{ .code = whole, .start = c.start, .end = mark.end };
            known = letter;
            taken = mark.end;
        }
        p.chars.at = taken;
        // A letter and a mark the face lacks go to another font together.
        if (p.others != null and known.glyph != 0) if (p.chars.next()) |after| {
            p.chars.at = taken;
            if (after.code >= 0x300 and after.code < 0x370 and !unicode.ignorable(after.code) and p.face.letter(after.code).glyph == 0) {
                p.bare = known;
                known.glyph = 0;
            }
        };
        return .{ c, known };
    }
};

/// Where the cluster that starts at `start` ends: the next place a cut may go.
fn clusterEnd(words: []const u8, start: usize) usize {
    if (start + 1 >= words.len) return words.len;
    // Two ASCII characters are never one cluster, but for CR LF.
    if (words[start] < 0x80 and words[start + 1] < 0x80 and words[start] != '\r') return start + 1;
    var breaker: unicode.Breaker = .{};
    var chars: Chars = .{ .bytes = words, .at = start };
    while (chars.next()) |c| {
        if (breaker.next(c.code) and c.start != start) return c.start;
    }
    return words.len;
}

/// Where the cluster starts that ends at `end`.
fn clusterBefore(words: []const u8, end: usize) usize {
    var start: usize = 0;
    while (true) {
        const next = clusterEnd(words, start);
        if (next >= end) return start;
        start = next;
    }
}

/// Whether the cluster that starts at `at` is a space and nothing else. A space can carry a mark.
fn spaceAt(words: []const u8, at: usize) bool {
    return at < words.len and words[at] == ' ' and clusterEnd(words, at) == at + 1;
}

/// `words` without the spaces it starts with. One that carries a mark stays.
fn trimStart(words: []const u8) []const u8 {
    var start: usize = 0;
    while (spaceAt(words, start)) start += 1;
    return words[start..];
}

/// `words` without the spaces it ends with. One that belongs to the character before it stays.
fn trimEnd(words: []const u8) []const u8 {
    var end = words.len;
    while (end > 0 and words[end - 1] == ' ' and !takesNext(words[0 .. end - 1])) end -= 1;
    return words[0..end];
}

/// Whether the last character of `words` takes what follows it into its cluster (GB9b: an Arabic
/// number sign, say).
fn takesNext(words: []const u8) bool {
    if (words.len == 0 or words[words.len - 1] < 0x80) return false;
    var start = words.len - 1;
    while (start > 0 and words.len - start < 4 and words[start] & 0xc0 == 0x80) start -= 1;
    var chars: Chars = .{ .bytes = words, .at = start };
    const last = chars.next().?;
    return last.end == words.len and unicode.class(last.code) == .prepend;
}

/// Where the letters of a line are seen.
pub const Line = @import("line.zig").Line;
/// Which way a text runs as a whole, for `Style.direction` of each of its lines: `.rtl` when its first letter does.
pub fn direction(words: []const u8) bidi.Base {
    return if (@import("line.zig").baseOf(.auto, words) == 1) .rtl else .ltr;
}

/// Whether some of `words` is laid out by shape.zig, whose letters may reach further up and down than the line box.
pub inline fn reachesFar(words: []const u8) bool {
    return !bidi.plain(words) and reaches(words);
}

noinline fn reaches(words: []const u8) bool {
    for (words, 0..) |b, i| {
        // They all start with one of these bytes, and no letter of Europe does.
        if (b < 0xd6) continue;
        var chars: Chars = .{ .bytes = words, .at = i };
        if (shape.needs(chars.next().?.code)) return true;
    }
    return false;
}

/// How wide `words` is, in logical pixels.
pub fn measure(fonts: *const Fonts, style: Style, words: []const u8) f32 {
    const timer = meter.start();
    defer meter.finish(.text_measure, timer);
    var pen: Pen = .init(fonts, style, words);
    // Inline the pen step so the compiler can discard the unused glyph positions.
    while (pen.move()) |_| {}
    return pen.x;
}

/// Where the glyphs of a line put ink, in logical pixels: `left` and `right` from the run's
/// start, `top` and `bottom` from the baseline, down positive (so `top` is below 0 for ink above
/// the baseline).
pub const Ink = struct { left: f32, top: f32, right: f32, bottom: f32 };

/// The box round the ink of `words` laid out in `style`, or null when nothing would be drawn (only
/// spaces). A curve counts its control points, so a round letter's box can be a hair larger than
/// its ink. For centring a symbol by what shows: "=" and "+" sit on the maths axis, well below the
/// middle of the line box that `lineHeight` gives.
pub fn ink(fonts: *const Fonts, style: Style, words: []const u8) ?Ink {
    const Box = struct {
        found: ?Ink = null,
        per_unit: f32,
        x: f32 = 0,
        up: f32 = 0,

        fn add(b: *@This(), fx: f32, fy: f32) void {
            const x = b.x + fx * b.per_unit;
            const y = -fy * b.per_unit - b.up;
            if (b.found) |*i| {
                i.left = @min(i.left, x);
                i.right = @max(i.right, x);
                i.top = @min(i.top, y);
                i.bottom = @max(i.bottom, y);
            } else b.found = .{ .left = x, .top = y, .right = x, .bottom = y };
        }
        /// Starts a contour.
        pub fn moveTo(b: *@This(), x: f32, y: f32) void {
            b.add(x, y);
        }
        /// A straight edge.
        pub fn lineTo(b: *@This(), x: f32, y: f32) void {
            b.add(x, y);
        }
        /// A curve: its control point and end both count.
        pub fn quadTo(b: *@This(), cx: f32, cy: f32, x: f32, y: f32) void {
            b.add(cx, cy);
            b.add(x, y);
        }
        /// Ends a contour.
        pub fn close(_: *@This()) void {}
    };
    var line: Line = undefined;
    line.start(fonts, style, words);
    const pen = &line.pen;
    var box: Box = .{ .per_unit = pen.per_unit };
    while (line.next()) |p| {
        if (p.emoji) {
            const font = pen.emoji.?.open().?;
            const place = font.place(pen.face, style.size, p.glyph);
            const b = font.box(p.glyph);
            const per_unit = place.size / font.font.units_per_em;
            // `add` counts in the face's units, up from the baseline.
            box.x = p.x + place.left;
            for ([2][2]f32{ .{ b.x0, b.y0 }, .{ b.x1, b.y1 } }) |corner|
                box.add(corner[0] * per_unit / box.per_unit, (corner[1] * per_unit - place.down) / box.per_unit);
            continue;
        }
        box.x = p.x;
        if (p.other != 0) {
            const face = pen.faceOf(p.other);
            const own = box.per_unit;
            box.per_unit = face.perUnit(style.size);
            box.up = p.y;
            face.font.outline(p.glyph, &box, .identity) catch {};
            box.up = 0;
            box.per_unit = own;
            continue;
        }
        pen.face.font.outline(p.glyph, &box, .identity) catch continue;
    }
    return box.found;
}

/// Text cut to fit. Draw `text`, then "…" when `dots`, as one run so the join is kerned.
/// `width` is how wide `text` alone is, exactly what `measure` gives for it; `total` is how wide
/// the whole is with the "…" (what `measure` gives for `text` ++ "…"), so drawing needn't
/// measure again. When even "…" doesn't fit, nothing is drawn: `text` is empty, `cut` is true
/// and `dots` false.
pub const Fit = struct { text: []const u8, cut: bool, dots: bool, width: f32, total: f32 };

/// `words` cut between two whole characters (a letter keeps its marks) so that it and a following
/// "…" fit in `max` logical pixels (ryos's `ui.fit`), or whole if it fits. The "…" is measured kerned against the character before
/// it, as it is drawn; if not even "…" fits, nothing does (zui review 2026-12-11, ZUI-18: v0.0.1
/// measured the "…" on its own and still drew it in a width too small for it).
pub fn fit(fonts: *const Fonts, style: Style, words: []const u8, max: f32) Fit {
    // Most lines fit, and then only their width is asked for.
    const whole = measure(fonts, style, words);
    if (whole <= max) return .{ .text = words, .cut = false, .dots = false, .width = whole, .total = whole };
    const dots = measure(fonts, style, ellipsis);
    if (!(dots <= max)) return .{ .text = words[0..0], .cut = true, .dots = false, .width = 0, .total = 0 };
    var dots_pen: Pen = .init(fonts, style, ellipsis);
    const dots_glyph = dots_pen.next().?.glyph;
    var pen: Pen = .init(fonts, style, words);
    var end: usize = 0;
    // Kerning looks back one glyph only, so the pen at a character's end has measured exactly
    // the text up to it, and the "…" after it moves by one pair more.
    var end_x: f32 = 0;
    var total = dots;
    var cluster_end = clusterEnd(words, 0);
    while (pen.next()) |p| {
        if (p.char.end < cluster_end) continue;
        cluster_end = clusterEnd(words, p.char.end);
        const with = pen.x + pen.kern(dots_glyph, false) + dots;
        if (!(with <= max)) break;
        end = p.char.end;
        end_x = pen.x;
        total = with;
    }
    if (pen.word_end != 0) {
        // The last letter before the cut looks otherwise without the next one, and may be wider.
        while (true) {
            var cut: Pen = .init(fonts, style, words[0..end]);
            while (cut.move()) |_| {}
            end_x = cut.x;
            total = cut.x + cut.kern(dots_glyph, false) + dots;
            if (total <= max or end == 0) break;
            end = clusterBefore(words, end);
        }
    }
    return .{ .text = words[0..end], .cut = true, .dots = true, .width = end_x, .total = total };
}

/// Breaks `words` into at most `lines.len` lines of at most `max` logical pixels, at spaces and between the
/// characters of Chinese and Japanese, which have none (`unicode.mayBreak`); a word
/// too long for a line is cut between whole characters (ryos's `ui.wrap`), and holds at least one.
/// The spaces at a break are left out, but not one that carries a mark. The last line holds whatever
/// is left: draw it with a `fit` so it ends in "…". Returns the number of lines. A NaN `max` fits
/// nothing, as in `fit`.
///
/// Each line is walked once with one pen, which gives both its last word break that fits and its
/// last character that fits, and the walk ends where the line is too wide. ryos's version measured
/// the whole rest for every line and every candidate line from its start: quadratic, 534 ms for
/// 10,000 characters (zui review 2026-12-09). The lines are the same.
pub fn wrap(fonts: *const Fonts, style: Style, words: []const u8, max: f32, lines: [][]const u8) usize {
    // `> max` alone let a NaN fit everything (zui review 2026-12-09).
    const most = if (std.math.isNan(max)) 0 else max;
    var rest = trimEnd(trimStart(words));
    // A line that is too wide stays too wide only if widths never shrink; otherwise the whole rest
    // is measured, as ryos did, in case it fits after all. Checked only once a line is too wide,
    // so a text that fits takes one pass: a 10-character label went from 3 to 6.6 µs when it was
    // checked up front (zui-stress, 2026-12-09). Later lines are parts of this rest, so one answer
    // holds for them all.
    var grows: ?bool = null;
    var n: usize = 0;
    while (rest.len > 0 and n < lines.len) {
        if (n == lines.len - 1) {
            lines[n] = rest;
            n += 1;
            break;
        }
        const end = lineEnd(fonts, style, rest, most, &grows) orelse {
            lines[n] = rest;
            n += 1;
            break;
        };
        lines[n] = trimEnd(rest[0..end]);
        n += 1;
        rest = trimStart(rest[end..]);
    }
    return n;
}

/// Where the first line of `rest` ends, before the blanks there; null when all of it fits. `grows` is `neverShrinks` once it was asked.
fn lineEnd(fonts: *const Fonts, style: Style, rest: []const u8, most: f32, grows: *?bool) ?usize {
    var pen: Pen = .init(fonts, style, rest);
    // The last word break that fits, and the last cluster end before the first that doesn't.
    var end: usize = 0;
    var cut: usize = 0;
    var cut_done = false;
    var whole = true;
    var cluster_end = clusterEnd(rest, 0);
    // Where the cluster under way starts.
    var began: usize = 0;
    while (pen.next()) |placed| {
        const at = placed.char.end;
        const over = pen.x > most;
        if (over) {
            if (grows.* == null) grows.* = neverShrinks(fonts, style, rest);
            // Nothing from here on fits: no need to look for the end of the word.
            if (grows.*.?) {
                whole = false;
                break;
            }
        }
        if (at < cluster_end) continue;
        cluster_end = clusterEnd(rest, at);
        const start = began;
        began = at;
        if (over) cut_done = true else if (!cut_done) cut = at;
        if (at == rest.len or (rest[at] == ' ' and cluster_end == at + 1) or @max(rest[start], rest[at]) >= 0xe2 and breaksAt(rest, start, at)) {
            if (over) {
                whole = false;
                break;
            }
            end = at;
        }
    }
    if (!whole and !grows.*.?) {
        while (pen.next()) |_| {}
        whole = pen.x <= most;
    }
    if (whole) return null;
    // One long word: as many characters as fit, and at least one.
    if (end == 0) {
        end = if (cut > 0) cut else clusterEnd(rest, 0);
        // See `fit`.
        if (pen.word_end != 0) while (measure(fonts, style, rest[0..end]) > most) {
            const before = clusterBefore(rest, end);
            if (before == 0) break;
            end = before;
        };
    }
    return end;
}

/// Where `wrap` breaks one line of text, with every byte of it in one of the pieces: for text that is being written. The blanks at a
/// break belong to the piece before it, where they may stick out; those at the start stay. Without words there is one empty piece.
pub const Breaks = struct {
    fonts: *const Fonts,
    style: Style,
    words: []const u8,
    /// How wide a piece may be, logical pixels.
    most: f32,
    at: usize = 0,
    grows: ?bool = null,
    done: bool = false,

    /// The next piece, from and to, or null after the last.
    pub fn next(b: *Breaks) ?[2]usize {
        if (b.done) return null;
        const start = b.at;
        const rest = b.words[start..];
        const end = lineEnd(b.fonts, b.style, rest, if (std.math.isNan(b.most)) 0 else b.most, &b.grows) orelse rest.len;
        b.at = b.words.len - trimStart(rest[end..]).len;
        b.done = b.at == b.words.len;
        return .{ start, b.at };
    }
};

/// Whether a line may end at `at`, after the cluster that starts at `start`, where there is no space. Never where
/// both sides start with a byte below 0xe2, which all that `unicode.mayBreak` looks for is above.
noinline fn breaksAt(words: []const u8, start: usize, at: usize) bool {
    var before: Chars = .{ .bytes = words, .at = start };
    var after: Chars = .{ .bytes = words, .at = at };
    return unicode.mayBreak(before.next().?.code, after.next().?.code);
}

/// Whether a pen over any part of `words` that starts where a cluster does never moves left, float
/// rounding included: then a line too wide at one point is too wide at every later one.
///
/// This looks at the steps the pen adds, not at how far it seemed to move. A kerning too small to
/// move a pen far along a long text still moves one near the start of a line, and a step that only
/// rounded to nothing can round to less than nothing elsewhere. So:
///
/// - An advance, with its letter spacing, must not be negative. Zero is fine: a pen rounds `x + a`
///   to no less than `x` for any `a` from zero up, however small. An accent or a zero-width space
///   has none, and one of them used to send the whole text down the slow path, 55 times the time
///   for 10,000 characters (2026-12-13).
/// - Kerning that pulls left must be outweighed by the advance after it, by more than the two
///   roundings can lose.
fn neverShrinks(fonts: *const Fonts, style: Style, words: []const u8) bool {
    var pen: Pen = .init(fonts, style, words);
    // The least a kerned-left glyph moves the pen by in all.
    var least = std.math.inf(f64);
    // At least as far from the start as any pen over any part of `words` gets.
    var reach: f64 = 0;
    while (pen.move()) |m| {
        // Written so that a NaN doesn't pass.
        if (!(m.advance >= 0)) return false;
        if (!(m.kerning >= 0)) {
            const both = @as(f64, m.advance) + m.kerning;
            if (!(both > 0)) return false;
            least = @min(least, both);
        }
        reach += @as(f64, m.advance) + @abs(m.kerning);
    }
    if (least == std.math.inf(f64)) return true;
    // Each of the two roundings loses at most 2^-24 of `reach`. This is 8 times both.
    return least > reach * 0x1p-20;
}

const testing = std.testing;

test {
    _ = unicode;
    _ = @import("unicode_tests.zig");
}

fn testFonts() !Fonts {
    var f: Fonts = .{};
    _ = try f.add(@embedFile("inter_medium"));
    _ = try f.add(@embedFile("inter_bold"));
    return f;
}

test "weights are separate faces, picked by weight" {
    const f = try testFonts();
    try testing.expectEqual(@as(FaceId, 0), f.byWeight(400));
    try testing.expectEqual(@as(FaceId, 1), f.byWeight(700));
    // Bold is wider.
    try testing.expect(measure(&f, .{ .face = 1 }, "Settings") > measure(&f, .{ .face = 0 }, "Settings"));
}

test "kerning pulls AV together" {
    const f = try testFonts();
    const style: Style = .{ .size = 20 };
    try testing.expect(measure(&f, style, "AV") < measure(&f, style, "A") + measure(&f, style, "V"));
}

test "tabular digits make every number the same width" {
    const f = try testFonts();
    const tab: Style = .{ .size = 16, .tabular = true };
    try testing.expectApproxEqAbs(measure(&f, tab, "11:11"), measure(&f, tab, "00:00"), 1e-3);
    try testing.expect(measure(&f, .{ .size = 16 }, "11:11") < measure(&f, .{ .size = 16 }, "00:00"));
}

test "fit cuts on a character boundary and leaves room for the dots" {
    const f = try testFonts();
    const style: Style = .{ .size = 14 };
    const whole = fit(&f, style, "short", 500);
    try testing.expect(!whole.cut);
    try testing.expectEqualStrings("short", whole.text);
    const words = "Ünïcödé everywhere: ééééé";
    const max = measure(&f, style, words) / 2;
    const part = fit(&f, style, words, max);
    try testing.expect(part.cut);
    try testing.expect(std.unicode.utf8ValidateSlice(part.text));
    try testing.expect(measure(&f, style, part.text) + measure(&f, style, ellipsis) <= max);
    // Nothing fits: an empty cut, not a crash.
    try testing.expectEqualStrings("", fit(&f, style, words, 1).text);
}

test "fit's width is exactly what measure gives for the part it keeps" {
    const f = try testFonts();
    // Kerned pairs (AV, To), spacing, and tabular digits that turn kerning off around them.
    const styles = [_]Style{ .{ .size = 14 }, .{ .size = 13, .spacing = 0.3 }, .{ .size = 16, .tabular = true } };
    const words = "AVATAR To 12:07 Wävy ÿ\u{fffd} end";
    for (styles) |style| {
        const full = measure(&f, style, words);
        var max: f32 = 0;
        while (max < full + 20) : (max += 0.75) {
            const got = fit(&f, style, words, max);
            try testing.expectEqual(measure(&f, style, got.text), got.width);
        }
    }
}

test "fit measures the dots kerned against what comes before, and keeps the whole within max" {
    // zui review 2026-12-11, ZUI-18: the "…" was measured alone, and drawn even where it didn't fit.
    const f = try testFonts();
    const styles = [_]Style{ .{ .size = 14 }, .{ .size = 16, .spacing = 0.3 }, .{ .size = 16, .tabular = true } };
    const words = "AVATAR To 12:07 Wävy ÿ\u{fffd} end";
    var joined: [64]u8 = undefined;
    for (styles) |style| {
        var max: f32 = 0;
        while (max < measure(&f, style, words) + 20) : (max += 0.25) {
            const got = fit(&f, style, words, max);
            if (!got.cut) {
                try testing.expectEqual(got.width, got.total);
                try testing.expect(!got.dots);
            } else if (got.dots) {
                @memcpy(joined[0..got.text.len], got.text);
                @memcpy(joined[got.text.len..][0..ellipsis.len], ellipsis);
                const drawn = measure(&f, style, joined[0 .. got.text.len + ellipsis.len]);
                try testing.expectApproxEqAbs(drawn, got.total, 1e-4);
            } else {
                try testing.expectEqualStrings("", got.text);
                try testing.expectEqual(@as(f32, 0), got.total);
            }
            try testing.expect(got.total <= max);
        }
    }
    // Narrower than "…" itself: nothing, not a "…" that spills out.
    const tiny = fit(&f, .{ .size = 16 }, "Hello", measure(&f, .{ .size = 16 }, ellipsis) - 0.5);
    try testing.expect(tiny.cut and !tiny.dots);
    try testing.expectEqualStrings("", tiny.text);
}

test "a character the dots kern against can stay where measuring the dots alone dropped it" {
    const f = try testFonts();
    const style: Style = .{ .size = 16 };
    // Find a pair that kerns tighter in front of "…" and a width that holds it only kerned.
    const cands = "ATVWYrvwy.,";
    for (cands) |c| {
        const one = [1]u8{c};
        var both: [1 + ellipsis.len]u8 = undefined;
        both[0] = c;
        @memcpy(both[1..], ellipsis);
        const kerned = measure(&f, style, &both);
        const apart = measure(&f, style, &one) + measure(&f, style, ellipsis);
        if (kerned >= apart) continue;
        const got = fit(&f, style, &(one ++ "AAAA".*), kerned);
        try testing.expectEqualStrings(&one, got.text);
        try testing.expect(got.dots);
        return;
    }
    return error.SkipZigTest; // the test font kerns nothing against "…"
}

test "wrap breaks at spaces, cuts long words, and leaves the rest on the last line" {
    const f = try testFonts();
    const style: Style = .{ .size = 14 };
    var lines: [3][]const u8 = undefined;
    const max = measure(&f, style, "Focus follows");
    const n = wrap(&f, style, "Focus follows the mouse pointer around", max, &lines);
    try testing.expectEqual(@as(usize, 3), n);
    try testing.expectEqualStrings("Focus follows", lines[0]);
    try testing.expect(measure(&f, style, lines[1]) <= max);
    var long: [1][]const u8 = undefined;
    _ = wrap(&f, style, "x", 1, &long);
    try testing.expectEqualStrings("x", long[0]);
    var two: [2][]const u8 = undefined;
    const k = wrap(&f, style, "Supercalifragilistic", measure(&f, style, "Super"), &two);
    try testing.expectEqual(@as(usize, 2), k);
    try testing.expectEqualStrings("Super", two[0]);
}

test "bad UTF-8 still lays out, one replacement per bad byte" {
    const f = try testFonts();
    var chars: Chars = .{ .bytes = "a\xffb\xe2\x80" };
    var n: usize = 0;
    while (chars.next()) |_| n += 1;
    try testing.expectEqual(@as(usize, 5), n);
    try testing.expect(measure(&f, .{}, "a\xffb") > measure(&f, .{}, "ab"));
}

/// ryos's `ui.wrap`, as zui had it before the review: the reference the new `wrap` must match.
fn wrapQuadratic(fonts: *const Fonts, style: Style, words: []const u8, max: f32, lines: [][]const u8) usize {
    const cutAtOld = struct {
        fn f(fs: *const Fonts, st: Style, w: []const u8, m: f32) usize {
            var pen: Pen = .init(fs, st, w);
            var end: usize = 0;
            while (pen.next()) |p| {
                if (pen.x > m) break;
                end = p.char.end;
            }
            return end;
        }
    }.f;
    var n: usize = 0;
    var rest = std.mem.trim(u8, words, " ");
    while (rest.len > 0 and n < lines.len) {
        if (n == lines.len - 1 or measure(fonts, style, rest) <= max) {
            lines[n] = rest;
            n += 1;
            break;
        }
        var end: usize = 0;
        var i: usize = 0;
        while (i <= rest.len) : (i += 1) {
            if (i == rest.len or rest[i] == ' ') {
                if (measure(fonts, style, rest[0..i]) > max) break;
                end = i;
            }
        }
        if (end == 0) {
            end = cutAtOld(fonts, style, rest, max);
            if (end == 0) {
                var chars: Chars = .{ .bytes = rest };
                end = (chars.next() orelse break).end;
            }
        }
        lines[n] = std.mem.trimEnd(u8, rest[0..end], " ");
        n += 1;
        rest = std.mem.trimStart(u8, rest[end..], " ");
    }
    return n;
}

test "the one-pass wrap breaks every text exactly as the quadratic one did" {
    const f = try testFonts();
    var rng: std.Random.DefaultPrng = .init(0x7a75692d77726170);
    const r = rng.random();
    // Kerned pairs, digits, punctuation, two- and three-byte characters, bad bytes, runs of spaces.
    const pieces = [_][]const u8{ "AV", "To", "Wa", "Yo", "LT", "ff", "i", "m", "W", "0", "7", ":", ",", ".", "é", "ü", "\u{2014}", "\xff", "\xe2\x80", " ", " ", " ", "  " };
    var buf: [400]u8 = undefined;
    var old: [24][]const u8 = undefined;
    var new: [24][]const u8 = undefined;
    var cases: usize = 0;
    var shrinking: usize = 0;
    // 3000 texts take a minute in Debug against the quadratic reference: Debug checks 300.
    const total: usize = if (@import("builtin").mode == .debug) 300 else 3000;
    while (cases < total) : (cases += 1) {
        var len: usize = 0;
        const want = r.uintLessThan(usize, buf.len - 8);
        while (len < want) {
            const piece = pieces[r.uintLessThan(usize, pieces.len)];
            @memcpy(buf[len..][0..piece.len], piece);
            len += piece.len;
        }
        const text = buf[0..len];
        const style: Style = .{
            .face = r.uintLessThan(u8, 2),
            .size = 6 + r.float(f32) * 30,
            // Now and then a negative spacing big enough to make widths shrink.
            .spacing = if (r.uintLessThan(u8, 8) == 0) -8 * r.float(f32) else r.float(f32) * 2 - 0.3,
            .tabular = r.boolean(),
        };
        if (!neverShrinks(&f, style, std.mem.trim(u8, text, " "))) shrinking += 1;
        const max = switch (r.uintLessThan(u8, 6)) {
            0 => 0,
            1 => -5,
            2 => r.float(f32) * 10,
            else => r.float(f32) * 400,
        };
        const count = 1 + r.uintLessThan(usize, old.len);
        const a = wrapQuadratic(&f, style, text, max, old[0..count]);
        const b = wrap(&f, style, text, max, new[0..count]);
        try testing.expectEqual(a, b);
        for (old[0..a], new[0..b]) |x, y| {
            try testing.expectEqual(x.ptr, y.ptr);
            try testing.expectEqual(x.len, y.len);
        }
    }
    // Both kinds of text were tried: widths that only grow, and widths that can shrink.
    try testing.expect(shrinking * 60 > cases and (cases - shrinking) * 60 > cases); // both kinds, each over 1 in 60
}

test "wrap fits nothing in a NaN width, as fit does" {
    const f = try testFonts();
    var lines: [3][]const u8 = undefined;
    const n = wrap(&f, .{}, "ab cd", std.math.nan(f32), &lines);
    try testing.expectEqual(@as(usize, 3), n);
    try testing.expectEqualStrings("a", lines[0]);
    try testing.expectEqualStrings("b", lines[1]);
    try testing.expectEqualStrings("cd", lines[2]);
    try testing.expectEqualStrings("", fit(&f, .{}, "ab cd", std.math.nan(f32)).text);
}

/// Inter Medium with some glyphs' advances changed, in font units.
var changed_font: [@embedFile("inter_medium").len]u8 = undefined;

fn fontsWith(changes: []const struct { u21, u16 }) !Fonts {
    @memcpy(&changed_font, @embedFile("inter_medium"));
    var fonts: Fonts = .{};
    _ = try fonts.add(&changed_font);
    const font = &fonts.faces[0].font;
    for (changes) |change| std.mem.writeInt(u16, changed_font[font.hmtx + @as(usize, font.glyphIndex(change[0])) * 4 ..][0..2], change[1], .big);
    return fonts;
}

test "a character with no width doesn't send wrap down its slow path" {
    const fonts = try testFonts();
    var lines: [1000][]const u8 = undefined;
    var buf: [4100]u8 = undefined;
    // An accent the letter takes in, one it can't, a zero-width space, a selector; and for
    // comparison none. Then a text with no spaces at all.
    for ([_][]const u8{ "", "\u{301}", "\u{325}", "\u{200b}", "\u{fe0f}", "\u{301}\u{301}" }) |extra| {
        for ([_][]const u8{ "evening rain on the ", "evening-rain-on-the-" }) |words| {
            var len: usize = 0;
            while (len < 4000) : (len += words.len) @memcpy(buf[len..][0..words.len], words);
            const middle = 2001; // after an "e"
            std.mem.copyBackwards(u8, buf[middle + extra.len .. len + extra.len], buf[middle..len]);
            @memcpy(buf[middle..][0..extra.len], extra);
            for ([_]f32{ 300, 60 }) |max| for ([_]f32{ 0, 0.4 }) |spacing| {
                // Each of these took the slow path before: a few seconds in Debug.
                placed_in_tests = 0;
                const n = wrap(&fonts, .{ .spacing = spacing }, buf[0 .. len + extra.len], max, &lines);
                errdefer std.debug.print("{d} lines, {d} glyphs for {d} bytes\n", .{ n, placed_in_tests, len });
                try testing.expect(n > 50 and n < lines.len);
                // Once to check that widths only grow, once for the lines, and at each line's end
                // the part of a word that goes to the next. It was a hundred times the text.
                try testing.expect(placed_in_tests < 4 * len);
            };
        }
    }
    // A text that fits is walked once and nothing is checked.
    placed_in_tests = 0;
    try testing.expectEqual(@as(usize, 1), wrap(&fonts, .{}, "Evening rain", 500, &lines));
    try testing.expectEqual(@as(usize, 12), placed_in_tests);
}

test "what counts as never shrinking: the steps themselves, not how far the pen seemed to go" {
    const plain = try testFonts();
    const at = plain.get(0);
    const kern_av = at.kern(at.font.glyphIndex('A'), at.font.glyphIndex('V'));
    try testing.expect(kern_av < 0);
    const tighter: u16 = @intFromFloat(-kern_av);

    for ([_][]const u8{ "AVAV", "a\u{301}b", "x\u{301}y", "\u{200b}", "a\u{fe0f}", "", "\u{430}\u{301}" }) |words|
        try testing.expect(neverShrinks(&plain, .{}, words));
    // Spacing that outweighs a letter, or that a mark with no width has nothing against. A hidden
    // character gets no spacing.
    try testing.expect(neverShrinks(&plain, .{ .spacing = -0.3 }, "a\u{200b}\u{fe0f}b"));
    try testing.expect(!neverShrinks(&plain, .{ .spacing = -0.3 }, " \u{301}y"));
    // On its letter it has none of its own.
    try testing.expect(neverShrinks(&plain, .{ .spacing = -0.3 }, "x\u{301}y"));
    try testing.expect(!neverShrinks(&plain, .{ .spacing = -8 }, "ill"));
    for ([_]Style{ .{ .size = std.math.nan(f32) }, .{ .spacing = std.math.nan(f32) }, .{ .size = std.math.inf(f32) }, .{ .size = -14 } }) |style|
        try testing.expect(!neverShrinks(&plain, style, "AV"));

    // A "V" with no width of its own that is kerned left of the "A", one the kerning takes exactly
    // all of, and one that is left a single unit.
    const none = try fontsWith(&.{.{ 'V', 0 }});
    try testing.expect(neverShrinks(&none, .{}, "VVV"));
    try testing.expect(!neverShrinks(&none, .{}, "AV"));
    const exact = try fontsWith(&.{.{ 'V', tighter }});
    try testing.expect(!neverShrinks(&exact, .{}, "AV"));
    const unit = try fontsWith(&.{.{ 'V', tighter + 1 }});
    try testing.expect(neverShrinks(&unit, .{}, "AV"));
    // Far along a line a unit is lost in the rounding: then it isn't enough.
    var long: [40_000]u8 = undefined;
    for (&long, 0..) |*c, i| c.* = "AV"[i % 2];
    try testing.expect(!neverShrinks(&unit, .{}, &long));
}

/// A long text for a test.
var long_text: [200_000]u8 = undefined;

test "a kerning too small to move the pen far along a line still counts" {
    // "V" has no width and "W" is as wide as a font allows. Far enough along a line of "W"s, "V"'s
    // kerning against "A" is less than the pen can tell: there it seems to stand still. At the
    // start of a line the same pair moves it left.
    const fonts = try fontsWith(&.{ .{ 'V', 0 }, .{ 'W', 65535 } });
    const face = fonts.get(0);
    const kerning = face.kern(face.font.glyphIndex('A'), face.font.glyphIndex('V')) * face.perUnit(14);
    try testing.expect(kerning < 0);
    var pen: Pen = .init(&fonts, .{}, "WWWW");
    var n: usize = 0;
    while (pen.x + kerning != pen.x) : (n += 1) {
        pen.chars.at = 0;
        _ = pen.next();
    }
    try testing.expect(n + 2 <= long_text.len);
    const text = long_text[0 .. n + 2];
    @memset(text[0..n], 'W');
    text[n..][0..2].* = "AV".*;
    pen = .init(&fonts, .{}, text);
    for (0..n + 1) |_| _ = pen.next();
    const before = pen.x;
    _ = pen.next();
    try testing.expectEqual(before, pen.x);
    try testing.expect(measure(&fonts, .{}, "AV") < measure(&fonts, .{}, "A"));
    try testing.expect(!neverShrinks(&fonts, .{}, text));
}

test "wrap matches the quadratic one on fonts whose letters kern to nothing, or less" {
    const plain = try testFonts();
    const at = plain.get(0);
    const tighter: u16 = @intFromFloat(-at.kern(at.font.glyphIndex('A'), at.font.glyphIndex('V')));
    var rng: std.Random.DefaultPrng = .init(0x6b65_726e);
    const r = rng.random();
    // No marks: the quadratic one doesn't know of them.
    const pieces = [_][]const u8{ "AV", "VA", "V", "A", "T", "o", "i", " ", " " };
    for ([_]u16{ 0, 1, tighter - 1, tighter, tighter + 1 }) |advance| {
        const fonts = try fontsWith(&.{.{ 'V', advance }});
        var buf: [120]u8 = undefined;
        for (0..if (builtin.mode == .debug) 25 else 600) |_| {
            var len: usize = 0;
            while (len < buf.len - 4) {
                const piece = pieces[r.uintLessThan(usize, pieces.len)];
                @memcpy(buf[len..][0..piece.len], piece);
                len += piece.len;
            }
            const style: Style = .{ .size = 4 + r.float(f32) * 30, .spacing = if (r.boolean()) 0 else r.float(f32) * 0.02 - 0.01 };
            // Widths the text really reaches, so a line is decided on the last bit.
            var pen: Pen = .init(&fonts, style, buf[0..len]);
            for (0..1 + r.uintLessThan(usize, 12)) |_| _ = pen.next();
            var old: [24][]const u8 = undefined;
            var new: [24][]const u8 = undefined;
            const a = wrapQuadratic(&fonts, style, buf[0..len], pen.x, &old);
            const b = wrap(&fonts, style, buf[0..len], pen.x, &new);
            try testing.expectEqual(a, b);
            for (old[0..a], new[0..b]) |x, y| {
                try testing.expectEqual(x.ptr, y.ptr);
                try testing.expectEqual(x.len, y.len);
            }
        }
    }
}

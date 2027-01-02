//! Lays out a string glyph by glyph. Measuring, cutting, wrapping and drawing all use it, so a measured width is exactly the drawn one.

const std = @import("std");
const builtin = @import("builtin");
const memo = @import("memo.zig");
const unicode = @import("unicode.zig");
const shape = @import("shape.zig");
const face_mod = @import("face.zig");
const chars_mod = @import("chars.zig");
const emoji_mod = @import("emoji.zig");
const others_mod = @import("others.zig");
const Fonts = @import("fonts.zig").Fonts;

const Face = face_mod.Face;
const FaceId = face_mod.FaceId;
const Style = face_mod.Style;
const Char = chars_mod.Char;
const Chars = chars_mod.Chars;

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
pub threadlocal var placed_in_tests: if (builtin.is_test) usize else void = if (builtin.is_test) 0 else {};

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
    /// Every glyph so far is the face's own and was placed by it alone, so nothing but the face and the style decides where
    /// they are. Another font, or one that is still being looked for, may be there later and change that.
    own: bool = true,

    /// A pen at the start of `words`.
    pub fn init(fonts: *const Fonts, style: Style, words: []const u8) Pen {
        @setRuntimeSafety(false); // or what it has room for is filled for every text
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
            p.own = false;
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
        if (known.glyph == 0) {
            p.own = false;
            if (p.others) |others| {
                if (p.borrow(others, c)) |m| return m;
                if (p.bare) |own| known = own;
                p.bare = null;
            }
        }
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
        p.own = false;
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
        const end = chars_mod.clusterEnd(words, first.start);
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

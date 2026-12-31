//! Which characters belong together, for layout: grapheme clusters (UAX #29, Unicode 18), letters
//! and marks that have one character for both, and characters that are never drawn.
//!
//! Pure functions over unicode_tables.zig, with no font in them. They say where text may be cut
//! and what a letter and its marks are called together; they don't shape.
//!
//! The rules follow Ghostty's idea of working in whole clusters, not its code. Unicode's own test
//! file is run in unicode_tests.zig.

const std = @import("std");
const tables = @import("unicode_tables.zig");

/// A character's part in the cluster rules.
pub const Class = tables.Class;

/// The whole Hangul syllables. They aren't in the table: a syllable that ends in a vowel (LV) is
/// the first of each 28.
fn syllable(c: u21) bool {
    return c >= 0xac00 and c <= 0xd7a3;
}

/// What `c` does in the cluster rules. For a whole Hangul syllable this is how it ends (`v` or
/// `t`); that it starts like an `l` is `Breaker`'s business.
pub fn class(c: u21) Class {
    if (c >= 0x20 and c < 0x7f) return .other;
    if (syllable(c)) return if ((c - 0xac00) % 28 == 0) .v else .t;
    // The last run that starts at `c` or before.
    var lo: usize = 0;
    var hi: usize = tables.runs.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        if (tables.runs[mid].first <= c) lo = mid + 1 else hi = mid;
    }
    return if (lo == 0) .other else tables.runs[lo - 1].class;
}

/// Finds where clusters end: give it every character in order, from the start of a cluster.
pub const Breaker = struct {
    last: ?Class = null,
    /// How far an emoji sequence (GB11) has come: a pictograph and its extenders, then one joiner.
    /// A second joiner ends it, as the rule has room for one.
    emoji: enum { none, pictograph, joined } = .none,
    /// After a conjunct linker and only conjunct extenders (GB9c as 18.0 has it; 17 also wanted a
    /// consonant before the linker).
    linked: bool = false,
    /// After an odd number of regional indicators: half a flag.
    half_flag: bool = false,

    /// Whether a cluster ends just before `c`. True for the first character.
    pub fn next(b: *Breaker, c: u21) bool {
        const now = class(c);
        const ends = if (b.last) |last| b.breaks(last, now, syllable(c)) else true;
        b.half_flag = now == .regional and !(b.last == .regional and b.half_flag);
        b.emoji = switch (now) {
            .pictograph => .pictograph,
            .extend, .conjunct_extend, .linker => if (b.emoji == .pictograph) .pictograph else .none,
            .zwj => if (b.emoji == .pictograph) .joined else .none,
            else => .none,
        };
        b.linked = switch (now) {
            .linker, .letter_linker => true,
            .conjunct_extend, .zwj => b.linked,
            else => false,
        };
        b.last = now;
        return ends;
    }

    fn breaks(b: *const Breaker, last: Class, now: Class, whole: bool) bool {
        if (last == .cr and now == .lf) return false; // GB3
        if (last == .cr or last == .lf or last == .control) return true; // GB4
        if (now == .cr or now == .lf or now == .control) return true; // GB5
        // GB6 to GB8. `whole` is a whole syllable, which starts like an L.
        if (last == .l and (now == .l or now == .v or whole)) return false;
        if (last == .v and !whole and (now == .v or now == .t)) return false;
        if (last == .t and !whole and now == .t) return false;
        switch (now) {
            .extend, .conjunct_extend, .linker, .zwj, .spacing => return false, // GB9, GB9a
            else => {},
        }
        if (last == .prepend) return false; // GB9b
        if (b.linked and now == .consonant) return false; // GB9c
        if (b.emoji == .joined and now == .pictograph) return false; // GB11
        if (b.half_flag and now == .regional) return false; // GB12, GB13
        return true; // GB999
    }
};

/// Whether `c` is never drawn (Default_Ignorable_Code_Point): joiners, selectors, direction marks,
/// the soft hyphen.
pub fn ignorable(c: u21) bool {
    for (tables.ignorable) |range| {
        if (c < range[0]) return false;
        if (c <= range[1]) return true;
    }
    return false;
}

/// Whether `c` could be an emoji: false for every letter and nearly all punctuation, at the price of
/// one or two comparisons. The digits, "#" and "*" aren't: they are only with a keycap after them.
pub inline fn maybeEmoji(c: u21) bool {
    return c >= 0x203c or c == 0xa9 or c == 0xae;
}

/// What `c` is among emoji by itself, and whether it takes a skin tone. The digits, "#" and "*" are
/// none here.
pub fn emoji(c: u21) tables.EmojiRun {
    var lo: usize = 0;
    var hi: usize = tables.emoji_runs.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        if (tables.emoji_runs[mid].first <= c) lo = mid + 1 else hi = mid;
    }
    return if (lo == 0) .{ .first = 0, .kind = .none, .base = false } else tables.emoji_runs[lo - 1];
}

/// The ignorable characters that stand for a blank in fonts that have them: the Hangul fillers.
/// HarfBuzz draws what the font has for them too.
pub fn filler(c: u21) bool {
    return c == 0x3164 or c == 0x115f or c == 0x1160 or c == 0xffa0;
}

/// The one character for a letter and a mark from U+0300 to U+036F, if Unicode has it.
pub fn compose(base: u21, mark: u21) ?u21 {
    if (mark < 0x300 or mark > 0x36f or base > 0xffff) return null;
    const key = @as(u32, base) << 16 | mark;
    var lo: usize = 0;
    var hi: usize = tables.pairs.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        const pair = tables.pairs[mid];
        const at = @as(u32, pair.base) << 16 | pair.mark;
        if (at == key) return pair.whole;
        if (at < key) lo = mid + 1 else hi = mid;
    }
    return null;
}

/// `compose`, and for Korean written in parts: a syllable from its first letter and vowel, or with its last letter.
pub fn composeAny(base: u21, next: u21) ?u21 {
    if (base >= 0x1100 and base < 0x1113 and next >= 0x1161 and next < 0x1176) return 0xac00 + ((base - 0x1100) * 21 + (next - 0x1161)) * 28;
    if (syllable(base) and (base - 0xac00) % 28 == 0 and next > 0x11a7 and next < 0x11c3) return base + (next - 0x11a7);
    return compose(base, next);
}

/// Whether a line may end between two characters with no space there: beside a Chinese, Japanese or Korean one, unless
/// a mark that belongs to what is before it would start the next line, or an opening one end this. The part of
/// Unicode's line breaking (UAX #14) that those languages need. Thai, Lao and Khmer have no spaces either, but need a
/// dictionary.
pub fn mayBreak(before: u21, after: u21) bool {
    if (!ideographic(before) and !ideographic(after)) return false;
    return !opens(before) and !neverFirst(after);
}

fn ideographic(c: u21) bool {
    return switch (c) {
        0x2e80...0x2fff, 0x3001...0x312f, 0x3130...0x9fff, 0xa960...0xa97f, 0xac00...0xd7a3, 0xf900...0xfaff, 0xfe30...0xfe4f, 0xff01...0xffe6, 0x20000...0x3ffff => true,
        else => false,
    };
}

fn opens(c: u21) bool {
    return switch (c) {
        '(', '[', '{', '$', 0xa1, 0xa3, 0xa5, 0xab, 0xbf, 0x2018, 0x201c => true,
        0x3008, 0x300a, 0x300c, 0x300e, 0x3010, 0x3014, 0x3016, 0x3018, 0x301a, 0x301d => true,
        0xff04, 0xff08, 0xff3b, 0xff5b, 0xff5f, 0xff62, 0xffe1, 0xffe5 => true,
        // A space that isn't to be broken at.
        0xa0, 0x202f, 0x2060 => true,
        else => false,
    };
}

fn neverFirst(c: u21) bool {
    return switch (c) {
        ')', ']', '}', '!', '?', ',', '.', ':', ';', '%', '/', 0xa2, 0xb0, 0xbb, 0x2019, 0x201d, 0x2026, 0x2030, 0x2103 => true,
        0x3001, 0x3002, 0x3005, 0x3009, 0x300b, 0x300d, 0x300f, 0x3011, 0x3015, 0x3017, 0x3019, 0x301b...0x301c, 0x301e...0x301f, 0x303b => true,
        // The small letters of Japanese, and what makes a letter long or says it again.
        0x3041, 0x3043, 0x3045, 0x3047, 0x3049, 0x3063, 0x3083, 0x3085, 0x3087, 0x308e, 0x3095...0x3096, 0x309b...0x309e => true,
        0x30a0...0x30a1, 0x30a3, 0x30a5, 0x30a7, 0x30a9, 0x30c3, 0x30e3, 0x30e5, 0x30e7, 0x30ee, 0x30f5...0x30f6, 0x30fb...0x30fe, 0x31f0...0x31ff => true,
        0xff01, 0xff05, 0xff09, 0xff0c, 0xff0e, 0xff1a...0xff1b, 0xff1f, 0xff3d, 0xff5d, 0xff60...0xff61, 0xff63...0xff65, 0xff67...0xff70, 0xff9e...0xff9f, 0xffe0 => true,
        0xa0, 0x202f, 0x2060 => true,
        else => false,
    };
}

test "a class for every character: the table's runs are in order, and syllables end as they should" {
    var last: i64 = -1;
    for (tables.runs) |run| {
        try std.testing.expect(run.first > last);
        last = run.first;
        if (!syllable(run.first)) try std.testing.expectEqual(run.class, class(run.first));
    }
    try std.testing.expectEqual(Class.other, class('a'));
    try std.testing.expectEqual(Class.v, class(0xac00));
    try std.testing.expectEqual(Class.t, class(0xac01));
    try std.testing.expectEqual(Class.t, class(0xd7a3));
    try std.testing.expectEqual(Class.other, class(0x10ffff));
}

test "emoji: what is shown as a picture, what is text, and nothing below the quick check" {
    for ([_]u21{ 0x1f600, 0x231a, 0x1f1e6, 0x1f3fb, 0x1f468 }) |c| try std.testing.expectEqual(tables.Emoji.picture, emoji(c).kind);
    for ([_]u21{ 0xa9, 0xae, 0x2122, 0x2764, 0x2600, 0x2640 }) |c| try std.testing.expectEqual(tables.Emoji.text, emoji(c).kind);
    for ([_]u21{ '1', '#', 'a', 0x200d, 0xfe0f, 0x20e3, 0x2026, 0x4e00, 0xe0067, 0x10ffff }) |c| try std.testing.expectEqual(tables.Emoji.none, emoji(c).kind);
    try std.testing.expect(emoji(0x1f44d).base and emoji(0x261d).base and !emoji(0x1f600).base);
    var c: u21 = 0;
    while (c < 0x3000) : (c += 1) if (!maybeEmoji(c)) try std.testing.expectEqual(tables.Emoji.none, emoji(c).kind);
}

test "compose and ignorable find every entry of their tables, and nothing beside them" {
    for (tables.pairs) |pair| try std.testing.expectEqual(@as(?u21, pair.whole), compose(pair.base, pair.mark));
    try std.testing.expectEqual(@as(?u21, null), compose('x', 0x323));
    try std.testing.expectEqual(@as(?u21, null), compose('e', 'e'));
    try std.testing.expectEqual(@as(?u21, null), compose(0x1f600, 0x301));
    for (tables.ignorable) |range| {
        try std.testing.expect(ignorable(range[0]) and ignorable(range[1]));
        try std.testing.expect(!ignorable(range[0] - 1) and !ignorable(range[1] + 1));
    }
    for ([_]u21{ 0x3164, 0x115f, 0x1160, 0xffa0 }) |c| try std.testing.expect(ignorable(c) and filler(c));
    try std.testing.expect(!ignorable(' ') and !ignorable(0xa0) and !ignorable(0x10ffff));
}

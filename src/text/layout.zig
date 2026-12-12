//! Faces, styles and laying out one line: measuring, the "…" cut and word wrap.
//!
//! A `Face` is one font at one weight: a file of its own, or one instance of a variable font.
//! `Fonts` holds an app's faces (weights are separate faces: regular, medium and bold are three).
//! `Pen` walks a string glyph by glyph, with kerning, letter spacing and tabular digits. Measuring,
//! cutting, wrapping and drawing all use it, so a measured width is exactly the drawn one.
//!
//! The cut and wrap come from ryos's `ui.fit` and `ui.wrap`, cutting on UTF-8 character boundaries.
//! Bytes that aren't valid UTF-8 are read as U+FFFD one byte at a time (tape's lesson), so bad
//! text still lays out instead of vanishing.

const std = @import("std");
const font_mod = @import("font.zig");
const variable = @import("variable.zig");

const Font = font_mod.Font;
const Kerning = font_mod.Kerning;

/// The "…" put after cut text.
pub const ellipsis = "\u{2026}";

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
};

/// One font at one weight, ready to lay out.
pub const Face = struct {
    font: Font,
    kerning: ?Kerning,
    /// The widest advance of the digits 0 to 9, in font units: the tabular digit width.
    digit_advance: f32,

    /// Reads a font from bytes that must outlive the face (`@embedFile` or a mapped file).
    pub fn init(data: []const u8) font_mod.Error!Face {
        return .of(try .init(data));
    }

    /// One instance of a variable font (`Font.initVariable`), from bytes that must outlive the
    /// face. Any number of faces can share the same bytes.
    pub fn initVariable(data: []const u8, settings: []const variable.Coordinate) variable.Error!Face {
        return .of(try .initVariable(data, settings));
    }

    fn of(font: Font) Face {
        return .{ .font = font, .kerning = Kerning.init(font.data), .digit_advance = widestDigit(&font) };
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
    pub fn kern(f: *const Face, left: u16, right: u16) f32 {
        const k = if (f.kerning) |*k| k else return 0;
        if (f.font.variation) |*v| return k.pairVaried(left, right, v);
        return @floatFromInt(k.pair(left, right));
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

    /// Adds a face from font bytes (which must outlive `Fonts`) and returns its id.
    pub fn add(f: *Fonts, data: []const u8) (font_mod.Error || error{TooManyFaces})!FaceId {
        if (f.count == max_faces) return error.TooManyFaces;
        f.faces[f.count] = try Face.init(data);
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
        // The kerning tables are where they were: only the instance changes.
        const font: Font = try .initVariable(face.font.data, settings);
        face.font = font;
        face.digit_advance = Face.widestDigit(&font);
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
    pub fn next(it: *Chars) ?Char {
        if (it.at >= it.bytes.len) return null;
        const start = it.at;
        const len = std.unicode.utf8ByteSequenceLength(it.bytes[start]) catch return it.bad(start);
        if (len > it.bytes.len - start) return it.bad(start);
        const code = std.unicode.utf8Decode(it.bytes[start..][0..len]) catch return it.bad(start);
        it.at = start + len;
        return .{ .code = code, .start = start, .end = it.at };
    }

    fn bad(it: *Chars, start: usize) Char {
        it.at = start + 1;
        return .{ .code = 0xfffd, .start = start, .end = start + 1 };
    }
};

/// A glyph placed by `Pen`: draw `glyph` with its origin `x` logical pixels from the run's start.
pub const Placed = struct {
    glyph: u16,
    x: f32,
    char: Char,
};

/// Lays out a string glyph by glyph: kerning, spacing and tabular digits.
pub const Pen = struct {
    face: *const Face,
    style: Style,
    per_unit: f32,
    chars: Chars,
    /// How far the pen has moved, in logical pixels.
    x: f32 = 0,
    prev: ?u16 = null,
    prev_tabular: bool = false,

    /// A pen at the start of `words`.
    pub fn init(fonts: *const Fonts, style: Style, words: []const u8) Pen {
        const face = fonts.get(style.face);
        return .{ .face = face, .style = style, .per_unit = face.perUnit(style.size), .chars = .{ .bytes = words } };
    }

    /// How far glyph `id` would move by kerning against the glyph before it, in logical pixels.
    /// Tabular digits aren't kerned, on either side of the pair.
    pub fn kern(p: *const Pen, id: u16, tabular: bool) f32 {
        const before = p.prev orelse return 0;
        if (tabular or p.prev_tabular) return 0;
        return p.face.kern(before, id) * p.per_unit;
    }

    /// The next glyph, moving the pen past it.
    pub fn next(p: *Pen) ?Placed {
        const c = p.chars.next() orelse return null;
        const f = &p.face.font;
        const id = f.glyphIndex(c.code);
        const tab = p.style.tabular and c.code >= '0' and c.code <= '9';
        p.x += p.kern(id, tab);
        const own = f.advance(id);
        const advance = if (tab) p.face.digit_advance else own;
        const placed: Placed = .{ .glyph = id, .x = p.x + (advance - own) / 2 * p.per_unit, .char = c };
        p.x += advance * p.per_unit + p.style.spacing;
        p.prev = id;
        p.prev_tabular = tab;
        return placed;
    }
};

/// How wide `words` is, in logical pixels.
pub fn measure(fonts: *const Fonts, style: Style, words: []const u8) f32 {
    var pen: Pen = .init(fonts, style, words);
    while (pen.next()) |_| {}
    return pen.x;
}

/// Text cut to fit. Draw `text`, then "…" when `dots`, as one run so the join is kerned.
/// `width` is how wide `text` alone is, exactly what `measure` gives for it; `total` is how wide
/// the whole is with the "…" (what `measure` gives for `text` ++ "…"), so drawing needn't
/// measure again. When even "…" doesn't fit, nothing is drawn: `text` is empty, `cut` is true
/// and `dots` false.
pub const Fit = struct { text: []const u8, cut: bool, dots: bool, width: f32, total: f32 };

/// `words` cut on a character boundary so that it and a following "…" fit in `max` logical pixels
/// (ryos's `ui.fit`), or whole if it fits. The "…" is measured kerned against the character before
/// it, as it is drawn; if not even "…" fits, nothing does (zui review 2026-12-11, ZUI-18: v0.0.1
/// measured the "…" on its own and still drew it in a width too small for it).
pub fn fit(fonts: *const Fonts, style: Style, words: []const u8, max: f32) Fit {
    const dots = measure(fonts, style, ellipsis);
    var dots_pen: Pen = .init(fonts, style, ellipsis);
    const dots_glyph = dots_pen.next().?.glyph;
    var pen: Pen = .init(fonts, style, words);
    var end: usize = 0;
    // Kerning looks back one glyph only, so the pen at a character's end has measured exactly
    // the text up to it, and the "…" after it moves by one pair more.
    var end_x: f32 = 0;
    var total = dots;
    var fits_with_dots = dots <= max;
    const dots_fit = fits_with_dots;
    while (pen.next()) |p| {
        if (!fits_with_dots) continue;
        const with = pen.x + pen.kern(dots_glyph, false) + dots;
        if (with <= max) {
            end = p.char.end;
            end_x = pen.x;
            total = with;
        } else fits_with_dots = false;
    }
    if (pen.x <= max) return .{ .text = words, .cut = false, .dots = false, .width = pen.x, .total = pen.x };
    if (!dots_fit) return .{ .text = words[0..0], .cut = true, .dots = false, .width = 0, .total = 0 };
    return .{ .text = words[0..end], .cut = true, .dots = true, .width = end_x, .total = total };
}

/// Breaks `words` into at most `lines.len` lines of at most `max` logical pixels, at spaces; a word
/// too long for a line is cut between characters (ryos's `ui.wrap`). The last line holds whatever
/// is left: draw it with a `fit` so it ends in "…". Returns the number of lines. A NaN `max` fits
/// nothing, as in `fit`.
///
/// Each line is walked once with one pen, which gives both its last word break that fits and its
/// last character that fits. ryos's version measured the whole rest for every line and every
/// candidate line from its start: quadratic, 534 ms for 10,000 characters (zui review
/// 2026-12-09). The lines are the same.
pub fn wrap(fonts: *const Fonts, style: Style, words: []const u8, max: f32, lines: [][]const u8) usize {
    // `> max` alone let a NaN fit everything (zui review 2026-12-09).
    const most = if (std.math.isNan(max)) 0 else max;
    var rest = std.mem.trim(u8, words, " ");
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
        var pen: Pen = .init(fonts, style, rest);
        // The last word break that fits, and the last character end before the first that doesn't.
        var end: usize = 0;
        var cut: usize = 0;
        var cut_done = false;
        var first: usize = 0;
        var whole = true;
        while (pen.next()) |placed| {
            const at = placed.char.end;
            if (first == 0) first = at;
            const over = pen.x > most;
            if (!cut_done) {
                if (over) cut_done = true else cut = at;
            }
            if (at == rest.len or rest[at] == ' ') {
                if (over) {
                    whole = false;
                    break;
                }
                end = at;
            }
        }
        if (!whole and grows == null) grows = alwaysGrows(fonts, style, rest);
        if (!whole and !grows.?) {
            while (pen.next()) |_| {}
            whole = pen.x <= most;
        }
        if (whole) {
            lines[n] = rest;
            n += 1;
            break;
        }
        // One long word: as many characters as fit, and at least one.
        if (end == 0) end = if (cut > 0) cut else first;
        lines[n] = std.mem.trimEnd(u8, rest[0..end], " ");
        n += 1;
        rest = std.mem.trimStart(u8, rest[end..], " ");
    }
    return n;
}

/// Whether a pen over any part of `words` only ever moves right, by enough that float rounding
/// can't undo it: then a line too wide at one point is too wide at every later one. Every step is
/// checked with its kerning and without (a line's first character has none). False with a
/// negative spacing or a kerning that outweighs an advance.
fn alwaysGrows(fonts: *const Fonts, style: Style, words: []const u8) bool {
    var pen: Pen = .init(fonts, style, words);
    var least = std.math.inf(f32);
    // At least as far as any pen over any part of `words` gets.
    var reach: f32 = 0;
    var before: f32 = 0;
    while (pen.next()) |placed| {
        const tab = style.tabular and placed.char.code >= '0' and placed.char.code <= '9';
        const own = if (tab) pen.face.digit_advance else pen.face.font.advance(placed.glyph);
        const plain = own * pen.per_unit + style.spacing;
        const step = pen.x - before;
        before = pen.x;
        if (!(plain > 0) or !(step > 0)) return false;
        least = @min(least, plain, step);
        reach += plain + @abs(step - plain);
    }
    // Each step is two roundings in the pen and two here: 8 units in the last place at `reach`.
    return least > reach * 0x1p-20;
}

const testing = std.testing;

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
        if (!alwaysGrows(&f, style, std.mem.trim(u8, text, " "))) shrinking += 1;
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

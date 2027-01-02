//! Laying out text: how wide it is, where its ink is, the "…" cut and word wrap. All of it walks with `Pen` (pen.zig).
//!
//! The cut and wrap come from ryos's `ui.fit` and `ui.wrap`. They cut between the characters a
//! reader sees (grapheme clusters, unicode.zig): a letter keeps its marks, and an emoji its parts.

const meter = @import("metrics");
const std = @import("std");
const builtin = @import("builtin");
const memo = @import("memo.zig");
const unicode = @import("unicode.zig");
const bidi = @import("bidi.zig");
const shape = @import("shape.zig");
const face_mod = @import("face.zig");
const chars_mod = @import("chars.zig");
const pen_mod = @import("pen.zig");
const line_mod = @import("line.zig");
const Fonts = @import("fonts.zig").Fonts;

const FaceId = face_mod.FaceId;
const Style = face_mod.Style;
const Chars = chars_mod.Chars;
const Pen = pen_mod.Pen;
const Line = line_mod.Line;

/// The "…" put after cut text.
pub const ellipsis = "\u{2026}";

/// Where the cluster starts that ends at `end`.
fn clusterBefore(words: []const u8, end: usize) usize {
    var start: usize = 0;
    while (true) {
        const next = chars_mod.clusterEnd(words, start);
        if (next >= end) return start;
        start = next;
    }
}

/// Whether the cluster that starts at `at` is a space and nothing else. A space can carry a mark.
fn spaceAt(words: []const u8, at: usize) bool {
    return at < words.len and words[at] == ' ' and chars_mod.clusterEnd(words, at) == at + 1;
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

/// Which way a text runs as a whole, for `Style.direction` of each of its lines: `.rtl` when its first letter does.
pub fn direction(words: []const u8) bidi.Base {
    return if (line_mod.baseOf(.auto, words) == 1) .rtl else .ltr;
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
    const serial = fonts.get(style.face).serial;
    // To look is 20 ns, and to look in vain 20 more than going through the letters, each of which takes 5: worth it from some words on.
    const worth = words.len >= 12 and serial != 0;
    const key = if (worth) memo.wordsKey(serial, style.size, style.spacing, style.tabular, .width, 0, words) else 0;
    if (worth) if (memo.words(key)) |known| return @bitCast(known);
    var pen: Pen = .init(fonts, style, words);
    // Inline the pen step so the compiler can discard the unused glyph positions.
    while (pen.move()) |_| {}
    if (worth and pen.own) memo.putWords(key, @bitCast(pen.x));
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
    var cluster_end = chars_mod.clusterEnd(words, 0);
    while (pen.next()) |p| {
        if (p.char.end < cluster_end) continue;
        cluster_end = chars_mod.clusterEnd(words, p.char.end);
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
    return wrapFrom(Plain{ .fonts = fonts, .style = style }, words, max, lines);
}

/// A text in one style, for `wrapFrom`.
pub const Plain = struct {
    fonts: *const Fonts,
    style: Style,

    fn walk(s: Plain, part: []const u8) Pen {
        return .init(s.fonts, s.style, part);
    }

    fn width(s: Plain, part: []const u8) f32 {
        return measure(s.fonts, s.style, part);
    }

    /// What the answer about `rest` is remembered under, or null: the end of its first line, or its widest word.
    pub fn key(s: Plain, kind: memo.Kind, rest: []const u8, most: f32) ?u64 {
        const serial = s.fonts.get(s.style.face).serial;
        // All of the rest goes into the key, for each line: in a long text that would cost more than finding the line.
        if (serial == 0 or rest.len > 512) return null;
        return memo.wordsKey(serial, s.style.size, s.style.spacing, s.style.tabular, kind, most, rest);
    }
};

/// How wide the widest word of `words` is, where only a space parts words: in less room `wrap` has to break inside one.
pub fn widestWord(fonts: *const Fonts, style: Style, words: []const u8) f32 {
    return widestWordFrom(Plain{ .fonts = fonts, .style = style }, words);
}

/// `widestWord` for a text from `source`, as in `wrapFrom`.
pub fn widestWordFrom(source: anytype, words: []const u8) f32 {
    const key = source.key(.word, words, 0);
    if (key) |k| if (memo.words(k)) |known| return @bitCast(known);
    var widest: f32 = 0;
    var own = true;
    var each = std.mem.tokenizeScalar(u8, words, ' ');
    while (each.next()) |word| {
        var pen = source.walk(word);
        while (pen.move()) |_| {}
        widest = @max(widest, pen.x);
        own = own and pen.own;
    }
    if (key) |k| if (own) memo.putWords(k, @bitCast(widest));
    return widest;
}

/// `wrap` for a text from `source`, which is `Plain` or `runs.Mixed`: it has `walk`, which goes through the letters of a part
/// of the text as a `Pen` does, `width` of a part, and `key` to remember a line by.
pub fn wrapFrom(source: anytype, words: []const u8, max: f32, lines: [][]const u8) usize {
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
        const end = lineEnd(source, rest, most, &grows) orelse {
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
fn lineEnd(source: anytype, rest: []const u8, most: f32, grows: *?bool) ?usize {
    const key = source.key(.line, rest, most) orelse return findLineEnd(source, rest, most, grows).end;
    const fits_all = std.math.maxInt(u32);
    if (memo.words(key)) |known| return if (known == fits_all) null else known;
    const found = findLineEnd(source, rest, most, grows);
    if (found.own) memo.putWords(key, if (found.end) |end| @intCast(end) else fits_all);
    return found.end;
}

/// `lineEnd` by going through the letters, and whether they are all the face's own (`Pen.own`).
fn findLineEnd(source: anytype, rest: []const u8, most: f32, grows: *?bool) struct { end: ?usize, own: bool } {
    var pen = source.walk(rest);
    // The last word break that fits, and the last cluster end before the first that doesn't.
    var end: usize = 0;
    var cut: usize = 0;
    var cut_done = false;
    var whole = true;
    var cluster_end = chars_mod.clusterEnd(rest, 0);
    // Where the cluster under way starts.
    var began: usize = 0;
    while (pen.next()) |placed| {
        const at = placed.char.end;
        const over = pen.x > most;
        if (over) {
            if (grows.* == null) grows.* = neverShrinks(source, rest);
            // Nothing from here on fits: no need to look for the end of the word.
            if (grows.*.?) {
                whole = false;
                break;
            }
        }
        if (at < cluster_end) continue;
        cluster_end = chars_mod.clusterEnd(rest, at);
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
    if (whole) return .{ .end = null, .own = pen.own };
    // One long word: as many characters as fit, and at least one.
    if (end == 0) {
        end = if (cut > 0) cut else chars_mod.clusterEnd(rest, 0);
        // See `fit`.
        if (pen.word_end != 0) while (source.width(rest[0..end]) > most) {
            const before = clusterBefore(rest, end);
            if (before == 0) break;
            end = before;
        };
    }
    return .{ .end = end, .own = pen.own };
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
        const end = lineEnd(Plain{ .fonts = b.fonts, .style = b.style }, rest, if (std.math.isNan(b.most)) 0 else b.most, &b.grows) orelse rest.len;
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
fn neverShrinks(source: anytype, words: []const u8) bool {
    var pen = source.walk(words);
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

test "the widest word is the widest of them measured alone, asked once or twice" {
    const fonts = try fontsWith(&.{});
    for ([_][]const u8{ "", " ", "one", "AV To wide  W ", "a much longer text with some words in it", "日本 and more", "\xff two" }) |words| {
        var widest: f32 = 0;
        var each = std.mem.tokenizeScalar(u8, words, ' ');
        while (each.next()) |word| widest = @max(widest, measure(&fonts, .{}, word));
        for (0..2) |_| try testing.expectEqual(widest, widestWord(&fonts, .{}, words));
        // The same words in another size aren't these.
        try testing.expectEqual(widest == 0, widest == widestWord(&fonts, .{ .size = 31 }, words));
    }
}

test "a remembered width is of these words in this style, and no other" {
    const fonts = try testFonts();
    // More texts than are remembered, each asked for twice, and in between the same words in every style that differs in one thing.
    var buf: [40]u8 = undefined;
    for (0..3) |_| for (0..900) |i| {
        const words = std.mem.print(&buf, "Picture {d} of {d}", .{ i * 7919 % 10007, i }) catch unreachable;
        for ([_]Style{ .{ .size = 14 }, .{ .size = 14.5 }, .{ .size = 14, .spacing = 0.5 }, .{ .size = 14, .tabular = true }, .{ .size = 14, .face = 1 } }) |style| {
            var pen: Pen = .init(&fonts, style, words);
            while (pen.move()) |_| {}
            try testing.expectEqual(pen.x, measure(&fonts, style, words));
            var some: [4][]const u8 = undefined;
            var again: [4][]const u8 = undefined;
            const n = wrap(&fonts, style, words, pen.x * 0.6, &some);
            try testing.expectEqual(n, wrap(&fonts, style, words, pen.x * 0.6, &again));
            for (some[0..n], again[0..n]) |a, b| try testing.expectEqualStrings(a, b);
            var grows: ?bool = null;
            try testing.expectEqual(findLineEnd(Plain{ .fonts = &fonts, .style = style }, words, pen.x * 0.6, &grows).end, lineEnd(Plain{ .fonts = &fonts, .style = style }, words, pen.x * 0.6, &grows));
            try testing.expectEqual(null, lineEnd(Plain{ .fonts = &fonts, .style = style }, words, pen.x, &grows));
        }
    };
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
    // 3000 texts take a minute in a debug build against the quadratic reference: that one checks 300.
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
        if (!neverShrinks(Plain{ .fonts = &f, .style = style }, std.mem.trim(u8, text, " "))) shrinking += 1;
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
            @memmove(buf[middle + extra.len .. len + extra.len], buf[middle..len]);
            @memcpy(buf[middle..][0..extra.len], extra);
            for ([_]f32{ 300, 60 }) |max| for ([_]f32{ 0, 0.4 }) |spacing| {
                // Each of these took the slow path before: a few seconds in a debug build.
                pen_mod.placed_in_tests = 0;
                const n = wrap(&fonts, .{ .spacing = spacing }, buf[0 .. len + extra.len], max, &lines);
                errdefer std.debug.print("{d} lines, {d} glyphs for {d} bytes\n", .{ n, pen_mod.placed_in_tests, len });
                try testing.expect(n > 50 and n < lines.len);
                // Once to check that widths only grow, once for the lines, and at each line's end
                // the part of a word that goes to the next. It was a hundred times the text.
                try testing.expect(pen_mod.placed_in_tests < 4 * len);
            };
        }
    }
    // A text that fits is walked once and nothing is checked.
    pen_mod.placed_in_tests = 0;
    try testing.expectEqual(@as(usize, 1), wrap(&fonts, .{}, "Evening rain", 500, &lines));
    try testing.expectEqual(@as(usize, 12), pen_mod.placed_in_tests);
}

test "what counts as never shrinking: the steps themselves, not how far the pen seemed to go" {
    const plain = try testFonts();
    const at = plain.get(0);
    const kern_av = at.kern(at.font.glyphIndex('A'), at.font.glyphIndex('V'));
    try testing.expect(kern_av < 0);
    const tighter: u16 = @trunc(-kern_av);

    for ([_][]const u8{ "AVAV", "a\u{301}b", "x\u{301}y", "\u{200b}", "a\u{fe0f}", "", "\u{430}\u{301}" }) |words|
        try testing.expect(neverShrinks(Plain{ .fonts = &plain, .style = .{} }, words));
    // Spacing that outweighs a letter, or that a mark with no width has nothing against. A hidden
    // character gets no spacing.
    try testing.expect(neverShrinks(Plain{ .fonts = &plain, .style = .{ .spacing = -0.3 } }, "a\u{200b}\u{fe0f}b"));
    try testing.expect(!neverShrinks(Plain{ .fonts = &plain, .style = .{ .spacing = -0.3 } }, " \u{301}y"));
    // On its letter it has none of its own.
    try testing.expect(neverShrinks(Plain{ .fonts = &plain, .style = .{ .spacing = -0.3 } }, "x\u{301}y"));
    try testing.expect(!neverShrinks(Plain{ .fonts = &plain, .style = .{ .spacing = -8 } }, "ill"));
    for ([_]Style{ .{ .size = std.math.nan(f32) }, .{ .spacing = std.math.nan(f32) }, .{ .size = std.math.inf(f32) }, .{ .size = -14 } }) |style|
        try testing.expect(!neverShrinks(Plain{ .fonts = &plain, .style = style }, "AV"));

    // A "V" with no width of its own that is kerned left of the "A", one the kerning takes exactly
    // all of, and one that is left a single unit.
    const none = try fontsWith(&.{.{ 'V', 0 }});
    try testing.expect(neverShrinks(Plain{ .fonts = &none, .style = .{} }, "VVV"));
    try testing.expect(!neverShrinks(Plain{ .fonts = &none, .style = .{} }, "AV"));
    const exact = try fontsWith(&.{.{ 'V', tighter }});
    try testing.expect(!neverShrinks(Plain{ .fonts = &exact, .style = .{} }, "AV"));
    const unit = try fontsWith(&.{.{ 'V', tighter + 1 }});
    try testing.expect(neverShrinks(Plain{ .fonts = &unit, .style = .{} }, "AV"));
    // Far along a line a unit is lost in the rounding: then it isn't enough.
    var long: [40_000]u8 = undefined;
    for (&long, 0..) |*c, i| c.* = "AV"[i % 2];
    try testing.expect(!neverShrinks(Plain{ .fonts = &unit, .style = .{} }, &long));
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
    try testing.expect(!neverShrinks(Plain{ .fonts = &fonts, .style = .{} }, text));
}

test "wrap matches the quadratic one on fonts whose letters kern to nothing, or less" {
    const plain = try testFonts();
    const at = plain.get(0);
    const tighter: u16 = @trunc(-at.kern(at.font.glyphIndex('A'), at.font.glyphIndex('V')));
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

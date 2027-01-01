//! A line as it is seen: its glyphs where they are drawn, also where some of it runs from the right.
//!
//! `Pen` goes through a text in the order it is read, always to the right, which is all that measuring, cutting
//! and wrapping need. For a line with Arabic or Hebrew in it, this puts what the pen gives where it belongs (bidi.zig).
//! Any other line it hands through as it is.

const bidi = @import("bidi.zig");
const chars_mod = @import("chars.zig");
const face_mod = @import("face.zig");
const fonts_mod = @import("fonts.zig");
const pen_mod = @import("pen.zig");
const unicode = @import("unicode.zig");

const Pen = pen_mod.Pen;
const Placed = pen_mod.Placed;

/// Gives the glyphs of a line in the order they are read, each where it is seen.
pub const Line = struct {
    pen: Pen,
    /// Some of it runs from the right. When false, nothing below is used.
    turned: bool,
    /// How the line itself runs.
    base: bidi.Level,
    /// The letter last given: the bytes it stands for, where its place is, and whether it runs from the right.
    at: Place,
    /// How wide the line is.
    width: f32,
    /// Parts of one level each, in the order they are read, of the characters up to `part_end`.
    runs: [bidi.most]Run,
    run: usize,
    part_end: usize,
    /// Where the pen was before the letter in `at`.
    from: f32,

    const Run = struct { end: u32, rtl: bool, from: f32, left: f32, right: f32 };

    /// Where a letter is, or several that are drawn as one.
    pub const Place = struct { start: usize, end: usize, left: f32, right: f32, rtl: bool };

    /// Makes it the line `words` in `style`. In place, as it is some kilobytes.
    pub fn start(l: *Line, fonts: *const fonts_mod.Fonts, style: face_mod.Style, words: []const u8) void {
        l.pen = .init(fonts, style, words);
        l.turned = style.direction == .rtl or bidi.any(words);
        l.at = .{ .start = 0, .end = 0, .left = 0, .right = 0, .rtl = false };
        l.base = 0;
        l.from = 0;
        l.part_end = 0;
        if (!l.turned) return;
        l.base = baseOf(style.direction, words);
        var all = l.pen;
        while (all.move()) |_| {}
        l.width = all.x;
    }

    /// The next glyph, or null at the end.
    pub fn next(l: *Line) ?Placed {
        const from = l.pen.x;
        if (l.turned and l.pen.chars.at >= l.part_end and l.pen.chars.at < l.pen.chars.bytes.len) l.part();
        var placed = (l.pen.move() orelse return null).placed;
        // Glyphs that share a place, and the marks on one, move the pen once.
        var shares = l.pen.x == from and placed.char.start <= l.at.end and l.at.end > 0;
        if (!l.turned) {
            if (!shares) l.at = .{ .start = placed.char.start, .end = placed.char.end, .left = from, .right = l.pen.x, .rtl = false };
            l.at.end = @max(l.at.end, placed.char.end);
            return placed;
        }
        while (placed.char.start >= l.runs[l.run].end) {
            l.run += 1;
            // That may be elsewhere in the line.
            shares = false;
        }
        const run = &l.runs[l.run];
        if (!shares) {
            const wide = l.pen.x - from;
            const left = if (run.rtl) run.right - (from - run.from) - wide else run.left + (from - run.from);
            l.at = .{ .start = placed.char.start, .end = placed.char.end, .left = left, .right = left + wide, .rtl = run.rtl };
            l.from = from;
        }
        l.at.end = @max(l.at.end, placed.char.end);
        placed.x += l.at.left - l.from;
        if (run.rtl) if (bidi.mirror(placed.char.code)) |code| {
            const face = if (placed.other == 0) l.pen.face else l.pen.faceOf(placed.other);
            const glyph = face.letter(code).glyph;
            if (glyph != 0) placed.glyph = glyph;
        };
        return placed;
    }

    /// Lays out the part of the line from where the pen is. Nearly every line is one part: `bidi.most` characters.
    noinline fn part(l: *Line) void {
        var codes: [bidi.most]u21 = undefined;
        var ends: [bidi.most]u32 = undefined;
        var chars = l.pen.chars;
        var n: usize = 0;
        // A longer one is parted after a blank, if it has one.
        var blank: usize = 0;
        while (n < codes.len) {
            const c = chars.next() orelse break;
            codes[n] = c.code;
            ends[n] = @intCast(c.end);
            n += 1;
            if (c.code == ' ') blank = n;
        }
        if (chars.at < chars.bytes.len and blank > 0) n = blank;
        var levels: [bidi.most]bidi.Level = undefined;
        bidi.levels(codes[0..n], l.base, levels[0..n]);
        // What a reader sees as one letter stays together, also where a mark was typed before its letter.
        var breaker: unicode.Breaker = .{};
        for (codes[0..n], 0..) |c, i| {
            if (!breaker.next(c) and i > 0) levels[i] = levels[i - 1];
        }
        // How wide each run is: another pen goes ahead.
        var pen = l.pen;
        const from = pen.x;
        var of: [bidi.most]bidi.Level = undefined;
        var count: usize = 0;
        var i: usize = 0;
        while (i < n) {
            const level = levels[i];
            while (i < n and levels[i] == level) i += 1;
            const before = pen.x;
            while (pen.chars.at < ends[i - 1]) _ = pen.move() orelse break;
            l.runs[count] = .{ .end = ends[i - 1], .rtl = level & 1 == 1, .from = before, .left = 0, .right = pen.x - before };
            of[count] = level;
            count += 1;
        }
        var places: [bidi.most]u16 = undefined;
        bidi.order(of[0..count], places[0..count]);
        // What is read first is at the start of the line, which is its right end when it runs from there.
        var x = if (l.base == 0) from else l.width - pen.x;
        for (places[0..count]) |at| {
            const run = &l.runs[at];
            run.left = x;
            run.right += x;
            x = run.right;
        }
        l.part_end = ends[n - 1];
        l.run = 0;
        // Nothing shares a place with the part before.
        l.at.end = 0;
    }
};

/// The level of a line that runs as `direction` says: 0 from the left, 1 from the right.
pub fn baseOf(direction: bidi.Base, words: []const u8) bidi.Level {
    switch (direction) {
        .ltr => return 0,
        .rtl => return 1,
        .auto => {},
    }
    if (!bidi.any(words)) return 0;
    var chars: chars_mod.Chars = .{ .bytes = words };
    var deep: usize = 0;
    while (chars.next()) |c| if (bidi.says(c.code, &deep)) |level| return level;
    return 0;
}

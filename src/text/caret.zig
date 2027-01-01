//! Where the caret can stand in one line of text, and which letter is at a point: for clicking and
//! selecting in a text field.
//!
//! It walks the line once as it is drawn (`layout.Line`), so a caret is exactly between
//! the letters as they are seen, kerning and emoji included. It stands only between whole letters as
//! people see them, as `Field` moves it. `zui.ui.TextField` uses it; an app that draws its own field can too.
//!
//! In Arabic and Hebrew the next letter is to the left. Where such a word meets an English one, a place between two
//! letters is seen in two spots: the caret is drawn beside the letter before it, the one just typed.

const std = @import("std");
const layout = @import("layout.zig");
const face_mod = @import("face.zig");
const fonts_mod = @import("fonts.zig");
const line_mod = @import("line.zig");
const Letters = @import("field.zig").Letters;

/// One letter as a reader sees it: its bytes, its left and right edge in logical pixels from the line's left end, and
/// whether it runs from the right.
pub const Letter = line_mod.Line.Place;

/// Every letter of a line, in the order they are read.
const Walk = struct {
    line: line_mod.Line,
    letters: Letters,
    at: usize,
    /// Several letters drawn as one, when that is what was met: they share its width evenly.
    shared: Letter,
    parts: u32,
    part: u32,

    fn start(w: *Walk, fonts: *const fonts_mod.Fonts, style: face_mod.Style, words: []const u8) void {
        w.line.start(fonts, style, words);
        w.letters = .{ .s = words };
        w.at = 0;
        w.parts = 0;
        w.part = 0;
        w.shared.end = 0;
    }

    fn next(w: *Walk) ?Letter {
        const from = w.at;
        const end = w.letters.next() orelse return null;
        w.at = end;
        if (end <= w.shared.end) return w.share(from, end);
        var l: Letter = .{ .start = from, .end = end, .left = w.line.pen.x, .right = w.line.pen.x, .rtl = w.line.at.rtl };
        var met = false;
        while (w.line.pen.chars.at < end) {
            _ = w.line.next() orelse break;
            var p = w.line.at;
            if (p.start < from) {
                // Nothing of its own is drawn: it stands after the letter before it.
                if (p.rtl) p.right = p.left else p.left = p.right;
            }
            l.left = if (met) @min(l.left, p.left) else p.left;
            l.right = if (met) @max(l.right, p.right) else p.right;
            l.rtl = p.rtl;
            met = true;
        }
        const reached = w.line.pen.chars.at;
        if (reached <= end) return l;
        var more = w.letters;
        w.parts = 1;
        while (more.next()) |e| {
            w.parts += 1;
            if (e >= reached) break;
        }
        w.shared = l;
        w.shared.end = reached;
        w.part = 0;
        return w.share(from, end);
    }

    fn share(w: *Walk, from: usize, end: usize) Letter {
        const all = w.shared.right - w.shared.left;
        const k: f32 = @floatFromInt(if (w.shared.rtl) w.parts - 1 - w.part else w.part);
        const n: f32 = @floatFromInt(w.parts);
        w.part = @min(w.part + 1, w.parts - 1);
        return .{ .start = from, .end = end, .left = w.shared.left + all * k / n, .right = w.shared.left + all * (k + 1) / n, .rtl = w.shared.rtl };
    }
};

/// A place for the caret.
pub const Stop = struct {
    /// Before the byte `at`.
    at: usize,
    /// How far it is from the left end of the line, logical pixels.
    x: f32,
};

/// Every place for the caret in a line, from the start (always there) to the end.
pub const Stops = struct {
    walk: Walk,
    /// The letter after the start, which says where that is.
    first: ?Letter = null,
    begun: bool = false,

    /// The stops of `words` drawn in `style`.
    pub fn init(fonts: *const fonts_mod.Fonts, style: face_mod.Style, words: []const u8) Stops {
        var s: Stops = .{ .walk = undefined };
        s.walk.start(fonts, style, words);
        return s;
    }

    /// The next one, or null after the end.
    pub fn next(s: *Stops) ?Stop {
        if (!s.begun) {
            s.begun = true;
            s.first = s.walk.next();
            const l = s.first orelse return .{ .at = 0, .x = 0 };
            return .{ .at = 0, .x = if (l.rtl) l.right else l.left };
        }
        const l = s.first orelse s.walk.next() orelse return null;
        s.first = null;
        return .{ .at = l.end, .x = if (l.rtl) l.left else l.right };
    }

    /// How wide the line is. After the last one.
    pub fn width(s: *const Stops) f32 {
        return s.walk.line.pen.x;
    }
};

/// What is behind some of a line's letters, for showing them as picked: one piece, or more where words that run both
/// ways are in it.
pub const Marks = struct {
    walk: Walk,
    range: [2]usize,
    ahead: ?Letter = null,

    /// The pieces behind the bytes from `range[0]` to `range[1]`.
    pub fn init(fonts: *const fonts_mod.Fonts, style: face_mod.Style, words: []const u8, range: [2]usize) Marks {
        var m: Marks = .{ .walk = undefined, .range = range };
        m.walk.start(fonts, style, words);
        return m;
    }

    fn letter(m: *Marks) ?Letter {
        if (m.ahead) |l| {
            m.ahead = null;
            return l;
        }
        while (m.walk.next()) |l| {
            if (l.start >= m.range[1]) return null;
            if (l.end > m.range[0]) return l;
        }
        return null;
    }

    /// The left and right edge of the next one, logical pixels from the line's left end.
    pub fn next(m: *Marks) ?[2]f32 {
        const first = m.letter() orelse return null;
        var at: [2]f32 = .{ first.left, first.right };
        while (m.letter()) |l| {
            // Beside the last one, but for rounding.
            const near_enough = 0.01;
            if (@abs(l.left - at[1]) < near_enough) at[1] = @max(at[1], l.right) else if (@abs(l.right - at[0]) < near_enough) at[0] = @min(at[0], l.left) else {
                m.ahead = l;
                break;
            }
        }
        return at;
    }
};

/// How far the caret before the byte `at` is from the left end of the line, logical pixels.
pub fn xOf(fonts: *const fonts_mod.Fonts, style: face_mod.Style, words: []const u8, at: usize) f32 {
    var stops: Stops = .init(fonts, style, words);
    var x: f32 = 0;
    while (stops.next()) |s| {
        if (s.at > at) break;
        x = s.x;
    }
    return x;
}

/// The letter at `x`, or the one at the end of the line that `x` is beyond. Null without letters.
fn letterAt(fonts: *const fonts_mod.Fonts, style: face_mod.Style, words: []const u8, x: f32) ?Letter {
    var walk: Walk = undefined;
    walk.start(fonts, style, words);
    var left: ?Letter = null;
    var right: ?Letter = null;
    while (walk.next()) |l| {
        if (x >= l.left and x < l.right) return l;
        if (left == null or l.left < left.?.left) left = l;
        if (right == null or l.right >= right.?.right) right = l;
    }
    const l = left orelse return null;
    return if (x < l.left) l else right;
}

/// The byte the caret goes before for a press `x` logical pixels from the left end of the line: the
/// nearest place between two letters.
pub fn near(fonts: *const fonts_mod.Fonts, style: face_mod.Style, words: []const u8, x: f32) usize {
    const l = letterAt(fonts, style, words, x) orelse return 0;
    return if ((x - l.left < l.right - x) != l.rtl) l.start else l.end;
}

/// Where the letter starts that is drawn `x` logical pixels from the left end of the line: the first or the
/// last one for a point beside the text. For a double click.
pub fn under(fonts: *const fonts_mod.Fonts, style: face_mod.Style, words: []const u8, x: f32) usize {
    return if (letterAt(fonts, style, words, x)) |l| l.start else 0;
}

const testing = std.testing;

fn testFonts() fonts_mod.Fonts {
    var f: fonts_mod.Fonts = .{};
    _ = f.add(@embedFile("inter_medium")) catch unreachable;
    return f;
}

test "caret: every stop is as far as the letters before it are wide" {
    const fonts = testFonts();
    for ([_]face_mod.Style{ .{}, .{ .size = 31.5 }, .{ .tabular = true }, .{ .spacing = 1.5 } }) |style| {
        for ([_][]const u8{ "", "AVAVA To, 1174", "e\u{301}a\u{308}b", "a\u{200d}b", "caf\xe9s" }) |words| {
            var stops: Stops = .init(&fonts, style, words);
            var last: usize = 0;
            var n: usize = 0;
            while (stops.next()) |s| : (n += 1) {
                try testing.expect(n == 0 or s.at > last);
                try testing.expectApproxEqAbs(layout.measure(&fonts, style, words[0..s.at]), s.x, 0.001);
                last = s.at;
            }
            try testing.expectEqual(words.len, last);
            try testing.expect(n >= 1);
        }
    }
}

test "caret: a point gives the nearest place, and the letter it is on" {
    const fonts = testFonts();
    const style: face_mod.Style = .{ .size = 20 };
    const words = "me\u{301}W"; // m, é of three bytes, W
    const m = layout.measure(&fonts, style, "m");
    const e = xOf(&fonts, style, words, 4);
    const all = layout.measure(&fonts, style, words);
    try testing.expectEqual(@as(f32, 0), xOf(&fonts, style, words, 0));
    try testing.expectEqual(m, xOf(&fonts, style, words, 1));
    // Inside a letter counts as before it, and past the end as the end.
    try testing.expectEqual(m, xOf(&fonts, style, words, 2));
    try testing.expectEqual(all, xOf(&fonts, style, words, 99));

    try testing.expectEqual(@as(usize, 0), near(&fonts, style, words, -50));
    try testing.expectEqual(@as(usize, 0), near(&fonts, style, words, m * 0.4));
    try testing.expectEqual(@as(usize, 1), near(&fonts, style, words, m * 0.6));
    try testing.expectEqual(@as(usize, 4), near(&fonts, style, words, e + 1));
    try testing.expectEqual(@as(usize, 5), near(&fonts, style, words, all + 50));

    try testing.expectEqual(@as(usize, 0), under(&fonts, style, words, -50));
    try testing.expectEqual(@as(usize, 0), under(&fonts, style, words, m * 0.9));
    try testing.expectEqual(@as(usize, 1), under(&fonts, style, words, m + 0.1));
    try testing.expectEqual(@as(usize, 4), under(&fonts, style, words, e + 0.1));
    try testing.expectEqual(@as(usize, 4), under(&fonts, style, words, all + 50));
    try testing.expectEqual(@as(usize, 0), under(&fonts, style, "", 5));
    try testing.expectEqual(@as(usize, 0), near(&fonts, style, "", 5));
}

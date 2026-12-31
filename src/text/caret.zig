//! Where the caret can stand in one line of text, and which letter is at a point: for clicking and
//! selecting in a text field.
//!
//! It walks the line once with the pen that draws it (`layout.Pen`), so a caret is exactly between
//! the letters as they are drawn, kerning and emoji included. It stands only between whole letters as
//! people see them, as `Field` moves it. `zui.ui.TextField` uses it; an app that draws its own field can too.

const std = @import("std");
const layout = @import("layout.zig");
const Letters = @import("field.zig").Letters;

/// A place for the caret.
pub const Stop = struct {
    /// Before the byte `at`.
    at: usize,
    /// How far it is from the start of the line, logical pixels.
    x: f32,
};

/// Every place for the caret in a line, from the start (always there) to the end.
pub const Stops = struct {
    pen: layout.Pen,
    letters: Letters,
    begun: bool = false,

    /// The stops of `words` drawn in `style`.
    pub fn init(fonts: *const layout.Fonts, style: layout.Style, words: []const u8) Stops {
        return .{ .pen = .init(fonts, style, words), .letters = .{ .s = words } };
    }

    /// The next one, or null after the end.
    pub fn next(s: *Stops) ?Stop {
        if (!s.begun) {
            s.begun = true;
            return .{ .at = 0, .x = 0 };
        }
        const end = s.letters.next() orelse return null;
        while (s.pen.chars.at < end) _ = s.pen.next() orelse break;
        return .{ .at = end, .x = s.pen.x };
    }
};

/// How far the caret before the byte `at` is from the start of the line, logical pixels.
pub fn xOf(fonts: *const layout.Fonts, style: layout.Style, words: []const u8, at: usize) f32 {
    var stops: Stops = .init(fonts, style, words);
    var x: f32 = 0;
    while (stops.next()) |s| {
        if (s.at > at) break;
        x = s.x;
    }
    return x;
}

/// The byte the caret goes before for a press `x` logical pixels from the start of the line: the
/// nearest place between two letters.
pub fn near(fonts: *const layout.Fonts, style: layout.Style, words: []const u8, x: f32) usize {
    var stops: Stops = .init(fonts, style, words);
    var last: Stop = stops.next().?;
    while (stops.next()) |s| {
        if (s.x >= x) return if (x - last.x < s.x - x) last.at else s.at;
        last = s;
    }
    return last.at;
}

/// Where the letter starts that is drawn `x` logical pixels from the start of the line: the first or the
/// last one for a point beside the text. For a double click.
pub fn under(fonts: *const layout.Fonts, style: layout.Style, words: []const u8, x: f32) usize {
    var stops: Stops = .init(fonts, style, words);
    var before: usize = 0;
    var at: usize = stops.next().?.at;
    while (stops.next()) |s| {
        if (s.x > x) return at;
        before = at;
        at = s.at;
    }
    return before;
}

const testing = std.testing;

fn testFonts() layout.Fonts {
    var f: layout.Fonts = .{};
    _ = f.add(@embedFile("inter_medium")) catch unreachable;
    return f;
}

test "caret: every stop is as far as the letters before it are wide" {
    const fonts = testFonts();
    for ([_]layout.Style{ .{}, .{ .size = 31.5 }, .{ .tabular = true }, .{ .spacing = 1.5 } }) |style| {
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
    const style: layout.Style = .{ .size = 20 };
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

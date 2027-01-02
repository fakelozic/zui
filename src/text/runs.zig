//! One text in several styles: a bold word in a sentence, a larger one, one in another font.
//!
//! The text stays whole, and its `Run`s say which bytes of it look how. So it breaks into lines as if it had one style
//! (`wrap`), also where a word changes its look half way. `Parts` then says what to draw of a line and where,
//! a part for each style, and also for each change of direction where Arabic or Hebrew is in it.
//!
//! Letters don't kern across two runs, and Arabic ones don't join.

const std = @import("std");
const bidi = @import("bidi.zig");
const chars_mod = @import("chars.zig");
const face_mod = @import("face.zig");
const layout = @import("layout.zig");
const memo = @import("memo.zig");
const pen_mod = @import("pen.zig");
const unicode = @import("unicode.zig");
const Fonts = @import("fonts.zig").Fonts;

const Style = face_mod.Style;
const Pen = pen_mod.Pen;

/// A stretch of a text in one style: from where the run before it ends up to byte `end`. The last one goes to the end of the text.
pub const Run = struct { end: u32, style: Style };

/// A text in several styles. There is at least one run.
pub const Mixed = struct {
    fonts: *const Fonts,
    runs: []const Run,
    /// All of it. Parts of it, as `wrap` gives them, are slices of this.
    words: []const u8,

    /// How wide `part` of the text is, in logical pixels.
    pub fn width(m: Mixed, part: []const u8) f32 {
        var x: f32 = 0;
        var at = m.offset(part);
        const end = at + part.len;
        var run = m.runAt(at);
        while (at < end) : (run += 1) {
            const to = @min(m.endOf(run), end);
            if (to > at) x += layout.measure(m.fonts, m.runs[run].style, m.words[at..to]);
            at = @max(to, at);
        }
        return x;
    }

    /// Breaks `part` of the text into lines, as `text.wrap` does.
    pub fn wrap(m: Mixed, part: []const u8, max: f32, lines: [][]const u8) usize {
        return layout.wrapFrom(m, part, max, lines);
    }

    /// Goes through the letters of `part`, for `layout.wrapFrom`.
    pub fn walk(m: Mixed, part: []const u8) Walk {
        const from = m.offset(part);
        const run = m.runAt(from);
        return .{ .mixed = m, .part = part, .run = run, .from = 0, .pen = m.penOf(run, part, from, 0) };
    }

    /// As `layout.Plain.key`, and the same where `rest` has one style.
    pub fn key(m: Mixed, kind: memo.Kind, rest: []const u8, most: f32) ?u64 {
        const from = m.offset(rest);
        var run = m.runAt(from);
        var at = m.endOf(run) - from;
        var sum = (layout.Plain{ .fonts = m.fonts, .style = m.runs[run].style }).key(kind, rest, most) orelse return null;
        // Each style after the first, and where it starts.
        while (at < rest.len) : (at = m.endOf(run) -| from) {
            run += 1;
            const style = m.runs[run].style;
            const serial = m.fonts.get(style.face).serial;
            if (serial == 0) return null;
            sum = memo.wordsKey(serial, style.size, style.spacing, style.tabular, .run, @floatFromInt(at), std.mem.asBytes(&sum));
        }
        return sum;
    }

    /// How wide the widest word of `part` is, as `text.widestWord`.
    pub fn widestWord(m: Mixed, part: []const u8) f32 {
        return layout.widestWordFrom(m, part);
    }

    fn offset(m: Mixed, part: []const u8) usize {
        return part.ptr - m.words.ptr;
    }

    fn endOf(m: Mixed, run: usize) usize {
        return if (run + 1 == m.runs.len) m.words.len else @min(m.runs[run].end, m.words.len);
    }

    /// The run that byte `at` is of.
    fn runAt(m: Mixed, at: usize) usize {
        for (0..m.runs.len) |i| if (at < m.endOf(i)) return i;
        return m.runs.len - 1;
    }

    /// A pen for what `run` has of `part`, which starts at byte `start` of the text, from `from` on in the part.
    fn penOf(m: Mixed, run: usize, part: []const u8, start: usize, from: usize) Pen {
        const end = @max(@min(m.endOf(run) -| start, part.len), from);
        return .init(m.fonts, m.runs[run].style, part[from..end]);
    }
};

/// Goes through the letters of a text in several styles, as a `Pen` does in one.
pub const Walk = struct {
    mixed: Mixed,
    part: []const u8,
    run: usize,
    /// Where the pen's run starts in `part`, and how far all pens before it moved.
    from: usize,
    before: f32 = 0,
    pen: Pen,
    /// As `Pen` has them, for the whole.
    x: f32 = 0,
    own: bool = true,
    word_end: usize = 0,

    /// The next glyph, and how far the pen moved for it.
    pub fn move(w: *Walk) ?Pen.Move {
        while (true) {
            if (w.pen.move()) |one| {
                var m = one;
                m.placed.x += w.before;
                m.placed.char.start += w.from;
                m.placed.char.end += w.from;
                w.x = w.before + w.pen.x;
                w.own = w.own and w.pen.own;
                w.word_end = @max(w.word_end, w.pen.word_end);
                return m;
            }
            w.from += w.pen.chars.bytes.len;
            w.before = w.x;
            if (w.from >= w.part.len) return null;
            w.run += 1;
            w.pen = w.mixed.penOf(w.run, w.part, w.mixed.offset(w.part), w.from);
        }
    }

    /// The next glyph.
    pub fn next(w: *Walk) ?pen_mod.Placed {
        return (w.move() orelse return null).placed;
    }
};

/// What is drawn of a line in one go: bytes `start` to `end` of the text, in the style of `run`, `x` from the line's left end.
/// Draw it with `rtl` as its direction.
pub const Part = struct { run: u32, start: u32, end: u32, rtl: bool, x: f32, width: f32 };

/// Gives the parts of one line, in the order they are read.
///
/// Where a run is parted because it turns round, the two letters there don't kern, though the width of the line counts it: such a line may
/// begin or end a part of a pixel off.
pub const Parts = struct {
    mixed: Mixed,
    /// The line, in bytes of the text.
    at: usize,
    end: usize,
    /// It runs from the right.
    rtl: bool,
    /// Some of it may run the other way.
    turned: bool,
    /// How wide all of it is, and what came before `at`.
    width: f32,
    x: f32 = 0,
    /// Those of up to `bidi.most` characters, when `turned`.
    some: [bidi.most]Part,
    given: usize = 0,
    ready: usize = 0,

    /// Makes it the parts of `line`, a part of the text that is `width` wide (`Mixed.width`). In place, as it is some kilobytes.
    pub fn start(p: *Parts, mixed: Mixed, line: []const u8, width: f32, rtl: bool) void {
        p.mixed = mixed;
        p.at = mixed.offset(line);
        p.end = p.at + line.len;
        p.rtl = rtl;
        p.turned = rtl or bidi.any(line);
        p.width = width;
        p.x = 0;
        p.given = 0;
        p.ready = 0;
    }

    /// The next part, or null after the last.
    pub fn next(p: *Parts) ?Part {
        if (p.given == p.ready) {
            if (p.at >= p.end) return null;
            if (!p.turned) return p.cut(p.end, false);
            p.more();
        }
        defer p.given += 1;
        return p.some[p.given];
    }

    /// The part from `at` on, as far as its run goes and at most to `to`.
    fn cut(p: *Parts, to: usize, rtl: bool) Part {
        const run = p.mixed.runAt(p.at);
        const end = @min(p.mixed.endOf(run), to);
        var style = p.mixed.runs[run].style;
        style.direction = if (rtl) .rtl else .ltr;
        const width = layout.measure(p.mixed.fonts, style, p.mixed.words[p.at..end]);
        const part: Part = .{ .run = @intCast(run), .start = @intCast(p.at), .end = @intCast(end), .rtl = rtl, .x = p.x, .width = width };
        p.at = end;
        p.x += width;
        return part;
    }

    /// Lays out the next characters of a line that is read both ways. Nearly every line is done at once.
    noinline fn more(p: *Parts) void {
        var codes: [bidi.most]u21 = undefined;
        var ends: [bidi.most]usize = undefined;
        var chars: chars_mod.Chars = .{ .bytes = p.mixed.words[0..p.end], .at = p.at };
        var n: usize = 0;
        while (n < codes.len) : (n += 1) {
            const c = chars.next() orelse break;
            codes[n] = c.code;
            ends[n] = c.end;
        }
        var levels: [bidi.most]bidi.Level = undefined;
        bidi.levels(codes[0..n], @intFromBool(p.rtl), levels[0..n]);
        // What a reader sees as one letter stays together.
        var breaker: unicode.Breaker = .{};
        for (codes[0..n], 0..) |c, i| {
            if (!breaker.next(c) and i > 0) levels[i] = levels[i - 1];
        }
        const before = p.x;
        var of: [bidi.most]bidi.Level = undefined;
        p.given = 0;
        p.ready = 0;
        var i: usize = 0;
        while (i < n) {
            const level = levels[i];
            while (i < n and levels[i] == level) i += 1;
            // No more parts than characters.
            while (p.at < ends[i - 1]) : (p.ready += 1) {
                p.some[p.ready] = p.cut(ends[i - 1], level & 1 == 1);
                of[p.ready] = level;
            }
        }
        var places: [bidi.most]u16 = undefined;
        bidi.order(of[0..p.ready], places[0..p.ready]);
        // What is read first is at the start of the line, which is its right end when it runs from there.
        var x = if (p.rtl) p.width - p.x else before;
        for (places[0..p.ready]) |k| {
            p.some[k].x = x;
            x += p.some[k].width;
        }
    }
};

const testing = std.testing;

fn testFonts() !Fonts {
    var f: Fonts = .{};
    _ = try f.add(@embedFile("inter_medium"));
    _ = try f.add(@embedFile("inter_bold"));
    return f;
}

test "a text cut into runs of one style breaks where the whole does" {
    const fonts = try testFonts();
    const words = "Focus follows the mouse, pointer-around and around: Supercalifragilistic e\u{301}tude 日本語のテキスト end";
    const style: Style = .{ .size = 14 };
    var rng: std.Random.DefaultPrng = .init(0x72756e73);
    const r = rng.random();
    for (0..400) |_| {
        // Cut only at blanks: in a word the two letters at a cut don't kern.
        var runs: [words.len]Run = undefined;
        var n: usize = 0;
        for (words, 0..) |b, i| if (b == ' ' and r.boolean()) {
            runs[n] = .{ .end = @intCast(i), .style = style };
            n += 1;
        };
        runs[n] = .{ .end = 0, .style = style };
        const m: Mixed = .{ .fonts = &fonts, .runs = runs[0 .. n + 1], .words = words };
        const max = 20 + r.float(f32) * 400;
        var one: [40][]const u8 = undefined;
        var many: [40][]const u8 = undefined;
        const a = layout.wrap(&fonts, style, words, max, &one);
        const b = m.wrap(words, max, &many);
        try testing.expectEqual(a, b);
        for (one[0..a], many[0..b]) |x, y| try testing.expectEqualStrings(x, y);
    }
}

test "every line of a text in several styles fits, and its parts lie side by side and say all of it" {
    const fonts = try testFonts();
    const pieces = [_][]const u8{ "AV", "To ", "wide", " ", "  ", "W", "e\u{301}", "\u{301}", "", "12", "שלום", " עולם", "(", ")", "مع", "日本", "\xff", "👋🏽" };
    var rng: std.Random.DefaultPrng = .init(0x70617274);
    const r = rng.random();
    for (0..2000) |_| {
        var buf: [400]u8 = undefined;
        var len: usize = 0;
        var runs: [24]Run = undefined;
        const n = 1 + r.uintLessThan(usize, runs.len);
        for (runs[0..n]) |*run| {
            for (0..r.uintLessThan(usize, 4)) |_| {
                const piece = pieces[r.uintLessThan(usize, pieces.len)];
                if (len + piece.len > buf.len) break;
                @memcpy(buf[len..][0..piece.len], piece);
                len += piece.len;
            }
            run.* = .{ .end = @intCast(len), .style = .{ .face = r.int(u1), .size = 10 + 4 * @as(f32, @floatFromInt(r.uintLessThan(u8, 4))) } };
        }
        const words = buf[0..len];
        const m: Mixed = .{ .fonts = &fonts, .runs = runs[0..n], .words = words };
        const max = 10 + r.float(f32) * 200;
        var lines: [200][]const u8 = undefined;
        const count = m.wrap(words, max, &lines);
        for (lines[0..count]) |line| {
            const width = m.width(line);
            // One that is a single letter may be too wide for any line.
            try testing.expect(width <= max + 0.01 or chars_mod.clusterEnd(line, 0) == line.len);
            for ([_]bool{ false, true }) |rtl| {
                // See `Parts`.
                const off: f32 = if (rtl or bidi.any(line)) 0.5 else 0.01;
                var parts: Parts = undefined;
                parts.start(m, line, width, rtl);
                var at = m.offset(line);
                var covered: f32 = 0;
                var seen: [400]Part = undefined;
                var k: usize = 0;
                while (parts.next()) |part| : (k += 1) {
                    try testing.expectEqual(at, part.start);
                    try testing.expect(part.end > part.start and part.end <= m.endOf(part.run));
                    try testing.expect(part.x >= -off and part.x + part.width <= width + off);
                    for (seen[0..k]) |o| try testing.expect(part.x + part.width <= o.x + off or o.x + o.width <= part.x + off or part.width == 0 or o.width == 0);
                    seen[k] = part;
                    at = part.end;
                    covered += part.width;
                }
                try testing.expectEqual(m.offset(line) + line.len, at);
                try testing.expectApproxEqAbs(width, covered, off);
            }
        }
    }
}

test "the remembered lines of a text are of these styles in these places, and no other" {
    const fonts = try testFonts();
    // Without a number nothing of a face is remembered.
    var forgets = fonts;
    for (forgets.faces[0..forgets.count]) |*face| face.serial = 0;
    const words = "Windows take focus when the pointer enters them, and keep it until another one does.";
    var different: usize = 0;
    var last: usize = 0;
    for (0..2) |_| for ([_]u32{ 0, 12, 13, 40, words.len }) |first| for ([_]u32{ 45, 60, words.len }) |second| for ([_]Style{ .{}, .{ .face = 1 }, .{ .size = 20 }, .{ .spacing = 2 } }) |style| {
        const runs = [_]Run{ .{ .end = first, .style = .{} }, .{ .end = second, .style = style }, .{ .end = 0, .style = .{} } };
        var one: [20][]const u8 = undefined;
        var two: [20][]const u8 = undefined;
        const a = (Mixed{ .fonts = &forgets, .runs = &runs, .words = words }).wrap(words, 200, &one);
        const b = (Mixed{ .fonts = &fonts, .runs = &runs, .words = words }).wrap(words, 200, &two);
        try testing.expectEqual(a, b);
        for (one[0..a], two[0..b]) |x, y| try testing.expectEqualStrings(x, y);
        different += @intFromBool(one[0].len != last);
        last = one[0].len;
    };
    try testing.expect(different > 10);
}

test "two Hebrew words in two styles are seen the other way round than the English between them" {
    const fonts = try testFonts();
    const words = "abc שלום עולם def";
    const first = std.mem.find(u8, words, " עולם").?;
    const m: Mixed = .{ .fonts = &fonts, .words = words, .runs = &.{ .{ .end = @intCast(first), .style = .{} }, .{ .end = 0, .style = .{ .face = 1 } } } };
    var parts: Parts = undefined;
    parts.start(m, words, m.width(words), false);
    const abc = parts.next().?;
    const shalom = parts.next().?;
    const olam = parts.next().?;
    const def = parts.next().?;
    try testing.expectEqual(null, parts.next());
    try testing.expect(!abc.rtl and shalom.rtl and olam.rtl and !def.rtl);
    // The word read first is the right one of the two.
    try testing.expect(abc.x < olam.x and olam.x < shalom.x and shalom.x < def.x);
}

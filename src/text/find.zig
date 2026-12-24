//! Search by name: does a name fit what was typed, and how well?
//!
//! A name and what was typed are compared in a squeezed form: small letters, accents off, no blanks and
//! no signs. Where words start is kept beside it. So "wifi" finds "Wi-Fi", "darkmode" finds "Dark
//! mode", "ecole" finds "École" and "dnd" finds "Do not disturb". Nothing here allocates.
//!
//! It is for lists of names an app holds in memory, up to some ten thousand. It is not for the text
//! inside a document or for a whole disk's files. docs/concepts/find.md shows how to use it.

const std = @import("std");
const tables = @import("unicode_tables.zig");

/// The letters of a squeezed name that are looked at. What comes after them isn't searched.
const most = 512;
/// The words of a question that count.
const max_words = 8;

/// How `Question.score` counts.
pub const How = struct {
    /// Let small typing mistakes and left out letters count too ("blutooth", "msg"). Ask without it
    /// first, and with it only when nothing fitted: in a long list there are many near misses.
    slips: bool = false,
    /// Among names that fit equally well, the shorter one is better. Turn it off when the list has
    /// an order of its own that should decide (the biggest city first).
    shorter: bool = true,
};

/// What was typed, made ready to compare with many names.
pub const Question = struct {
    buf: [128]u32 = undefined,
    words: [max_words][2]u8 = undefined,
    count: u8 = 0,
    len: u8 = 0,

    /// Blanks and "/" part the words. The first eight words and 128 letters count.
    pub fn init(typed: []const u8) Question {
        var q: Question = .{};
        var left = typed;
        while (nextWord(&left)) |w| {
            if (q.count == max_words) break;
            var s: Squeezed = undefined;
            s.of(w);
            // A word that is too long is cut: what is left of it must still fit.
            const n = @min(s.len, q.buf.len - q.len);
            if (n == 0) continue;
            @memcpy(q.buf[q.len..][0..n], s.b[0..n]);
            q.words[q.count] = .{ q.len, @intCast(n) };
            q.count += 1;
            q.len += @intCast(n);
        }
        return q;
    }

    /// Nothing to look for: nothing was typed, or only blanks and signs. Every name fits then.
    pub fn empty(q: *const Question) bool {
        return q.count == 0;
    }

    /// Whether every word is in some field, all fields counting the same. For lists that only hide what
    /// doesn't fit.
    pub fn fits(q: *const Question, fields: []const []const u8) bool {
        var found: [max_words]bool = @splat(false);
        var s: Squeezed = undefined;
        for (fields) |f| {
            s.of(f);
            for (0..q.count) |i| found[i] = found[i] or place(&s, q.word(i)) > 0 or initials(&s, q.word(i)) > 0;
        }
        return std.mem.findScalar(bool, found[0..q.count], false) == null;
    }

    /// Whether `name` begins with the first word typed. For lists that show those names first and keep
    /// their own order otherwise.
    pub fn begins(q: *const Question, name: []const u8) bool {
        if (q.count == 0) return true;
        var s: Squeezed = undefined;
        s.of(name);
        return std.mem.startsWith(u32, s.b[0..s.len], q.word(0));
    }

    fn word(q: *const Question, i: usize) []const u32 {
        return q.buf[q.words[i][0]..][0..q.words[i][1]];
    }

    /// How well a thing fits: more is better, 0 is not at all. `fields[0]` is its name. The others are
    /// other words for it (keywords, its country, the channel), and count less. Each word typed must
    /// be in some field, in any order.
    pub fn score(q: *const Question, fields: []const []const u8, how: How) u32 {
        if (q.count == 0) return 1;
        var best: [max_words]u32 = @splat(0);
        var phrase: u32 = 0;
        var len: usize = 0;
        var s: Squeezed = undefined;
        for (fields, 0..) |f, k| {
            s.of(f);
            if (k == 0) {
                len = s.len;
                if (q.count > 1) phrase = place(&s, q.buf[0..q.len]);
            }
            for (best[0..q.count], 0..) |*b, i| {
                const w = q.word(i);
                var got = place(&s, w);
                if (got < word_front) got = @max(got, initials(&s, w));
                if (got == 0 and how.slips) got = slipped(&s, w);
                // Other words are a list: the first of them is no better than the last.
                if (k > 0) got = if (got == inside) 0 else @as(u32, @min(got, full_word)) * 6 / 10;
                b.* = @max(b.*, got);
            }
        }
        var sum: u32 = 0;
        for (best[0..q.count]) |b| {
            if (b == 0) return 0;
            sum += b;
        }
        const long: u32 = if (how.shorter) @intCast(@min(len, 60) / 2) else 0;
        return 100 + sum * 4 / q.count + phrase - long;
    }
};

// How good one word's place in a name is. Only their order and rough distances matter.
const whole = 100;
const first_word = 80;
const front = 70;
const full_word = 60;
const all_initials = 58;
const word_front = 50;
const some_initials = 40;
const one_slip = 30;
const two_slips = 22;
const inside = 20;
const gaps = 12;

/// A text as it is compared.
const Squeezed = struct {
    b: [most]u32,
    /// Where a word starts, and the end.
    start: [most + 1]bool,
    len: usize,

    fn of(s: *Squeezed, text: []const u8) void {
        var n: usize = 0;
        var last: Class = .sign;
        var i: usize = 0;
        while (i < text.len and n + 2 <= most) {
            const len: usize = if (text[i] < 0x80) 1 else std.unicode.utf8ByteSequenceLength(text[i]) catch 1;
            var u: u21 = if (text[i] < 0x80) text[i] else if (len == 1 or i + len > text.len) 0 else std.unicode.utf8Decode(text[i..][0..len]) catch 0;
            i += if (u == 0) 1 else len;
            // The wide letters and signs of Chinese and Japanese text are the usual ones.
            if (u >= 0xff01 and u <= 0xff5e) u -= 0xfee0;
            const class: Class = .of(u);
            if (class == .mark) continue;
            defer last = class;
            if (class == .sign) continue;
            const two: [2]u8 = switch (u) {
                0xdf, 0x1e9e => "ss".*,
                0xe6, 0xc6 => "ae".*,
                0x153, 0x152 => "oe".*,
                0xfe, 0xde => "th".*,
                else => .{ 0, 0 },
            };
            s.start[n] = last.parts(class);
            s.b[n] = if (two[0] != 0) two[0] else plain(u);
            n += 1;
            if (two[0] != 0) {
                s.start[n] = false;
                s.b[n] = two[1];
                n += 1;
            }
        }
        s.start[n] = true;
        s.len = n;
    }
};

/// What a letter is, for finding where words start.
pub const Class = enum {
    /// Belongs to the letter before it, or isn't drawn: as if it weren't there.
    mark,
    /// Signs, blanks and what isn't UTF-8: they part words.
    sign,
    small,
    capital,
    digit,
    /// A word by itself: pictures, and the letters of languages written without blanks.
    alone,

    /// `u`'s own.
    pub fn of(u: u21) Class {
        return switch (u) {
            'a'...'z' => .small,
            'A'...'Z', 0xc0...0xd6, 0xd8...0xde, 0x391...0x3a9, 0x400...0x42f, 0x531...0x556 => .capital,
            '0'...'9' => .digit,
            0xad, 0x300...0x36f, 0x200b...0x200f, 0x2060...0x2064, 0x20d0...0x20ff, 0x3099...0x309a, 0xfe00...0xfe0f => .mark,
            0xaa, 0xb5, 0xba => .small,
            0...'0' - 1, '9' + 1...'A' - 1, 'Z' + 1...'a' - 1, 'z' + 1...0xa9, 0xab...0xac, 0xae...0xb4, 0xb6...0xb9, 0xbb...0xbf, 0xd7, 0xf7 => .sign,
            0x2000...0x200a, 0x2010...0x205f, 0x2e00...0x2e7f, 0x3000...0x3004, 0x3008...0x3020, 0x3030, 0x303d, 0x30a0, 0x30fb, 0xfe10...0xfe1f, 0xfe30...0xfe6f, 0xfeff, 0xff5f...0xff65 => .sign,
            // Thai, Lao, Burmese, Khmer; Chinese and Japanese; arrows, signs and emoji.
            0xe00...0xeff, 0x1000...0x109f, 0x1780...0x17ff, 0x2190...0x2bff, 0x2e80...0x2fff, 0x3005...0x3007, 0x3021...0x302f, 0x3031...0x303c, 0x303e...0x3098, 0x309b...0x309f, 0x30a1...0x30fa, 0x30fc...0x30ff, 0x31f0...0x9fff, 0xf900...0xfaff, 0xff66...0xff9f, 0x1f000...0x3ffff => .alone,
            else => .small,
        };
    }

    /// Whether a word starts between the two.
    fn parts(before: Class, now: Class) bool {
        return switch (before) {
            .sign, .alone => true,
            else => now == .alone or (now == .capital and before != .capital) or (now == .digit) != (before == .digit),
        };
    }
};

/// The next word of `left`, which then starts after it. Also parted by the blanks that aren't one byte: the no-break
/// spaces (a web page's, a French keyboard's) and the wide one that Japanese and Chinese keyboards type.
fn nextWord(left: *[]const u8) ?[]const u8 {
    const blanks = [_][]const u8{ " ", "\t", "\r", "\n", "/", "\u{a0}", "\u{202f}", "\u{3000}" };
    const s = left.*;
    var from: usize = 0;
    var at: usize = 0;
    while (at < s.len) {
        const blank = for (blanks) |b| {
            if (std.mem.startsWith(u8, s[at..], b)) break b.len;
        } else {
            at += 1;
            continue;
        };
        if (at > from) break;
        at += blank;
        from = at;
    }
    left.* = s[at..];
    return if (at > from) s[from..at] else null;
}

/// A letter with an accent and the one without, sorted by the first.
const Plain = struct { whole: u16, base: u16 };
const plains = sorted: {
    @setEvalBranchQuota(2_000_000);
    var all: [tables.pairs.len]Plain = undefined;
    var n: usize = 0;
    for (tables.pairs) |p| if (p.whole < 0x10000) {
        all[n] = .{ .whole = p.whole, .base = p.base };
        n += 1;
    };
    std.sort.pdq(Plain, all[0..n], {}, struct {
        fn less(_: void, a: Plain, b: Plain) bool {
            return a.whole < b.whole;
        }
    }.less);
    const out = all[0..n].*;
    break :sorted out;
};

/// `c` as a small letter without its accents.
fn plain(given: u21) u21 {
    if (given < 0x80) return if (given >= 'A' and given <= 'Z') given + 32 else given;
    var c = given;
    while (c < 0x10000) {
        var from: usize = 0;
        var to: usize = plains.len;
        while (from < to) {
            const mid = (from + to) / 2;
            if (plains[mid].whole < c) from = mid + 1 else to = mid;
        }
        if (from == plains.len or plains[from].whole != c) break;
        c = plains[from].base;
    }
    return switch (c) {
        'A'...'Z', 0xc0...0xcf, 0xd1...0xd6, 0xd9...0xdd, 0x391...0x3a9, 0x410...0x42f => c + 32,
        0x100...0x10f, 0x112...0x125, 0x128...0x12f, 0x132...0x137, 0x14a...0x177 => c | 1,
        0x139...0x140, 0x143...0x148 => c + (c & 1),
        0x400...0x40f => c + 80,
        0x3c2 => 0x3c3, // ς is σ at a word's end
        0x18f => 0x259, // Azerbaijani Ə
        0x490...0x4bf, 0x4d0...0x52f => c | 1, // Ukrainian Ґ, Kazakh Қ, Ң, Ү, Ө
        0x4c0 => 0x4cf,
        0x4c1...0x4ce => c + (c & 1),
        0x531...0x556 => c + 48, // Armenian
        0xf8, 0xd8 => 'o',
        0x142, 0x141 => 'l',
        0x111, 0x110, 0xf0, 0xd0 => 'd',
        0x127, 0x126 => 'h',
        0x131, 0x130 => 'i',
        else => c,
    };
}

/// How good the best place of `w` is, 0 when it isn't there. One that starts inside a word has to stay in it.
fn place(s: *const Squeezed, w: []const u32) u32 {
    const name = s.b[0..s.len];
    if (w.len > name.len) return 0;
    var best: u32 = 0;
    const last = name.len - w.len;
    var p: usize = 0;
    while (std.mem.findScalarPos(u32, name[0 .. last + 1], p, w[0])) |at| : (p = at + 1) {
        if (!std.mem.eql(u32, name[at + 1 ..][0 .. w.len - 1], w[1..])) continue;
        const ends = s.start[at + w.len];
        if (at == 0) return if (w.len == name.len) whole else if (ends) first_word else front;
        const got: u32 = if (s.start[at]) (if (ends) full_word else word_front) else got: {
            if (w.len == 1) break :got 0;
            for (s.start[at + 1 ..][0 .. w.len - 1]) |x| if (x) break :got 0;
            break :got inside;
        };
        best = @max(best, got);
    }
    return best;
}

/// "dnd" for "Do not disturb": the first letters of its words, from the first word on.
fn initials(s: *const Squeezed, w: []const u32) u32 {
    if (w.len < 2) return 0;
    var k: usize = 0;
    for (s.b[0..s.len], s.start[0..s.len]) |c, starts| if (starts) {
        if (k == w.len) return some_initials;
        if (c != w[k]) return 0;
        k += 1;
    };
    return if (k == w.len) all_initials else 0;
}

/// A word with a mistake in it, or with letters left out.
fn slipped(s: *const Squeezed, w: []const u32) u32 {
    if (w.len < 3) return 0;
    const allowed: u8 = if (w.len >= 8) 2 else if (w.len >= 4) 1 else 0;
    var best: u32 = 0;
    for (s.start[0..s.len], 0..) |starts, p| if (starts) {
        if (allowed > 0) {
            const d = distance(s.b[p..s.len], w, allowed);
            if (d <= allowed) best = @max(best, @as(u32, if (d <= 1) one_slip else two_slips) + @as(u32, if (p == 0) 3 else 0));
        }
        if (best == 0 and s.b[p] == w[0] and spread(s, p, w)) best = gaps;
    };
    return best;
}

/// "msg" for "messages": the letters in order from a word's start on, in that word or at other words' starts.
fn spread(s: *const Squeezed, from: usize, w: []const u32) bool {
    var k: usize = 1;
    var p = from + 1;
    var own = true;
    while (p < s.len and k < w.len and p - from <= w.len * 3) : (p += 1) {
        if (s.start[p]) own = false;
        if (s.b[p] == w[k] and (own or s.start[p])) {
            k += 1;
            own = own or s.start[p];
        }
    }
    return k == w.len;
}

/// How many mistakes make `w` out of the front of `name`: a letter wrong, missing, too many, or two
/// swapped. More than `most_slips` is just more.
fn distance(name: []const u32, w: []const u32, most_slips: u8) u8 {
    const longest = 32;
    if (w.len > longest) return 255;
    const n = @min(name.len, w.len + most_slips);
    var rows: [3][longest + 4]u8 = undefined;
    var two: []u8 = &rows[0];
    var one: []u8 = &rows[1];
    var now: []u8 = &rows[2];
    for (one[0 .. n + 1], 0..) |*x, i| x.* = @intCast(i);
    for (w, 1..) |c, i| {
        now[0] = @intCast(i);
        var least: u8 = now[0];
        for (name[0..n], 1..) |x, k| {
            var d = @min(one[k] + 1, now[k - 1] + 1, one[k - 1] + @intFromBool(x != c));
            if (i > 1 and k > 1 and x == w[i - 2] and name[k - 2] == c) d = @min(d, two[k - 2] + 1);
            now[k] = d;
            least = @min(least, d);
        }
        if (least > most_slips) return 255;
        const t = two;
        two = one;
        one = now;
        now = t;
    }
    return std.mem.min(u8, one[0 .. n + 1]);
}

const testing = std.testing;

fn repeated(comptime s: []const u8, comptime n: usize) [s.len * n]u8 {
    return @bitCast(@as([n][s.len]u8, @splat(s[0..s.len].*)));
}

test "find: small letters, no accents, no signs" {
    var s: Squeezed = undefined;
    for ([_][2][]const u8{
        .{ "Wi-Fi", "wifi" },
        .{ "École", "ecole" },
        .{ "E\u{301}cole", "ecole" },
        .{ "Straße", "strasse" },
        .{ "Łódź", "lodz" },
        .{ "Beginner’s", "beginners" },
        .{ "Ёлка", "елка" },
        .{ "Ωμέγα", "ωμεγα" },
        .{ "千寻", "千寻" },
        .{ "\xff\xfe ok\xc3", "ok" },
        .{ "ǖ", "u" },
        .{ "İstanbul ıI", "istanbulii" },
        .{ "Do\u{ad}nau", "donau" },
        .{ "❤\u{fe0f}🌙", "❤🌙" },
        .{ "SÃO PAULO", "saopaulo" },
        .{ "Œuvre Æsir Þór", "oeuvreaesirthor" },
        .{ "Ｗｉ－Ｆｉ　５", "wifi5" },
        .{ "Đĺ Ø", "dlo" },
        // Capitals of Ukrainian, Kazakh, Azerbaijani, Armenian and Maltese.
        .{ "ҐҚҢҮӨҺ", "ґқңүөһ" },
        .{ "ӘƏ", "әə" },
        .{ "ՀԱՅ", "հայ" },
        .{ "Ħal", "hal" },
    }) |c| {
        s.of(c[0]);
        var buf: [100]u8 = undefined;
        var n: usize = 0;
        for (s.b[0..s.len]) |x| n += try std.unicode.utf8Encode(@intCast(x), buf[n..]);
        try testing.expectEqualStrings(c[1], buf[0..n]);
    }
    // A soft hyphen parts nothing.
    s.of("Do\u{ad}nau");
    try testing.expect(!s.start[2]);
    // Longer than what is looked at: cut, never over the end.
    s.of(&repeated("ß", 1000));
    try testing.expect(s.len <= most and s.len > most - 2);
    s.of(&repeated("🌙", 1000));
    try testing.expect(s.len <= most and s.len > most - 2);
}

/// What `typed` finds first among `names`, as an app would ask.
fn firstOf(typed: []const u8, names: []const []const u8) []const u8 {
    const q: Question = .init(typed);
    for ([_]bool{ false, true }) |slips| {
        var best: u32 = 0;
        var at: usize = 0;
        for (names, 0..) |n, i| {
            var fields: [2][]const u8 = undefined;
            var it = std.mem.splitScalar(u8, n, '|');
            fields[0] = it.first();
            fields[1] = it.rest();
            const got = q.score(&fields, .{ .slips = slips });
            if (got > best) {
                best = got;
                at = i;
            }
        }
        if (best > 0) return std.mem.sliceTo(names[at], '|');
    }
    return "";
}

test "find: what is meant comes first" {
    const names = [_][]const u8{
        "Wallpaper|background picture desktop", "Lock screen wallpaper|background",     "Wi-Fi|wireless network internet",
        "Bluetooth|headphones pair",            "Dark mode|theme night black",          "Resolution|screen size display",
        "Refresh rate|hz hertz display",        "Variable refresh rate|freesync gsync", "Font size|text bigger letters",
        "Do not disturb|mute notifications",    "Notifications from Discord|messages",  "High contrast|accessibility",
        "Keyboard layout|language keys",        "Two finger scrolling|trackpad",
        "Écran externe|monitor",
        "Größe der Schrift|text",
        "Animations|motion effects",            "Clock format|24 hour time",            "Night light|blue warm",
        "Messages|chat",                        "Time zone|clock region",
    };
    for ([_][2][]const u8{
        .{ "wifi", "Wi-Fi" },                           .{ "WI FI", "Wi-Fi" },
        .{ "dark", "Dark mode" },                       .{ "darkmode", "Dark mode" },
        .{ "blutooth", "Bluetooth" },                   .{ "lbuetooth", "Bluetooth" },
        .{ "wallpapr", "Wallpaper" },                   .{ "background", "Wallpaper" },
        .{ "screen res", "Resolution" },                .{ "size font", "Font size" },
        .{ "hz", "Refresh rate" },                      .{ "vrr", "Variable refresh rate" },
        .{ "dnd", "Do not disturb" },                   .{ "do not distrub", "Do not disturb" },
        .{ "mute notif", "Do not disturb" },            .{ "discord notifications", "Notifications from Discord" },
        .{ "accesibility contrast", "High contrast" },  .{ "keybord layout", "Keyboard layout" },
        .{ "trackpad scroll", "Two finger scrolling" },
        .{ "ecran", "Écran externe" },
        .{ "GRÖSSE", "Größe der Schrift" },
        .{ "animatons", "Animations" },                 .{ "clok format", "Clock format" },
        .{ "nightlight", "Night light" },               .{ "msg", "Messages" },
        .{ "timezone", "Time zone" },                   .{ "  time   zone ", "Time zone" },
        .{ "qqqq", "" },
    }) |c| try testing.expectEqualStrings(c[1], firstOf(c[0], &names));
}

test "find: nothing typed, and only signs, fit everything" {
    for ([_][]const u8{ "", "   ", " - ", "???" }) |typed| {
        const q: Question = .init(typed);
        try testing.expect(q.empty() and q.fits(&.{"anything"}) and q.fits(&.{""}) and q.fits(&.{}));
    }
    const q: Question = .init("a");
    try testing.expect(!q.empty() and !q.fits(&.{}) and !q.fits(&.{""}) and !q.fits(&.{"???"}));
}

test "find: every word must be there, in any field and any order" {
    const fields = [_][]const u8{ "Paris", "France" };
    for ([_][]const u8{ "paris", "france", "paris france", "france paris", "PAR fra" }) |t| try testing.expect(Question.init(t).fits(&fields));
    for ([_][]const u8{ "paris texas", "pariss", "aris france x" }) |t| try testing.expect(!Question.init(t).fits(&fields));
    // One letter in the middle of a word is no find; two are, in the name.
    try testing.expect(!Question.init("r").fits(&.{"Paris"}));
    try testing.expect(Question.init("ri").fits(&.{"Paris"}));
    // For the order, other words count only from a word's start; hiding rows asks all fields alike.
    try testing.expectEqual(@as(u32, 0), Question.init("ri").score(&.{ "Rome", "Paris" }, .{}));
    try testing.expect(Question.init("ri").fits(&.{ "Rome", "Paris" }));
    // From inside one word into the next isn't one either.
    try testing.expect(!Question.init("isfr").fits(&.{"Paris France"}));
}

test "find: shorter names first, or the list's own order" {
    const q: Question = .init("san");
    const short: How = .{};
    try testing.expect(q.score(&.{"San Jose"}, short) > q.score(&.{"San Francisco"}, short));
    const own: How = .{ .shorter = false };
    try testing.expectEqual(q.score(&.{"San Jose"}, own), q.score(&.{"San Francisco"}, own));
    // Better fits stay better.
    try testing.expect(q.score(&.{"San"}, own) > q.score(&.{"San Jose"}, own));
    try testing.expect(q.score(&.{"San Jose"}, own) > q.score(&.{"Santiago"}, own));
    try testing.expect(q.score(&.{"Santiago"}, own) > q.score(&.{"El Santo"}, own));
}

test "find: a slip never counts more than the same thing typed right" {
    const right: Question = .init("bluetooth");
    const wrong: Question = .init("blutooth");
    const how: How = .{ .slips = true };
    try testing.expectEqual(@as(u32, 0), wrong.score(&.{"Bluetooth"}, .{}));
    try testing.expect(right.score(&.{"Bluetooth"}, how) > wrong.score(&.{"Bluetooth"}, how));
    try testing.expect(wrong.score(&.{"Bluetooth"}, how) > 0);
    // Words of three letters must be right: too much would fit.
    try testing.expectEqual(@as(u32, 0), Question.init("cat").score(&.{"Car"}, how));
}

test "find: letters count, not bytes, in every language" {
    const how: How = .{ .slips = true };
    // Three letters must be right, and one letter is only found where a word begins.
    for ([_][2][]const u8{ .{ "cat", "Cut" }, .{ "кот", "Кит" }, .{ "x千", "千与千寻" }, .{ "и", "Кит" }, .{ "i", "Kit" } }) |c| {
        try testing.expectEqual(@as(u32, 0), Question.init(c[0]).score(&.{c[1]}, how));
    }
    try testing.expect(Question.init("новотси").score(&.{"Новости"}, how) > 0);
    try testing.expect(Question.init("ннп").fits(&.{"Новости на планете"}));
}

test "find: words behind any sign or emoji, and in text written without blanks" {
    for ([_][2][]const u8{
        .{ "アニメ", "【公式】アニメ" },
        .{ "アニメ", "東京アニメ" },
        .{ "寻", "千与千寻" },
        .{ "lofi", "🎵lofi" },
        .{ "live", "「live」" },
        .{ "ไทย", "เพลงไทย" },
        .{ "ガ", "ガンダム" },
        .{ "2024", "映画2024年" },
    }) |c| try testing.expect(Question.init(c[0]).score(&.{ "Trailer", c[1] }, .{}) > 0);
}

test "find: which names begin with what was typed" {
    for ([_][2][]const u8{ .{ "Wi-Fi codes", "wifi" }, .{ "Österreich", "- ös rei" }, .{ "Trip to Lisbon", "trip lis" }, .{ "x", " -" } }) |c| {
        try testing.expect(Question.init(c[1]).begins(c[0]));
    }
    try testing.expect(!Question.init("lisbon").begins("Trip to Lisbon") and !Question.init("tripp").begins("Trip"));
}

test "find: a blank wider than one byte parts words as well" {
    for ([_][]const u8{ "dark mode", "dark\u{a0}mode", "dark\u{202f}mode", "\u{3000}dark\u{3000}\u{3000}mode\u{a0}", "/dark/mode" }) |typed| {
        const q: Question = .init(typed);
        try testing.expectEqual(2, q.count);
        try testing.expect(q.score(&.{"Mode, dark"}, .{}) > 0);
    }
    try testing.expect(Question.init("\u{a0}\u{3000}").empty());
}

test "find: long and broken text is safe, and a question can be copied" {
    var prng: std.Random.DefaultPrng = .init(7);
    const random = prng.random();
    var a: [700]u8 = undefined;
    var b: [300]u8 = undefined;
    for (0..3000) |i| {
        const x = a[0..random.uintLessThan(usize, a.len)];
        const y = b[0..random.uintLessThan(usize, b.len)];
        random.bytes(x);
        random.bytes(y);
        // Half of them are letters and blanks, so that something fits.
        if (i % 2 == 0) {
            for (x) |*c| c.* = "abc deABé-1"[c.* % 12];
            for (y) |*c| c.* = "abc deABé-1"[c.* % 12];
        }
        const q: Question = .init(y);
        const moved = q;
        const got = q.score(&.{ x, y }, .{ .slips = true });
        try testing.expectEqual(got, moved.score(&.{ x, y }, .{ .slips = true }));
        try testing.expect(got >= q.score(&.{ x, y }, .{}));
    }
    // A pasted sentence, and one endless word, still ask for what they begin with.
    const long: Question = .init(&repeated("x", 400));
    try testing.expect(!long.empty() and !long.fits(&.{"x"}) and long.fits(&.{&repeated("x", 400)}));
}

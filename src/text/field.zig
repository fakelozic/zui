//! One line of text being typed: the words, the caret and what is selected.
//!
//! No keys, no fonts and no drawing in it, so it works with any window and any look. A key's meaning
//! comes from `zui.runner.fieldKey`; the app draws `text()` with a caret at `caret` and a mark behind
//! `range()`. The caret moves by whole letters as people see them: an emoji of a family, or a letter
//! with its accent, is one step. docs/concepts/find.md shows a search box made of it.

const std = @import("std");
const Breaker = @import("unicode.zig").Breaker;
const Chars = @import("layout.zig").Chars;
const Class = @import("find.zig").Class;
const secret_memory = @import("os").secret.allocator;

/// Which way from the caret.
pub const Way = enum {
    /// Towards the start.
    back,
    /// Towards the end.
    on,
};
/// How far.
pub const Step = enum {
    /// One letter as people see it.
    letter,
    /// To the next word's edge.
    word,
    /// To the end of the line.
    all,
};

/// See the file's own words above. `.{}` is an empty one.
pub const Field = struct {
    /// What is typed. Read it with `text`; change it with `put`, `paste`, `erase` and `set`.
    words: std.ArrayList(u8) = .empty,
    /// Where typing goes, in bytes.
    caret: usize = 0,
    /// The other end of what is selected; `caret` when nothing is.
    mark: usize = 0,
    /// Goes up by one each time `words` changes, and stays when only the caret moves: compare it before and
    /// after a key to know whether to search again.
    changes: u32 = 0,
    past: History = .{},
    undone: History = .{},
    /// The last change was one letter typed: the next one belongs to the same undo.
    typing: bool = false,
    /// It is a password (`hide`).
    secret: bool = false,

    /// The most bytes typing and pasting make it. `set` takes what it is given.
    pub const most = 1000;

    /// Gives its memory back.
    pub fn deinit(f: *Field, gpa: std.mem.Allocator) void {
        f.words.deinit(f.memory(gpa));
        f.past.clear(gpa);
        f.undone.clear(gpa);
        f.* = undefined;
    }

    /// From now on it holds a password: in memory that never reaches the disk (`os.secret`), wiped as it changes, with
    /// nothing kept to undo. Nor does it tell where a word ends: a step by words goes to the end.
    pub fn hide(f: *Field, gpa: std.mem.Allocator) error{OutOfMemory}!void {
        if (f.secret) return;
        // As much as it ever needs, so that it stays in one place.
        var words: std.ArrayList(u8) = try .initCapacity(secret_memory, @max(most, f.words.items.len));
        words.appendSliceAssumeCapacity(f.words.items);
        std.crypto.secureZero(u8, f.words.allocatedSlice());
        f.words.deinit(gpa);
        f.words = words;
        for ([_]*History{ &f.past, &f.undone }) |h| {
            for (h.items[0..h.len]) |w| std.crypto.secureZero(u8, w.words);
            h.clear(gpa);
        }
        f.secret = true;
        f.typing = false;
    }

    fn memory(f: *const Field, gpa: std.mem.Allocator) std.mem.Allocator {
        return if (f.secret) secret_memory else gpa;
    }

    /// Nothing of what was taken away stays behind the words.
    fn wipe(f: *Field) void {
        if (f.secret) std.crypto.secureZero(u8, f.words.unusedCapacitySlice());
    }

    /// What is typed.
    pub fn text(f: *const Field) []const u8 {
        return f.words.items;
    }

    /// Starts with `words`, its first `pick` bytes selected and the caret after them (a file's name
    /// without its ending, say). There is nothing to undo then. Without memory it is empty.
    pub fn set(f: *Field, gpa: std.mem.Allocator, words: []const u8, pick: usize) void {
        if (f.isOwn(words)) {
            const copy = f.memory(gpa).dupe(u8, words) catch "";
            defer f.memory(gpa).free(copy);
            return f.set(gpa, copy, pick);
        }
        f.past.clear(gpa);
        f.undone.clear(gpa);
        f.typing = false;
        f.words.clearRetainingCapacity();
        f.words.appendSlice(f.memory(gpa), words) catch {};
        f.wipe();
        f.changes +%= 1;
        f.mark = 0;
        f.caret = f.whole(pick);
    }

    /// Whether `s` is part of what is typed (`text`, `picked`): it moves and goes when that changes.
    fn isOwn(f: *const Field, s: []const u8) bool {
        const all = f.words.allocatedSlice();
        return s.len > 0 and @intFromPtr(s.ptr) >= @intFromPtr(all.ptr) and @intFromPtr(s.ptr) < @intFromPtr(all.ptr) + all.len;
    }

    /// What is selected, from and to. Both are the caret when nothing is.
    pub fn range(f: *const Field) [2]usize {
        return .{ @min(f.caret, f.mark), @max(f.caret, f.mark) };
    }

    /// The selected words, for the clipboard. Empty when nothing is selected.
    pub fn picked(f: *const Field) []const u8 {
        const r = f.range();
        return f.words.items[r[0]..r[1]];
    }

    /// Puts `s` in place of what is selected. Nothing happens when it isn't UTF-8 or would make the
    /// line longer both than `most` and than it is.
    pub fn put(f: *Field, gpa: std.mem.Allocator, s: []const u8) void {
        f.replace(gpa, f.range(), s);
    }

    /// `put` in place of the bytes `r`. The caret and the mark are still where the person left them:
    /// that is what `undo` brings back.
    fn replace(f: *Field, gpa: std.mem.Allocator, r: [2]usize, s: []const u8) void {
        if (f.isOwn(s)) {
            const copy = f.memory(gpa).dupe(u8, s) catch return;
            defer f.memory(gpa).free(copy);
            return f.replace(gpa, r, copy);
        }
        const len = f.words.items.len - (r[1] - r[0]) + s.len;
        if (!std.unicode.utf8ValidateSlice(s) or len > @max(most, f.words.items.len)) return;
        if (s.len == 0 and r[0] == r[1]) return;
        // Letters typed one after the other are undone together, word by word.
        const letter = r[0] == r[1] and s.len > 0 and s.len <= 4 and s[0] != ' ';
        // Room first: without it nothing changes, and there is nothing to undo.
        f.words.ensureTotalCapacity(f.memory(gpa), len) catch return;
        if (!(letter and f.typing) and !f.secret) f.past.add(gpa, f);
        f.undone.clear(gpa);
        f.words.replaceRangeAssumeCapacity(r[0], r[1] - r[0], s);
        f.wipe();
        f.changes +%= 1;
        f.caret = r[0] + s.len;
        f.mark = f.caret;
        f.typing = letter;
    }

    /// Puts in what was copied somewhere, as one line: the end of a line becomes a space, and what
    /// isn't a letter is left out. As much of it as fits.
    pub fn paste(f: *Field, gpa: std.mem.Allocator, s: []const u8) void {
        const r = f.range();
        const room = most -| (f.words.items.len - (r[1] - r[0]));
        var buf: [most]u8 = undefined;
        defer if (f.secret) std.crypto.secureZero(u8, &buf);
        var n: usize = 0;
        const t = std.mem.trimEnd(u8, s, "\r\n");
        var i: usize = 0;
        while (i < t.len) {
            const len = std.unicode.utf8ByteSequenceLength(t[i]) catch 1;
            const one = t[i..@min(t.len, i + len)];
            if (!std.unicode.utf8ValidateSlice(one)) {
                i += 1;
                continue;
            }
            i += one.len;
            if (one[0] == '\n' and i > 1 and t[i - 2] == '\r') continue;
            const letter = switch (std.unicode.utf8Decode(one) catch unreachable) {
                0...0x1f, 0x7f...0x9f, 0x2028, 0x2029 => " ",
                else => one,
            };
            if (n + letter.len > room) {
                // Not half of a letter: an emoji may be several characters.
                var breaker: Breaker = .{};
                var chars: Chars = .{ .bytes = buf[0..n] };
                var start: usize = 0;
                while (chars.next()) |c| if (breaker.next(c.code)) {
                    start = c.start;
                };
                if (!breaker.next(std.unicode.utf8Decode(letter) catch unreachable)) n = start;
                break;
            }
            @memcpy(buf[n..][0..letter.len], letter);
            n += letter.len;
        }
        if (n == 0) return;
        f.typing = false;
        f.put(gpa, buf[0..n]);
        f.typing = false;
    }

    /// Moves the caret, and with `select` picks what it goes over. With something selected and no
    /// `select`, a letter's step goes to the end of the selection on that side.
    pub fn move(f: *Field, way: Way, step: Step, select: bool) void {
        const r = f.range();
        f.caret = if (!select and step == .letter and r[0] != r[1])
            (if (way == .back) r[0] else r[1])
        else
            f.from(way, step);
        if (!select) f.mark = f.caret;
        f.typing = false;
    }

    /// Takes away what is selected, or else what a `move` would go over.
    pub fn erase(f: *Field, gpa: std.mem.Allocator, way: Way, step: Step) void {
        const to = f.from(way, step);
        const r: [2]usize = if (f.caret != f.mark) f.range() else .{ @min(f.caret, to), @max(f.caret, to) };
        f.replace(gpa, r, "");
        f.typing = false;
    }

    /// Selects everything.
    pub fn pickAll(f: *Field) void {
        f.mark = 0;
        f.caret = f.words.items.len;
        f.typing = false;
    }

    /// Puts the caret at the byte `at`, or before the letter `at` is inside of: where the pointer
    /// pressed. With `select` it picks up to there (a drag).
    pub fn place(f: *Field, at: usize, select: bool) void {
        f.caret = f.whole(at);
        if (!select) f.mark = f.caret;
        f.typing = false;
    }

    /// The word the byte `at` is in, from and to: what a double click picks. Blanks next to each other are
    /// picked together, and any other sign alone. Both are the end past it.
    pub fn wordAt(f: *const Field, at: usize) [2]usize {
        const Kind = enum { word, blank, sign };
        const s = f.words.items;
        if (f.secret) return if (at < s.len) .{ 0, s.len } else .{ s.len, s.len };
        var it: Letters = .{ .s = s };
        var start: usize = 0;
        var first: usize = 0;
        var kind: Kind = .sign;
        var found = false;
        while (it.next()) |end| : (start = end) {
            var chars: Chars = .{ .bytes = s, .at = start };
            const code = chars.next().?.code;
            const now: Kind = switch (code) {
                ' ', '\t', 0xa0, 0x2000...0x200a, 0x202f, 0x205f, 0x3000 => .blank,
                else => if (Class.of(code) == .sign) .sign else .word,
            };
            if (now != kind or now == .sign) {
                if (found) return .{ first, start };
                first = start;
                kind = now;
            }
            if (at < end) found = true;
        }
        return if (found) .{ first, s.len } else .{ s.len, s.len };
    }

    /// Takes the last change back. Letters typed one after the other are one change. False when there
    /// is none.
    pub fn undo(f: *Field, gpa: std.mem.Allocator) bool {
        return f.swap(gpa, &f.past, &f.undone);
    }

    /// Makes again what `undo` took back. False when there is nothing.
    pub fn redo(f: *Field, gpa: std.mem.Allocator) bool {
        return f.swap(gpa, &f.undone, &f.past);
    }

    fn swap(f: *Field, gpa: std.mem.Allocator, out: *History, in: *History) bool {
        if (out.len == 0) return false;
        const was = &out.items[out.len - 1];
        f.words.ensureTotalCapacity(gpa, was.words.len) catch return false;
        in.add(gpa, f);
        out.len -= 1;
        f.words.clearRetainingCapacity();
        f.words.appendSliceAssumeCapacity(was.words);
        f.changes +%= 1;
        f.caret = was.caret;
        f.mark = was.mark;
        gpa.free(was.words);
        f.typing = false;
        return true;
    }

    /// Where a step from the caret ends.
    fn from(f: *const Field, way: Way, step: Step) usize {
        const s = f.words.items;
        var i = f.caret;
        switch (if (f.secret and step == .word) .all else step) {
            .all => return if (way == .back) 0 else s.len,
            .word => {
                // Back to the start of the last word that starts before the caret, on to the end of
                // the first one that ends after it.
                var it: Chars = .{ .bytes = s };
                var start: usize = 0;
                var in = false;
                i = while (it.next()) |c| {
                    if (way == .back and c.start >= f.caret) break start;
                    // An accent of its own goes on with what it is on.
                    const word = switch (Class.of(c.code)) {
                        .mark => in,
                        .sign => false,
                        else => true,
                    };
                    if (way == .on and in and !word and c.start > f.caret) break c.start;
                    if (word and !in) start = c.start;
                    in = word;
                } else if (way == .back) start else s.len;
            },
            .letter => {
                var it: Letters = .{ .s = s };
                var last: usize = 0;
                while (it.next()) |end| : (last = end) {
                    if (way == .back and end >= i) return last;
                    if (way == .on and end > i) return end;
                }
                return if (way == .back) last else s.len;
            },
        }
        // A letter may hold a sign and what goes on with a word (`#️⃣`): never inside one.
        const start = f.whole(i);
        if (way == .back or start == i) return start;
        var it: Letters = .{ .s = s, .at = start };
        // The first is where it starts.
        while (it.next()) |end| if (end > i) return end;
        return s.len;
    }

    /// `at`, or the start of the letter it is inside of.
    fn whole(f: *const Field, at: usize) usize {
        var it: Letters = .{ .s = f.words.items };
        var last: usize = 0;
        while (it.next()) |end| : (last = end) if (end > at) return last;
        return last;
    }
};

/// Where each letter ends, one after the other. A byte that isn't UTF-8 (`set` takes any file's name)
/// is a letter, as it is where text is drawn.
pub const Letters = struct {
    /// The line.
    s: []const u8,
    at: usize = 0,
    breaker: Breaker = .{},

    /// Where the next letter ends, in bytes; null after the last.
    pub fn next(it: *Letters) ?usize {
        var chars: Chars = .{ .bytes = it.s, .at = it.at };
        while (chars.next()) |c| {
            const ends = it.breaker.next(c.code);
            it.at = c.end;
            if (ends and c.start > 0) return c.start;
        }
        if (it.at > it.s.len or it.s.len == 0) return null;
        it.at = it.s.len + 1;
        return it.s.len;
    }
};

/// Earlier states of a field, the oldest dropped first.
const History = struct {
    const Was = struct { words: []u8, caret: usize, mark: usize };

    items: [32]Was = undefined,
    len: usize = 0,

    fn add(h: *History, gpa: std.mem.Allocator, f: *const Field) void {
        // Without memory this change can't be undone. Typing goes on.
        const words = gpa.dupe(u8, f.words.items) catch return;
        if (h.len == h.items.len) {
            gpa.free(h.items[0].words);
            std.mem.copyForwards(Was, h.items[0 .. h.len - 1], h.items[1..]);
            h.len -= 1;
        }
        h.items[h.len] = .{ .words = words, .caret = f.caret, .mark = f.mark };
        h.len += 1;
    }

    fn clear(h: *History, gpa: std.mem.Allocator) void {
        for (h.items[0..h.len]) |w| gpa.free(w.words);
        h.len = 0;
    }
};

const testing = std.testing;

test "field: a password leaves no copy behind, and tells nothing of its words" {
    const gpa = testing.allocator;
    var f: Field = .{};
    defer f.deinit(gpa);
    f.set(gpa, "one two", 0);
    f.move(.on, .all, false);
    f.put(gpa, " three");
    try f.hide(gpa);
    try testing.expectEqualStrings("one two three", f.text());
    try testing.expect(!f.undo(gpa) and !f.redo(gpa));
    const place = f.words.items.ptr;
    f.move(.back, .word, false);
    try testing.expectEqual(0, f.caret);
    f.move(.on, .word, true);
    try testing.expectEqualStrings("one two three", f.picked());
    try testing.expectEqual([2]usize{ 0, 13 }, f.wordAt(5));
    // Typed over, pasted over, and its own words put in again.
    f.put(gpa, "äb");
    try testing.expect(std.mem.allEqual(u8, f.words.allocatedSlice()[f.text().len..], 0));
    f.paste(gpa, "more words\n");
    f.put(gpa, f.text()[0..4]);
    f.move(.back, .letter, false);
    f.erase(gpa, .back, .word);
    try testing.expectEqualStrings("m", f.text());
    try testing.expect(std.mem.allEqual(u8, f.words.allocatedSlice()[f.text().len..], 0));
    try testing.expect(!f.undo(gpa) and f.past.len == 0);
    f.set(gpa, "", 0);
    try testing.expect(std.mem.allEqual(u8, f.words.allocatedSlice(), 0));
    try testing.expectEqual(place, f.words.items.ptr);
}

test "field: the word at a place, blanks together, a sign alone" {
    const gpa = testing.allocator;
    var f: Field = .{};
    defer f.deinit(gpa);
    const words = "Très  bien, e\u{301}te\u{301}2! \u{1f44d}日本";
    f.set(gpa, words, 0);
    const cases = [_]struct { []const u8, []const u8 }{
        .{ "Tr", "Très" },
        .{ "s  ", "Très" },
        .{ "  b", "  " },
        .{ " b", "  " },
        .{ "ien", "bien" },
        .{ ", ", "," },
        .{ " e", " " },
        .{ "\u{301}t", "e\u{301}te\u{301}2" },
        .{ "2!", "e\u{301}te\u{301}2" },
        .{ "! ", "!" },
        .{ "日", "\u{1f44d}日本" },
    };
    for (cases) |c| {
        const r = f.wordAt(std.mem.indexOf(u8, words, c[0]).?);
        try testing.expectEqualStrings(c[1], words[r[0]..r[1]]);
    }
    try testing.expectEqual([2]usize{ words.len, words.len }, f.wordAt(words.len));
    f.set(gpa, "", 0);
    try testing.expectEqual([2]usize{ 0, 0 }, f.wordAt(0));
    // A name in another encoding is a word all the same.
    f.set(gpa, "caf\xe9s x", 0);
    try testing.expectEqual([2]usize{ 0, 5 }, f.wordAt(3));
}

test "field: a step by word stays out of letters made of a sign and marks" {
    const gpa = testing.allocator;
    var f: Field = .{};
    defer f.deinit(gpa);
    // The keycap is "#", U+FE0F and U+20E3 in one letter of 7 bytes.
    f.set(gpa, "ab #\u{fe0f}\u{20e3} cd", 0);
    f.caret = f.words.items.len;
    f.mark = f.caret;
    for ([_]Way{ .back, .on }) |way| for (0..6) |_| {
        f.move(way, .word, false);
        try testing.expect(f.caret <= 3 or f.caret >= 10);
    };
    try testing.expectEqual(f.words.items.len, f.caret);
}

test "field: a step by word goes on from a sign that joins what follows" {
    const gpa = testing.allocator;
    var f: Field = .{};
    defer f.deinit(gpa);
    // U+0600 makes one letter with what comes after it, but is a word of its own.
    for ([_][]const u8{ "\u{0600}#", "a \u{0600}# b", "\u{0600}\u{0600}. x" }) |words| {
        f.set(gpa, words, 0);
        f.move(.back, .all, false);
        var before: usize = 0;
        while (f.caret < words.len) {
            f.move(.on, .word, false);
            try testing.expect(f.caret > before);
            before = f.caret;
        }
    }
}

test "field: a paste that doesn't fit ends with a whole letter" {
    const gpa = testing.allocator;
    var f: Field = .{};
    defer f.deinit(gpa);
    var long: [Field.most - 6]u8 = @splat('a');
    f.set(gpa, &long, 0);
    f.move(.on, .all, false);
    // A family: three people joined, 18 bytes. The first would fit.
    f.paste(gpa, "b\u{1f468}\u{200d}\u{1f469}\u{200d}\u{1f467}");
    try testing.expectEqual(long.len + 1, f.words.items.len);
    // Letters of their own go in as far as they fit.
    f.set(gpa, &long, 0);
    f.move(.on, .all, false);
    f.paste(gpa, "abcdefgh");
    try testing.expectEqual(Field.most, f.words.items.len);
}

test "field: the caret goes by whole letters, and Backspace takes a whole one" {
    const gpa = testing.allocator;
    var f: Field = .{};
    defer f.deinit(gpa);
    const parts = [_][]const u8{ "a", "e\u{301}", "ß", "👩\u{200d}👩\u{200d}👧", "🇫🇷", "👍🏽", "千", "b" };
    for (parts) |s| f.put(gpa, s);
    var end = f.text().len;
    var i = parts.len;
    while (i > 0) : (i -= 1) {
        try testing.expectEqual(end, f.caret);
        f.move(.back, .letter, false);
        end -= parts[i - 1].len;
    }
    try testing.expectEqual(@as(usize, 0), f.caret);
    f.move(.back, .letter, false);
    try testing.expectEqual(@as(usize, 0), f.caret);
    for (parts) |s| {
        const was = f.caret;
        f.move(.on, .letter, false);
        try testing.expectEqual(was + s.len, f.caret);
    }
    f.move(.on, .letter, false);
    try testing.expectEqual(f.text().len, f.caret);
    // Inside a letter is before it.
    f.place(2, false);
    try testing.expectEqual(@as(usize, 1), f.caret);
    f.place(9999, false);
    i = parts.len;
    while (i > 0) : (i -= 1) {
        const was = f.text().len;
        f.erase(gpa, .back, .letter);
        try testing.expectEqual(was - parts[i - 1].len, f.text().len);
    }
    f.erase(gpa, .back, .letter);
    f.erase(gpa, .on, .word);
    try testing.expectEqualStrings("", f.text());
}

test "field: words, selecting, and what is typed takes the place of what is selected" {
    const gpa = testing.allocator;
    var f: Field = .{};
    defer f.deinit(gpa);
    f.set(gpa, "summer trip.jpg", 11);
    try testing.expectEqualStrings("summer trip", f.picked());
    f.move(.back, .letter, false);
    try testing.expectEqual(@as(usize, 0), f.caret);
    f.move(.on, .word, false);
    try testing.expectEqual(@as(usize, 6), f.caret);
    f.move(.on, .word, true);
    try testing.expectEqualStrings(" trip", f.picked());
    f.move(.on, .letter, false);
    try testing.expectEqual(@as(usize, 11), f.caret);
    f.erase(gpa, .back, .word);
    try testing.expectEqualStrings("summer .jpg", f.text());
    f.pickAll();
    f.put(gpa, "x");
    try testing.expectEqualStrings("x", f.text());
    f.move(.back, .all, true);
    try testing.expectEqualStrings("x", f.picked());
    f.erase(gpa, .on, .letter);
    try testing.expectEqualStrings("", f.text());
    f.put(gpa, "\xff");
    try testing.expectEqualStrings("", f.text());
}

test "field: what is pasted becomes one line, takes the place of what is selected, and ends somewhere" {
    const gpa = testing.allocator;
    var f: Field = .{};
    defer f.deinit(gpa);
    f.paste(gpa, "one\r\ntwo\nthree\tfour\n\n");
    try testing.expectEqualStrings("one two three four", f.text());
    f.place(4, false);
    f.place(7, true);
    f.paste(gpa, "zw\xffölf\xc3");
    try testing.expectEqualStrings("one zwölf three four", f.text());
    try testing.expectEqual(@as(usize, 10), f.caret);
    // Nothing to put in: what is selected stays.
    f.pickAll();
    f.paste(gpa, "\n");
    try testing.expectEqualStrings("one zwölf three four", f.text());
    f.move(.on, .all, false);
    f.paste(gpa, &@as([4000]u8, @splat('x')));
    try testing.expectEqual(@as(usize, Field.most), f.text().len);
    f.paste(gpa, "y");
    f.put(gpa, "y");
    try testing.expectEqual(@as(usize, Field.most), f.text().len);
    // Never half a letter.
    f.set(gpa, "", 0);
    f.paste(gpa, "a" ++ @as([1000]u8, @bitCast(@as([500][2]u8, @splat("ö".*)))));
    try testing.expectEqual(@as(usize, Field.most - 1), f.text().len);
    try testing.expect(std.unicode.utf8ValidateSlice(f.text()));
}

test "field: undo takes back a word typed, a paste, an erase, and redo makes them again" {
    const gpa = testing.allocator;
    var f: Field = .{};
    defer f.deinit(gpa);
    try testing.expect(!f.undo(gpa) and !f.redo(gpa));
    for ("two") |c| f.put(gpa, &.{c});
    f.put(gpa, " ");
    for ("words") |c| f.put(gpa, &.{c});
    f.paste(gpa, " more");
    f.erase(gpa, .back, .word);
    const steps = [_][]const u8{ "two words ", "two words more", "two words", "two ", "two", "" };
    for (steps, 0..) |s, i| {
        try testing.expectEqualStrings(s, f.text());
        try testing.expectEqual(i + 1 < steps.len, f.undo(gpa));
    }
    var i = steps.len - 1;
    while (i > 0) : (i -= 1) {
        try testing.expect(f.redo(gpa));
        try testing.expectEqualStrings(steps[i - 1], f.text());
    }
    try testing.expect(!f.redo(gpa));
    // After something new there is nothing to redo, and the oldest go first.
    _ = f.undo(gpa);
    for (0..100) |_| f.paste(gpa, "z");
    try testing.expect(!f.redo(gpa));
    var n: usize = 0;
    while (f.undo(gpa)) n += 1;
    try testing.expectEqual(@as(usize, 32), n);
    // Another text starts anew.
    f.set(gpa, "new", 0);
    try testing.expect(!f.undo(gpa) and !f.redo(gpa));
}

test "field: a line set longer than typing makes it can be shortened, not made longer" {
    const gpa = testing.allocator;
    var f: Field = .{};
    defer f.deinit(gpa);
    f.set(gpa, &@as([1500]u8, @splat('x')), 1500);
    f.move(.on, .all, false);
    f.put(gpa, "y");
    f.paste(gpa, "y");
    try testing.expectEqual(@as(usize, 1500), f.text().len);
    f.erase(gpa, .back, .letter);
    try testing.expectEqual(@as(usize, 1499), f.text().len);
}

test "field: `changes` goes up with the words, not with the caret" {
    const gpa = testing.allocator;
    var f: Field = .{};
    defer f.deinit(gpa);
    f.put(gpa, "one two");
    const was = f.changes;
    f.move(.back, .word, true);
    f.pickAll();
    f.place(3, false);
    f.put(gpa, "");
    _ = f.redo(gpa);
    try testing.expectEqual(was, f.changes);
    f.erase(gpa, .back, .letter);
    try testing.expect(f.undo(gpa) and f.redo(gpa));
    f.set(gpa, "new", 0);
    try testing.expectEqual(was + 4, f.changes);
}

test "field: without memory nothing breaks" {
    const Scene = struct {
        fn run(gpa: std.mem.Allocator) !void {
            var f: Field = .{};
            defer f.deinit(gpa);
            f.set(gpa, "start", 5);
            f.paste(gpa, " and a longer rest of it, so that it has to grow");
            f.erase(gpa, .back, .word);
            _ = f.undo(gpa);
            _ = f.redo(gpa);
            try testing.expect(f.caret <= f.text().len and f.mark <= f.text().len);
            // The caller of `checkAllAllocationFailures` wants to hear of it.
            const p = try gpa.create(u8);
            gpa.destroy(p);
        }
    };
    for (0..12) |at| {
        var failing: testing.FailingAllocator = .init(testing.allocator, .{ .fail_index = at });
        Scene.run(failing.allocator()) catch |e| try testing.expectEqual(error.OutOfMemory, e);
    }
}

test "field: a name that isn't UTF-8 opens, and each bad byte is a letter" {
    const gpa = testing.allocator;
    // Latin-1, cut off at every place a letter of two, three or four bytes can be.
    for ([_][]const u8{ "caf\xe9", "caf\xe9s", "fa\xe7ade.txt", "\xf0\x9f\x91", "\xf0", "\xc3", "a\x80\x80", "\xff\xfe" }) |name| {
        var f: Field = .{};
        defer f.deinit(gpa);
        f.set(gpa, name, name.len);
        try testing.expectEqualStrings(name, f.text());
        try testing.expectEqual(name.len, f.caret);
        // One step a character, as `Chars` draws them.
        var chars: Chars = .{ .bytes = name };
        var n: usize = 0;
        while (chars.next()) |_| n += 1;
        for (0..n) |_| f.erase(gpa, .back, .letter);
        try testing.expectEqualStrings("", f.text());
    }
    var f: Field = .{};
    defer f.deinit(gpa);
    f.set(gpa, "fa\xe7ade.txt", 0);
    f.place(3, false);
    f.erase(gpa, .back, .letter);
    try testing.expectEqualStrings("faade.txt", f.text());
}

test "field: undoing Backspace selects nothing, so typing goes on" {
    const gpa = testing.allocator;
    var f: Field = .{};
    defer f.deinit(gpa);
    for ("hello") |c| f.put(gpa, &.{c});
    f.erase(gpa, .back, .letter);
    try testing.expect(f.undo(gpa));
    try testing.expectEqualStrings("", f.picked());
    f.put(gpa, "!");
    try testing.expectEqualStrings("hello!", f.text());
    // What was selected before it was erased is selected again.
    f.pickAll();
    f.erase(gpa, .back, .letter);
    try testing.expect(f.undo(gpa));
    try testing.expectEqualStrings("hello!", f.picked());
}

test "field: without memory nothing changes, and what can be undone or made again stays" {
    const gpa = testing.allocator;
    var f: Field = .{};
    defer f.deinit(gpa);
    f.put(gpa, "abc");
    f.put(gpa, " d");
    try testing.expect(f.undo(gpa));
    const past = f.past.len;
    var none: testing.FailingAllocator = .init(gpa, .{ .fail_index = 0, .resize_fail_index = 0 });
    f.put(none.allocator(), &@as([500]u8, @splat('x')));
    try testing.expectEqualStrings("abc", f.text());
    try testing.expectEqual(past, f.past.len);
    try testing.expect(f.redo(gpa));
    try testing.expectEqualStrings("abc d", f.text());
}

test "field: a step by word stops at every language's signs and blanks" {
    const gpa = testing.allocator;
    var f: Field = .{};
    defer f.deinit(gpa);
    // A no-break space, an em dash, curly quotes, an Arabic comma, a Chinese full stop, and an accent of its own.
    const words = "Très\u{a0}bien\u{2014}\u{201c}Čau\u{201d} e\u{301}te\u{301}\u{3000}日本\u{3002}終";
    const starts = [_][]const u8{ "終", "日本", "e\u{301}te", "Čau", "bien", "Très" };
    f.set(gpa, words, words.len);
    for (starts) |w| {
        f.move(.back, .word, false);
        try testing.expect(std.mem.startsWith(u8, words[f.caret..], w));
    }
    f.move(.back, .word, false);
    try testing.expectEqual(@as(usize, 0), f.caret);
    const ends = [_][]const u8{ "Très", "bien", "Čau", "te\u{301}", "日本", "終" };
    for (ends) |w| {
        f.move(.on, .word, false);
        try testing.expect(std.mem.endsWith(u8, words[0..f.caret], w));
    }
    try testing.expectEqual(words.len, f.caret);
}

test "field: a paste turns every kind of line break and control character into a space" {
    const gpa = testing.allocator;
    var f: Field = .{};
    defer f.deinit(gpa);
    f.paste(gpa, "a\u{85}b\u{2028}c\u{2029}d\u{9b}e\u{7f}f\u{a0}g");
    try testing.expectEqualStrings("a b c d e f\u{a0}g", f.words.items);
}

test "field: its own words can be put into it, and set, also when its memory moves" {
    const gpa = testing.allocator;
    var f: Field = .{};
    defer f.deinit(gpa);
    f.set(gpa, "ab cd", 5);
    // All of it again behind itself, until it has moved several times.
    for (0..6) |_| {
        f.move(.on, .all, false);
        f.put(gpa, f.text());
    }
    try testing.expectEqual(5 * 64, f.text().len);
    for (f.text(), 0..) |c, i| try testing.expectEqual("ab cd"[i % 5], c);
    // In front of itself: what is put in lies behind the place, and moves.
    f.set(gpa, "one two", 0);
    f.put(gpa, f.text()[4..]);
    try testing.expectEqualStrings("twoone two", f.text());
    try testing.expect(f.undo(gpa));
    try testing.expectEqualStrings("one two", f.text());
    f.set(gpa, f.text()[4..], 0);
    try testing.expectEqualStrings("two", f.text());
    // Without memory nothing changes.
    f.put(testing.failing_allocator, f.text());
    try testing.expectEqualStrings("two", f.text());
}

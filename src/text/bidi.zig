//! Which way the letters of a line run: Arabic and Hebrew from the right, with the English words and the numbers
//! inside them from the left. Unicode's rules (UAX #9, version 18), on characters alone: no font and no width in here.
//!
//! `levels` gives each character its level, `order` puts parts of a line where they are seen. layout.zig uses them
//! for a line that has such letters (`Line`); any other line never comes here (`any`). Unicode's two test files are
//! run in bidi_tests.zig.

const std = @import("std");
const tables = @import("bidi_tables.zig");

/// What a character does to the direction of a line.
pub const Class = tables.Class;

/// A level: even runs from the left, odd from the right, and a higher one lies inside a lower.
pub const Level = u8;

/// Which way a whole line runs: where it starts, and where its signs and blanks go.
pub const Base = @import("draw").list.Direction;

/// The deepest level the signs in a text can ask for.
const max_depth = 125;

/// The class of `c`.
pub fn class(c: u21) Class {
    if (c < 0x80) return ascii[c];
    // Nearly all that is asked for: the letters of Hebrew and Arabic, and the marks on the Arabic ones.
    if (c >= 0x5d0 and c <= 0x5ea) return .r;
    if (c >= 0x620 and c <= 0x64a) return .al;
    if (c >= 0x64b and c <= 0x65f) return .nsm;
    return search(c);
}

const ascii: [128]Class = blk: {
    @setEvalBranchQuota(20_000);
    var t: [128]Class = undefined;
    for (&t, 0..) |*to, c| to.* = search(c);
    break :blk t;
};

fn search(c: u21) Class {
    // The last run that starts at `c` or before. The first starts at 0.
    var lo: usize = 0;
    var hi: usize = tables.runs.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        if (tables.runs[mid].first <= c) lo = mid + 1 else hi = mid;
    }
    return tables.runs[lo - 1].class;
}

/// What `c` looks like where the line runs from the right: "(" is then drawn as ")". Null for most.
pub fn mirror(c: u21) ?u21 {
    if (c > 0xffff) return null;
    var lo: usize = 0;
    var hi: usize = tables.mirrors.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        const at = tables.mirrors[mid];
        if (at[0] == c) return at[1];
        if (at[0] < c) lo = mid + 1 else hi = mid;
    }
    return null;
}

const Bracket = struct { opens: bool, pair: u21 };

fn bracket(c: u21) ?Bracket {
    if (c > 0xffff) return null;
    var lo: usize = 0;
    var hi: usize = tables.brackets.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        const at = tables.brackets[mid];
        // What tells a pair is its closing one. U+232A and U+3009 are the same character.
        if (at.code == c) {
            const closing = if (at.opens) at.other else at.code;
            return .{ .opens = at.opens, .pair = if (closing == 0x232a) 0x3009 else closing };
        }
        if (at.code < c) lo = mid + 1 else hi = mid;
    }
    return null;
}

/// Whether some of `words` may run from the right. Quick, and false for every text without such a letter or sign: then
/// each character is right of the one before it.
pub inline fn any(words: []const u8) bool {
    return plain(words) == false and anyFrom(words, 0);
}

/// Whether no byte of `words` is 0xd6 or above: then it has no letter that runs from the right and none that changes
/// with its neighbours, as no letter of a European language starts with such a byte. Many bytes at once, as it is asked
/// of every text that is drawn.
pub inline fn plain(words: []const u8) bool {
    const least = 0xd6;
    if (words.len >= 16) {
        const V = @Vector(16, u8);
        var high: V = @splat(0);
        var i: usize = 0;
        while (i + 16 < words.len) : (i += 16) high = @max(high, @as(V, words[i..][0..16].*));
        // The last ones, some of them again.
        high = @max(high, @as(V, words[words.len - 16 ..][0..16].*));
        return @reduce(.Max, high) < least;
    }
    if (words.len >= 4) {
        // As two halves that may share bytes.
        const half: usize = if (words.len >= 8) 8 else 4;
        var both: [16]u8 = @splat(0);
        if (half == 8) {
            both[0..8].* = words[0..8].*;
            both[8..16].* = words[words.len - 8 ..][0..8].*;
        } else {
            both[0..4].* = words[0..4].*;
            both[8..12].* = words[words.len - 4 ..][0..4].*;
        }
        return @reduce(.Max, @as(@Vector(16, u8), both)) < least;
    }
    for (words) |b| if (b >= least) return false;
    return true;
}

noinline fn anyFrom(words: []const u8, from: usize) bool {
    for (words[from..], from..) |b, i| {
        const then = if (i + 1 < words.len) words[i + 1] else 0;
        const last = if (i + 2 < words.len) words[i + 2] else 0;
        switch (b) {
            // U+0580 to U+07FF, which are Hebrew and Arabic but for a few Armenian ones, and U+0800 to U+08FF.
            0xd6...0xdf => return true,
            0xe0 => if (then < 0xa4) return true,
            // The signs: U+200F, U+202B, U+202E, U+2067 and U+2068.
            0xe2 => if ((then == 0x80 and (last == 0x8f or last == 0xab or last == 0xae)) or (then == 0x81 and (last == 0xa7 or last == 0xa8))) return true,
            // U+FB1D to U+FEFC.
            0xef => if (then >= 0xac and then <= 0xbb) return true,
            // U+10800 to U+10FFF, and U+1E800 to U+1EFFF.
            0xf0 => if ((then == 0x90 and last >= 0xa0) or (then == 0x9e and last >= 0xa0)) return true,
            else => {},
        }
    }
    return false;
}

/// The level of a line that runs as its first letter does (rules P2 and P3): 1 when that runs from the right.
/// What is between a sign that sets a part apart and its end doesn't count.
pub fn baseOf(codes: []const u21) Level {
    var deep: usize = 0;
    for (codes) |c| if (says(c, &deep)) |level| return level;
    return 0;
}

/// Whether `c` decides it, as the next character of a text: the level if it does. `deep` starts at 0.
pub fn says(c: u21, deep: *usize) ?Level {
    switch (class(c)) {
        .lri, .rli, .fsi => deep.* += 1,
        .pdi => deep.* -|= 1,
        .b => return 0,
        .l => if (deep.* == 0) return 0,
        .r, .al => if (deep.* == 0) return 1,
        else => {},
    }
    return null;
}

/// The most characters `levels` takes at once.
pub const most = 512;
const Index = u16;
const none: Index = std.math.maxInt(Index);

/// Gives each of `codes` its level, one line whose own level is `base`. At most `most` characters, and as many levels.
///
/// A sign that is never drawn (an embedding and its end) has the level of what is before it.
pub fn levels(codes: []const u21, base: Level, out: []Level) void {
    std.debug.assert(codes.len <= most and out.len == codes.len and base <= 1);
    var work: Work = undefined;
    work.run(codes, base, out);
}

const Work = struct {
    codes: []const u21,
    levels: []Level,
    base: Level,
    /// The level the signs in the text ask for, before the letters have their say.
    asked: [most]Level,
    /// The classes as they came, and as the rules change them.
    was: [most]Class,
    now: [most]Class,
    /// For a sign that sets a part apart, where that ends, and the other way round.
    pair: [most]Index,
    /// The characters of one sequence (rule X10), in order.
    seq: [most]Index,

    fn run(w: *Work, codes: []const u21, base: Level, out: []Level) void {
        w.codes = codes;
        w.levels = out;
        w.base = base;
        const n = codes.len;
        for (codes, w.was[0..n], w.now[0..n]) |c, *was, *now| {
            was.* = class(c);
            now.* = was.*;
        }
        w.pairIsolates();
        w.explicit();
        w.sequences();
        w.ends();
    }

    /// Rule BD9: which sign ends which.
    fn pairIsolates(w: *Work) void {
        const n = w.codes.len;
        @memset(w.pair[0..n], none);
        // `seq` isn't used yet: it holds the open ones.
        var open: usize = 0;
        for (w.was[0..n], 0..) |c, i| switch (c) {
            .lri, .rli, .fsi => {
                w.seq[open] = @intCast(i);
                open += 1;
            },
            .pdi => if (open > 0) {
                open -= 1;
                w.pair[i] = w.seq[open];
                w.pair[w.seq[open]] = @intCast(i);
            },
            .b => open = 0,
            else => {},
        };
    }

    /// Whether rule X9 takes it out.
    fn gone(c: Class) bool {
        return switch (c) {
            .rle, .lre, .rlo, .lro, .pdf, .bn => true,
            else => false,
        };
    }

    fn isInitiator(c: Class) bool {
        return c == .lri or c == .rli or c == .fsi;
    }

    /// Rules X1 to X8.
    fn explicit(w: *Work) void {
        const Entry = struct { level: Level, over: ?Class, isolate: bool };
        var stack: [max_depth + 2]Entry = undefined;
        stack[0] = .{ .level = w.base, .over = null, .isolate = false };
        var top: usize = 0;
        // Signs too deep to count, and those that set a part apart and did count.
        var lost_isolates: usize = 0;
        var lost: usize = 0;
        var valid: usize = 0;
        for (w.codes, 0..) |_, i| {
            const was = w.was[i];
            switch (was) {
                .rle, .lre, .rlo, .lro => {
                    w.asked[i] = stack[top].level;
                    const next = nextLevel(stack[top].level, was == .rle or was == .rlo);
                    if (next <= max_depth and lost_isolates == 0 and lost == 0) {
                        top += 1;
                        stack[top] = .{ .level = next, .over = switch (was) {
                            .rlo => .r,
                            .lro => .l,
                            else => null,
                        }, .isolate = false };
                    } else if (lost_isolates == 0) lost += 1;
                },
                .rli, .lri, .fsi => {
                    w.asked[i] = stack[top].level;
                    if (stack[top].over) |over| w.now[i] = over;
                    const right = switch (was) {
                        .rli => true,
                        .lri => false,
                        else => baseOf(w.codes[i + 1 .. if (w.pair[i] == none) w.codes.len else w.pair[i]]) == 1,
                    };
                    const next = nextLevel(stack[top].level, right);
                    if (next <= max_depth and lost_isolates == 0 and lost == 0) {
                        valid += 1;
                        top += 1;
                        stack[top] = .{ .level = next, .over = null, .isolate = true };
                    } else lost_isolates += 1;
                },
                .pdi => {
                    if (lost_isolates > 0) {
                        lost_isolates -= 1;
                    } else if (valid > 0) {
                        lost = 0;
                        while (!stack[top].isolate) top -= 1;
                        top -= 1;
                        valid -= 1;
                    }
                    w.asked[i] = stack[top].level;
                    if (stack[top].over) |over| w.now[i] = over;
                },
                .pdf => {
                    w.asked[i] = stack[top].level;
                    if (lost_isolates > 0) {} else if (lost > 0) lost -= 1 else if (!stack[top].isolate and top > 0) top -= 1;
                },
                .b => {
                    // Everything ends with the paragraph.
                    top = 0;
                    lost_isolates = 0;
                    lost = 0;
                    valid = 0;
                    w.asked[i] = w.base;
                },
                .bn => w.asked[i] = stack[top].level,
                else => {
                    w.asked[i] = stack[top].level;
                    if (stack[top].over) |over| w.now[i] = over;
                },
            }
        }
    }

    fn nextLevel(level: Level, right: bool) Level {
        return if (right) (level + 1) | 1 else (level + 2) & ~@as(Level, 1);
    }

    /// Rule X10: the parts at one level, joined over what is set apart inside them, each through the rules for
    /// letters, numbers and signs.
    fn sequences(w: *Work) void {
        const n = w.codes.len;
        var i: usize = 0;
        // The level of what was before, and whether that goes on after something set apart.
        var before: ?usize = null;
        while (i < n) : (i += 1) {
            if (gone(w.was[i])) continue;
            const starts = if (before) |b| w.asked[b] != w.asked[i] else true;
            // One that ends something set apart goes on where that began.
            if (starts and !(w.was[i] == .pdi and w.pair[i] != none)) w.sequence(i, before);
            before = i;
        }
    }

    /// The sequence that starts at `first`, whose neighbour before is `before`.
    fn sequence(w: *Work, first: usize, before: ?usize) void {
        const n = w.codes.len;
        const level = w.asked[first];
        var count: usize = 0;
        var i = first;
        // What is after its end.
        var after: ?usize = null;
        while (i < n) {
            if (gone(w.was[i])) {
                i += 1;
                continue;
            }
            if (w.asked[i] != level) {
                after = i;
                break;
            }
            w.seq[count] = @intCast(i);
            count += 1;
            var next = i + 1;
            while (next < n and gone(w.was[next])) next += 1;
            if (isInitiator(w.was[i]) and (next == n or w.asked[next] != level)) {
                // What it sets apart has no end: beside it is the line itself.
                if (w.pair[i] == none) break;
                next = w.pair[i];
            }
            i = next;
        }
        const sos = towards(@max(level, if (before) |b| w.asked[b] else w.base));
        const eos = towards(@max(level, if (after) |a| w.asked[a] else w.base));
        const seq = w.seq[0..count];
        w.weak(seq, sos);
        w.pairs(seq, sos, level);
        w.neutral(seq, sos, eos, level);
        for (seq) |at| {
            const c = w.now[at];
            // Rules I1 and I2.
            w.levels[at] = if (level & 1 == 0) switch (c) {
                .r => level + 1,
                .an, .en => level + 2,
                else => level,
            } else switch (c) {
                .l, .en, .an => level + 1,
                else => level,
            };
        }
    }

    fn towards(level: Level) Class {
        return if (level & 1 == 0) .l else .r;
    }

    /// Rules W1 to W7: numbers, and the signs and marks with them.
    fn weak(w: *Work, seq: []const Index, sos: Class) void {
        const now = &w.now;
        var last = sos;
        // W1: a mark is as the letter it is on.
        for (seq) |i| {
            if (now[i] == .nsm) now[i] = if (isInitiator(last) or last == .pdi) .on else last;
            last = now[i];
        }
        // W2 and W3: a number after an Arabic letter is an Arabic one.
        var strong = sos;
        for (seq) |i| switch (now[i]) {
            .l, .r => strong = now[i],
            .al => {
                strong = .al;
                now[i] = .r;
            },
            .en => if (strong == .al) {
                now[i] = .an;
            },
            else => {},
        };
        // W4: one sign between two numbers is part of them.
        if (seq.len > 2) for (seq[0 .. seq.len - 2], seq[1 .. seq.len - 1], seq[2..]) |a, i, b| {
            if (now[a] != now[b]) continue;
            if (now[a] == .en and (now[i] == .es or now[i] == .cs)) now[i] = .en;
            if (now[a] == .an and now[i] == .cs) now[i] = .an;
        };
        // W5 and W6: a sign of money or percent beside a number is part of it; the rest are as any sign.
        var k: usize = 0;
        while (k < seq.len) : (k += 1) switch (now[seq[k]]) {
            .et => {
                var end = k;
                while (end < seq.len and now[seq[end]] == .et) end += 1;
                const number = (k > 0 and now[seq[k - 1]] == .en) or (end < seq.len and now[seq[end]] == .en);
                for (seq[k..end]) |i| now[i] = if (number) .en else .on;
                k = end - 1;
            },
            .es, .cs => now[seq[k]] = .on,
            else => {},
        };
        // W7: a number in English text is as its letters.
        strong = sos;
        for (seq) |i| switch (now[i]) {
            .l, .r => strong = now[i],
            .en => if (strong == .l) {
                now[i] = .l;
            },
            else => {},
        };
    }

    /// A class as the rules for signs see it: numbers count as from the right.
    fn side(c: Class) ?Class {
        return switch (c) {
            .l => .l,
            .r, .en, .an => .r,
            else => null,
        };
    }

    /// Rule N0: the two of a pair of brackets go the same way.
    fn pairs(w: *Work, seq: []const Index, sos: Class, level: Level) void {
        const now = &w.now;
        // BD16: 63 open ones at most.
        var open: [63]struct { pair: u21, at: Index } = undefined;
        var depth: usize = 0;
        // Where each opening one closes, by its place in `seq`.
        var closes: [most]Index = undefined;
        @memset(closes[0..seq.len], none);
        var found = false;
        for (seq, 0..) |i, k| {
            if (now[i] != .on) continue;
            const b = bracket(w.codes[i]) orelse continue;
            if (b.opens) {
                // Too deep: none of this sequence counts, but for those already closed. (Rule BD16 stops here.)
                if (depth == open.len) break;
                open[depth] = .{ .pair = b.pair, .at = @intCast(k) };
                depth += 1;
                continue;
            }
            var d = depth;
            while (d > 0) {
                d -= 1;
                if (open[d].pair != b.pair) continue;
                closes[open[d].at] = @intCast(k);
                found = true;
                depth = d;
                break;
            }
        }
        if (!found) return;
        const own = towards(level);
        for (0..seq.len) |k| {
            if (closes[k] == none) continue;
            const end = closes[k];
            var inside: ?Class = null;
            for (seq[k + 1 .. end]) |i| {
                const s = side(now[i]) orelse continue;
                inside = s;
                if (s == own) break;
            }
            const in = inside orelse continue;
            const to = if (in == own) own else blk: {
                // Something else inside: as what is before it, if that is the same.
                var before = sos;
                var j = k;
                while (j > 0) {
                    j -= 1;
                    if (side(now[seq[j]])) |s| {
                        before = s;
                        break;
                    }
                }
                break :blk if (before == in) in else own;
            };
            for ([_]usize{ k, end }) |at| {
                now[seq[at]] = to;
                // The marks on it go with it.
                for (seq[at + 1 ..]) |i| {
                    if (w.was[i] != .nsm) break;
                    now[i] = to;
                }
            }
        }
    }

    /// Rules N1 and N2: signs and blanks go with what is on both sides of them, or with the line.
    fn neutral(w: *Work, seq: []const Index, sos: Class, eos: Class, level: Level) void {
        const now = &w.now;
        var before = sos;
        var k: usize = 0;
        while (k < seq.len) {
            if (side(now[seq[k]])) |s| {
                before = s;
                k += 1;
                continue;
            }
            var end = k;
            while (end < seq.len and side(now[seq[end]]) == null) end += 1;
            const after = if (end < seq.len) side(now[seq[end]]).? else eos;
            for (seq[k..end]) |i| now[i] = if (before == after) before else towards(level);
            k = end;
        }
    }

    /// Rule L1: blanks at the end of the line, and before a tab, are the line's own. What X9 took out goes with what
    /// is before it.
    fn ends(w: *Work) void {
        var trailing = true;
        var i = w.codes.len;
        while (i > 0) {
            i -= 1;
            switch (w.was[i]) {
                .b, .s => {
                    w.levels[i] = w.base;
                    trailing = true;
                },
                .ws, .lri, .rli, .fsi, .pdi => if (trailing) {
                    w.levels[i] = w.base;
                },
                .rle, .lre, .rlo, .lro, .pdf, .bn => {},
                else => trailing = false,
            }
        }
        var last = w.base;
        for (w.levels, w.was[0..w.codes.len]) |*l, was| {
            if (gone(was)) l.* = last else last = l.*;
        }
    }
};

/// Puts parts of a line in the order they are seen from the left (rule L2): `out[0]` is which part is leftmost. Each
/// part has one level, and they come in the order they are read.
pub fn order(of: []const Level, out: []Index) void {
    std.debug.assert(of.len == out.len and of.len <= most);
    var high: Level = 0;
    var low: Level = std.math.maxInt(Level);
    for (of, out, 0..) |l, *to, i| {
        to.* = @intCast(i);
        high = @max(high, l);
        if (l & 1 == 1) low = @min(low, l);
    }
    // `of` stays in reading order, so the level of what is at a place is asked through `out`.
    while (high >= low) : (high -= 1) {
        var i: usize = 0;
        while (i < out.len) : (i += 1) {
            if (of[out[i]] < high) continue;
            var end = i;
            while (end < out.len and of[out[end]] >= high) end += 1;
            std.mem.reverse(Index, out[i..end]);
            i = end;
        }
    }
}

test {
    _ = @import("bidi_tests.zig");
}

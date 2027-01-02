//! What was worked out before: a character's glyph and advance, the kerning between two glyphs, how wide a text is and
//! where its line ends. Finding the first two in the file means searching its tables each time, 125 ns a character in a
//! static font and 225 in a variable one, for every measure, cut, wrap and draw of the same words
//! (zui-stress, 2026-12-22). Remembered, a character takes about 5.
//!
//! One set of fixed tables serves every face in the program. They are statics: they allocate nothing
//! and cost no memory until used, and then at most 92 KB (4 more once there are emoji, and 48 once letters come
//! from other fonts than the app's). A face is
//! known by its serial number, which is never given twice, so an entry can't outlive what it was
//! worked out from: a face moved to another instance (`Fonts.vary`) gets a new number and starts again.
//!
//! Any thread may read and write. Each entry is guarded by a counter that is odd while it is being
//! written (a sequence lock): a reader that meets a writer finds nothing, a writer that meets another
//! leaves it be, and nobody waits. Both then use the font file, which gives the same answer.

const std = @import("std");
const Atomic = std.atomic.Value;

/// What stands for a face here. 0 is remembered nowhere.
pub const Serial = u32;

var given: Atomic(u64) = .init(0);

/// A number no other face has had. After four billion of them, 0.
pub fn serial() Serial {
    return std.math.cast(Serial, given.fetchAdd(1, .monotonic) + 1) orelse 0;
}

/// A table of `slots` (a power of two) answers, each in one of the two places its key goes to. With only one, two answers a
/// page needs could push each other out in every frame, and each was looked up in the font again every time.
fn Table(comptime V: type, comptime slots: usize) type {
    return struct {
        const Self = @This();
        const Entry = struct {
            /// 0 when the entry has never been written.
            key: Atomic(u64) = .init(0),
            value: Atomic(V) = .init(0),
            /// Odd while the entry is being written.
            turn: Atomic(u32) = .init(0),

            inline fn read(e: *Entry, key: u64) ?V {
                const turn = e.turn.load(.acquire);
                // Each of these loads comes after the one before it. Whoever sees a new key or value
                // sees the turn that was taken to write it.
                const found = e.key.load(.acquire);
                const value = e.value.load(.acquire);
                if (found != key or turn & 1 != 0 or e.turn.load(.monotonic) != turn) return null;
                return value;
            }
        };
        entries: [slots]Entry = @splat(.{}),

        inline fn at(key: u64) usize {
            const shift = comptime @as(u7, 64) - std.math.log2_int(usize, slots);
            return @intCast((key *% 0x9E3779B97F4A7C15) >> shift);
        }

        /// The answer for `key`, if it is in the first of its places. Short, as it is inlined where text is measured.
        inline fn get(t: *Self, key: u64) ?V {
            return t.entries[at(key)].read(key);
        }

        /// The answer from its other place, for before the font is asked.
        fn getOther(t: *Self, key: u64) ?V {
            return t.entries[at(key) ^ 1].read(key);
        }

        fn put(t: *Self, key: u64, value: V) void {
            const i = at(key);
            const one = &t.entries[i];
            const two = &t.entries[i ^ 1];
            // The one written less often, so they take turns.
            const e = if (one.key.load(.monotonic) == key or one.turn.load(.monotonic) <= two.turn.load(.monotonic)) one else two;
            const turn = e.turn.load(.monotonic);
            if (turn & 1 != 0 or e.turn.cmpxchgStrong(turn, turn +% 1, .acquire, .monotonic) != null) return;
            e.key.store(key, .release);
            e.value.store(value, .release);
            e.turn.store(turn +% 2, .release);
        }
    };
}

/// A character's glyph and that glyph's advance in font units.
pub const Letter = struct { glyph: u16, advance: f32 };

var letters: Table(u64, 512) = .{};
var sequences: Table(u32, 256) = .{};
var texts: Table(u32, 1024) = .{};
var pairs: Table(u32, 4096) = .{};
// A page of Chinese has some thousand different characters.
var others: Table(u64, 2048) = .{};

/// Set in the key of a character its face has no glyph for: `letter` never finds those.
const lacking: u64 = 1 << 31;

/// The glyph and advance of `code` in the face `face`, if known and in the first place it may be in. Never glyph 0:
/// that is what `lacks` is for.
pub inline fn letter(face: Serial, code: u21) ?Letter {
    const v = letters.get(@as(u64, face) << 32 | code) orelse return null;
    return .{ .glyph = @truncate(v >> 32), .advance = @bitCast(@as(u32, @truncate(v))) };
}

/// The same from the second place such an answer may be in. Look there before asking the font.
pub fn letterElsewhere(face: Serial, code: u21) ?Letter {
    const v = letters.getOther(@as(u64, face) << 32 | code) orelse return null;
    return .{ .glyph = @truncate(v >> 32), .advance = @bitCast(@as(u32, @truncate(v))) };
}

/// Glyph 0 and its advance, if it is known that the face has none for `code`.
pub fn lacks(face: Serial, code: u21) ?Letter {
    const key = @as(u64, face) << 32 | lacking | code;
    const v = letters.get(key) orelse letters.getOther(key) orelse return null;
    return .{ .glyph = 0, .advance = @bitCast(@as(u32, @truncate(v))) };
}

/// Remembers `letter`, or `lacks` for glyph 0.
pub fn putLetter(face: Serial, code: u21, l: Letter) void {
    if (face != 0) letters.put(@as(u64, face) << 32 | @as(u64, if (l.glyph == 0) lacking else 0) | code, @as(u64, l.glyph) << 32 | @as(u32, @bitCast(l.advance)));
}

/// What is asked about some words: how wide they are, where their first line ends, or how wide their widest word is.
/// `run` is one more style in words of several, whose key so far is `said` (`runs.Mixed`).
pub const Kind = enum(u8) { width, line, word, run };

/// What an answer about words is remembered under: the words and all it depends on. `kind` and `limit` tell the questions apart.
pub fn wordsKey(face: Serial, size: f32, spacing: f32, tabular: bool, kind: Kind, limit: f32, said: []const u8) u64 {
    // Folded by hand and not hashed, which took as long as hashing a short word.
    const look = @as(u64, @as(u32, @bitCast(size))) << 32 | face;
    const room = @as(u64, @as(u32, @bitCast(limit))) << 32 | @as(u32, @bitCast(spacing));
    const asked = @as(u64, @backingInt(kind)) << 1 | @intFromBool(tabular);
    return std.hash.Wyhash.hash(fold(fold(look, room), asked), said) | 1;
}

/// Two numbers as one, in which every bit of both counts.
inline fn fold(a: u64, b: u64) u64 {
    const both = @as(u128, a ^ 0xa0761d6478bd642f) * (b ^ 0xe7037ed1a0b428db);
    return @as(u64, @truncate(both)) ^ @as(u64, @truncate(both >> 64));
}

/// The answer: a width in logical pixels (its bits), or where a line ends, if known. `key` is a `wordsKey`.
pub inline fn words(key: u64) ?u32 {
    return texts.get(key) orelse texts.getOther(key);
}

/// Remembers `words`. Only what depends on nothing but the face may be: another font may come or go.
pub fn putWords(key: u64, value: u32) void {
    texts.put(key, value);
}

/// What a run of characters that may be one emoji stands for, if known. `key` is a hash of the font's
/// number and the characters, not 0.
pub inline fn sequence(key: u64) ?u32 {
    return sequences.get(key) orelse sequences.getOther(key);
}

/// Remembers `sequence`.
pub fn putSequence(key: u64, value: u32) void {
    sequences.put(key, value);
}

/// Which other font has a character (others.zig), if known. `key` stands for the character, and isn't 0.
pub inline fn other(key: u64) ?u64 {
    return others.get(key) orelse others.getOther(key);
}

/// Remembers `other`.
pub fn putOther(key: u64, value: u64) void {
    others.put(key, value);
}

fn pairKey(face: Serial, left: u16, right: u16) u64 {
    return @as(u64, face) << 32 | @as(u32, left) << 16 | right;
}

/// The kerning between two glyphs of the face `face`, in font units, if known and in the first place it may be in.
pub inline fn pair(face: Serial, left: u16, right: u16) ?f32 {
    return @bitCast(pairs.get(pairKey(face, left, right)) orelse return null);
}

/// The same from the second place such an answer may be in. Look there before asking the font.
pub fn pairElsewhere(face: Serial, left: u16, right: u16) ?f32 {
    return @bitCast(pairs.getOther(pairKey(face, left, right)) orelse return null);
}

/// Remembers `pair`.
pub fn putPair(face: Serial, left: u16, right: u16, kerning: f32) void {
    if (face != 0) pairs.put(pairKey(face, left, right), @bitCast(kerning));
}

const testing = std.testing;

test "nothing is remembered for number 0" {
    putLetter(0, 'a', .{ .glyph = 7, .advance = 8 });
    putPair(0, 1, 2, 3);
    try testing.expect(letter(0, 'a') == null and pair(0, 1, 2) == null);
}

test "every look, room and question has a key of its own" {
    var seen: std.AutoHashMapUnmanaged(u64, void) = .empty;
    defer seen.deinit(testing.allocator);
    var asked: usize = 0;
    for (1..9) |face| for ([_]f32{ 0, 11, 12, 12.5, 13, 14, 96 }) |size| for ([_]f32{ 0, -0.3, 0.3, 1 }) |spacing| for ([_]bool{ false, true }) |tabular|
        for (std.enums.values(Kind)) |kind| for ([_]f32{ 0, 1, 200, 200.5, 4000 }) |limit| for ([_][]const u8{ "", "a", "one more word" }) |said| {
            try seen.put(testing.allocator, wordsKey(@intCast(face), size, spacing, tabular, kind, limit, said), {});
            asked += 1;
        };
    try testing.expectEqual(asked, seen.count());
}

test "threads that write and read the same entries never get a mixed answer" {
    const T = Table(u64, 4);
    const Job = struct {
        fn run(t: *T, wrong: *Atomic(u32), found: *Atomic(u32), seed: u64) void {
            var key = seed;
            for (0..60_000) |_| {
                key = key *% 6364136223846793005 +% 1442695040888963407;
                const k = (key >> 60) + 1;
                if (key >> 40 & 1 == 0) {
                    t.put(k, k *% 0x0123456789abcdef);
                } else if (t.get(k)) |v| {
                    _ = found.fetchAdd(1, .monotonic);
                    if (v != k *% 0x0123456789abcdef) _ = wrong.fetchAdd(1, .monotonic);
                }
            }
        }
    };
    var table: T = .{};
    var wrong: Atomic(u32) = .init(0);
    var found: Atomic(u32) = .init(0);
    var threads: [3]std.Thread = undefined;
    for (&threads, 1..) |*t, i| t.* = try std.Thread.spawn(.{}, Job.run, .{ &table, &wrong, &found, i });
    Job.run(&table, &wrong, &found, 99);
    for (threads) |t| t.join();
    try testing.expectEqual(0, wrong.load(.monotonic));
    try testing.expect(found.load(.monotonic) > 1000);
}

test "the tables are as small as the top of this file says" {
    try testing.expect(@sizeOf(@TypeOf(letters)) + @sizeOf(@TypeOf(pairs)) <= 78 * 1024);
    try testing.expect(@sizeOf(@TypeOf(sequences)) <= 6 * 1024);
    try testing.expect(@sizeOf(@TypeOf(others)) <= 48 * 1024);
}

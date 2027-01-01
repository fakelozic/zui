//! Words whose letters change with their neighbours: Arabic, which joins them, Hindi, which puts some before the one
//! they follow, and every other script that needs the same. HarfBuzz does it, the library GTK, Qt and the browsers
//! use. It is loaded at run time, when the first such word is to be laid out: a program that only shows English never
//! opens it, and nothing is needed to build. Without it (`why` says so) each letter is as the font has it, unjoined.
//!
//! **A word at a time.** What is asked for here is one word (`scan`): letters of one script, without the blank beside
//! them, in the first font that has them. So the width of a line is the sum of its words, which makes cutting and
//! wrapping as simple as for English, and a word is laid out once and then remembered, whatever line it is in. The size
//! doesn't matter: everything here is in font units.
//!
//! **What it costs.** Nothing until the first such word. Then HarfBuzz itself, and up to 100 KB here for the words
//! that were seen last, in fixed tables. Any thread may ask; one at a time is answered.

const std = @import("std");
const builtin = @import("builtin");
const os = @import("os");
const bidi = @import("bidi.zig");
const chars_mod = @import("chars.zig");
const face_mod = @import("face.zig");
const others_mod = @import("others.zig");
const read = @import("bytes.zig");
const unicode = @import("unicode.zig");

const Face = face_mod.Face;
const Others = others_mod.Others;

/// The library's file name.
pub const soname = "libharfbuzz.so.0";

const Blob = opaque {};
const HbFace = opaque {};
const HbFont = opaque {};
const Buffer = opaque {};
const Info = extern struct { codepoint: u32, mask: u32, cluster: u32, _: [2]u32 };
const Position = extern struct { x_advance: i32, y_advance: i32, x_offset: i32, y_offset: i32, _: u32 };

/// The functions zui needs, by their C names: all there since HarfBuzz 1.4.2 (2017).
pub const Api = struct {
    hb_blob_create: *const fn (data: [*]const u8, length: c_uint, mode: c_int, user: ?*anyopaque, destroy: ?*const anyopaque) callconv(.c) *Blob,
    hb_blob_destroy: *const fn (blob: *Blob) callconv(.c) void,
    hb_face_create: *const fn (blob: *Blob, index: c_uint) callconv(.c) *HbFace,
    hb_face_destroy: *const fn (face: *HbFace) callconv(.c) void,
    hb_font_create: *const fn (face: *HbFace) callconv(.c) *HbFont,
    hb_font_destroy: *const fn (font: *HbFont) callconv(.c) void,
    hb_font_set_scale: *const fn (font: *HbFont, x: c_int, y: c_int) callconv(.c) void,
    hb_font_set_var_coords_normalized: *const fn (font: *HbFont, coords: [*]const c_int, count: c_uint) callconv(.c) void,
    hb_ot_font_set_funcs: *const fn (font: *HbFont) callconv(.c) void,
    hb_buffer_create: *const fn () callconv(.c) *Buffer,
    hb_buffer_clear_contents: *const fn (buffer: *Buffer) callconv(.c) void,
    hb_buffer_add_utf8: *const fn (buffer: *Buffer, text: [*]const u8, text_length: c_int, item_offset: c_uint, item_length: c_int) callconv(.c) void,
    hb_buffer_set_direction: *const fn (buffer: *Buffer, direction: c_int) callconv(.c) void,
    hb_buffer_guess_segment_properties: *const fn (buffer: *Buffer) callconv(.c) void,
    hb_buffer_get_glyph_infos: *const fn (buffer: *Buffer, count: *c_uint) callconv(.c) ?[*]const Info,
    hb_buffer_get_glyph_positions: *const fn (buffer: *Buffer, count: *c_uint) callconv(.c) ?[*]const Position,
    hb_shape: *const fn (font: *HbFont, buffer: *Buffer, features: ?*const anyopaque, count: c_uint) callconv(.c) void,
};

/// The library, loaded on first use; a failure is remembered.
pub const Library = os.load.Library(Api, soname);

const read_only = 1;
const left_to_right = 4;
const right_to_left = 5;
/// HarfBuzz counts in whole numbers: in these parts of a font unit.
const parts = 64;

/// Why letters aren't joined, copied into `buf`: what the loader said. Empty when they are, or no word asked yet.
pub fn why(buf: []u8) []const u8 {
    return Library.failure(buf);
}

// ── Which characters ────────────────────────────────────────────────────────────────────────

/// Characters of one script, as far as laying out words goes.
const Script = struct {
    first: u21,
    last: u21,
    /// What tells it from others. Several ranges can be one script.
    id: u16,
    rtl: bool = false,
    /// Its letters touch, so no space is put between them.
    joined: bool = false,
};

const arabic = 0x600;
const devanagari = 0x900;
const myanmar = 0x1000;
const khmer = 0x1780;
const meetei = 0xabc0;

/// Every script whose words come here, in order.
const scripts = [_]Script{
    .{ .first = 0x590, .last = 0x5ff, .id = 0x590, .rtl = true }, // Hebrew
    .{ .first = 0x600, .last = 0x6ff, .id = arabic, .rtl = true, .joined = true },
    .{ .first = 0x700, .last = 0x74f, .id = 0x700, .rtl = true, .joined = true }, // Syriac
    .{ .first = 0x750, .last = 0x77f, .id = arabic, .rtl = true, .joined = true },
    .{ .first = 0x780, .last = 0x7bf, .id = 0x780, .rtl = true }, // Thaana
    .{ .first = 0x7c0, .last = 0x7ff, .id = 0x7c0, .rtl = true, .joined = true }, // N'Ko
    .{ .first = 0x800, .last = 0x83f, .id = 0x800, .rtl = true }, // Samaritan
    .{ .first = 0x840, .last = 0x85f, .id = 0x840, .rtl = true, .joined = true }, // Mandaic
    .{ .first = 0x860, .last = 0x86f, .id = 0x700, .rtl = true, .joined = true },
    .{ .first = 0x870, .last = 0x8ff, .id = arabic, .rtl = true, .joined = true },
    .{ .first = 0x900, .last = 0x97f, .id = devanagari, .joined = true }, // Hindi, Marathi, Nepali
    .{ .first = 0x980, .last = 0x9ff, .id = 0x980, .joined = true }, // Bengali
    .{ .first = 0xa00, .last = 0xa7f, .id = 0xa00, .joined = true }, // Punjabi
    .{ .first = 0xa80, .last = 0xaff, .id = 0xa80 }, // Gujarati
    .{ .first = 0xb00, .last = 0xb7f, .id = 0xb00 }, // Odia
    .{ .first = 0xb80, .last = 0xbff, .id = 0xb80 }, // Tamil
    .{ .first = 0xc00, .last = 0xc7f, .id = 0xc00 }, // Telugu
    .{ .first = 0xc80, .last = 0xcff, .id = 0xc80 }, // Kannada
    .{ .first = 0xd00, .last = 0xd7f, .id = 0xd00 }, // Malayalam
    .{ .first = 0xd80, .last = 0xdff, .id = 0xd80 }, // Sinhala
    .{ .first = 0xe00, .last = 0xe7f, .id = 0xe00 }, // Thai
    .{ .first = 0xe80, .last = 0xeff, .id = 0xe80 }, // Lao
    .{ .first = 0xf00, .last = 0xfff, .id = 0xf00 }, // Tibetan
    .{ .first = 0x1000, .last = 0x109f, .id = myanmar },
    .{ .first = 0x1700, .last = 0x171f, .id = 0x1700 },
    .{ .first = 0x1720, .last = 0x173f, .id = 0x1720 },
    .{ .first = 0x1740, .last = 0x175f, .id = 0x1740 },
    .{ .first = 0x1760, .last = 0x177f, .id = 0x1760 },
    .{ .first = 0x1780, .last = 0x17ff, .id = khmer },
    .{ .first = 0x1800, .last = 0x18af, .id = 0x1800, .joined = true }, // Mongolian
    .{ .first = 0x1900, .last = 0x194f, .id = 0x1900 },
    .{ .first = 0x1950, .last = 0x197f, .id = 0x1950 },
    .{ .first = 0x1980, .last = 0x19df, .id = 0x1980 },
    .{ .first = 0x1a00, .last = 0x1a1f, .id = 0x1a00 },
    .{ .first = 0x1a20, .last = 0x1aaf, .id = 0x1a20 },
    .{ .first = 0x1b00, .last = 0x1b7f, .id = 0x1b00 },
    .{ .first = 0x1b80, .last = 0x1bbf, .id = 0x1b80 },
    .{ .first = 0x1bc0, .last = 0x1bff, .id = 0x1bc0 },
    .{ .first = 0x1c00, .last = 0x1c4f, .id = 0x1c00 },
    .{ .first = 0x1cc0, .last = 0x1ccf, .id = 0x1b80 },
    .{ .first = 0xa800, .last = 0xa82f, .id = 0xa800 },
    .{ .first = 0xa840, .last = 0xa87f, .id = 0xa840, .joined = true },
    .{ .first = 0xa880, .last = 0xa8df, .id = 0xa880 },
    .{ .first = 0xa8e0, .last = 0xa8ff, .id = devanagari, .joined = true },
    .{ .first = 0xa900, .last = 0xa92f, .id = 0xa900 },
    .{ .first = 0xa930, .last = 0xa95f, .id = 0xa930 },
    .{ .first = 0xa980, .last = 0xa9df, .id = 0xa980 },
    .{ .first = 0xa9e0, .last = 0xa9ff, .id = myanmar },
    .{ .first = 0xaa00, .last = 0xaa5f, .id = 0xaa00 },
    .{ .first = 0xaa60, .last = 0xaa7f, .id = myanmar },
    .{ .first = 0xaa80, .last = 0xaadf, .id = 0xaa80 },
    .{ .first = 0xaae0, .last = 0xaaff, .id = meetei },
    .{ .first = 0xabc0, .last = 0xabff, .id = meetei },
    .{ .first = 0xfb1d, .last = 0xfb4f, .id = 0x590, .rtl = true },
    .{ .first = 0xfb50, .last = 0xfdff, .id = arabic, .rtl = true, .joined = true },
    .{ .first = 0xfe70, .last = 0xfefe, .id = arabic, .rtl = true, .joined = true },
};

/// Whether `c` is laid out here, and with which others. Null for the letters of Europe, China, Japan and Korea, for
/// signs and for blanks.
fn scriptOf(c: u21) ?Script {
    if (c > 0xffff) {
        // Scripts of the past, and a few of today (Chakma, Adlam): a block of 128 for each.
        const rtl = (c >= 0x10800 and c < 0x11000) or (c >= 0x1e800 and c < 0x1f000);
        if (!rtl and (c < 0x11000 or c >= 0x12000)) return null;
        return .{ .first = c, .last = c, .id = @intCast(0x8000 | (c >> 7)), .rtl = rtl, .joined = rtl };
    }
    var lo: usize = 0;
    var hi: usize = scripts.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        const s = &scripts[mid];
        if (c < s.first) hi = mid else if (c > s.last) lo = mid + 1 else return s.*;
    }
    return null;
}

/// Whether a word that starts with `c` is laid out here. Quick for what most text is.
pub inline fn needs(c: u21) bool {
    if (c < 0x590) return false;
    // Chinese, Japanese and Korean, and the signs before them.
    if (c >= 0x1d00 and c < 0xa800) return false;
    if (c >= 0xac00 and c < 0xfb1d) return false;
    return scriptOf(c) != null;
}

/// What goes with any script: marks, and the signs that join and part.
fn follows(c: u21) bool {
    return switch (c) {
        0x300...0x36f, 0x1ab0...0x1aff, 0x1cd0...0x1cff, 0x1dc0...0x1dff, 0x200c, 0x200d, 0x20d0...0x20ff, 0xfe00...0xfe0f, 0xfe20...0xfe2f => true,
        else => false,
    };
}

/// A part of a word that runs one way, whatever line it is in.
const Part = enum { letters, number, sign };

fn partOf(c: u21, rtl: bool) Part {
    if (!rtl) return .letters;
    return switch (bidi.class(c)) {
        .r, .al, .nsm, .bn => .letters,
        .an, .en => .number,
        else => .sign,
    };
}

/// The most characters laid out together: more than any word has. One without blanks goes in pieces, which still join.
const most_chars = 48;
/// How many characters HarfBuzz looks at on either side of a piece.
const most_beside = 5;

/// A word found in a text, and what touches it where it is only a piece of one.
pub const Word = struct {
    /// Bytes from the word's start.
    len: u32,
    rtl: bool,
    joined: bool,
    /// Bytes before and after that belong to the same word.
    before: u32,
    after: u32,
};

/// Whether `c` belongs in a word of `script` and `part`.
inline fn same(c: u21, script: *const Script, part: Part) bool {
    if (c < 0x300) return false;
    const its = if (c >= script.first and c <= script.last) script.* else blk: {
        if (follows(c)) return true;
        break :blk scriptOf(c) orelse return false;
    };
    if (its.id != script.id) return false;
    if (!its.rtl) return true;
    // A mark goes with what it is on.
    const p = partOf(c, true);
    return (p == part and p != .sign) or (part != .letters and bidi.class(c) == .nsm);
}

/// The word of `text` that starts at `start`, if it is one that is laid out here. Of any other script, a letter with marks.
pub fn scan(text: []const u8, start: usize) ?Word {
    var chars: chars_mod.Chars = .{ .bytes = text, .at = start };
    const first = chars.next() orelse return null;
    const script = scriptOf(first.code) orelse return marked(text, start, first.end);
    const part = partOf(first.code, script.rtl);
    var n: usize = 1;
    var end = first.end;
    var after: usize = 0;
    while (chars.next()) |c| {
        // A mark of another script still goes with the letter it is on. Nothing below U+0300 is one.
        if (!same(c.code, &script, part) and (c.code < 0x300 or ends(text, start, c.end))) break;
        n += 1;
        if (n > most_chars) {
            end = pieceEnd(text, start, end);
            var beside: chars_mod.Chars = .{ .bytes = text, .at = end };
            for (0..most_beside) |_| {
                const next = beside.next() orelse break;
                if (!same(next.code, &script, part)) break;
                after = next.end - end;
            }
            break;
        }
        end = c.end;
    }
    return .{
        .len = @intCast(end - start),
        .rtl = script.rtl and part != .number,
        .joined = script.joined,
        .before = if (script.joined and start > 0 and text[start - 1] >= 0x80) @intCast(touching(text, start, &script, part)) else 0,
        .after = @intCast(after),
    };
}

/// The letter that ends at `end`, of a script that isn't laid out here, and its marks. Null without any.
fn marked(text: []const u8, start: usize, end: usize) ?Word {
    var chars: chars_mod.Chars = .{ .bytes = text, .at = end };
    var to = end;
    for (1..most_chars) |_| {
        const c = chars.next() orelse break;
        if (!follows(c.code)) break;
        to = c.end;
    }
    if (to == end) return null;
    return .{ .len = @intCast(to - start), .rtl = false, .joined = false, .before = 0, .after = 0 };
}

/// Whether the last character before `to` starts something new to a reader, in a word that starts at `start`.
noinline fn ends(text: []const u8, start: usize, to: usize) bool {
    var breaker: unicode.Breaker = .{};
    var chars: chars_mod.Chars = .{ .bytes = text[0..to], .at = start };
    var last = true;
    while (chars.next()) |c| last = breaker.next(c.code);
    return last;
}

/// Where a piece of a long word ends, `to` at most: after a whole character, or there if one has more marks than there
/// is room.
noinline fn pieceEnd(text: []const u8, start: usize, to: usize) usize {
    var breaker: unicode.Breaker = .{};
    var chars: chars_mod.Chars = .{ .bytes = text, .at = start };
    var whole = start;
    while (chars.next()) |c| {
        if (breaker.next(c.code)) whole = c.start;
        if (c.start >= to) break;
    }
    return if (whole > start) whole else to;
}

/// How many bytes before `start` belong to the same word.
fn touching(text: []const u8, start: usize, script: *const Script, part: Part) usize {
    var at = start;
    for (0..most_beside) |_| {
        if (at == 0) break;
        var from = at - 1;
        while (from > 0 and at - from < 4 and text[from] & 0xc0 == 0x80) from -= 1;
        var chars: chars_mod.Chars = .{ .bytes = text, .at = from };
        const c = chars.next().?;
        // Bad bytes, or another word.
        if (c.end != at or !same(c.code, script, part)) break;
        at = from;
    }
    return start - at;
}

// ── What a word is laid out as ──────────────────────────────────────────────────────────────

/// A glyph of a word. They come in the order the word is read, those of one character (or of several drawn as one)
/// together, from the left.
pub const Glyph = extern struct {
    id: u16,
    /// The bytes of the word it stands for, which all glyphs of those bytes share.
    start: u16,
    end: u16,
    /// The first and the last glyph of those bytes.
    first: bool,
    last: bool,
    /// Where it goes, from the left of its bytes' place and up from the baseline. Font units.
    x: f32,
    y: f32,
    /// How wide the place of its bytes is.
    advance: f32,
};

/// What `Placed.other` is for a glyph of the app's own font that is laid out here.
pub const own: u8 = 255;

/// A word laid out.
pub const Laid = struct {
    key: u64,
    /// The bytes it stands for: fewer than the word when its next character is of another font.
    len: u32,
    glyphs: u32,
    /// Which font, as in `Placed.other`.
    other: u8,
    joined: bool,
};

const Entry = struct {
    /// 0 when never written.
    key: u64 = 0,
    /// Where its glyphs start, counted over everything ever written.
    at: u64 = 0,
    len: u16 = 0,
    count: u16 = 0,
    other: u8 = 0,
};

/// Each word is in one of two places. Powers of two.
const most_words = 1024;
const most_glyphs = 4096;
/// The most glyphs of one word.
const most_of_one = 256;

var lock: os.Mutex = .{};
var entries: [most_words]Entry = @splat(.{});
var glyphs: [most_glyphs]Glyph = undefined;
/// How many glyphs were ever written: they go round in `glyphs`.
var written: u64 = 0;
var buffer: ?*Buffer = null;
var fonts: [6]struct { serial: u32 = 0, font: ?*HbFont = null, used: u64 = 0 } = @splat(.{});
var turn: u64 = 0;
/// Words laid out so far, and whether to do as if HarfBuzz weren't there: for tests.
pub var laid_in_tests: if (builtin.is_test) usize else void = if (builtin.is_test) 0 else {};
/// For tests: as on a computer without HarfBuzz.
pub var absent_in_tests: if (builtin.is_test) bool else void = if (builtin.is_test) false else {};

/// What a word is asked for with. The fonts are those of `Fonts`.
pub const Ask = struct { face: *const Face, others: ?*Others, text: []const u8, start: usize };

/// What a word is found again by. Its length is in it as it is: two words made to have the same hash are at worst drawn
/// as each other, and never reach past the end of the text.
fn keyOf(a: *const Ask, w: *const Word) u64 {
    comptime std.debug.assert(most_chars * 4 <= 0xff);
    const number: u64 = if (a.others) |o| o.numbered() else 0;
    var h: std.hash.Wyhash = .init(number << 32 | a.face.serial);
    h.update(&.{ @intCast(w.before), @intCast(w.after) });
    h.update(a.text[a.start - w.before .. a.start + w.len + w.after]);
    return h.final() & ~@as(u64, 0xff) | w.len;
}

/// The word that starts at `a.start`, laid out, and its first glyphs in `out`, as many as there are and have room. Null when it
/// isn't one for here (`scan`), or no font has it.
pub fn word(a: *const Ask, out: []Glyph) ?Laid {
    const w = scan(a.text, a.start) orelse return null;
    const key = keyOf(a, &w);
    const e = take(a, &w, key, 0, out) orelse return null;
    return .{ .key = key, .len = e.len, .glyphs = e.count, .other = e.other, .joined = w.joined };
}

/// The glyphs from `from` on of a word that `word` gave for the same `a`.
pub fn more(a: *const Ask, laid: *const Laid, from: u32, out: []Glyph) void {
    // Meanwhile others may have taken its place. Laid out again it is the same.
    _ = take(a, &scan(a.text, a.start).?, laid.key, from, out).?;
}

/// Finds the word, or lays it out, and copies its glyphs: the lock is taken once for all of them.
fn take(a: *const Ask, w: *const Word, key: u64, from: u32, out: []Glyph) ?Entry {
    {
        lock.lock();
        defer lock.unlock();
        if (find(key)) |e| return copied(e, from, out);
    }
    // Looking for a font may take a program's answer, and nobody else should wait for that.
    const chosen = choose(a, a.text[a.start..][0..w.len]) orelse return null;
    lock.lock();
    defer lock.unlock();
    return copied(find(key) orelse lay(a, w, key, chosen), from, out);
}

fn copied(e: *const Entry, from: u32, out: []Glyph) Entry {
    for (out[0..@min(out.len, e.count - from)], e.at + from..) |*g, at| g.* = glyphs[@intCast(at % most_glyphs)];
    return e.*;
}

fn places(key: u64) [2]*Entry {
    const i: usize = @intCast(key >> comptime (64 - @as(u7, std.math.log2_int(usize, most_words))));
    return .{ &entries[i], &entries[i ^ 1] };
}

fn find(key: u64) ?*const Entry {
    for (places(key)) |e| {
        if (e.key == key and written - e.at <= most_glyphs) return e;
    }
    return null;
}

/// Lays the word out in the font chosen for it and remembers it. Called with the lock.
fn lay(a: *const Ask, w: *const Word, key: u64, chosen: Chosen) *const Entry {
    const text = a.text[a.start..][0..w.len];
    const other, const face, const len = chosen;
    var made: [most_of_one]Glyph = undefined;
    const got = shaped(a, w, face, len, &made) orelse plain(face, text[0..len], &made);
    if (builtin.is_test) laid_in_tests += 1;
    const two = places(key);
    const e = if (two[0].key == key or two[0].at <= two[1].at) two[0] else two[1];
    e.* = .{ .key = key, .at = written, .len = @intCast(len), .count = @intCast(got.len), .other = other };
    for (got) |g| {
        glyphs[@intCast(written % most_glyphs)] = g;
        written += 1;
    }
    return e;
}

/// Which font it is (`Laid.other`), its face, and how many bytes it has.
const Chosen = struct { u8, *const Face, usize };

/// The font for `text`, and how much of it that font has. The app's own first. What a reader sees as one character is
/// never of two.
fn choose(a: *const Ask, text: []const u8) ?Chosen {
    var codes: [8]u21 = undefined;
    var at: usize = 0;
    const first = cluster(text, &at, &codes);
    if (first.len == 0) return null;
    const other: u8, const face: *const Face = if (has(a.face, first))
        .{ own, a.face }
    else blk: {
        if (a.others) |others| if (others.find(a.face, first) orelse others.find(a.face, first[0..1])) |found|
            break :blk .{ found.slot, others.face(found.slot) };
        if (has(a.face, first[0..1])) break :blk .{ own, a.face };
        return null;
    };
    while (at < text.len) {
        var next = at;
        if (!has(face, cluster(text, &next, &codes))) break;
        at = next;
    }
    return .{ other, face, at };
}

/// The characters of the cluster at `at` that are drawn, and `at` past it.
fn cluster(text: []const u8, at: *usize, codes: []u21) []const u21 {
    var n: usize = 0;
    var breaker: unicode.Breaker = .{};
    var chars: chars_mod.Chars = .{ .bytes = text, .at = at.* };
    while (chars.next()) |c| {
        if (breaker.next(c.code) and c.start != at.*) {
            at.* = c.start;
            return codes[0..n];
        }
        if (n == codes.len or unicode.ignorable(c.code)) continue;
        codes[n] = c.code;
        n += 1;
    }
    at.* = text.len;
    return codes[0..n];
}

fn has(face: *const Face, codes: []const u21) bool {
    for (codes) |c| if (face.letter(c).glyph == 0) return false;
    return true;
}

fn shaped(a: *const Ask, w: *const Word, face: *const Face, len: usize, out: *[most_of_one]Glyph) ?[]Glyph {
    if (builtin.is_test) if (absent_in_tests) return null;
    const hb = Library.get() catch return null;
    const font = fontOf(hb, face) orelse return null;
    const buf = buffer orelse blk: {
        buffer = hb.hb_buffer_create();
        break :blk buffer.?;
    };
    hb.hb_buffer_clear_contents(buf);
    const from = a.start - w.before;
    // Also what follows in the same word and is of another font, as the last letter joins to it.
    const to = a.start + w.len + w.after;
    hb.hb_buffer_add_utf8(buf, a.text[from..].ptr, @intCast(to - from), @intCast(w.before), @intCast(len));
    hb.hb_buffer_set_direction(buf, if (w.rtl) right_to_left else left_to_right);
    hb.hb_buffer_guess_segment_properties(buf);
    hb.hb_shape(font, buf, null, 0);
    var count: c_uint = 0;
    const infos = (hb.hb_buffer_get_glyph_infos(buf, &count) orelse return null)[0..count];
    const positions = (hb.hb_buffer_get_glyph_positions(buf, &count) orelse return null)[0..count];
    if (count == 0 or count > out.len or positions.len != infos.len) return null;
    // From the left, the glyphs of the same bytes beside each other. Out they go in the order of the bytes.
    var n: usize = 0;
    var left: usize = 0;
    var right: usize = count;
    // Where the bytes of the ones done end.
    var done: usize = 0;
    while (left < right) {
        var lo = left;
        var hi = right;
        if (w.rtl) {
            lo = right - 1;
            while (lo > left and infos[lo - 1].cluster == infos[right - 1].cluster) lo -= 1;
            right = lo;
        } else {
            hi = left + 1;
            while (hi < right and infos[hi].cluster == infos[left].cluster) hi += 1;
            left = hi;
        }
        const end = if (left == right) len else std.math.sub(usize, infos[if (w.rtl) right - 1 else left].cluster, w.before) catch return null;
        // HarfBuzz keeps them in order. What it would say otherwise isn't believed.
        if (end <= done or end > len) return null;
        var x: f32 = 0;
        for (infos[lo..hi], positions[lo..hi], lo..) |info, p, i| {
            out[n] = .{
                .id = std.math.cast(u16, info.codepoint) orelse return null,
                .start = @intCast(done),
                .end = @intCast(end),
                .first = i == lo,
                .last = i == hi - 1,
                .x = x + units(p.x_offset),
                .y = units(p.y_offset),
                .advance = 0,
            };
            x += units(p.x_advance);
            n += 1;
        }
        for (out[n - (hi - lo) .. n]) |*g| g.advance = x;
        done = end;
    }
    return out[0..n];
}

fn units(v: i32) f32 {
    return @as(f32, @floatFromInt(v)) / parts;
}

/// The face for HarfBuzz. A few are kept: it takes time to get to know one.
fn fontOf(hb: *const Api, face: *const Face) ?*HbFont {
    turn += 1;
    var oldest: usize = 0;
    for (&fonts, 0..) |*f, i| {
        if (f.font != null and f.serial == face.serial and face.serial != 0) {
            f.used = turn;
            return f.font;
        }
        if (f.used < fonts[oldest].used) oldest = i;
    }
    const data = face.font.data;
    const index: c_uint = for (0..64) |i| {
        if ((read.faceAt(data, @intCast(i)) catch return null) == face.font.face) break @intCast(i);
    } else return null;
    const blob = hb.hb_blob_create(data.ptr, std.math.cast(c_uint, data.len) orelse return null, read_only, null, null);
    defer hb.hb_blob_destroy(blob);
    const its = hb.hb_face_create(blob, index);
    defer hb.hb_face_destroy(its);
    const font = hb.hb_font_create(its);
    hb.hb_ot_font_set_funcs(font);
    const scale: c_int = @intFromFloat(face.font.units_per_em * parts);
    hb.hb_font_set_scale(font, scale, scale);
    if (face.font.variation) |*v| {
        var coords: [@typeInfo(@TypeOf(v.coords)).array.len]c_int = undefined;
        for (v.coords, &coords) |c, *to| to.* = c;
        hb.hb_font_set_var_coords_normalized(font, &coords, v.axis_count);
    }
    const f = &fonts[oldest];
    if (f.font) |old| hb.hb_font_destroy(old);
    f.* = .{ .serial = face.serial, .font = font, .used = turn };
    return font;
}

/// Each letter as the font has it: without HarfBuzz.
fn plain(face: *const Face, text: []const u8, out: *[most_of_one]Glyph) []Glyph {
    var n: usize = 0;
    var at: usize = 0;
    var codes: [8]u21 = undefined;
    while (at < text.len) {
        const start = at;
        const some = cluster(text, &at, &codes);
        const from = n;
        var x: f32 = 0;
        // One with nothing to draw still has its place.
        for (if (some.len > 0) some else &[_]u21{' '}) |c| {
            const l = face.letter(c);
            out[n] = .{ .id = l.glyph, .start = @intCast(start), .end = @intCast(at), .first = n == from, .last = false, .x = x, .y = 0, .advance = 0 };
            x += if (some.len > 0) l.advance else 0;
            n += 1;
        }
        out[n - 1].last = true;
        for (out[from..n]) |*g| g.advance = x;
    }
    return out[0..n];
}

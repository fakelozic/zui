//! Emoji: which characters are one, which picture of a colour font stands for them, and how big it is
//! beside the letters.
//!
//! **What is an emoji.** Unicode's rules (UTS #51), as Pango and Chromium apply them: a character
//! shown as a picture by itself (Emoji_Presentation), one followed by the selector that asks for it
//! (U+FE0F), and the sequences: skin tones, joined ones (families, professions), flags, keycaps, and
//! the flags spelled with tags. "1", "©" and "™" stay letters, and so does what U+FE0E follows. A
//! character that may be an emoji but is text by itself ("❤", "☀") is a picture all the same when the
//! text's own font has no letter for it: that would be a box.
//!
//! **Which picture.** A sequence is one picture when the font has a ligature for it (its `GSUB` table),
//! as HarfBuzz finds it. Otherwise the longest start of it the font knows is drawn, and then the
//! rest: a family no font has is drawn as its people, side by side.
//!
//! **How big.** As the font has it at the text's size, like Skia and Pango, with two exceptions that
//! keep a line as it is: never higher than the line box of the letters, and beside a monospace font
//! exactly two of its cells wide, as terminals do.
//!
//! The font isn't looked for or read until the first emoji is met.

const std = @import("std");
const os = @import("os");
const read = @import("bytes.zig");
const font_mod = @import("font.zig");
const colr = @import("colr.zig");
const Strikes = @import("strikes.zig").Strikes;
const chars_mod = @import("chars.zig");
const face_mod = @import("face.zig");
const unicode = @import("unicode.zig");
const memo = @import("memo.zig");

const Error = read.Error;
const u16At = read.u16At;
const u32At = read.u32At;

const joiner = 0x200d;
const as_text = 0xfe0e;
const as_picture = 0xfe0f;
const keycap = 0x20e3;

/// The most characters of one emoji that are read. The longest have 10.
const most_codes = 24;
/// The most ligature tables of a font that are used. Noto has two.
const most_tables = 16;

/// A colour font for emoji. Set `Fonts.emoji` to one:
///
/// ```zig
/// fonts.emoji = text.desktop.emoji(environ); // the desktop's
/// ```
///
/// or make one from a font's bytes with `init`. It must outlive the `Fonts` and stay where it is.
/// Any thread may use it.
pub const EmojiFont = struct {
    /// The font's file, or null until it is asked for.
    data: ?[]const u8,
    /// Finds the file. Called once, when the first emoji is met.
    ask: ?*const fn () ?[]const u8 = null,
    lock: os.Mutex = .{},
    state: std.atomic.Value(enum(u8) { unread, useless, ready }) = .init(.unread),
    // The rest is there once it is ready.
    font: font_mod.Font = undefined,
    pictures: Kind = undefined,
    /// What its answers are remembered under (memo.zig).
    serial: memo.Serial = undefined,
    tables: [most_tables]usize = undefined,
    table_count: usize = 0,

    /// How a font keeps its pictures: as shapes with colours, or as small PNG files.
    const Kind = union(enum) {
        shapes: colr.Colr,
        strikes: Strikes,

        /// Shapes when it has both: they are sharp at every size.
        fn of(data: []const u8) Error!struct { font_mod.Font, Kind } {
            if (shapesOf(data)) |f| return f else |_| {}
            return .{ try .initPictures(data), .{ .strikes = try .init(data) } };
        }
        fn shapesOf(data: []const u8) Error!struct { font_mod.Font, Kind } {
            return .{ try .init(data), .{ .shapes = try .init(data) } };
        }
    };

    /// A font from bytes that must outlive it: a file with `COLR` pictures over TrueType outlines, or with `CBDT` ones. They are read when
    /// the first emoji is met; a font that can't be used is then as good as none.
    pub fn init(data: []const u8) EmojiFont {
        return .{ .data = data };
    }

    /// The font, read, or null when there is none to use.
    pub fn open(f: *EmojiFont) ?*const EmojiFont {
        switch (f.state.load(.acquire)) {
            .ready => return f,
            .useless => return null,
            .unread => {},
        }
        f.lock.lock();
        defer f.lock.unlock();
        // Another thread may have read it by now.
        if (f.state.load(.acquire) == .unread) {
            const good = if (f.readFont()) |_| true else |_| false;
            f.state.store(if (good) .ready else .useless, .release);
        }
        return if (f.state.load(.acquire) == .ready) f else null;
    }

    fn readFont(f: *EmojiFont) Error!void {
        const data = f.data orelse (if (f.ask) |ask| ask() else null) orelse return error.BadFont;
        f.data = data;
        f.font, f.pictures = try Kind.of(data);
        f.serial = memo.serial();
        f.table_count = 0;
        // Without ligatures there are still the plain ones.
        f.findLigatures(data) catch {};
    }

    /// Whether `data` is a font this can draw emoji from.
    pub fn usable(data: []const u8) bool {
        _ = Kind.of(data) catch return false;
        return true;
    }

    /// Finds the ligature tables of the features that are always on.
    fn findLigatures(f: *EmojiFont, d: []const u8) Error!void {
        const gsub = try read.table(d, "GSUB");
        const features = gsub + try u16At(d, gsub + 6);
        const lookups = gsub + try u16At(d, gsub + 8);
        const lookup_count = try u16At(d, lookups);
        // Which have been looked at. A real font has a few.
        var seen: [64]u16 = undefined;
        var seen_len: usize = 0;
        for (0..@min(try u16At(d, features), 512)) |i| {
            const record = features + 2 + i * 6;
            const tag = try u32At(d, record);
            const known = for ([_]*const [4]u8{ "ccmp", "liga", "rlig", "clig" }) |t| {
                if (std.mem.readInt(u32, t, .big) == tag) break true;
            } else false;
            if (!known) continue;
            const feature = features + try u16At(d, record + 4);
            for (0..@min(try u16At(d, feature + 2), 512)) |k| {
                const index = try u16At(d, feature + 4 + k * 2);
                if (index >= lookup_count or std.mem.findScalar(u16, seen[0..seen_len], index) != null) continue;
                if (seen_len == seen.len) return;
                seen[seen_len] = index;
                seen_len += 1;
                const lookup = lookups + try u16At(d, lookups + 2 + @as(usize, index) * 2);
                const kind = try u16At(d, lookup);
                if (kind != 4 and kind != 7) continue;
                for (0..@min(try u16At(d, lookup + 4), 512)) |s| {
                    var sub = lookup + try u16At(d, lookup + 6 + s * 2);
                    if (kind == 7) {
                        // Another table, further away.
                        if (try u16At(d, sub + 2) != 4) continue;
                        sub = std.math.add(usize, sub, try u32At(d, sub + 4)) catch return error.BadFont;
                    }
                    if (f.table_count == most_tables) return;
                    f.tables[f.table_count] = sub;
                    f.table_count += 1;
                }
            }
        }
    }

    /// A picture, and how many of the characters asked about it stands for.
    const Match = struct { glyph: u16, count: u8 };

    /// The picture for the longest start of `codes` that has one.
    fn longest(f: *const EmojiFont, codes: []const u21) ?Match {
        var key = std.hash.Wyhash.hash(f.serial, std.mem.sliceAsBytes(codes));
        key +|= @intFromBool(key == 0);
        const known = if (f.serial == 0) null else memo.sequence(key);
        const v = known orelse blk: {
            const m = f.search(codes) orelse Match{ .glyph = 0, .count = 0 };
            const v = @as(u32, m.count) << 16 | m.glyph;
            if (f.serial != 0) memo.putSequence(key, v);
            break :blk v;
        };
        return if (v >> 16 == 0) null else .{ .glyph = @truncate(v), .count = @intCast(v >> 16) };
    }

    fn search(f: *const EmojiFont, codes: []const u21) ?Match {
        var glyphs: [most_codes]u16 = undefined;
        for (codes, glyphs[0..codes.len]) |c, *g| g.* = f.font.glyphIndex(c);
        if (glyphs[0] == 0) return null;
        var best: Match = .{ .glyph = glyphs[0], .count = 1 };
        for (f.tables[0..f.table_count]) |table| {
            const m = f.ligature(table, codes, glyphs[0..codes.len]) catch null orelse continue;
            if (m.count > best.count) best = m;
        }
        if (!switch (f.pictures) {
            inline else => |*p| p.has(best.glyph),
        }) return null;
        // A selector the font has no use for is part of what it follows.
        while (best.count < codes.len and codes[best.count] == as_picture) best.count += 1;
        return best;
    }

    /// The longest ligature of `table` that `codes` starts with.
    fn ligature(f: *const EmojiFont, table: usize, codes: []const u21, glyphs: []const u16) Error!?Match {
        const d = f.font.data;
        if (try u16At(d, table) != 1) return null;
        const covered = try font_mod.Kerning.coverage(d, table + try u16At(d, table + 2), glyphs[0]) orelse return null;
        if (covered >= try u16At(d, table + 4)) return null;
        const set = table + try u16At(d, table + 6 + covered * 2);
        var best: ?Match = null;
        // Noto's biggest set has 210.
        next: for (0..@min(try u16At(d, set), 4096)) |i| {
            const at = set + try u16At(d, set + 2 + i * 2);
            const parts = try u16At(d, at + 2);
            if (parts < 2 or parts > codes.len) continue;
            var k: usize = 1;
            for (0..parts - 1) |p| {
                const want = try u16At(d, at + 4 + p * 2);
                // Fonts leave the selectors out: Noto has the keycap as "1" and U+20E3.
                while (k < codes.len and codes[k] == as_picture and glyphs[k] != want) k += 1;
                if (k == codes.len or glyphs[k] != want or want == 0) continue :next;
                k += 1;
            }
            if (best == null or k > best.?.count) best = .{ .glyph = try u16At(d, at), .count = @intCast(k) };
        }
        return best;
    }

    /// The emoji that `words` has at `first`, and where it ends: null when that is text, which is also
    /// the answer when the font has no picture for it. `joined` when a joiner after another emoji comes
    /// before it. `first` is one that `unicode.maybeEmoji` lets through, or a character a selector or a
    /// keycap may follow.
    pub fn find(f: *const EmojiFont, face: *const face_mod.Face, words: []const u8, first: chars_mod.Char, joined: bool) ?Found {
        const code = first.code;
        const what = unicode.emoji(code);
        const digit = code < 0x80;
        if (what.kind == .none and !digit) return null;
        const s: Sequence = .read(words, first);
        if (digit) {
            if (!s.has(keycap)) return null;
        } else if (s.len == 1 and what.kind == .text and !joined and face.letter(code).glyph != 0) return null;
        const m = f.longest(s.codes[0..s.len]) orelse return null;
        if (digit) {
            if (s.codes[m.count - 1] != keycap) return null;
        } else {
            const asked = s.len > 1 and (s.codes[1] == as_picture or what.base and tone(s.codes[1]));
            const picture = !s.text and (what.kind == .picture or asked or joined or m.count > 1);
            if (!picture and face.letter(code).glyph != 0) return null;
        }
        return .{ .glyph = m.glyph, .end = s.ends[m.count - 1] };
    }

    /// An emoji's glyph, and where in the bytes what comes after it starts.
    pub const Found = struct { glyph: u16, end: usize };

    /// Where a picture goes beside letters, in logical pixels.
    pub const Place = struct {
        /// The em size it is drawn at.
        size: f32,
        /// How far right of the pen its origin is.
        left: f32,
        /// How far the pen moves.
        advance: f32,
        /// How far below the letters' baseline its own is.
        down: f32,
    };

    /// How `glyph` sits among the letters of `face` at `size`.
    pub fn place(f: *const EmojiFont, face: *const face_mod.Face, size: f32, glyph: u16) Place {
        const em = f.font.units_per_em;
        const wide = f.font.advance(glyph) / em;
        const above = f.font.ascender / em;
        const below = -f.font.descender / em;
        const line_above = face.font.ascender / face.font.units_per_em;
        const line_below = -face.font.descender / face.font.units_per_em;
        // All of these are shares of an em.
        var k = @min(1, (line_above + line_below) / (above + below));
        if (!(k > 0)) k = 1;
        var advance = wide * k;
        if (cell(face)) |one| {
            advance = 2 * one;
            if (wide * k > advance) k = advance / wide;
        }
        const over = above * k - line_above;
        const under = below * k - line_below;
        return .{
            .size = size * k,
            .left = (advance - wide * k) / 2 * size,
            .advance = advance * size,
            .down = size * if (over > 0) over else if (under > 0) -under else 0,
        };
    }

    /// The width of every letter in a monospace font, as a share of the em.
    fn cell(face: *const face_mod.Face) ?f32 {
        const i = face.letter('i');
        const m = face.letter('M');
        const space = face.letter(' ');
        if (i.glyph == 0 or m.glyph == 0 or !(i.advance > 0) or i.advance != m.advance or i.advance != space.advance) return null;
        return i.advance / face.font.units_per_em;
    }

    /// Where a glyph's picture may be, in font units: the box the font gives for it, or one that holds
    /// any real one.
    pub fn box(f: *const EmojiFont, glyph: u16) colr.Box {
        if (switch (f.pictures) {
            .shapes => |*p| p.clipBox(glyph),
            .strikes => |*p| p.box(glyph, f.font.units_per_em),
        }) |b| return b;
        const more = f.font.units_per_em / 4;
        return .{ .x0 = -more, .y0 = f.font.descender - more, .x1 = f.font.advance(glyph) + more, .y1 = f.font.ascender + more };
    }

    /// Paints `glyph` into `out`, `job.w` × `job.h` premultiplied pixels: `colr.Colr.paint`.
    pub fn paint(f: *const EmojiFont, gpa: std.mem.Allocator, glyph: u16, job: *colr.Colr.Job, out: []u32) (Error || error{OutOfMemory})!void {
        return switch (f.pictures) {
            .shapes => |*p| p.paint(gpa, &f.font, glyph, job, out),
            .strikes => |*p| p.paint(gpa, glyph, f.font.units_per_em, job, out),
        };
    }
};

/// A skin tone.
fn tone(c: u21) bool {
    return c >= 0x1f3fb and c <= 0x1f3ff;
}

fn regional(c: u21) bool {
    return c >= 0x1f1e6 and c <= 0x1f1ff;
}

/// Whether an emoji may start at `first`, as far as can be said without a font to draw it from: false
/// for nearly all text, so that text alone never has one looked for. The rest is as for `find`.
pub fn maybe(face: *const face_mod.Face, words: []const u8, first: chars_mod.Char, joined: bool) bool {
    if (first.code >= 0x80) switch (unicode.emoji(first.code).kind) {
        .none => return false,
        .picture => return true,
        .text => if (joined or face.letter(first.code).glyph == 0) return true,
    };
    var chars: chars_mod.Chars = .{ .bytes = words, .at = first.end };
    const then = (chars.next() orelse return false).code;
    return switch (then) {
        as_picture, keycap => true,
        joiner => first.code >= 0x80,
        else => tone(then),
    };
}

/// The characters that may be one emoji together.
const Sequence = struct {
    codes: [most_codes]u21 = undefined,
    /// Where each ends in the bytes.
    ends: [most_codes]usize = undefined,
    len: usize = 0,
    /// The first is asked to be text.
    text: bool = false,

    fn read(words: []const u8, first: chars_mod.Char) Sequence {
        var s: Sequence = .{};
        s.add(first);
        var chars: chars_mod.Chars = .{ .bytes = words, .at = first.end };
        if (regional(first.code)) {
            if (chars.next()) |c| if (regional(c.code)) s.add(c);
            return s;
        }
        while (s.len + 2 <= most_codes) {
            const c = chars.next() orelse break;
            switch (c.code) {
                as_picture, keycap, 0x1f3fb...0x1f3ff, 0xe0020...0xe007f => s.add(c),
                as_text => {
                    s.text = s.len == 1;
                    break;
                },
                joiner => {
                    const then = chars.next() orelse break;
                    if (unicode.emoji(then.code).kind == .none) break;
                    s.add(c);
                    s.add(then);
                },
                else => break,
            }
        }
        return s;
    }

    fn add(s: *Sequence, c: chars_mod.Char) void {
        s.codes[s.len] = c.code;
        s.ends[s.len] = c.end;
        s.len += 1;
    }

    fn has(s: *const Sequence, code: u21) bool {
        return std.mem.findScalar(u21, s.codes[0..s.len], code) != null;
    }
};

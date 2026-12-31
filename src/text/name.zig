//! A font's family name from its own `name` table, for an app that shows which font it uses when
//! the file was found without fontconfig. From folio's `platform/font_name.zig`.
//!
//! Which name, as fontconfig's first family: the typographic family (name ID 16, "JetBrains
//! Mono" for every weight) when there is one, else the family (ID 1, which a weight outside
//! regular/bold/italic carries in it: "JetBrains Mono ExtraBold"). Which record, as FreeType's
//! `tt_face_get_name`: Windows Unicode in English first, then any Windows Unicode, then Mac Roman
//! in English, then any Mac Roman, then the Unicode platform. The OpenType spec:
//! https://learn.microsoft.com/en-us/typography/opentype/spec/name

const std = @import("std");
const read = @import("bytes.zig");

/// The family, in UTF-8, in `buf` (cut at a whole character when it doesn't fit), or null when
/// the font has no usable `name` table. Of a collection, the first face's. A control character shows as `?`.
pub fn family(data: []const u8, buf: []u8) ?[]const u8 {
    const name = table(data, "name") orelse return null;
    const count = int(u16, name, 2) orelse return null;
    const storage = int(u16, name, 4) orelse return null;
    var best: ?Record = null;
    for (0..count) |i| {
        const at = 6 + i * 12;
        const r: Record = .{
            .platform = int(u16, name, at) orelse return null,
            .encoding = int(u16, name, at + 2) orelse return null,
            .language = int(u16, name, at + 4) orelse return null,
            .id = int(u16, name, at + 6) orelse return null,
            .len = int(u16, name, at + 8) orelse return null,
            .offset = int(u16, name, at + 10) orelse return null,
        };
        if (r.id != 16 and r.id != 1) continue;
        if (r.len == 0 or r.rank() == 0) continue;
        const start = @as(usize, storage) + r.offset;
        if (start + r.len > name.len) continue;
        if (best) |b| if (!r.better(b)) continue;
        best = r;
    }
    const r = best orelse return null;
    const start = @as(usize, storage) + r.offset;
    const text = name[start..][0..r.len];
    const out = if (r.platform == 1) macRoman(text, buf) else utf16(text, buf);
    return if (out.len == 0) null else out;
}

const Record = struct {
    platform: u16,
    encoding: u16,
    language: u16,
    id: u16,
    len: u16,
    offset: u16,

    /// 0 when it can't be read here.
    fn rank(r: Record) u8 {
        return switch (r.platform) {
            // Symbol, Unicode BMP, Unicode full: all UTF-16BE.
            3 => if (r.encoding != 0 and r.encoding != 1 and r.encoding != 10) 0 else if (r.language & 0x3ff == 0x009) 5 else 4,
            1 => if (r.encoding != 0) 0 else if (r.language == 0) 3 else 2,
            0 => 1,
            else => 0,
        };
    }

    /// The typographic family over the family, then the better record.
    fn better(r: Record, than: Record) bool {
        if (r.id != than.id) return r.id == 16;
        return r.rank() > than.rank();
    }
};

/// The table tagged `tag`, or null.
fn table(data: []const u8, tag: *const [4]u8) ?[]const u8 {
    const face = read.faceAt(data, 0) catch return null;
    const count = int(u16, data, face + 4) orelse return null;
    for (0..count) |i| {
        const at = face + 12 + i * 16;
        const t = if (at + 4 <= data.len) data[at..][0..4] else return null;
        if (!std.mem.eql(u8, t, tag)) continue;
        const offset = int(u32, data, at + 8) orelse return null;
        const len = int(u32, data, at + 12) orelse return null;
        if (offset > data.len or len > data.len - offset) return null;
        return data[offset..][0..len];
    }
    return null;
}

fn int(comptime T: type, d: []const u8, at: usize) ?T {
    if (at > d.len or d.len - at < @sizeOf(T)) return null;
    return std.mem.readInt(T, d[at..][0..@sizeOf(T)], .big);
}

/// UTF-16BE to UTF-8. A lone surrogate becomes U+FFFD.
fn utf16(text: []const u8, buf: []u8) []const u8 {
    var len: usize = 0;
    var i: usize = 0;
    while (i + 1 < text.len) {
        var c: u21 = std.mem.readInt(u16, text[i..][0..2], .big);
        i += 2;
        if (c >= 0xd800 and c < 0xdc00 and i + 1 < text.len) {
            const low = std.mem.readInt(u16, text[i..][0..2], .big);
            if (low >= 0xdc00 and low < 0xe000) {
                c = 0x10000 + ((c - 0xd800) << 10) + (low - 0xdc00);
                i += 2;
            }
        }
        if (c >= 0xd800 and c < 0xe000) c = 0xfffd;
        len = put(buf, len, c) orelse break;
    }
    return buf[0..len];
}

/// Mac Roman to UTF-8: ASCII as it is; the rest, rare in a family name, as `?`.
fn macRoman(text: []const u8, buf: []u8) []const u8 {
    var len: usize = 0;
    for (text) |b| len = put(buf, len, if (b < 0x80) b else '?') orelse break;
    return buf[0..len];
}

/// Adds `c` at `len`; null when it doesn't fit whole.
fn put(buf: []u8, len: usize, c: u21) ?usize {
    const shown: u21 = if (c < 0x20 or c == 0x7f or (c >= 0x80 and c < 0xa0)) '?' else c;
    var tmp: [4]u8 = undefined;
    const n = std.unicode.utf8Encode(shown, &tmp) catch unreachable;
    if (len + n > buf.len) return null;
    @memcpy(buf[len..][0..n], tmp[0..n]);
    return len + n;
}

const testing = std.testing;
const inter_medium = @embedFile("inter_medium");

test "Inter names itself as fontconfig does" {
    var buf: [64]u8 = undefined;
    // `fc-scan --format '%{family[0]}'` on assets/fonts/*.ttf: "Inter" for each. Medium's name ID 1
    // is "Inter Medium"; the typographic family (ID 16) wins.
    for ([_][]const u8{ inter_medium, @embedFile("inter_bold"), @embedFile("inter_variable") }) |data| {
        const got = family(data, &buf).?;
        try testing.expect(std.mem.startsWith(u8, got, "Inter"));
        try testing.expect(std.mem.indexOf(u8, got, "Medium") == null);
    }
}

/// A font that is only a `name` table holding `records` (id, platform, encoding, language,
/// text already encoded).
fn fake(comptime records: []const struct { u16, u16, u16, u16, []const u8 }, out: []u8) []const u8 {
    var w: std.Io.Writer = .fixed(out);
    const table_at = 12 + 16;
    const head = 6 + records.len * 12;
    var strings: usize = 0;
    for (records) |r| strings += r[4].len;
    // The table directory: one table.
    w.writeInt(u32, 0x00010000, .big) catch unreachable;
    w.writeInt(u16, 1, .big) catch unreachable;
    w.splatByteAll(0, 6) catch unreachable;
    w.writeAll("name") catch unreachable;
    w.writeInt(u32, 0, .big) catch unreachable;
    w.writeInt(u32, table_at, .big) catch unreachable;
    w.writeInt(u32, @intCast(head + strings), .big) catch unreachable;
    // The name table.
    w.writeInt(u16, 0, .big) catch unreachable;
    w.writeInt(u16, records.len, .big) catch unreachable;
    w.writeInt(u16, head, .big) catch unreachable;
    var offset: u16 = 0;
    for (records) |r| {
        for ([_]u16{ r[1], r[2], r[3], r[0], @intCast(r[4].len), offset }) |v| w.writeInt(u16, v, .big) catch unreachable;
        offset += @intCast(r[4].len);
    }
    for (records) |r| w.writeAll(r[4]) catch unreachable;
    return w.buffered();
}

fn be(comptime s: []const u8) []const u8 {
    comptime {
        var out: [s.len * 2]u8 = undefined;
        for (s, 0..) |c, i| out[i * 2 ..][0..2].* = .{ 0, c };
        const done = out;
        return &done;
    }
}

test "the typographic family wins; then Windows English, Windows, Mac English, Mac, Unicode" {
    var font: [512]u8 = undefined;
    var buf: [64]u8 = undefined;
    // ID 16 over ID 1, even from a worse platform.
    try testing.expectEqualStrings("Mono", family(fake(&.{ .{ 1, 3, 1, 0x409, be("Mono Heavy") }, .{ 16, 1, 0, 0, "Mono" } }, &font), &buf).?);
    // Among one ID, in order, whatever the order of the records.
    try testing.expectEqualStrings("win-en", family(fake(&.{ .{ 1, 0, 3, 0, be("uni") }, .{ 1, 1, 0, 5, "mac" }, .{ 1, 1, 0, 0, "mac-en" }, .{ 1, 3, 1, 0x407, be("win") }, .{ 1, 3, 1, 0x809, be("win-en") } }, &font), &buf).?);
    try testing.expectEqualStrings("win", family(fake(&.{ .{ 1, 0, 3, 0, be("uni") }, .{ 1, 1, 0, 0, "mac-en" }, .{ 1, 3, 1, 0x407, be("win") } }, &font), &buf).?);
    try testing.expectEqualStrings("mac-en", family(fake(&.{ .{ 1, 0, 3, 0, be("uni") }, .{ 1, 1, 0, 5, "mac" }, .{ 1, 1, 0, 0, "mac-en" } }, &font), &buf).?);
    try testing.expectEqualStrings("mac", family(fake(&.{ .{ 1, 0, 3, 0, be("uni") }, .{ 1, 1, 0, 5, "mac" } }, &font), &buf).?);
    try testing.expectEqualStrings("uni", family(fake(&.{.{ 1, 0, 3, 0, be("uni") }}, &font), &buf).?);
    // Other names, other encodings (Shift JIS), empty ones: none.
    try testing.expect(family(fake(&.{ .{ 4, 3, 1, 0x409, be("Full Name") }, .{ 1, 3, 2, 0x411, "sjis" }, .{ 1, 3, 1, 0x409, "" } }, &font), &buf) == null);
}

test "UTF-16: pairs joined, lone halves replaced, controls shown as ?, cut at a whole character" {
    var font: [512]u8 = undefined;
    var buf: [64]u8 = undefined;
    // "Ä", U+1F600 as a pair, a lone high half, a newline.
    const text = [_]u8{ 0x00, 0xc4, 0xd8, 0x3d, 0xde, 0x00, 0xd8, 0x00, 0x00, 0x41, 0x00, 0x0a };
    try testing.expectEqualStrings("Ä😀\u{fffd}A?", family(fake(&.{.{ 1, 3, 1, 0x409, &text }}, &font), &buf).?);
    // Four bytes of room: "Ä" (2) fits, the emoji (4) doesn't, so nothing after it either.
    var small: [4]u8 = undefined;
    try testing.expectEqualStrings("Ä", family(fake(&.{.{ 1, 3, 1, 0x409, &text }}, &font), &small).?);
    // Mac Roman beyond ASCII ("é" is 0x8e there; 0xe9 is "È", but "é" in Latin-1).
    try testing.expectEqualStrings("Caf??", family(fake(&.{.{ 1, 1, 0, 0, "Caf\x8e\xe9" }}, &font), &buf).?);
}

test "a broken name table, or none, gives null and reads nothing outside the file" {
    var font: [512]u8 = undefined;
    var buf: [64]u8 = undefined;
    const good = fake(&.{.{ 1, 3, 1, 0x409, be("Mono") }}, &font);
    try testing.expectEqualStrings("Mono", family(good, &buf).?);
    // Every shorter file: each cut is null or the whole name, never a crash.
    for (0..good.len) |n| {
        const got = family(good[0..n], &buf) orelse continue;
        try testing.expectEqualStrings("Mono", got);
    }
    // A string past the table's end.
    var bad: [512]u8 = undefined;
    @memcpy(bad[0..good.len], good);
    bad[12 + 16 + 6 + 10 + 1] = 0xf0;
    try testing.expect(family(bad[0..good.len], &buf) == null);
    try testing.expect(family("", &buf) == null);
    try testing.expect(family(inter_medium[0..12], &buf) == null);
}

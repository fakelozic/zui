//! Reads XML one piece at a time: as much of it as an icon's file needs. It allocates nothing, and what it gives are parts
//! of the text it reads, or of a buffer of its caller's.
//!
//! It is for files somebody else wrote. It doesn't check that tags match, loads nothing from elsewhere, and a name for a
//! piece of text (`<!ENTITY a "…">`) is replaced once and never again in what it stands for, so a small file can't grow.

const std = @import("std");

/// One piece of the file.
pub const Piece = union(enum) {
    /// `<name …>`. `inside` is what stands between the name and the end, for `Attributes`. `alone`: `<name … />`.
    open: struct { name: []const u8, inside: []const u8, alone: bool },
    /// `</name>`.
    close: []const u8,
    /// Text between tags, as it stands in the file, or what `<![CDATA[…]]>` holds.
    text: []const u8,
};

/// The pieces of a file, one after the other.
pub const Reader = struct {
    /// The file.
    s: []const u8,
    /// How far it has been read.
    i: usize = 0,
    /// The part of `<!DOCTYPE …[ here ]>` with its names for pieces of text.
    names: []const u8 = "",

    /// The next piece, or null at the end. What is no XML ends it too.
    pub fn next(r: *Reader) ?Piece {
        while (r.i < r.s.len) {
            const rest = r.s[r.i..];
            if (rest[0] != '<') {
                const n = std.mem.findScalar(u8, rest, '<') orelse rest.len;
                r.i += n;
                return .{ .text = rest[0..n] };
            }
            if (std.mem.startsWith(u8, rest, "<!--")) {
                r.i += 4;
                r.past("-->") orelse return null;
                continue;
            }
            if (std.mem.startsWith(u8, rest, "<![CDATA[")) {
                r.i += 9;
                const from = r.i;
                r.past("]]>") orelse return null;
                return .{ .text = r.s[from .. r.i - 3] };
            }
            if (std.mem.startsWith(u8, rest, "<?")) {
                r.past("?>") orelse return null;
                continue;
            }
            if (std.mem.startsWith(u8, rest, "<!")) {
                r.doctype() orelse return null;
                continue;
            }
            const end = tagEnd(rest) orelse return null;
            r.i += end + 1;
            var inside = rest[1..end];
            if (inside.len > 0 and inside[0] == '/') return .{ .close = std.mem.trim(u8, inside[1..], space) };
            const alone = inside.len > 0 and inside[inside.len - 1] == '/';
            if (alone) inside = inside[0 .. inside.len - 1];
            const n = std.mem.findAny(u8, inside, space) orelse inside.len;
            return .{ .open = .{ .name = inside[0..n], .inside = inside[n..], .alone = alone } };
        }
        return null;
    }

    fn past(r: *Reader, end: []const u8) ?void {
        r.i = (std.mem.findPos(u8, r.s, r.i, end) orelse return null) + end.len;
    }

    fn doctype(r: *Reader) ?void {
        const from = r.i;
        var quote: u8 = 0;
        var in: ?usize = null;
        while (r.i < r.s.len) : (r.i += 1) {
            const c = r.s[r.i];
            if (quote != 0) {
                if (c == quote) quote = 0;
            } else switch (c) {
                '"', '\'' => quote = c,
                '[' => in = r.i + 1,
                ']' => if (in) |a| {
                    r.names = r.s[a..r.i];
                    in = null;
                },
                '>' => if (in == null) {
                    r.i += 1;
                    std.debug.assert(r.i > from);
                    return;
                },
                else => {},
            }
        }
        return null;
    }

    /// `raw` with `&amp;`, `&#65;` and the file's own names replaced. Null when `buf` is too small: twice as long as `raw` and
    /// the names of the file together always does for a file that means no harm.
    pub fn plain(r: *const Reader, raw: []const u8, buf: []u8) ?[]const u8 {
        if (std.mem.findScalar(u8, raw, '&') == null) return raw;
        var n: usize = 0;
        var i: usize = 0;
        while (i < raw.len) {
            if (raw[i] == '&') if (std.mem.findScalarPos(u8, raw[0..@min(raw.len, i + 64)], i, ';')) |end| {
                var code: [4]u8 = undefined;
                if (r.meaning(raw[i + 1 .. end], &code)) |words| {
                    if (n + words.len > buf.len) return null;
                    @memcpy(buf[n..][0..words.len], words);
                    n += words.len;
                    i = end + 1;
                    continue;
                }
            };
            if (n == buf.len) return null;
            buf[n] = raw[i];
            n += 1;
            i += 1;
        }
        return buf[0..n];
    }

    fn meaning(r: *const Reader, name: []const u8, code: *[4]u8) ?[]const u8 {
        if (name.len > 1 and name[0] == '#') {
            const hex = name[1] == 'x' or name[1] == 'X';
            const c = std.fmt.parseInt(u21, name[if (hex) 2 else 1..], if (hex) 16 else 10) catch return null;
            return code[0 .. std.unicode.utf8Encode(c, code) catch return null];
        }
        const known = [_][2][]const u8{ .{ "amp", "&" }, .{ "lt", "<" }, .{ "gt", ">" }, .{ "quot", "\"" }, .{ "apos", "'" } };
        for (known) |k| if (std.mem.eql(u8, k[0], name)) return k[1];
        var rest = r.names;
        while (std.mem.find(u8, rest, "<!ENTITY")) |at| {
            rest = std.mem.trimStart(u8, rest[at + 8 ..], space);
            if (!std.mem.startsWith(u8, rest, name)) continue;
            const value = std.mem.trimStart(u8, rest[name.len..], space);
            if (value.len == 0 or value.len == rest.len - name.len or (value[0] != '"' and value[0] != '\'')) continue;
            const end = std.mem.findScalarPos(u8, value, 1, value[0]) orelse return null;
            return value[1..end];
        }
        return null;
    }
};

const space = " \t\r\n";

/// Where the `>` is that ends the tag `s` begins with: not one in a value.
fn tagEnd(s: []const u8) ?usize {
    var quote: u8 = 0;
    for (s, 0..) |c, i| {
        if (quote != 0) {
            if (c == quote) quote = 0;
        } else switch (c) {
            '"', '\'' => quote = c,
            '>' => return i,
            else => {},
        }
    }
    return null;
}

/// What stands in a tag: `name="value"`, one after the other.
pub const Attributes = struct {
    /// `Piece.open.inside`.
    s: []const u8,

    /// The next name and its value, as it stands in the file (`Reader.plain`).
    pub fn next(a: *Attributes) ?[2][]const u8 {
        a.s = std.mem.trimStart(u8, a.s, space);
        const eq = std.mem.findScalar(u8, a.s, '=') orelse return null;
        const name = std.mem.trimEnd(u8, a.s[0..eq], space);
        const rest = std.mem.trimStart(u8, a.s[eq + 1 ..], space);
        if (rest.len == 0 or (rest[0] != '"' and rest[0] != '\'')) return null;
        const end = std.mem.findScalarPos(u8, rest, 1, rest[0]) orelse return null;
        a.s = rest[end + 1 ..];
        return .{ name, rest[1..end] };
    }
};

const testing = std.testing;

test "pieces come in order, and what is no content is left out" {
    var r: Reader = .{ .s = "\xEF\xBB\xBF<?xml version='1.0'?><!DOCTYPE svg [ <!ENTITY a \"x > y\"> ]><!-- <g> --><a b = 'c>' d=\"e\"  f='&a;&lt;&#x41;&no;'/>t<![CDATA[<z>]]></a >" };
    try testing.expectEqualStrings("\xEF\xBB\xBF", r.next().?.text);
    const open = r.next().?.open;
    try testing.expectEqualStrings("a", open.name);
    try testing.expect(open.alone);
    var at: Attributes = .{ .s = open.inside };
    for ([_][2][]const u8{ .{ "b", "c>" }, .{ "d", "e" } }) |want| {
        const got = at.next().?;
        try testing.expectEqualStrings(want[0], got[0]);
        try testing.expectEqualStrings(want[1], got[1]);
    }
    var buf: [64]u8 = undefined;
    try testing.expectEqualStrings("x > y<A&no;", r.plain(at.next().?[1], &buf).?);
    try testing.expectEqual(null, at.next());
    try testing.expectEqualStrings("t", r.next().?.text);
    try testing.expectEqualStrings("<z>", r.next().?.text);
    try testing.expectEqualStrings("a", r.next().?.close);
    try testing.expectEqual(null, r.next());
}

test "a file that stops anywhere, or holds anything, is read to its end" {
    const whole = "<?xml?><!DOCTYPE a [<!ENTITY b 'c'>]><svg a='&b;'><!--x--><![CDATA[y]]></svg>";
    for (0..whole.len) |n| try drain(whole[0..n]);
    var rng: std.Random.DefaultPrng = .init(1);
    const alphabet = "<>/!-[]?&;='\" ab#";
    for (0..3000) |_| {
        var buf: [60]u8 = undefined;
        for (&buf) |*c| c.* = alphabet[rng.random().uintLessThan(usize, alphabet.len)];
        try drain(&buf);
    }
}

fn drain(s: []const u8) !void {
    var r: Reader = .{ .s = s };
    var n: usize = 0;
    while (r.next()) |piece| {
        n += 1;
        try testing.expect(n <= s.len + 1);
        if (piece == .open) {
            var at: Attributes = .{ .s = piece.open.inside };
            while (at.next()) |kv| {
                var buf: [32]u8 = undefined;
                _ = r.plain(kv[1], &buf);
            }
        }
    }
}

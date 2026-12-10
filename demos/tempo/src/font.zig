//! TrueType fonts: reading glyph outlines, character maps, advances and pair kerning.
//!
//! lull's `font.zig` (first written for tomat): `glyf` outlines (quadratic, simple and composite),
//! `cmap` formats 4 and 12, advances from `hmtx`, ascender and descender as `ab_glyph` reads them,
//! and pair kerning from the GPOS `kern` feature (formats 1 and 2). ryos's copy differs only in its
//! header comment and the font its test embeds. The rasteriser moved to `zui.draw` (draw/raster.zig).
//!
//! Fonts are outside input (system files), so every read is bounds-checked and returns
//! `error.BadFont` instead of trapping, and the work per call is bounded. Fixes over lull's copy,
//! all found or checked by the fuzz test (tests.zig):
//! - a composite glyph made of itself, many times over, made `outline` take exponential time: a
//!   budget of parts per glyph now stops it;
//! - `Kerning.init` sliced `data[record..]` past the end when the feature list ran off the font;
//! - a feature list or lookup list with tens of thousands of entries could keep `Kerning.init`
//!   busy for seconds: it now walks a bounded number;
//! - `units_per_em` of 0 (or absurd) gave infinite scales: such fonts are refused.

const std = @import("std");

/// The one way a font can be wrong.
pub const Error = error{BadFont};

/// How many component parts one composite glyph may expand to (each nesting counts).
const most_parts = 64;
/// How many points a simple glyph may have; real ones have a few hundred.
const most_points = 1024;

/// A parsed font: where its tables are, and its global metrics. Holds a slice of the caller's
/// bytes, which must outlive it.
pub const Font = struct {
    data: []const u8,
    units_per_em: f32,
    long_loca: bool,
    glyph_count: u16,
    metric_count: u16,
    /// As `ab_glyph` reads them: OS/2 typo metrics when the font asks for them, else `hhea`.
    ascender: f32,
    descender: f32,
    /// OS/2 `usWeightClass`: 400 regular, 500 medium, 700 bold. 400 when missing.
    weight: u16,
    loca: usize,
    glyf: usize,
    hmtx: usize,
    cmap: usize,
    cmap_format: u16,

    /// Reads the tables a font needs. Fails on anything that isn't a usable TrueType font.
    pub fn init(data: []const u8) Error!Font {
        const head = try table(data, "head");
        const maxp = try table(data, "maxp");
        const hhea = try table(data, "hhea");
        const upem = try u16At(data, head + 18);
        if (upem < 16 or upem > 16384) return error.BadFont;
        var font: Font = .{
            .data = data,
            .units_per_em = @floatFromInt(upem),
            .long_loca = try i16At(data, head + 50) != 0,
            .glyph_count = try u16At(data, maxp + 4),
            .metric_count = try u16At(data, hhea + 34),
            .ascender = @floatFromInt(try i16At(data, hhea + 4)),
            .descender = @floatFromInt(try i16At(data, hhea + 6)),
            .weight = 400,
            .loca = try table(data, "loca"),
            .glyf = try table(data, "glyf"),
            .hmtx = try table(data, "hmtx"),
            .cmap = 0,
            .cmap_format = 0,
        };
        if (table(data, "OS/2")) |os2| {
            font.weight = u16At(data, os2 + 4) catch 400;
            const selection = try u16At(data, os2 + 62);
            if (selection & (1 << 7) != 0) {
                font.ascender = @floatFromInt(try i16At(data, os2 + 68));
                font.descender = @floatFromInt(try i16At(data, os2 + 70));
            }
        } else |_| {}
        try font.findCmap(try table(data, "cmap"));
        return font;
    }

    fn findCmap(font: *Font, cmap: usize) Error!void {
        const count = try u16At(font.data, cmap + 2);
        var best: u16 = 0;
        for (0..count) |i| {
            const record = cmap + 4 + i * 8;
            const platform = try u16At(font.data, record);
            const encoding = try u16At(font.data, record + 2);
            const offset = cmap + try u32At(font.data, record + 4);
            const format = u16At(font.data, offset) catch continue;
            const unicode = platform == 0 or (platform == 3 and (encoding == 1 or encoding == 10));
            if (!unicode or (format != 4 and format != 12)) continue;
            if (format >= best) {
                best = format;
                font.cmap = offset;
                font.cmap_format = format;
            }
        }
        if (best == 0) return error.BadFont;
    }

    /// The glyph for a character, or 0 (the missing glyph).
    pub fn glyphIndex(font: *const Font, char: u21) u16 {
        const g = font.lookup(char) catch 0;
        return if (g < font.glyph_count) g else 0;
    }

    fn lookup(font: *const Font, char: u21) Error!u16 {
        const d = font.data;
        const at = font.cmap;
        if (font.cmap_format == 12) {
            // Groups are sorted by start code: a binary search.
            const groups = try u32At(d, at + 12);
            if (groups > (d.len -| (at + 16)) / 12) return error.BadFont;
            var lo: usize = 0;
            var hi: usize = groups;
            while (lo < hi) {
                const mid = lo + (hi - lo) / 2;
                const g = at + 16 + mid * 12;
                const first = try u32At(d, g);
                const last = try u32At(d, g + 4);
                if (char < first) {
                    hi = mid;
                } else if (char > last) {
                    lo = mid + 1;
                } else return @truncate(try u32At(d, g + 8) +% (char - first));
            }
            return 0;
        }
        if (char > 0xffff) return 0;
        const segments = (try u16At(d, at + 6)) / 2;
        const ends = at + 14;
        const starts = ends + segments * 2 + 2;
        const deltas = starts + segments * 2;
        const ranges = deltas + segments * 2;
        for (0..segments) |i| {
            const end = try u16At(d, ends + i * 2);
            if (char > end) continue;
            const start = try u16At(d, starts + i * 2);
            if (char < start) return 0;
            const delta = try u16At(d, deltas + i * 2);
            const range = try u16At(d, ranges + i * 2);
            if (range == 0) return @truncate(@as(u32, char) +% delta);
            const glyph_at = ranges + i * 2 + range + (char - start) * 2;
            const glyph = try u16At(d, glyph_at);
            return if (glyph == 0) 0 else @truncate(@as(u32, glyph) +% delta);
        }
        return 0;
    }

    /// How far the pen moves after a glyph, in font units.
    pub fn advance(font: *const Font, glyph: u16) f32 {
        const index = @min(glyph, font.metric_count -| 1);
        return @floatFromInt(u16At(font.data, font.hmtx + @as(usize, index) * 4) catch 0);
    }

    fn glyphRange(font: *const Font, glyph: u16) Error![]const u8 {
        if (glyph >= font.glyph_count) return error.BadFont;
        const start, const end = if (font.long_loca) .{
            try u32At(font.data, font.loca + @as(usize, glyph) * 4),
            try u32At(font.data, font.loca + @as(usize, glyph) * 4 + 4),
        } else .{
            @as(u32, try u16At(font.data, font.loca + @as(usize, glyph) * 2)) * 2,
            @as(u32, try u16At(font.data, font.loca + @as(usize, glyph) * 2 + 2)) * 2,
        };
        if (end < start or end > font.data.len - font.glyf) return error.BadFont;
        return font.data[font.glyf + start .. font.glyf + end];
    }

    /// Feeds a glyph's outline to `sink` (`moveTo`, `lineTo`, `quadTo`, `close`), in font units,
    /// moved and scaled by `transform`. `draw.Raster` is such a sink.
    pub fn outline(font: *const Font, glyph: u16, sink: anytype, transform: Transform) Error!void {
        var parts: u32 = 0;
        return font.outlineInner(glyph, sink, transform, 0, &parts);
    }

    fn outlineInner(font: *const Font, glyph: u16, sink: anytype, transform: Transform, depth: u8, parts: *u32) Error!void {
        if (depth > 8) return error.BadFont;
        parts.* += 1;
        if (parts.* > most_parts) return error.BadFont;
        const g = try font.glyphRange(glyph);
        if (g.len == 0) return; // a space
        const contours = try i16At(g, 0);
        if (contours >= 0) return simple(g, @intCast(contours), sink, transform);
        // A composite: other glyphs, each moved (and maybe scaled).
        var at: usize = 10;
        while (true) {
            const flags = try u16At(g, at);
            const part = try u16At(g, at + 2);
            at += 4;
            var dx: f32 = 0;
            var dy: f32 = 0;
            if (flags & 1 != 0) {
                dx = @floatFromInt(try i16At(g, at));
                dy = @floatFromInt(try i16At(g, at + 2));
                at += 4;
            } else {
                dx = @floatFromInt(@as(i8, @bitCast(try byteAt(g, at))));
                dy = @floatFromInt(@as(i8, @bitCast(try byteAt(g, at + 1))));
                at += 2;
            }
            // Matched points instead of offsets: rare, and not in the fonts we use.
            if (flags & 2 == 0) {
                dx = 0;
                dy = 0;
            }
            var m: [4]f32 = .{ 1, 0, 0, 1 };
            if (flags & 8 != 0) {
                m[0] = try f2dot14(g, at);
                m[3] = m[0];
                at += 2;
            } else if (flags & 0x40 != 0) {
                m[0] = try f2dot14(g, at);
                m[3] = try f2dot14(g, at + 2);
                at += 4;
            } else if (flags & 0x80 != 0) {
                m = .{ try f2dot14(g, at), try f2dot14(g, at + 2), try f2dot14(g, at + 4), try f2dot14(g, at + 6) };
                at += 8;
            }
            const inner: Transform = .{ .m = m, .dx = dx, .dy = dy };
            try font.outlineInner(part, sink, transform.after(inner), depth + 1, parts);
            if (flags & 0x20 == 0) return;
        }
    }
};

/// Maps a point in a part's units into its parent's: `m` first, then the offset.
pub const Transform = struct {
    m: [4]f32 = .{ 1, 0, 0, 1 },
    dx: f32 = 0,
    dy: f32 = 0,

    /// No change.
    pub const identity: Transform = .{};

    fn apply(t: Transform, x: f32, y: f32) [2]f32 {
        return .{ t.m[0] * x + t.m[2] * y + t.dx, t.m[1] * x + t.m[3] * y + t.dy };
    }

    /// `outer` applied after `inner`.
    fn after(outer: Transform, inner: Transform) Transform {
        const o = outer.m;
        const i = inner.m;
        const d = outer.apply(inner.dx, inner.dy);
        return .{
            .m = .{ o[0] * i[0] + o[2] * i[1], o[1] * i[0] + o[3] * i[1], o[0] * i[2] + o[2] * i[3], o[1] * i[2] + o[3] * i[3] },
            .dx = d[0],
            .dy = d[1],
        };
    }
};

fn simple(g: []const u8, contours: usize, sink: anytype, t: Transform) Error!void {
    if (contours == 0) return;
    const points = (try u16At(g, 10 + (contours - 1) * 2)) + @as(usize, 1);
    const instructions = try u16At(g, 10 + contours * 2);
    var at: usize = 10 + contours * 2 + 2 + instructions;
    // Flags, then x deltas, then y deltas. Fixed buffers: no real glyph has 1024 points.
    if (points > most_points) return error.BadFont;
    var flags: [most_points]u8 = undefined;
    var i: usize = 0;
    while (i < points) {
        const flag = try byteAt(g, at);
        at += 1;
        var repeat: usize = 1;
        if (flag & 8 != 0) {
            repeat += try byteAt(g, at);
            at += 1;
        }
        while (repeat > 0 and i < points) : (repeat -= 1) {
            flags[i] = flag;
            i += 1;
        }
    }
    var xs: [most_points]f32 = undefined;
    var ys: [most_points]f32 = undefined;
    inline for (.{ .{ &xs, 2, 16 }, .{ &ys, 4, 32 } }) |axis| {
        var value: i32 = 0;
        for (0..points) |p| {
            const flag = flags[p];
            if (flag & axis[1] != 0) {
                const delta: i32 = try byteAt(g, at);
                at += 1;
                value += if (flag & axis[2] != 0) delta else -delta;
            } else if (flag & axis[2] == 0) {
                value += try i16At(g, at);
                at += 2;
            }
            axis[0][p] = @floatFromInt(value);
        }
    }
    var start: usize = 0;
    for (0..contours) |c| {
        const end = (try u16At(g, 10 + c * 2)) + @as(usize, 1);
        if (end <= start or end > points) return error.BadFont;
        contour(flags[start..end], xs[start..end], ys[start..end], sink, t);
        start = end;
    }
}

/// One closed contour, with TrueType's implied on-curve points between two off-curve ones.
fn contour(flags: []const u8, xs: []const f32, ys: []const f32, sink: anytype, t: Transform) void {
    const n = flags.len;
    const on = struct {
        fn on(f: u8) bool {
            return f & 1 != 0;
        }
    }.on;
    // Start at an on-curve point, or between the first two off-curve ones.
    var first: [2]f32 = undefined;
    var begin: usize = 0;
    if (on(flags[0])) {
        first = .{ xs[0], ys[0] };
        begin = 1;
    } else if (on(flags[n - 1])) {
        first = .{ xs[n - 1], ys[n - 1] };
        begin = 0;
    } else {
        first = .{ (xs[0] + xs[n - 1]) / 2, (ys[0] + ys[n - 1]) / 2 };
        begin = 0;
    }
    const start = t.apply(first[0], first[1]);
    sink.moveTo(start[0], start[1]);
    var control: ?[2]f32 = null;
    var k: usize = 0;
    const total = if (on(flags[0])) n - 1 else if (on(flags[n - 1])) n - 1 else n;
    while (k < total) : (k += 1) {
        const idx = (begin + k) % n;
        const here = [2]f32{ xs[idx], ys[idx] };
        if (on(flags[idx])) {
            const p = t.apply(here[0], here[1]);
            if (control) |c| {
                const q = t.apply(c[0], c[1]);
                sink.quadTo(q[0], q[1], p[0], p[1]);
            } else sink.lineTo(p[0], p[1]);
            control = null;
        } else {
            if (control) |c| {
                const mid = [2]f32{ (c[0] + here[0]) / 2, (c[1] + here[1]) / 2 };
                const q = t.apply(c[0], c[1]);
                const m = t.apply(mid[0], mid[1]);
                sink.quadTo(q[0], q[1], m[0], m[1]);
            }
            control = here;
        }
    }
    if (control) |c| {
        const q = t.apply(c[0], c[1]);
        sink.quadTo(q[0], q[1], start[0], start[1]);
    } else sink.lineTo(start[0], start[1]);
    sink.close();
}

fn table(data: []const u8, tag: *const [4]u8) Error!usize {
    const count = try u16At(data, 4);
    for (0..count) |i| {
        const record = 12 + i * 16;
        if (record + 16 > data.len) return error.BadFont;
        if (std.mem.eql(u8, data[record..][0..4], tag)) {
            const offset = try u32At(data, record + 8);
            if (offset >= data.len) return error.BadFont;
            return offset;
        }
    }
    return error.BadFont;
}

fn byteAt(d: []const u8, at: usize) Error!u8 {
    if (at >= d.len) return error.BadFont;
    return d[at];
}

fn u16At(d: []const u8, at: usize) Error!u16 {
    if (at > d.len or d.len - at < 2) return error.BadFont;
    return std.mem.readInt(u16, d[at..][0..2], .big);
}

fn i16At(d: []const u8, at: usize) Error!i16 {
    return @bitCast(try u16At(d, at));
}

fn u32At(d: []const u8, at: usize) Error!u32 {
    if (at > d.len or d.len - at < 4) return error.BadFont;
    return std.mem.readInt(u32, d[at..][0..4], .big);
}

fn f2dot14(d: []const u8, at: usize) Error!f32 {
    return @as(f32, @floatFromInt(try i16At(d, at))) / 16384.0;
}

/// Pair kerning from the GPOS table's `kern` feature (pair adjustment, formats 1 and 2): the x
/// advance to add between two glyphs, in font units. Fonts without it simply don't kern.
pub const Kerning = struct {
    data: []const u8,
    subtables: [32]usize = undefined,
    count: usize = 0,

    /// The kerning of a font's bytes, or null if it has none (or it can't be read).
    pub fn init(data: []const u8) ?Kerning {
        return initGpos(data) catch null;
    }

    fn initGpos(data: []const u8) Error!?Kerning {
        const gpos = table(data, "GPOS") catch return null;
        var k: Kerning = .{ .data = data };
        const features = gpos + try u16At(data, gpos + 6);
        const lookups = gpos + try u16At(data, gpos + 8);
        const lookup_count = try u16At(data, lookups);
        var seen: [64]u16 = undefined;
        var seen_len: usize = 0;
        // A bound on the work: real fonts have a few dozen features and lookups.
        var budget: usize = 4096;
        for (0..try u16At(data, features)) |f| {
            budget -|= 1;
            if (budget == 0) break;
            const record = features + 2 + f * 6;
            if (record > data.len or data.len - record < 6) return error.BadFont;
            if (!std.mem.eql(u8, data[record..][0..4], "kern")) continue;
            const feature = features + try u16At(data, record + 4);
            for (0..try u16At(data, feature + 2)) |i| {
                budget -|= 1;
                if (budget == 0) break;
                const index = try u16At(data, feature + 4 + i * 2);
                if (index >= lookup_count or std.mem.findScalar(u16, seen[0..seen_len], index) != null or seen_len == seen.len) continue;
                seen[seen_len] = index;
                seen_len += 1;
                const lookup = lookups + try u16At(data, lookups + 2 + @as(usize, index) * 2);
                const kind = try u16At(data, lookup);
                for (0..try u16At(data, lookup + 4)) |s| {
                    budget -|= 1;
                    if (budget == 0 or k.count == k.subtables.len) break;
                    var sub = lookup + try u16At(data, lookup + 6 + s * 2);
                    var sub_kind = kind;
                    if (kind == 9) {
                        sub_kind = try u16At(data, sub + 2);
                        sub = sub + try u32At(data, sub + 4);
                    }
                    if (sub_kind != 2) continue;
                    k.subtables[k.count] = sub;
                    k.count += 1;
                }
            }
        }
        return if (k.count == 0) null else k;
    }

    /// The adjustment between `left` and `right`, in font units.
    pub fn pair(k: *const Kerning, left: u16, right: u16) i16 {
        for (k.subtables[0..k.count]) |sub| {
            if (k.inSubtable(sub, left, right) catch null) |value| return value;
        }
        return 0;
    }

    fn inSubtable(k: *const Kerning, sub: usize, left: u16, right: u16) Error!?i16 {
        const d = k.data;
        const format = try u16At(d, sub);
        const covered = try coverage(d, sub + try u16At(d, sub + 2), left) orelse return null;
        const first = try u16At(d, sub + 4);
        const second = try u16At(d, sub + 6);
        const first_size = @popCount(first) * @as(usize, 2);
        const record_size = first_size + @popCount(second) * @as(usize, 2);
        // XAdvance is bit 2: its place in the record is after any placements that come first.
        // Without it the subtable still owns the pairs it lists (they move nothing sideways), but
        // a pair it doesn't list goes on to the next subtable: returning 0 for every pair here
        // hid later subtables (zui review 2026-12-09).
        const has_advance = first & 4 != 0;
        const advance_at = @popCount(first & 3) * @as(usize, 2);
        if (format == 1) {
            if (covered >= try u16At(d, sub + 8)) return null;
            const set = sub + try u16At(d, sub + 10 + covered * 2);
            // Pair sets are sorted by the second glyph: a binary search.
            const count = try u16At(d, set);
            var lo: usize = 0;
            var hi: usize = count;
            while (lo < hi) {
                const mid = lo + (hi - lo) / 2;
                const record = set + 2 + mid * (2 + record_size);
                const g = try u16At(d, record);
                if (g == right) return if (has_advance) try i16At(d, record + 2 + advance_at) else 0;
                if (g < right) lo = mid + 1 else hi = mid;
            }
            return null;
        }
        if (format == 2) {
            const class1 = try classOf(d, sub + try u16At(d, sub + 8), left);
            const class2 = try classOf(d, sub + try u16At(d, sub + 10), right);
            const count1 = try u16At(d, sub + 12);
            const count2 = try u16At(d, sub + 14);
            if (class1 >= count1 or class2 >= count2) return null;
            if (!has_advance) return 0;
            const record = sub + 16 + (@as(usize, class1) * count2 + class2) * record_size;
            return try i16At(d, record + advance_at);
        }
        return null;
    }

    fn coverage(d: []const u8, at: usize, glyph: u16) Error!?usize {
        const format = try u16At(d, at);
        if (format == 1) {
            const count = try u16At(d, at + 2);
            var lo: usize = 0;
            var hi: usize = count;
            while (lo < hi) {
                const mid = (lo + hi) / 2;
                const g = try u16At(d, at + 4 + mid * 2);
                if (g == glyph) return mid;
                if (g < glyph) lo = mid + 1 else hi = mid;
            }
            return null;
        }
        if (format == 2) {
            for (0..try u16At(d, at + 2)) |i| {
                const range = at + 4 + i * 6;
                const start = try u16At(d, range);
                const end = try u16At(d, range + 2);
                if (glyph >= start and glyph <= end) return @as(usize, try u16At(d, range + 4)) + (glyph - start);
            }
        }
        return null;
    }

    fn classOf(d: []const u8, at: usize, glyph: u16) Error!u16 {
        const format = try u16At(d, at);
        if (format == 1) {
            const start = try u16At(d, at + 2);
            const count = try u16At(d, at + 4);
            if (glyph < start or glyph - start >= count) return 0;
            return try u16At(d, at + 6 + @as(usize, glyph - start) * 2);
        }
        if (format == 2) {
            for (0..try u16At(d, at + 2)) |i| {
                const range = at + 4 + i * 6;
                if (glyph >= try u16At(d, range) and glyph <= try u16At(d, range + 2)) return try u16At(d, range + 4);
            }
        }
        return 0;
    }
};


//! TrueType fonts: reading glyph outlines, character maps, advances and pair kerning.
//!
//! A static font, or one instance of a variable font (`Font.initVariable`): the same reads, with
//! the instance's deltas from variable.zig added to each outline, advance and kerning pair.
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
const read = @import("bytes.zig");
const variable = @import("variable.zig");
const cff_mod = @import("cff.zig");

const tableOf = read.tableOf;
const byteAt = read.byteAt;
const u16At = read.u16At;
const i16At = read.i16At;
const u32At = read.u32At;
const f2dot14 = read.f2dot14;

/// The one way a font can be wrong.
pub const Error = read.Error;

/// How many component parts one composite glyph may expand to (each nesting counts).
const most_parts = 64;
/// How many points a simple glyph of a variable font may have; real ones have a few hundred. Without
/// variations there is no limit of its own, but this many count as one part more (`most_parts`): one
/// flag in Noto's emoji has 13,667.
const most_points = 1024;

/// How deep composite glyphs may nest.
const most_depth = 8;

/// A parsed font: where its tables are, and its global metrics. Holds a slice of the caller's
/// bytes, which must outlive it.
pub const Font = struct {
    data: []const u8,
    /// Where this face's list of tables is in `data`: 0 unless it is one of a collection.
    face: usize = 0,
    units_per_em: f32,
    long_loca: bool,
    glyph_count: u16,
    metric_count: u16,
    /// As `ab_glyph` reads them: OS/2 typo metrics when the font asks for them, else `hhea`.
    ascender: f32,
    descender: f32,
    /// OS/2 `usWeightClass`: 400 regular, 500 medium, 700 bold. 400 when missing. For an instance
    /// of a variable font, its `wght` coordinate.
    weight: u16,
    head: usize,
    loca: usize,
    glyf: usize,
    /// Where the outlines are when they aren't in `glyf`.
    cff: ?struct { at: usize, two: bool } = null,
    hmtx: usize,
    cmap: usize,
    cmap_format: u16,
    /// Which instance of a variable font this is. Null for a static font, and for a variable one
    /// read with `init`, which is drawn at its defaults.
    variation: ?variable.Variation = null,

    /// Reads the tables a font needs. Fails on anything that isn't a usable font: one with TrueType
    /// (`glyf`) or PostScript (`CFF `, `CFF2`) outlines.
    /// Of a collection (`.ttc`), the first face.
    pub fn init(data: []const u8) Error!Font {
        return initFace(data, 0);
    }

    /// Face `index` of a collection, a file with several fonts in it. A file with one font has only
    /// face 0. A variable font is drawn at its defaults.
    pub fn initFace(data: []const u8, index: u16) Error!Font {
        return initWith(data, index, true);
    }

    /// A font that has pictures and no outlines (strikes.zig). Asked for one, it fails.
    pub fn initPictures(data: []const u8) Error!Font {
        return initWith(data, 0, false);
    }

    fn initWith(data: []const u8, index: u16, outlines: bool) Error!Font {
        const face = try read.faceAt(data, index);
        const head = try tableOf(data, face, "head");
        const maxp = try tableOf(data, face, "maxp");
        const hhea = try tableOf(data, face, "hhea");
        const upem = try u16At(data, head + 18);
        if (upem < 16 or upem > 16384) return error.BadFont;
        var font: Font = .{
            .data = data,
            .face = face,
            .units_per_em = @floatFromInt(upem),
            .long_loca = try i16At(data, head + 50) != 0,
            .glyph_count = try u16At(data, maxp + 4),
            .metric_count = try u16At(data, hhea + 34),
            .ascender = @floatFromInt(try i16At(data, hhea + 4)),
            .descender = @floatFromInt(try i16At(data, hhea + 6)),
            .weight = 400,
            .head = head,
            // Past the end, where every read is an error.
            .loca = data.len,
            .glyf = data.len,
            .hmtx = try tableOf(data, face, "hmtx"),
            .cmap = 0,
            .cmap_format = 0,
        };
        if (outlines) {
            if (tableOf(data, face, "glyf")) |glyf| {
                font.glyf = glyf;
                font.loca = try tableOf(data, face, "loca");
            } else |_| {
                font.cff = if (tableOf(data, face, "CFF2")) |at| .{ .at = at, .two = true } else |_| .{ .at = try tableOf(data, face, "CFF "), .two = false };
                _ = try font.postScript();
            }
        }
        if (tableOf(data, face, "OS/2")) |os2| {
            font.weight = u16At(data, os2 + 4) catch 400;
            const selection = try u16At(data, os2 + 62);
            if (selection & (1 << 7) != 0) {
                font.ascender = @floatFromInt(try i16At(data, os2 + 68));
                font.descender = @floatFromInt(try i16At(data, os2 + 70));
            }
        } else |_| {}
        try font.findCmap(try tableOf(data, face, "cmap"));
        return font;
    }

    /// Where a line under words goes, in font units: how far its top is below the baseline, and how thick it is.
    pub const Underline = struct { down: f32, thick: f32 };

    /// The line under words as the font's maker wants it (`post`). For a font that says nothing of use there it is
    /// where most fonts have it: a tenth of the em down, a twentieth thick. Never below the line box.
    pub fn underline(f: *const Font) Underline {
        var line: Underline = .{ .down = f.units_per_em / 10, .thick = f.units_per_em / 20 };
        if (tableOf(f.data, f.face, "post")) |post| said: {
            const down = -@as(f32, @floatFromInt(i16At(f.data, post + 8) catch break :said));
            const thick: f32 = @floatFromInt(i16At(f.data, post + 10) catch break :said);
            // A font of pictures has the line an em further down, others have zeros.
            if (thick > 0 and down > 0 and down + thick <= f.units_per_em / 2) line = .{ .down = down, .thick = thick };
        } else |_| {}
        line.down = @max(@min(line.down, -f.descender - line.thick), 0);
        return line;
    }

    /// One instance of a variable font: the outlines, advances and kerning the font has at
    /// `settings`. An axis they don't name is at its default, and a value past an axis's end is at
    /// that end. `variable.axes` lists what the font can vary.
    pub fn initVariable(data: []const u8, settings: []const variable.Coordinate) variable.Error!Font {
        return initFaceVariable(data, 0, settings);
    }

    /// `initVariable`, for face `index` of a collection.
    pub fn initFaceVariable(data: []const u8, index: u16, settings: []const variable.Coordinate) variable.Error!Font {
        var font: Font = try .initFace(data, index);
        const v: variable.Variation = try .initFace(data, font.face, settings);
        font.ascender += v.ascender;
        font.descender += v.descender;
        // An axis may reach past a u16, if never in a real font.
        if (v.weight) |w| font.weight = @trunc(@round(std.math.clamp(w, 0, 65535)));
        font.variation = v;
        return font;
    }

    /// Where the parts of its `CFF ` or `CFF2` table are. Read for each glyph: it takes a fraction of what drawing the
    /// glyph does, and every face would have to hold it.
    pub fn postScript(font: *const Font) Error!cff_mod.Cff {
        const c = font.cff orelse return error.BadFont;
        return .init(font.data, c.at, c.two);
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
        // Sorted by where they end: the first that doesn't end before the character.
        var i: usize = 0;
        var hi: usize = segments;
        while (i < hi) {
            const mid = i + (hi - i) / 2;
            if (try u16At(d, ends + mid * 2) < char) i = mid + 1 else hi = mid;
        }
        if (i == segments) return 0;
        const start = try u16At(d, starts + i * 2);
        if (char < start) return 0;
        const delta = try u16At(d, deltas + i * 2);
        const range = try u16At(d, ranges + i * 2);
        if (range == 0) return @truncate(@as(u32, char) +% delta);
        const glyph_at = ranges + i * 2 + range + (char - start) * 2;
        const glyph = try u16At(d, glyph_at);
        return if (glyph == 0) 0 else @truncate(@as(u32, glyph) +% delta);
    }

    /// Which blocks of 256 characters the font has any of, a bit for each: never too few, now and then one too many.
    /// For looking through many fonts without keeping them.
    pub fn blocks(font: *const Font) [768]bool {
        var has: [768]bool = @splat(false);
        font.markBlocks(&has) catch {};
        return has;
    }

    fn markBlocks(font: *const Font, has: *[768]bool) Error!void {
        const d = font.data;
        const at = font.cmap;
        const wide = font.cmap_format == 12;
        const count: usize = if (wide) try u32At(d, at + 12) else try u16At(d, at + 6) / 2;
        // No font has more characters than this.
        for (0..@min(count, 65536)) |i| {
            const first: u32, const last: u32 = if (wide) .{
                try u32At(d, at + 16 + i * 12),
                try u32At(d, at + 16 + i * 12 + 4),
            } else .{
                try u16At(d, at + 14 + count * 2 + 2 + i * 2),
                try u16At(d, at + 14 + i * 2),
            };
            if (first > last or first >> 8 >= has.len) continue;
            @memset(has[first >> 8 .. @min(last >> 8, has.len - 1) + 1], true);
        }
    }

    /// How far the pen moves after a glyph, in font units.
    pub fn advance(font: *const Font, glyph: u16) f32 {
        const index = @min(glyph, font.metric_count -| 1);
        const own: f32 = @floatFromInt(u16At(font.data, font.hmtx + @as(usize, index) * 4) catch 0);
        const v = if (font.variation) |*v| v else return own;
        const more = v.advance(font.data, glyph) orelse if (font.cff != null) 0 else blk: {
            // No HVAR: the advance is how far apart the glyph's first two phantom points are.
            const p = font.phantoms(v, glyph) catch break :blk 0;
            break :blk p[1] - p[0];
        };
        return @max(own + more, 0);
    }

    /// How far the points that stand for a glyph's origin and its advance move along the line in
    /// this instance. A composite may take both from one of its parts ("use my metrics").
    fn phantoms(font: *const Font, v: *const variable.Variation, whole: u16) Error![2]f32 {
        var glyph = whole;
        for (0..most_depth) |_| {
            const g = try font.glyphRange(glyph);
            const contours = if (g.len == 0) 0 else try i16At(g, 0);
            var points: usize = 0;
            if (contours > 0) {
                points = @as(usize, try u16At(g, 10 + (@as(usize, @intCast(contours)) - 1) * 2)) + 1;
            } else if (contours < 0) {
                var parts: Parts = .{ .g = g };
                var from: ?u16 = null;
                while (try parts.next()) |p| {
                    points += 1;
                    if (points > most_points) return error.BadFont;
                    if (p.flags & 0x200 != 0) from = p.glyph;
                }
                if (from) |part| {
                    glyph = part;
                    continue;
                }
            }
            return phantomsOf(v, font.data, glyph, points);
        }
        return error.BadFont;
    }

    noinline fn phantomsOf(v: *const variable.Variation, data: []const u8, glyph: u16, points: usize) Error![2]f32 {
        if (points > most_points) return error.BadFont;
        var dx: [variable.most_points]f32 = undefined;
        var dy: [variable.most_points]f32 = undefined;
        // Phantom points are always listed or left alone, never interpolated: no outline needed.
        try v.deltas(data, glyph, null, dx[0 .. points + 4], dy[0 .. points + 4]);
        return .{ dx[points], dx[points + 1] };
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

    /// The box the font says a glyph's outline stays in: least x and y, then most, in font units.
    /// Null for one with no outline. Not of an instance: its points may be elsewhere. Only TrueType
    /// outlines have one.
    pub fn box(font: *const Font, glyph: u16) Error!?[4]f32 {
        const g = try font.glyphRange(glyph);
        if (g.len == 0) return null;
        var b: [4]f32 = undefined;
        for (&b, 0..) |*v, i| v.* = @floatFromInt(try i16At(g, 2 + i * 2));
        return b;
    }

    /// Feeds a glyph's outline to `sink` (`moveTo`, `lineTo`, `quadTo`, `close`), in font units,
    /// moved and scaled by `transform`. `draw.Raster` is such a sink.
    pub fn outline(font: *const Font, glyph: u16, sink: anytype, transform: Transform) Error!void {
        if (font.cff != null) {
            const c = try font.postScript();
            var out: FromCubic(@TypeOf(sink)) = .{ .sink = sink, .t = transform, .em = font.units_per_em };
            return c.outline(font.data, if (font.variation) |*v| v else null, glyph, out.asSink());
        }
        var parts: u32 = 0;
        var t = transform;
        if (font.variation) |*v| {
            // The origin moves with its phantom point, unless the font says it never does.
            const flags = u16At(font.data, font.head + 16) catch 0;
            if (flags & 2 == 0) t = transform.after(.{ .dx = -(try font.phantoms(v, glyph))[0] });
        }
        return font.outlineInner(glyph, sink, t, 0, &parts);
    }

    fn outlineInner(font: *const Font, glyph: u16, sink: anytype, transform: Transform, depth: u8, parts: *u32) Error!void {
        if (depth > most_depth) return error.BadFont;
        parts.* += 1;
        if (parts.* > most_parts) return error.BadFont;
        const g = try font.glyphRange(glyph);
        if (g.len == 0) return; // a space
        const contours = try i16At(g, 0);
        const v = if (font.variation) |*v| v else null;
        if (contours >= 0) {
            if (v) |instance| return simpleVaried(font.data, instance, glyph, g, @intCast(contours), sink, transform);
            parts.* += try simple(g, @intCast(contours), sink, transform, most_parts - parts.*);
            return;
        }
        // A composite: other glyphs, each moved (and maybe scaled).
        var dx: [most_parts + 4]f32 = @splat(0);
        var dy: [most_parts + 4]f32 = @splat(0);
        if (v) |instance| {
            // An instance moves the parts as if each were a point.
            var count: usize = 0;
            var it: Parts = .{ .g = g };
            while (try it.next()) |_| {
                count += 1;
                if (count > most_parts) return error.BadFont;
            }
            try instance.deltas(font.data, glyph, null, dx[0 .. count + 4], dy[0 .. count + 4]);
        }
        var it: Parts = .{ .g = g };
        var i: usize = 0;
        while (try it.next()) |p| : (i += 1) {
            var inner: Transform = .{ .m = p.m, .dx = p.dx, .dy = p.dy };
            // Matched points instead of offsets: rare, and not in the fonts we use.
            if (p.flags & 2 == 0) {
                inner.dx = 0;
                inner.dy = 0;
            } else if (i < dx.len) { // past it, the budget of parts stops the loop anyway
                inner.dx += dx[i];
                inner.dy += dy[i];
            }
            try font.outlineInner(p.glyph, sink, transform.after(inner), depth + 1, parts);
        }
    }
};

/// What `cff.Cff.outline` draws to, for a sink that takes only quadratic curves.
fn FromCubic(comptime S: type) type {
    return struct {
        const Self = @This();
        sink: S,
        t: Transform,
        em: f32,
        pen: [2]f32 = .{ 0, 0 },

        fn asSink(f: *Self) cff_mod.Sink {
            return .{ .to = f, .move = move, .line = line, .curve = curve, .close = close };
        }
        fn of(to: *anyopaque) *Self {
            return @ptrCast(@alignCast(to));
        }
        fn move(to: *anyopaque, p: [2]f32) void {
            const f = of(to);
            f.pen = p;
            const at = f.t.apply(p[0], p[1]);
            f.sink.moveTo(at[0], at[1]);
        }
        fn line(to: *anyopaque, p: [2]f32) void {
            const f = of(to);
            f.pen = p;
            const at = f.t.apply(p[0], p[1]);
            f.sink.lineTo(at[0], at[1]);
        }
        fn curve(to: *anyopaque, a: [2]f32, b: [2]f32, p: [2]f32) void {
            const f = of(to);
            cff_mod.quads(f.pen, a, b, p, f.em, f);
            f.pen = p;
        }
        fn close(to: *anyopaque) void {
            of(to).sink.close();
        }
        /// For `cff.quads`.
        pub fn quadTo(f: *Self, cx: f32, cy: f32, x: f32, y: f32) void {
            const by = f.t.apply(cx, cy);
            const at = f.t.apply(x, y);
            f.sink.quadTo(by[0], by[1], at[0], at[1]);
        }
    };
}

/// Walks a composite glyph's parts.
const Parts = struct {
    g: []const u8,
    at: usize = 10,
    more: bool = true,

    const Part = struct { flags: u16, glyph: u16, dx: f32, dy: f32, m: [4]f32 };

    fn next(it: *Parts) Error!?Part {
        if (!it.more) return null;
        const g = it.g;
        var at = it.at;
        const flags = try u16At(g, at);
        var p: Part = .{ .flags = flags, .glyph = try u16At(g, at + 2), .dx = 0, .dy = 0, .m = .{ 1, 0, 0, 1 } };
        at += 4;
        if (flags & 1 != 0) {
            p.dx = @floatFromInt(try i16At(g, at));
            p.dy = @floatFromInt(try i16At(g, at + 2));
            at += 4;
        } else {
            p.dx = @floatFromInt(@as(i8, @bitCast(try byteAt(g, at))));
            p.dy = @floatFromInt(@as(i8, @bitCast(try byteAt(g, at + 1))));
            at += 2;
        }
        if (flags & 8 != 0) {
            p.m[0] = try f2dot14(g, at);
            p.m[3] = p.m[0];
            at += 2;
        } else if (flags & 0x40 != 0) {
            p.m[0] = try f2dot14(g, at);
            p.m[3] = try f2dot14(g, at + 2);
            at += 4;
        } else if (flags & 0x80 != 0) {
            p.m = .{ try f2dot14(g, at), try f2dot14(g, at + 2), try f2dot14(g, at + 4), try f2dot14(g, at + 6) };
            at += 8;
        }
        it.at = at;
        it.more = flags & 0x20 != 0;
        return p;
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

/// A simple glyph's points, read into fixed buffers: no real glyph has 1024.
const Outline = struct {
    flags: [most_points]u8 = undefined,
    xs: [most_points]f32 = undefined,
    ys: [most_points]f32 = undefined,

    /// Reads a glyph of one contour or more; returns how many points it has.
    fn load(o: *Outline, g: []const u8, contours: usize) Error!usize {
        const points = (try u16At(g, 10 + (contours - 1) * 2)) + @as(usize, 1);
        const instructions = try u16At(g, 10 + contours * 2);
        var at: usize = 10 + contours * 2 + 2 + instructions;
        // Flags, then x deltas, then y deltas.
        if (points > most_points) return error.BadFont;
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
                o.flags[i] = flag;
                i += 1;
            }
        }
        inline for (.{ .{ &o.xs, 2, 16 }, .{ &o.ys, 4, 32 } }) |axis| {
            var value: i32 = 0;
            for (0..points) |p| {
                const flag = o.flags[p];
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
        return points;
    }

    /// Feeds the contours to `sink`.
    fn draw(o: *const Outline, g: []const u8, contours: usize, points: usize, sink: anytype, t: Transform) Error!void {
        var start: usize = 0;
        for (0..contours) |c| {
            const end = (try u16At(g, 10 + c * 2)) + @as(usize, 1);
            if (end <= start or end > points) return error.BadFont;
            contour(o.flags[start..end], o.xs[start..end], o.ys[start..end], sink, t);
            start = end;
        }
    }
};

/// Feeds a glyph's contours to `sink`, reading its points one by one. Returns how many parts it counts
/// as beside its own: one for each 1024 points, at most `room`.
fn simple(g: []const u8, contours: usize, sink: anytype, t: Transform, room: u32) Error!u32 {
    if (contours == 0) return 0;
    const total = (try u16At(g, 10 + (contours - 1) * 2)) + @as(usize, 1);
    const more: u32 = @intCast((total - 1) / most_points);
    if (more > room) return error.BadFont;
    var points: Points = try .init(g, 10 + contours * 2 + 2 + try u16At(g, 10 + contours * 2), total);
    var start: usize = 0;
    for (0..contours) |c| {
        const end = (try u16At(g, 10 + c * 2)) + @as(usize, 1);
        if (end <= start or end > total) return error.BadFont;
        try stream(&points, end - start, sink, t);
        start = end;
    }
    return more;
}

/// Reads a simple glyph's points in order: its flags, x steps and y steps are three lists.
const Points = struct {
    g: []const u8,
    flags: usize,
    xs: usize,
    ys: usize,
    flag: u8 = 0,
    /// How many more points have the same flag.
    repeat: u8 = 0,
    x: i32 = 0,
    y: i32 = 0,

    const Point = struct { on: bool, at: [2]f32 };

    /// `total` points whose flags start at `at`. Checks that all of the lists are there.
    fn init(g: []const u8, at: usize, total: usize) Error!Points {
        // Where the x steps start, and how long they and the y steps are, is known once the flags
        // have been read.
        var flags = at;
        var xs: usize = 0;
        var ys: usize = 0;
        var left = total;
        while (left > 0) {
            const flag = try byteAt(g, flags);
            flags += 1;
            var n: usize = 1;
            if (flag & 8 != 0) {
                n += try byteAt(g, flags);
                flags += 1;
            }
            n = @min(n, left);
            left -= n;
            xs += n * @as(usize, if (flag & 2 != 0) 1 else if (flag & 16 == 0) 2 else 0);
            ys += n * @as(usize, if (flag & 4 != 0) 1 else if (flag & 32 == 0) 2 else 0);
        }
        if (xs + ys > g.len - flags) return error.BadFont;
        return .{ .g = g, .flags = at, .xs = flags, .ys = flags + xs };
    }

    fn step(g: []const u8, at: *usize, flag: u8, short: u8, same: u8) Error!i32 {
        if (flag & short != 0) {
            const delta: i32 = try byteAt(g, at.*);
            at.* += 1;
            return if (flag & same != 0) delta else -delta;
        }
        if (flag & same != 0) return 0;
        const delta: i32 = try i16At(g, at.*);
        at.* += 2;
        return delta;
    }

    fn next(p: *Points) Error!Point {
        if (p.repeat > 0) p.repeat -= 1 else {
            p.flag = try byteAt(p.g, p.flags);
            p.flags += 1;
            if (p.flag & 8 != 0) {
                p.repeat = try byteAt(p.g, p.flags);
                p.flags += 1;
            }
        }
        p.x += try step(p.g, &p.xs, p.flag, 2, 16);
        p.y += try step(p.g, &p.ys, p.flag, 4, 32);
        return .{ .on = p.flag & 1 != 0, .at = .{ @floatFromInt(p.x), @floatFromInt(p.y) } };
    }
};

/// `contour` for points that are read as they come.
fn stream(points: *Points, n: usize, sink: anytype, t: Transform) Error!void {
    const first = try points.next();
    // Start at an on-curve point, or between the first two off-curve ones.
    var begin = first.at;
    var control: ?[2]f32 = null;
    // Points still to be drawn: not the last one when it is the start.
    var left = n - 1;
    if (!first.on) {
        // Rare: the start is known only at the end.
        var ahead = points.*;
        var last = first;
        for (0..left) |_| last = try ahead.next();
        if (last.on) {
            begin = last.at;
            left -|= 1;
        } else begin = .{ (first.at[0] + last.at[0]) / 2, (first.at[1] + last.at[1]) / 2 };
        control = first.at;
    }
    const start = t.apply(begin[0], begin[1]);
    sink.moveTo(start[0], start[1]);
    for (0..left) |_| {
        const p = try points.next();
        const here = t.apply(p.at[0], p.at[1]);
        if (control) |c| {
            const q = t.apply(c[0], c[1]);
            const to = if (p.on) here else t.apply((c[0] + p.at[0]) / 2, (c[1] + p.at[1]) / 2);
            sink.quadTo(q[0], q[1], to[0], to[1]);
        } else if (p.on) sink.lineTo(here[0], here[1]);
        control = if (p.on) null else p.at;
    }
    if (left < n - 1) _ = try points.next();
    if (control) |c| {
        const q = t.apply(c[0], c[1]);
        sink.quadTo(q[0], q[1], start[0], start[1]);
    } else sink.lineTo(start[0], start[1]);
    sink.close();
}

/// `simple`, with each point moved to where this instance has it.
noinline fn simpleVaried(data: []const u8, v: *const variable.Variation, glyph: u16, g: []const u8, contours: usize, sink: anytype, t: Transform) Error!void {
    if (contours == 0) return;
    var o: Outline = .{};
    const points = try o.load(g, contours);
    var dx: [variable.most_points]f32 = undefined;
    var dy: [variable.most_points]f32 = undefined;
    const shape: variable.Shape = .{ .xs = o.xs[0..points], .ys = o.ys[0..points], .glyph = g, .contours = contours };
    try v.deltas(data, glyph, shape, dx[0 .. points + 4], dy[0 .. points + 4]);
    for (o.xs[0..points], dx[0..points]) |*x, d| x.* += d;
    for (o.ys[0..points], dy[0..points]) |*y, d| y.* += d;
    return o.draw(g, contours, points, sink, t);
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

/// Pair kerning from the GPOS table's `kern` feature (pair adjustment, formats 1 and 2): the x
/// advance to add between two glyphs, in font units. Fonts without it simply don't kern.
pub const Kerning = struct {
    data: []const u8,
    subtables: [32]usize = undefined,
    /// Which lookup each subtable belongs to, as the position it was found in.
    lookups: [32]u8 = undefined,
    count: usize = 0,

    /// The kerning of a font's bytes, or null if it has none (or it can't be read).
    pub fn init(data: []const u8) ?Kerning {
        return initGpos(data, read.faceAt(data, 0) catch return null) catch null;
    }

    /// The kerning of a font that was read, also of one in a collection.
    pub fn of(font: *const Font) ?Kerning {
        return initGpos(font.data, font.face) catch null;
    }

    fn initGpos(data: []const u8, face: usize) Error!?Kerning {
        const gpos = tableOf(data, face, "GPOS") catch return null;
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
                    k.lookups[k.count] = @intCast(seen_len - 1); // `seen` holds 64
                    k.count += 1;
                }
            }
        }
        return if (k.count == 0) null else k;
    }

    /// The adjustment between `left` and `right`, in font units: a variable font's at its defaults.
    ///
    /// Only the first subtable that covers the pair counts, even when it says 0 and belongs to one
    /// of several lookups. Static text has always been laid out this way; Inter keeps the kerning
    /// of quotes, brackets and dashes before some letters in a later lookup, which this misses.
    pub fn pair(k: *const Kerning, left: u16, right: u16) i16 {
        for (k.subtables[0..k.count]) |sub| {
            if (k.inSubtable(sub, left, right) catch null) |found| return found.value;
        }
        return 0;
    }

    /// The adjustment between `left` and `right` in an instance of a variable font, in font units.
    /// Every lookup adjusts the pair, each with its first subtable that covers it, as the
    /// specification says and HarfBuzz does.
    pub fn pairVaried(k: *const Kerning, left: u16, right: u16, v: *const variable.Variation) f32 {
        var sum: f32 = 0;
        var done: ?u8 = null;
        for (k.subtables[0..k.count], k.lookups[0..k.count]) |sub, lookup| {
            if (done == lookup) continue;
            const found = k.inSubtable(sub, left, right) catch null orelse continue;
            done = lookup;
            sum += @floatFromInt(found.value);
            if (found.varies != 0) sum += v.kern(k.data, found.varies);
        }
        return sum;
    }

    /// A pair's adjustment at the defaults, and where the table is that says how it varies (0 for
    /// none).
    const Pair = struct { value: i16, varies: usize = 0 };

    /// Reads the x advance of the value record at `at`, whose offsets count from `base`.
    fn valueAt(d: []const u8, at: usize, base: usize, format: u16) Error!Pair {
        // XAdvance is bit 2 and its VariationIndex offset bit 6: each is after the values of the
        // lower bits. A font that breaks off before the offset keeps its plain value.
        const value = try i16At(d, at + @popCount(format & 3) * @as(usize, 2));
        if (format & 0x40 == 0) return .{ .value = value };
        const offset = u16At(d, at + @popCount(format & 0x3f) * @as(usize, 2)) catch 0;
        return .{ .value = value, .varies = if (offset == 0) 0 else base + offset };
    }

    fn inSubtable(k: *const Kerning, sub: usize, left: u16, right: u16) Error!?Pair {
        const d = k.data;
        const format = try u16At(d, sub);
        const covered = try coverage(d, sub + try u16At(d, sub + 2), left) orelse return null;
        const first = try u16At(d, sub + 4);
        const second = try u16At(d, sub + 6);
        const first_size = @popCount(first) * @as(usize, 2);
        const record_size = first_size + @popCount(second) * @as(usize, 2);
        // Without an x advance the subtable still owns the pairs it lists (they move nothing
        // sideways), but a pair it doesn't list goes on to the next subtable: returning 0 for
        // every pair here hid later subtables (zui review 2026-12-09).
        const has_advance = first & 4 != 0;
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
                if (g == right) return if (has_advance) try valueAt(d, record + 2, set, first) else .{ .value = 0 };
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
            if (!has_advance) return .{ .value = 0 };
            const record = sub + 16 + (@as(usize, class1) * count2 + class2) * record_size;
            return try valueAt(d, record, sub, first);
        }
        return null;
    }

    /// Which of the glyphs a coverage table lists `glyph` is, or null when it isn't there. Every
    /// OpenType layout table has these, not only kerning.
    pub fn coverage(d: []const u8, at: usize, glyph: u16) Error!?usize {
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
            const range = try findRange(d, at + 2, glyph) orelse return null;
            return @as(usize, try u16At(d, range + 4)) + (glyph - try u16At(d, range));
        }
        return null;
    }

    /// The range record (start, end, value; 6 bytes each, after a u16 count at `at`) holding
    /// `glyph`, by binary search: the spec keeps them in start order, and HarfBuzz searches them
    /// the same way. A linear scan cost 84% of drawing a line of Inter (2026-12-11). A font that
    /// breaks the order loses some kerning, nothing else.
    fn findRange(d: []const u8, at: usize, glyph: u16) Error!?usize {
        var lo: usize = 0;
        var hi: usize = try u16At(d, at);
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            const range = at + 2 + mid * 6;
            if (glyph < try u16At(d, range)) {
                hi = mid;
            } else if (glyph > try u16At(d, range + 2)) {
                lo = mid + 1;
            } else return range;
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
            const range = try findRange(d, at + 2, glyph) orelse return 0;
            return try u16At(d, range + 4);
        }
        return 0;
    }
};

const testing = std.testing;
const draw = @import("draw");

test "a pair subtable with no x advance doesn't hide a later one that has it" {
    // Two PairPos format 1 subtables for first glyph 5. The first adjusts only the x placement
    // (value format 1), and only for (5, 9); the second kerns (5, 7) by -50 (value format 4).
    const words = [_]u16{
        // Subtable 1 at 0: format, coverage, value formats, one pair set.
        1, 12, 1, 0, 1, 18,
        // Its coverage at 12: format 1, one glyph.
        1, 1,  5,
        // Its pair set at 18: one record, (9, x placement -30).
        1, 9, @bitCast(@as(i16, -30)),
        // Subtable 2 at 24.
        1, 12, 4, 0, 1, 18,
        1, 1,  5, 1, 7, @bitCast(@as(i16, -50)),
    };
    var bytes: [words.len * 2]u8 = undefined;
    for (words, 0..) |w, i| std.mem.writeInt(u16, bytes[i * 2 ..][0..2], w, .big);
    var k: Kerning = .{ .data = &bytes };
    k.subtables[0] = 0;
    k.subtables[1] = 24;
    k.count = 2;
    // The first subtable has no record for (5, 7): the second one is asked (zui review 2026-12-09).
    try testing.expectEqual(@as(i16, -50), k.pair(5, 7));
    // It has one for (5, 9): that pair is the first subtable's, which moves nothing sideways.
    try testing.expectEqual(@as(i16, 0), k.pair(5, 9));
    try testing.expectEqual(@as(i16, 0), k.pair(6, 7));
}

test "the range search finds what a scan finds, in every range table of Inter's kerning" {
    const inter = try Font.init(@embedFile("inter_medium"));
    const k = Kerning.init(inter.data) orelse return error.NoKerning;
    const d = inter.data;
    var tables: usize = 0;
    for (k.subtables[0..k.count]) |sub| {
        // Coverage, and for class pairs both class tables: every one in range-record form.
        var at: [3]usize = .{ sub + try u16At(d, sub + 2), 0, 0 };
        if (try u16At(d, sub) == 2) {
            at[1] = sub + try u16At(d, sub + 8);
            at[2] = sub + try u16At(d, sub + 10);
        }
        for (at) |t| {
            if (t == 0 or try u16At(d, t) != 2) continue;
            tables += 1;
            for (0..inter.glyph_count + 1) |g| {
                const glyph: u16 = @intCast(g);
                // The scan the search replaced.
                var want: ?usize = null;
                for (0..try u16At(d, t + 2)) |i| {
                    const range = t + 4 + i * 6;
                    if (glyph >= try u16At(d, range) and glyph <= try u16At(d, range + 2)) {
                        want = range;
                        break;
                    }
                }
                try testing.expectEqual(want, try Kerning.findRange(d, t + 2, glyph));
            }
        }
    }
    // Inter's kerning is all class pairs: the search must really have been tried.
    try testing.expect(tables >= 2);
}

test "a damaged range table loses kerning, never memory safety" {
    // The search trusts the start order, so a broken table is the case to try: random bytes over
    // the records and counts past the end of the font. Every answer must still be one of the
    // table's own records, inside the font, or null or an error (the memory check of 2026-12-11).
    const inter = try Font.init(@embedFile("inter_medium"));
    const k = Kerning.init(inter.data) orelse return error.NoKerning;
    const d = try testing.allocator.dupe(u8, inter.data);
    defer testing.allocator.free(d);
    var prng: std.Random.DefaultPrng = .init(0x2026_1211);
    const rnd = prng.random();
    var tried: usize = 0;
    for (k.subtables[0..k.count]) |sub| {
        if (try u16At(inter.data, sub) != 2) continue;
        for ([_]usize{ 2, 8, 10 }) |field| {
            const t = sub + try u16At(inter.data, sub + field);
            if (try u16At(inter.data, t) != 2) continue;
            const count = try u16At(inter.data, t + 2);
            for (0..200) |round| {
                @memcpy(d, inter.data);
                // A count up to 0xffff, often running past the end of the font.
                if (round % 3 == 0) std.mem.writeInt(u16, d[t + 2 ..][0..2], rnd.int(u16), .big);
                for (0..rnd.uintAtMost(usize, 16)) |_| {
                    d[t + 4 + rnd.uintLessThan(usize, @as(usize, count) * 6)] = rnd.int(u8);
                }
                // The table cut short, too.
                const len = if (round % 5 == 0) t + 4 + rnd.uintLessThan(usize, @as(usize, count) * 6) else d.len;
                const cut = d[0..len];
                const records = std.mem.readInt(u16, d[t + 2 ..][0..2], .big);
                for (0..inter.glyph_count + 2) |g| {
                    const found = Kerning.findRange(cut, t + 2, @intCast(g)) catch continue orelse continue;
                    try testing.expect(found + 6 <= cut.len);
                    try testing.expect(found >= t + 4 and (found - t - 4) % 6 == 0);
                    try testing.expect((found - t - 4) / 6 < records);
                }
                // And the whole pair lookup on the damaged font.
                if (Kerning.init(cut)) |broken| {
                    for (0..64) |_| _ = broken.pair(rnd.uintAtMost(u16, inter.glyph_count), rnd.uintAtMost(u16, inter.glyph_count));
                }
                tried += 1;
            }
        }
    }
    try testing.expect(tried >= 400);
}

test "the bundled fonts read, draw and kern" {
    const inter = try Font.init(@embedFile("inter_medium"));
    try testing.expectEqual(@as(u16, 500), inter.weight);
    const a = inter.glyphIndex('A');
    const v = inter.glyphIndex('V');
    try testing.expect(a != 0 and v != 0);
    const kerning = Kerning.init(inter.data) orelse return error.NoKerning;
    // "AV" is the classic kerned pair: it moves closer.
    try testing.expect(kerning.pair(a, v) < 0);
    var mask: [40 * 40]f32 = @splat(0);
    var acc: [42 * 40]f32 = undefined;
    var r: draw.Raster = .init(&acc, 40, 40);
    r.scale = 24.0 / inter.units_per_em;
    r.origin_x = 2;
    r.origin_y = 30;
    try inter.outline(a, &r, .identity);
    r.finish(&mask);
    var ink: f32 = 0;
    for (mask) |m| ink += m;
    try testing.expect(ink > 30 and ink < 400);
}

test "the line under words is where the font says, and never below the line box" {
    const inter: Font = try .init(@embedFile("inter_medium"));
    // It says 340, and that line would end 3 below its own line box.
    try testing.expectEqual(Font.Underline{ .down = 337, .thick = 157 }, inter.underline());
    // This one has no table for it.
    var buf: [4096]u8 = @splat(0);
    var bare: Font = try .init(try buildSelfComposite(&buf));
    bare.descender = -250;
    try testing.expectEqual(Font.Underline{ .down = 100, .thick = 50 }, bare.underline());
    bare.descender = -120;
    try testing.expectEqual(70, bare.underline().down);
    bare.descender = 0;
    try testing.expectEqual(0, bare.underline().down);
    // Nothing of use in the table, or a line far away: as if it said nothing.
    const bytes = try testing.allocator.dupe(u8, inter.data);
    defer testing.allocator.free(bytes);
    const post = try tableOf(bytes, 0, "post");
    for ([_][2]i16{ .{ 0, 0 }, .{ -1900, 100 }, .{ 300, 100 }, .{ -300, -5 } }) |said| {
        std.mem.writeInt(i16, bytes[post + 8 ..][0..2], said[0], .big);
        std.mem.writeInt(i16, bytes[post + 10 ..][0..2], said[1], .big);
        const odd: Font = try .init(bytes);
        try testing.expectEqual(Font.Underline{ .down = 204.8, .thick = 102.4 }, odd.underline());
    }
}

test "characters past the BMP, and missing ones, map to a glyph or to 0" {
    const inter = try Font.init(@embedFile("inter_medium"));
    try testing.expectEqual(@as(u16, 0), inter.glyphIndex(0x10ffff));
    try testing.expect(inter.glyphIndex(0x2026) != 0); // the ellipsis
    try testing.expect(inter.glyphIndex('0') != 0);
}

test "a composite made of itself many times stops instead of running for ever" {
    // A tiny font: one composite glyph whose 100 parts each name glyph 0 itself.
    var buf: [4096]u8 = @splat(0);
    const g = try buildSelfComposite(&buf);
    const font = try Font.init(g);
    const Sink = struct {
        n: usize = 0,
        fn moveTo(s: *@This(), _: f32, _: f32) void {
            s.n += 1;
        }
        fn lineTo(s: *@This(), _: f32, _: f32) void {
            s.n += 1;
        }
        fn quadTo(s: *@This(), _: f32, _: f32, _: f32, _: f32) void {
            s.n += 1;
        }
        fn close(s: *@This()) void {
            s.n += 1;
        }
    };
    var sink: Sink = .{};
    try testing.expectError(error.BadFont, font.outline(0, &sink, .identity));
}

/// Writes a minimal font (head, maxp, hhea, loca, glyf, hmtx, cmap) whose glyph 0 is a composite of
/// 100 copies of itself. Returns the bytes used.
fn buildSelfComposite(buf: []u8) ![]const u8 {
    const tags = [_]*const [4]u8{ "cmap", "glyf", "head", "hhea", "hmtx", "loca", "maxp" };
    const header = 12 + tags.len * 16;
    var at: usize = header;
    var offsets: [tags.len]usize = undefined;
    // cmap: one format 4 subtable with the 0xffff end segment only.
    offsets[0] = at;
    const cmap = buf[at..];
    std.mem.writeInt(u16, cmap[2..4], 1, .big);
    std.mem.writeInt(u16, cmap[4..6], 3, .big);
    std.mem.writeInt(u16, cmap[6..8], 1, .big);
    std.mem.writeInt(u32, cmap[8..12], 12, .big);
    const sub = cmap[12..];
    std.mem.writeInt(u16, sub[0..2], 4, .big);
    std.mem.writeInt(u16, sub[6..8], 2, .big);
    std.mem.writeInt(u16, sub[14..16], 0xffff, .big);
    std.mem.writeInt(u16, sub[18..20], 0xffff, .big);
    at += 12 + 24;
    // glyf: a composite of 100 parts, each glyph 0 with byte offsets, "more components" set.
    offsets[1] = at;
    const glyf = buf[at..];
    std.mem.writeInt(i16, glyf[0..2], -1, .big);
    var p: usize = 10;
    for (0..100) |i| {
        std.mem.writeInt(u16, glyf[p..][0..2], if (i < 99) 0x22 else 0x02, .big);
        std.mem.writeInt(u16, glyf[p + 2 ..][0..2], 0, .big);
        p += 6;
    }
    const glyf_len = p;
    at += (glyf_len + 3) & ~@as(usize, 3);
    offsets[2] = at; // head
    std.mem.writeInt(u16, buf[at + 18 ..][0..2], 1000, .big);
    std.mem.writeInt(i16, buf[at + 50 ..][0..2], 1, .big); // long loca
    at += 56;
    offsets[3] = at; // hhea
    std.mem.writeInt(u16, buf[at + 34 ..][0..2], 1, .big);
    at += 36;
    offsets[4] = at; // hmtx
    std.mem.writeInt(u16, buf[at..][0..2], 500, .big);
    at += 4;
    offsets[5] = at; // loca: glyph 0 is the whole glyf table
    std.mem.writeInt(u32, buf[at + 4 ..][0..4], @intCast(glyf_len), .big);
    at += 8;
    offsets[6] = at; // maxp
    std.mem.writeInt(u16, buf[at + 4 ..][0..2], 1, .big);
    at += 6;
    std.mem.writeInt(u16, buf[4..6], tags.len, .big);
    for (tags, 0..) |tag, i| {
        const rec = buf[12 + i * 16 ..];
        @memcpy(rec[0..4], tag);
        std.mem.writeInt(u32, rec[8..12], @intCast(offsets[i]), .big);
    }
    return buf[0..at];
}

test "reading points one by one gives the lines and curves reading them all first gives" {
    const Log = struct {
        hash: std.hash.Wyhash = .init(0),
        fn add(l: *@This(), kind: u8, v: []const f32) void {
            l.hash.update(&.{kind});
            l.hash.update(std.mem.sliceAsBytes(v));
        }
        pub fn moveTo(l: *@This(), x: f32, y: f32) void {
            l.add(0, &.{ x, y });
        }
        pub fn lineTo(l: *@This(), x: f32, y: f32) void {
            l.add(1, &.{ x, y });
        }
        pub fn quadTo(l: *@This(), cx: f32, cy: f32, x: f32, y: f32) void {
            l.add(2, &.{ cx, cy, x, y });
        }
        pub fn close(l: *@This()) void {
            l.add(3, &.{});
        }
    };
    // InterVariable's defaults have contours that start off the curve.
    for ([_][]const u8{ @embedFile("inter_medium"), @embedFile("inter_variable") }) |data| {
        const inter = try Font.init(data);
        var seen: usize = 0;
        for (0..inter.glyph_count) |i| {
            const g = try inter.glyphRange(@intCast(i));
            if (g.len == 0) continue;
            const contours = std.math.cast(usize, try i16At(g, 0)) orelse continue;
            if (contours == 0) continue;
            const t: Transform = .{ .m = .{ 0.7, 0.1, -0.2, 1.1 }, .dx = 3, .dy = 0.3 };
            var one: Log = .{};
            var all: Log = .{};
            try testing.expectEqual(0, try simple(g, contours, &one, t, 0));
            var o: Outline = .{};
            try o.draw(g, contours, try o.load(g, contours), &all, t);
            try testing.expectEqual(all.hash.final(), one.hash.final());
            seen += 1;
        }
        try testing.expect(seen > 1000);
    }
    // Contours that start off the curve, with the last point on it, and with none on it at all.
    const tail = [_]u8{ 10, 0, 10, 0, 246, 10, 10, 246 };
    for ([_]u8{ 0x00, 0x01 }) |last| {
        const g = [_]u8{ 0, 1 } ++ @as([8]u8, @splat(0)) ++ [_]u8{ 0, 3, 0, 0, 0x36, 0x36, 0x36, 0x36 | last } ++ tail;
        var one: Log = .{};
        var all: Log = .{};
        _ = try simple(&g, 1, &one, .identity, 0);
        var o: Outline = .{};
        try o.draw(&g, 1, try o.load(&g, 1), &all, .identity);
        try testing.expectEqual(all.hash.final(), one.hash.final());
        // Cut short anywhere, it isn't drawn.
        for (0..g.len) |n| try testing.expectError(error.BadFont, simple(g[0..n], 1, &one, .identity, 0));
    }
}

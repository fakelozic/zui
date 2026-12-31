//! Variable fonts: one TrueType file that holds a whole range of weights, optical sizes and more,
//! and the outlines, advances and kerning of any point in that range (an **instance**).
//!
//! An instance is the default outline plus weighted sums of stored differences (deltas). This file
//! reads the axes (`fvar`), maps a person's numbers onto the font's own scale (`avar`, which is why
//! weight 600 isn't simply halfway from 400 to 800), and adds up the deltas of outlines (`gvar`),
//! advances (`HVAR`), kerning (`GDEF`'s variation store) and the line height (`MVAR`). Nothing is
//! made up: there is no synthetic bold and no stretching.
//!
//! An instance is a `Variation`: a hundred-odd bytes of coordinates and table offsets inside its
//! `Font`. It copies no font data and allocates nothing, so many instances of the same bytes are
//! cheap. Deltas are worked out when a glyph is drawn into the cache, and for each advance as text
//! is laid out.
//!
//! Where engines agree and the specification is loose, this follows HarfBuzz and FreeType:
//! coordinates are rounded to 2.14 fixed point after `avar`, points a tuple leaves out are
//! interpolated along their contour, and the outline shifts with its left phantom point. Points
//! and advances aren't rounded to whole font units: the rasteriser takes fractions.
//!
//! Like font.zig, everything here is bounds-checked and bounded (fuzzed in variable_tests.zig). Damaged
//! `fvar`, `avar` or `gvar` headers refuse the instance; a damaged delta loses that glyph, or that
//! advance's or pair's adjustment, and nothing else.
//!
//! From the OpenType 1.9.1 specification (the chapters named after each table, and "OpenType Font
//! Variations Common Table Formats"). No code is copied from another engine. The tests hold it to
//! values fontTools and HarfBuzz worked out (testing/inter_variable.zig).

const std = @import("std");
const read = @import("bytes.zig");

const byteAt = read.byteAt;
const u16At = read.u16At;
const i16At = read.i16At;
const u32At = read.u32At;
const f2dot14 = read.f2dot14;

/// Why a variable font's instance couldn't be made.
pub const Error = read.Error || error{
    /// The font has no axes (`fvar`) or no outline variations (`gvar`): load it with `Fonts.add`.
    NotVariable,
    /// More than `max_axes` axes, or `avar` version 2 (axes that steer each other).
    UnsupportedFont,
    /// The font has no axis with that tag. `axes` lists the ones it has.
    UnknownAxis,
    /// A coordinate is NaN or infinite, or sets the same axis twice.
    BadCoordinate,
};

/// The most axes a font may have. Roboto Flex, about the most of any font in use, has 13.
pub const max_axes = 16;
/// The most points (its four phantom points included) a glyph's deltas cover: what font.zig draws.
pub const most_points = 1024 + 4;
/// How many tuples may apply to one glyph at once. Real fonts use a few dozen at the very most.
const most_tuples = 512;
/// How many regions one advance's or pair's deltas may name.
const most_regions = 4096;

/// One way a font can vary, as its maker defined it.
pub const Axis = struct {
    /// Four letters: `wght` weight, `opsz` optical size, `wdth` width, `slnt` slant, `ital` italic;
    /// a font's own axes are in capitals (`GRAD`).
    tag: [4]u8,
    /// The least it goes to.
    min: f32,
    /// Where the font sits unless told otherwise.
    default: f32,
    /// The most it goes to.
    max: f32,
    /// The font asks that people aren't shown this axis.
    hidden: bool = false,

    /// `value` kept within the axis.
    pub fn clamp(a: Axis, value: f32) f32 {
        return std.math.clamp(value, a.min, a.max);
    }
};

/// A font's axes, in its own order.
pub const Axes = struct {
    items: [max_axes]Axis = undefined,
    len: usize = 0,

    /// The axes.
    pub fn slice(a: *const Axes) []const Axis {
        return a.items[0..a.len];
    }

    /// The axis with this tag, or null.
    pub fn find(a: *const Axes, tag: *const [4]u8) ?Axis {
        for (a.slice()) |axis| if (std.mem.eql(u8, &axis.tag, tag)) return axis;
        return null;
    }
};

/// The axes of a font's bytes: what `Fonts.addVariable` can set. `error.NotVariable` for a static
/// font.
pub fn axes(data: []const u8) Error!Axes {
    return axesOf(data, try read.faceAt(data, 0));
}

/// `axes`, for the face whose list of tables is at `face` (`bytes.faceAt`).
fn axesOf(data: []const u8, face: usize) Error!Axes {
    const fvar = read.tableOf(data, face, "fvar") catch {
        // A font without the table isn't broken; bytes that aren't a font are.
        _ = try read.tableOf(data, face, "head");
        return error.NotVariable;
    };
    if (try u16At(data, fvar) != 1) return error.UnsupportedFont;
    const first = fvar + try u16At(data, fvar + 4);
    const count = try u16At(data, fvar + 8);
    const size = try u16At(data, fvar + 10);
    if (count == 0) return error.NotVariable;
    if (count > max_axes) return error.UnsupportedFont;
    if (size < 20) return error.BadFont;
    var found: Axes = .{ .len = count };
    for (found.items[0..count], 0..) |*axis, i| {
        const at = first + i * size;
        _ = try u32At(data, at);
        axis.* = .{
            .tag = data[at..][0..4].*,
            .min = @floatCast(try read.fixedAt(data, at + 4)),
            .default = @floatCast(try read.fixedAt(data, at + 8)),
            .max = @floatCast(try read.fixedAt(data, at + 12)),
            .hidden = try u16At(data, at + 16) & 1 != 0,
        };
        if (!(axis.min <= axis.default and axis.default <= axis.max)) return error.BadFont;
    }
    return found;
}

/// Where to put one axis: `.wght(430)`, or `.of("GRAD", 60)` for an axis with no short name here.
/// A value past the axis's end means the end, as in CSS.
pub const Coordinate = struct {
    tag: [4]u8,
    value: f32,

    /// Any axis by its tag.
    pub fn of(tag: *const [4]u8, value: f32) Coordinate {
        return .{ .tag = tag.*, .value = value };
    }

    /// Weight: 400 regular, 700 bold, and everything between.
    pub fn wght(value: f32) Coordinate {
        return .of("wght", value);
    }

    /// Optical size: the size the letters are drawn for. Give it the text's size in logical
    /// pixels, as browsers do: small text opens up, big text tightens and sharpens.
    pub fn opsz(value: f32) Coordinate {
        return .of("opsz", value);
    }

    /// Width, in percent of normal.
    pub fn wdth(value: f32) Coordinate {
        return .of("wdth", value);
    }

    /// Slant, in degrees counter-clockwise (so an italic lean is negative).
    pub fn slnt(value: f32) Coordinate {
        return .of("slnt", value);
    }
};

/// One instance: the font's normalized coordinates and where its variation tables are. Part of
/// `Font`, which makes it (`Font.initVariable`).
pub const Variation = struct {
    /// Each axis from -1 (its least) through 0 (its default) to 1 (its most), in 2.14 fixed point.
    coords: [max_axes]i16 = @splat(0),
    axis_count: u8,
    /// Tells this instance from the font's others in the glyph cache and the draw list's damage.
    /// 0 is the default instance, the same outlines as the static font. Exact for fonts with one
    /// or two axes; a hash of the rest for more.
    key: u32,
    /// The `wght` coordinate, when the font has that axis.
    weight: ?f32 = null,
    // gvar: where the shared tuples, the offsets and the glyphs' data are.
    // None in a font with `CFF2` outlines.
    tuples: usize = 0,
    tuple_count: u16 = 0,
    offsets: usize = 0,
    long_offsets: bool = false,
    glyph_count: u16 = 0,
    glyph_data: usize = 0,
    /// HVAR's store and, when it has one, its glyph map. Null: advances come from `gvar`.
    advances: ?struct { store: usize, map: ?usize } = null,
    /// GDEF's store, which the kerning's deltas are in.
    kerning: ?usize = null,
    /// The change in ascender and descender (MVAR `hasc`, `hdsc`), in font units.
    ascender: f32 = 0,
    descender: f32 = 0,

    /// The instance of `data` at `settings`; an axis they don't name is at its default.
    pub fn init(data: []const u8, settings: []const Coordinate) Error!Variation {
        return initFace(data, try read.faceAt(data, 0), settings);
    }

    /// `init`, for the face whose list of tables is at `face` (`bytes.faceAt`).
    pub fn initFace(data: []const u8, face: usize, settings: []const Coordinate) Error!Variation {
        const found = try axesOf(data, face);
        var values: [max_axes]f32 = undefined;
        var given: [max_axes]bool = @splat(false);
        for (found.slice(), values[0..found.len]) |axis, *value| value.* = axis.default;
        for (settings) |s| {
            if (!std.math.isFinite(s.value)) return error.BadCoordinate;
            var known = false;
            for (found.slice(), values[0..found.len], given[0..found.len]) |axis, *value, *was| {
                if (!std.mem.eql(u8, &axis.tag, &s.tag)) continue;
                if (was.*) return error.BadCoordinate;
                was.* = true;
                known = true;
                value.* = axis.clamp(s.value);
            }
            if (!known) return error.UnknownAxis;
        }

        var v: Variation = .{ .axis_count = @intCast(found.len), .key = 0 };
        if (read.tableOf(data, face, "gvar")) |gvar| {
            if (try u16At(data, gvar) != 1) return error.UnsupportedFont;
            if (try u16At(data, gvar + 4) != found.len) return error.BadFont;
            v.tuples = gvar + try u32At(data, gvar + 8);
            v.tuple_count = try u16At(data, gvar + 6);
            v.offsets = gvar + 20;
            v.long_offsets = try u16At(data, gvar + 14) & 1 != 0;
            v.glyph_count = try u16At(data, gvar + 12);
            v.glyph_data = gvar + try u32At(data, gvar + 16);
        } else |_| {
            // These outlines vary by themselves (cff.zig).
            _ = read.tableOf(data, face, "CFF2") catch return error.NotVariable;
        }
        for (found.slice(), values[0..found.len], v.coords[0..found.len]) |axis, value, *c| {
            if (std.mem.eql(u8, &axis.tag, "wght")) v.weight = value;
            c.* = toFixed(normalize(axis, value));
        }
        try v.mapAxes(data, face);
        v.key = keyOf(v.coords[0..found.len]);
        // The rest only adjusts: a font without these, or with broken ones, still draws.
        if (read.tableOf(data, face, "HVAR")) |hvar| {
            v.advances = advancesAt(data, hvar) catch null;
        } else |_| {}
        if (read.tableOf(data, face, "GDEF")) |gdef| {
            v.kerning = storeOf(data, gdef) catch null;
        } else |_| {}
        v.lineMetrics(data, face) catch {};
        return v;
    }

    /// `avar`: bends each axis as the font's maker drew it.
    fn mapAxes(v: *Variation, data: []const u8, face: usize) Error!void {
        const avar = read.tableOf(data, face, "avar") catch return;
        if (try u16At(data, avar) != 1) return error.UnsupportedFont;
        if (try u16At(data, avar + 6) != v.axis_count) return error.BadFont;
        var at = avar + 8;
        for (v.coords[0..v.axis_count]) |*c| {
            const count = try u16At(data, at);
            const pairs = at + 2;
            at = pairs + @as(usize, count) * 4;
            if (at > data.len) return error.BadFont;
            if (count > 0) c.* = toFixed(try mapSegment(data, pairs, count, fromFixed(c.*)));
        }
    }

    fn lineMetrics(v: *Variation, data: []const u8, face: usize) read.Error!void {
        const mvar = read.tableOf(data, face, "MVAR") catch return;
        if (try u16At(data, mvar) != 1) return;
        const size = try u16At(data, mvar + 6);
        const count = try u16At(data, mvar + 8);
        const store = mvar + try u16At(data, mvar + 10);
        // The registered tags are a few dozen.
        for (0..@min(count, 256)) |i| {
            const record = mvar + 12 + i * size;
            _ = try u32At(data, record);
            const out = if (std.mem.eql(u8, data[record..][0..4], "hasc"))
                &v.ascender
            else if (std.mem.eql(u8, data[record..][0..4], "hdsc"))
                &v.descender
            else
                continue;
            out.* = try v.storeDelta(data, store, try u16At(data, record + 4), try u16At(data, record + 6));
        }
    }

    /// How much wider (or narrower) this instance's advance of `glyph` is than `hmtx` says, in font
    /// units. Null when the font has no HVAR: the phantom points say it then (`phantoms`).
    pub fn advance(v: *const Variation, data: []const u8, glyph: u16) ?f32 {
        const h = v.advances orelse return null;
        const outer, const inner = deltaIndex(data, h.map, glyph) catch return 0;
        return v.storeDelta(data, h.store, outer, inner) catch 0;
    }

    /// What the `VariationIndex` table at `at` (in GPOS) adds to a kerning value here, in font
    /// units. 0 for anything else that can stand there (hinting tweaks for old screens).
    pub fn kern(v: *const Variation, data: []const u8, at: usize) f32 {
        const store = v.kerning orelse return 0;
        return v.kernAt(data, store, at) catch 0;
    }

    fn kernAt(v: *const Variation, data: []const u8, store: usize, at: usize) read.Error!f32 {
        if (try u16At(data, at + 4) != 0x8000) return 0;
        return v.storeDelta(data, store, try u16At(data, at), try u16At(data, at + 2));
    }

    /// One value of an item variation store: the sum of its deltas, each times how strongly its
    /// region applies here.
    fn storeDelta(v: *const Variation, d: []const u8, store: usize, outer: u16, inner: u16) read.Error!f32 {
        if (try u16At(d, store) != 1) return error.BadFont;
        const regions = store + try u32At(d, store + 2);
        if (try u16At(d, regions) != v.axis_count) return error.BadFont;
        const region_count = try u16At(d, regions + 2);
        if (outer >= try u16At(d, store + 6)) return 0; // also 0xffff: "doesn't vary"
        const sub = store + try u32At(d, store + 8 + @as(usize, outer) * 4);
        if (inner >= try u16At(d, sub)) return 0;
        const words = try u16At(d, sub + 2);
        const count = try u16At(d, sub + 4);
        if (count > most_regions) return error.BadFont;
        // Each row has `wide` big deltas, then small ones; the top bit doubles both sizes.
        const wide: usize = words & 0x7fff;
        const big: usize = if (words & 0x8000 != 0) 4 else 2;
        if (wide > count) return error.BadFont;
        const indexes = sub + 6;
        var at = indexes + @as(usize, count) * 2 + inner * (wide * big + (count - wide) * (big / 2));
        var sum: f32 = 0;
        for (0..count) |i| {
            const size = if (i < wide) big else big / 2;
            defer at += size;
            const region = try u16At(d, indexes + i * 2);
            if (region >= region_count) return error.BadFont;
            const scalar = try v.regionScalar(d, regions + 4 + @as(usize, region) * v.axis_count * 6);
            if (scalar == 0) continue;
            const delta: i32 = switch (size) {
                1 => @as(i8, @bitCast(try byteAt(d, at))),
                2 => try i16At(d, at),
                else => @bitCast(try u32At(d, at)),
            };
            sum += scalar * @as(f32, @floatFromInt(delta));
        }
        return sum;
    }

    /// How strongly a region (start, peak and end per axis) applies at these coordinates, 0 to 1.
    fn regionScalar(v: *const Variation, d: []const u8, at: usize) read.Error!f32 {
        var scalar: f32 = 1;
        for (v.coords[0..v.axis_count], 0..) |c, i| {
            const start = try i16At(d, at + i * 6);
            const peak = try i16At(d, at + i * 6 + 2);
            const end = try i16At(d, at + i * 6 + 4);
            scalar *= tent(c, start, peak, end);
            if (scalar == 0) return 0;
        }
        return scalar;
    }

    /// How far this instance moves each of a glyph's points: `dx` and `dy` get one value each for
    /// the points of `shape` (or, without one, for a composite's parts) and then its four phantom
    /// points. They are cleared first, so a glyph that doesn't vary gives zeros.
    ///
    /// Not inlined: its 9 KB of scratch is on the stack only while a varied glyph is worked out.
    pub noinline fn deltas(v: *const Variation, data: []const u8, glyph: u16, shape: ?Shape, dx: []f32, dy: []f32) read.Error!void {
        std.debug.assert(dx.len == dy.len and dx.len <= most_points);
        @memset(dx, 0);
        @memset(dy, 0);
        const d = try v.glyphData(data, glyph);
        if (d.len == 0) return;
        const tuple_size = @as(usize, v.axis_count) * 2;
        const flags = try u16At(d, 0);
        var body: usize = try u16At(d, 2);
        var header: usize = 4;
        var shared: Points = .{};
        if (flags & 0x8000 != 0) body = try shared.take(d, body);
        var own: Points = .{};
        var applied: usize = 0;
        for (0..flags & 0x0fff) |_| {
            const size = try u16At(d, header);
            const index = try u16At(d, header + 2);
            header += 4;
            const peak = if (index & 0x8000 != 0) blk: {
                defer header += tuple_size;
                break :blk try part(d, header, tuple_size);
            } else blk: {
                if (index & 0x0fff >= v.tuple_count) return error.BadFont;
                break :blk try part(data, v.tuples + (index & 0x0fff) * tuple_size, tuple_size);
            };
            const range: ?[]const u8 = if (index & 0x4000 != 0) blk: {
                defer header += 2 * tuple_size;
                break :blk try part(d, header, 2 * tuple_size);
            } else null;
            const tuple = try part(d, body, size);
            body += size;
            const scalar = try v.tupleScalar(peak, range);
            if (scalar == 0) continue;
            applied += 1;
            if (applied > most_tuples) return error.BadFont;
            var at: usize = 0;
            const points = if (index & 0x2000 != 0) blk: {
                at = try own.take(tuple, 0);
                break :blk &own;
            } else &shared;
            var values: Packed = .{ .d = tuple, .at = at };
            if (points.all) {
                for (dx) |*o| o.* += scalar * try values.next();
                for (dy) |*o| o.* += scalar * try values.next();
            } else try points.spread(&values, scalar, shape, dx, dy);
        }
    }

    /// A glyph's part of `gvar`, empty when it doesn't vary.
    fn glyphData(v: *const Variation, data: []const u8, glyph: u16) read.Error![]const u8 {
        if (glyph >= v.glyph_count) return &.{};
        const g: usize = glyph;
        const start: usize, const end: usize = if (v.long_offsets) .{
            try u32At(data, v.offsets + g * 4),
            try u32At(data, v.offsets + g * 4 + 4),
        } else .{
            @as(usize, try u16At(data, v.offsets + g * 2)) * 2,
            @as(usize, try u16At(data, v.offsets + g * 2 + 2)) * 2,
        };
        if (end < start) return error.BadFont;
        return part(data, v.glyph_data + start, end - start);
    }

    /// How strongly a tuple applies at these coordinates, 0 to 1: full at its peak, falling to
    /// nothing at the default (or at the ends of its own range).
    fn tupleScalar(v: *const Variation, peaks: []const u8, range: ?[]const u8) read.Error!f32 {
        var scalar: f32 = 1;
        for (v.coords[0..v.axis_count], 0..) |c, i| {
            const peak = try i16At(peaks, i * 2);
            const start = if (range) |r| try i16At(r, i * 2) else @min(peak, 0);
            const end = if (range) |r| try i16At(r, (v.axis_count + i) * 2) else @max(peak, 0);
            scalar *= tent(c, start, peak, end);
            if (scalar == 0) return 0;
        }
        return scalar;
    }
};

/// How strongly each region of row `outer` of the item variation store at `store` applies to `v`, into
/// `out`: what the numbers of a `CFF2` glyph are blended with. Returns how many there are. Without an
/// instance the font is at its defaults, where none applies.
pub fn masters(d: []const u8, store: usize, outer: u16, v: ?*const Variation, out: []f32) read.Error!usize {
    if (try u16At(d, store) != 1) return error.BadFont;
    const regions = store + try u32At(d, store + 2);
    const axis_count = try u16At(d, regions);
    if (v) |one| if (axis_count != one.axis_count) return error.BadFont;
    if (outer >= try u16At(d, store + 6)) return error.BadFont;
    const sub = store + try u32At(d, store + 8 + @as(usize, outer) * 4);
    const count = try u16At(d, sub + 4);
    if (count > out.len) return error.BadFont;
    for (out[0..count], 0..) |*s, i| {
        const region = try u16At(d, sub + 6 + i * 2);
        if (region >= try u16At(d, regions + 2)) return error.BadFont;
        s.* = if (v) |one| try one.regionScalar(d, regions + 4 + @as(usize, region) * axis_count * 6) else 0;
    }
    return count;
}

/// What `deltas` needs to know of a simple glyph to place the points a tuple leaves out: its
/// default outline, and its bytes, which say where each contour ends.
pub const Shape = struct {
    xs: []const f32,
    ys: []const f32,
    /// The glyph's `glyf` bytes.
    glyph: []const u8,
    contours: usize,
};

/// How strongly one axis at `c` lets a delta through: 1 at `peak`, falling in a straight line to 0
/// at `start` and `end`. An axis the delta doesn't depend on (`peak` 0) lets everything through,
/// and so does a range that makes no sense, as the specification says.
fn tent(c: i16, start: i16, peak: i16, end: i16) f32 {
    if (peak == 0 or c == peak) return 1;
    if (start > peak or peak > end or (start < 0 and end > 0)) return 1;
    if (c <= start or c >= end) return 0;
    const at: f32 = @floatFromInt(c);
    const top: f32 = @floatFromInt(peak);
    const from: f32 = @floatFromInt(if (c < peak) start else end);
    return (at - from) / (top - from);
}

/// The points one tuple moves: all of them, or a list.
const Points = struct {
    all: bool = true,
    len: usize = 0,
    list: [most_points]u16 = undefined,

    /// Reads a packed list at `start`; returns where it ends.
    fn take(p: *Points, d: []const u8, start: usize) read.Error!usize {
        var at = start;
        var count: usize = try byteAt(d, at);
        at += 1;
        p.all = count == 0;
        if (count & 0x80 != 0) {
            count = (count & 0x7f) << 8 | try byteAt(d, at);
            at += 1;
        }
        if (count > most_points) return error.BadFont;
        p.len = count;
        var point: u16 = 0;
        var i: usize = 0;
        while (i < count) {
            const control = try byteAt(d, at);
            at += 1;
            const wide = control & 0x80 != 0;
            for (0..@min(@as(usize, control & 0x7f) + 1, count - i)) |_| {
                // Each is the step from the one before.
                point +%= if (wide) try u16At(d, at) else try byteAt(d, at);
                at += if (wide) 2 else 1;
                p.list[i] = point;
                i += 1;
            }
        }
        return at;
    }

    /// Adds `values` (every x, then every y) to the listed points, and to the rest of the outline
    /// what their neighbours on the contour say.
    fn spread(p: *const Points, values: *Packed, scalar: f32, shape: ?Shape, dx: []f32, dy: []f32) read.Error!void {
        var moved: [most_points]f32 = undefined;
        var listed: [most_points]bool = undefined;
        for ([_][]f32{ dx, dy }, 0..) |out, axis| {
            @memset(moved[0..out.len], 0);
            @memset(listed[0..out.len], false);
            for (p.list[0..p.len]) |point| {
                const value = try values.next();
                if (point >= out.len) continue;
                moved[point] = value;
                listed[point] = true;
            }
            if (shape) |s| {
                const own = if (axis == 0) s.xs else s.ys;
                var start: usize = 0;
                for (0..s.contours) |c| {
                    const end = @as(usize, try u16At(s.glyph, 10 + c * 2)) + 1;
                    if (end <= start or end > own.len) return error.BadFont;
                    infer(own[start..end], listed[start..end], moved[start..end]);
                    start = end;
                }
            }
            for (out, moved[0..out.len]) |*o, m| o.* += scalar * m;
        }
    }
};

/// Fills in one contour's points that a tuple leaves out, along one axis: each goes with the
/// listed points before and after it (TrueType's IUP). A contour with none listed stays put.
fn infer(own: []const f32, listed: []const bool, moved: []f32) void {
    const first = std.mem.findScalar(bool, listed, true) orelse return;
    var a = first;
    while (true) {
        var b = a + 1;
        while (!listed[b % own.len]) b += 1;
        const before = a % own.len;
        const after = b % own.len;
        for (a + 1..b) |k| {
            const i = k % own.len;
            moved[i] = between(own[i], own[before], moved[before], own[after], moved[after]);
        }
        if (b >= first + own.len) return;
        a = b;
    }
}

/// How far a point at `x` moves between neighbours at `x1` and `x2` that move `d1` and `d2`: in
/// proportion between them, and with the nearer one outside them.
fn between(x: f32, x1: f32, d1: f32, x2: f32, d2: f32) f32 {
    if (x1 == x2) return if (d1 == d2) d1 else 0;
    const low, const low_d, const high, const high_d = if (x1 < x2) .{ x1, d1, x2, d2 } else .{ x2, d2, x1, d1 };
    if (x <= low) return low_d;
    if (x >= high) return high_d;
    return low_d + (high_d - low_d) * ((x - low) / (high - low));
}

/// Walks run-length packed deltas.
const Packed = struct {
    d: []const u8,
    at: usize,
    left: u8 = 0,
    /// Bytes per value in this run; 0 for a run of zeros.
    size: u8 = 0,

    fn next(p: *Packed) read.Error!f32 {
        if (p.left == 0) {
            const control = try byteAt(p.d, p.at);
            p.at += 1;
            p.left = (control & 0x3f) + 1;
            p.size = switch (@as(u2, @intCast(control >> 6))) {
                0 => 1,
                1 => 2,
                2 => 0,
                3 => 4,
            };
        }
        p.left -= 1;
        const at = p.at;
        p.at += p.size;
        return switch (p.size) {
            0 => 0,
            1 => @floatFromInt(@as(i8, @bitCast(try byteAt(p.d, at)))),
            2 => @floatFromInt(try i16At(p.d, at)),
            else => @floatFromInt(@as(i32, @bitCast(try u32At(p.d, at)))),
        };
    }
};

/// `value` on its axis from -1 to 1, with the default at 0. A straight line each side of it.
fn normalize(axis: Axis, value: f32) f64 {
    const v: f64 = value;
    if (value < axis.default) return (v - axis.default) / (@as(f64, axis.default) - axis.min);
    if (value > axis.default) return (v - axis.default) / (@as(f64, axis.max) - axis.default);
    return 0;
}

/// Where an `avar` axis map of `count` (from, to) pairs puts `x`.
fn mapSegment(d: []const u8, pairs: usize, count: usize, x: f64) read.Error!f64 {
    var before: [2]f64 = .{ 0, 0 };
    for (0..count) |i| {
        const here: [2]f64 = .{ try f2dot14(d, pairs + i * 4), try f2dot14(d, pairs + i * 4 + 2) };
        if (x == here[0]) return here[1];
        if (x < here[0]) {
            if (i == 0) return x - here[0] + here[1];
            // `before` is below `x` and `here` above, so they differ.
            return before[1] + (here[1] - before[1]) * ((x - before[0]) / (here[0] - before[0]));
        }
        before = here;
    }
    return x - before[0] + before[1];
}

fn toFixed(v: f64) i16 {
    return @intFromFloat(@round(std.math.clamp(v, -1, 1) * 16384));
}

fn fromFixed(v: i16) f64 {
    return @as(f64, @floatFromInt(v)) / 16384;
}

fn keyOf(coords: []const i16) u32 {
    var key: u32 = 0;
    for (coords[0..@min(coords.len, 2)], 0..) |c, i| key |= @as(u32, @as(u16, @bitCast(c))) << @intCast(i * 16);
    // Nothing more to tell apart, or every other axis at its default: exact.
    const rest = coords[@min(coords.len, 2)..];
    if (std.mem.allEqual(i16, rest, 0)) return key;
    return @truncate(std.hash.Wyhash.hash(key, std.mem.sliceAsBytes(rest)));
}

fn part(d: []const u8, at: usize, len: usize) read.Error![]const u8 {
    if (at > d.len or d.len - at < len) return error.BadFont;
    return d[at..][0..len];
}

fn advancesAt(d: []const u8, hvar: usize) read.Error!@typeInfo(@FieldType(Variation, "advances")).optional.child {
    if (try u16At(d, hvar) != 1) return error.BadFont;
    const map = try u32At(d, hvar + 8);
    return .{ .store = hvar + try u32At(d, hvar + 4), .map = if (map == 0) null else hvar + map };
}

/// GDEF's variation store (version 1.3), or null.
fn storeOf(d: []const u8, gdef: usize) read.Error!?usize {
    if (try u32At(d, gdef) < 0x0001_0003) return null;
    const store = try u32At(d, gdef + 14);
    return if (store == 0) null else gdef + store;
}

/// Where a glyph's deltas are in a store: which table, and which row.
fn deltaIndex(d: []const u8, map: ?usize, glyph: u16) read.Error![2]u16 {
    const at = map orelse return .{ 0, glyph };
    const format = try byteAt(d, at);
    if (format > 1) return error.BadFont;
    const entry = try byteAt(d, at + 1);
    const count: usize = if (format == 0) try u16At(d, at + 2) else try u32At(d, at + 2);
    const entries = at + @as(usize, if (format == 0) 4 else 6);
    if (count == 0) return .{ 0, glyph };
    const size: usize = (entry >> 4 & 3) + 1;
    // Glyphs past the end share the last entry.
    const bytes = try part(d, entries + @min(glyph, count - 1) * size, size);
    var value: u32 = 0;
    for (bytes) |b| value = value << 8 | b;
    const bits: u5 = @intCast((entry & 0x0f) + 1);
    return .{ std.math.cast(u16, value >> bits) orelse return error.BadFont, @truncate(value & ((@as(u32, 1) << bits) - 1)) };
}

const testing = std.testing;

/// Writes big-endian words, for tables made by hand.
fn wordsInto(out: []u8, values: []const u16) []u8 {
    for (values, 0..) |v, i| std.mem.writeInt(u16, out[i * 2 ..][0..2], v, .big);
    return out[0 .. values.len * 2];
}

fn fixed(v: f64) u16 {
    return @bitCast(toFixed(v));
}

test "a delta fades from its peak to nothing at the ends of its range" {
    const at = struct {
        fn at(c: f64, start: f64, peak: f64, end: f64) f32 {
            return tent(toFixed(c), toFixed(start), toFixed(peak), toFixed(end));
        }
    }.at;
    try testing.expectEqual(@as(f32, 1), at(0.5, 0, 0.5, 1));
    try testing.expectEqual(@as(f32, 0.5), at(0.25, 0, 0.5, 1));
    try testing.expectEqual(@as(f32, 0.5), at(0.75, 0, 0.5, 1));
    try testing.expectEqual(@as(f32, 0), at(-0.25, 0, 0.5, 1));
    try testing.expectEqual(@as(f32, 0), at(1, 0, 0.5, 1));
    try testing.expectEqual(@as(f32, 0.75), at(-0.75, -1, -1, 0));
    // An axis it doesn't depend on, and ranges that make no sense, let it through whole.
    try testing.expectEqual(@as(f32, 1), at(0.3, -1, 0, 1));
    try testing.expectEqual(@as(f32, 1), at(0.3, 0.6, 0.5, 1));
    try testing.expectEqual(@as(f32, 1), at(0.3, -1, 0.5, 1));
}

test "points a tuple leaves out go with their neighbours on the contour" {
    const own = [_]f32{ 0, 50, 100, 150, 40, -20 };
    var moved = [_]f32{ 10, 0, 30, 0, 0, 0 };
    infer(&own, &.{ true, false, true, false, false, false }, &moved);
    // Halfway between; past the far one; two fifths; past the near one.
    try testing.expectEqualSlices(f32, &.{ 10, 20, 30, 30, 18, 10 }, &moved);
    // One listed point takes the whole contour along; none leaves it alone.
    moved = .{ 0, 0, 0, 7, 0, 0 };
    infer(&own, &.{ false, false, false, true, false, false }, &moved);
    try testing.expectEqualSlices(f32, &(@as([6]f32, @splat(7))), &moved);
    moved = @splat(0);
    infer(&own, &(@as([6]bool, @splat(false))), &moved);
    try testing.expectEqualSlices(f32, &(@as([6]f32, @splat(0))), &moved);
}

test "gvar's other forms: a range of its own, a private point list, zero runs, 16 and 32-bit deltas" {
    // Glyph 0 of a one-axis font, at 0.5: one tuple that peaks at 0.75 between 0.25 and 1, so it
    // applies by half. It lists points 1 and 300 steps on (word steps), of which only 1 is there.
    var buf: [256]u8 = undefined;
    const head = wordsInto(&buf, &.{ 1, 12, 0, 0xe000, fixed(0.75), fixed(0.25) });
    std.mem.writeInt(u16, buf[head.len..][0..2], fixed(1), .big);
    const body = [_]u8{
        2, 0x81, 0, 1, 1, 44, // two points, as words: 1, then 301
        0x41, 0x01, 0x00, 0, 9, // x: 256 and 9, 16-bit
        0xc0, 0xff, 0xff, 0xff, 0x9c, 0x80, // y: -100 in 32 bits, then a run of one zero
    };
    const data_at = head.len + 2;
    std.mem.writeInt(u16, buf[2..4], @intCast(data_at), .big);
    std.mem.writeInt(u16, buf[4..6], body.len, .big);
    @memcpy(buf[data_at..][0..body.len], &body);
    const glyph_len = data_at + body.len;
    const offsets_at = glyph_len;
    _ = wordsInto(buf[offsets_at..], &.{ 0, 0, 0, @intCast(glyph_len) });
    var v: Variation = .{ .axis_count = 1, .key = 1, .tuples = 0, .tuple_count = 0, .offsets = offsets_at, .long_offsets = true, .glyph_count = 1, .glyph_data = 0 };
    v.coords[0] = toFixed(0.5);
    var dx: [6]f32 = undefined;
    var dy: [6]f32 = undefined;
    try v.deltas(buf[0 .. offsets_at + 8], 0, null, &dx, &dy);
    try testing.expectEqualSlices(f32, &.{ 0, 128, 0, 0, 0, 0 }, &dx);
    try testing.expectEqualSlices(f32, &.{ 0, -50, 0, 0, 0, 0 }, &dy);
    // Outside its range it does nothing; a glyph past the table doesn't vary.
    v.coords[0] = toFixed(0.25);
    try v.deltas(buf[0 .. offsets_at + 8], 0, null, &dx, &dy);
    try testing.expectEqual(@as(f32, 0), dx[1]);
    try v.deltas(buf[0 .. offsets_at + 8], 1, null, &dx, &dy);
    try testing.expectEqual(@as(f32, 0), dx[1]);
}

test "a variation store with long deltas, and a glyph map whose last entry is shared" {
    var buf: [128]u8 = undefined;
    // The store: one region (0 to 1, peak 1) and one table of two rows, one 32-bit delta each.
    const store = wordsInto(&buf, &.{
        1, 0, 12, 1, 0, 22, // format, region list at 12, one table at 22
        1, 1, 0, fixed(1), fixed(1), // one axis, one region
        2, 0x8001, 1, 0, // two rows, one long delta, region 0
        0, 1000, 0xffff, 0xfc18, // 1000 and -1000
    });
    var v: Variation = .{ .axis_count = 1, .key = 1, .tuples = 0, .tuple_count = 0, .offsets = 0, .long_offsets = false, .glyph_count = 0, .glyph_data = 0 };
    v.coords[0] = toFixed(0.25);
    try testing.expectEqual(@as(f32, 250), try v.storeDelta(store, 0, 0, 0));
    try testing.expectEqual(@as(f32, -250), try v.storeDelta(store, 0, 0, 1));
    // Rows and tables that aren't there don't vary.
    try testing.expectEqual(@as(f32, 0), try v.storeDelta(store, 0, 0, 2));
    try testing.expectEqual(@as(f32, 0), try v.storeDelta(store, 0, 0xffff, 0xffff));
    try testing.expectError(error.BadFont, v.storeDelta(store[0 .. store.len - 2], 0, 0, 1));
    // Two-byte entries, 4 bits of row: glyph 0 is table 0 row 1, every later one table 2 row 3.
    const map = [_]u8{ 0, 0x13, 0, 2, 0x00, 0x01, 0x00, 0x23 };
    try testing.expectEqual([2]u16{ 0, 1 }, try deltaIndex(&map, 0, 0));
    try testing.expectEqual([2]u16{ 2, 3 }, try deltaIndex(&map, 0, 1));
    try testing.expectEqual([2]u16{ 2, 3 }, try deltaIndex(&map, 0, 900));
    try testing.expectEqual([2]u16{ 0, 900 }, try deltaIndex(&map, null, 900));
}

test "an instance's key is exact for two axes, and tells more apart too" {
    try testing.expectEqual(@as(u32, 0), keyOf(&.{ 0, 0, 0 }));
    try testing.expectEqual(@as(u32, 0xffff_0001), keyOf(&.{ 1, -1 }));
    try testing.expectEqual(keyOf(&.{ 5, 6 }), keyOf(&.{ 5, 6, 0, 0 }));
    try testing.expect(keyOf(&.{ 5, 6, 1 }) != keyOf(&.{ 5, 6, 0 }));
    try testing.expect(keyOf(&.{ 5, 6, 1, 0 }) != keyOf(&.{ 5, 6, 0, 1 }));
}

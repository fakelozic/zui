//! How much of a pixel a line of some thickness covers.

const std = @import("std");
const raster = @import("raster.zig");
const many_mod = @import("many.zig");
const mapping_mod = @import("mapping.zig");
const shape_mod = @import("shape.zig");

const lanes = many_mod.lanes;
const Floats = many_mod.Floats;
const PerPixel = many_mod.PerPixel;
const bytesOf = many_mod.bytesOf;
const every = many_mod.every;
const pick = many_mod.pick;
const whichBoth = many_mod.whichBoth;
const whichNot = many_mod.whichNot;
const whichAny = many_mod.whichAny;
const Mapping = mapping_mod.Mapping;
const diagonal = shape_mod.diagonal;
const areaWithin = shape_mod.areaWithin;

/// Scratch for one path: a coverage mask and the rasteriser's accumulator. Statics cost nothing
/// until touched, so `shared_scratch` (2 MB, enough for a 512 × 512 device-pixel path) can sit
/// in every program. One canvas per thread may use it; give other threads their own.
pub const Scratch = struct {
    /// How much of a path is rasterised at a time, in device pixels per side.
    pub const side = 512;
    mask: [side * side]f32 = undefined,
    acc: [(side + 2) * side]f32 = undefined,

    comptime {
        std.debug.assert(raster.Raster.cellsFor(fine_side, fine_side, true) <= (side + 2) * side);
    }
};

/// The same for one whose edges are counted finely (`Raster.initFine`).
pub const fine_side = 126;

/// The same memory for a long stroke, which needs neither.
pub fn segmentsOf(s: *Scratch) []StrokeSegment {
    return @ptrCast(s.acc[0 .. s.acc.len - s.acc.len % (@sizeOf(StrokeSegment) / 4)]);
}

/// The most segments `stroke` keeps on the stack; longer paths take the scratch.
pub const max_stroke_segments = 128;

/// Where a pixel is against the line of a stroke: how far its middle is from the nearest point of it, and on which side.
/// `T` is f32 or a vector of them.
fn FromLine(comptime T: type) type {
    return struct {
        /// The distance, squared.
        square: T,
        /// The longer side of the way there, squared.
        long: T,
        /// How much the edge turns in a pixel there (`Near.bend`).
        bend: T,

        const far: @This() = .{ .square = every(T, 1e12), .long = every(T, 1e12), .bend = every(T, 0) };

        /// How much of the pixel a line covers that is `half` thick on either side. A hairline is as light as it is thin.
        inline fn cover(l: @This(), half: f32) T {
            const d = @sqrt(l.square);
            const per = every(T, 1) / d;
            const long = @sqrt(l.long) * per;
            const short = @sqrt(@max(l.square - l.long, every(T, 0))) * per;
            const near_side = areaWithin(T, d - every(T, half), long, short, l.bend);
            if (half >= diagonal) return near_side;
            // So thin that the pixel can reach over its other edge.
            return @max(near_side - areaWithin(T, d + every(T, half), long, short, every(T, 0)), every(T, 0));
        }
    };
}

/// The way from where a pixel is to the nearest point of a line.
fn WayTo(comptime T: type) type {
    return struct {
        x: T,
        y: T,
        /// How much the edge turns in a pixel there (`Near.bend`).
        bend: T,

        const far: @This() = .{ .x = every(T, std.math.inf(f32)), .y = every(T, std.math.inf(f32)), .bend = every(T, 0) };

        inline fn square(w: @This()) T {
            return w.x * w.x + w.y * w.y;
        }
        inline fn which(mask_: anytype, a: @This(), b: @This()) @This() {
            return .{ .x = pick(T, mask_, a.x, b.x), .y = pick(T, mask_, a.y, b.y), .bend = pick(T, mask_, a.bend, b.bend) };
        }
        inline fn cover(w: @This(), half: f32) T {
            const l: FromLine(T) = .{ .square = w.square(), .long = @max(w.x * w.x, w.y * w.y), .bend = w.bend };
            return l.cover(half);
        }
    };
}

/// The nearest point of a stroke to each pixel, and the nearest of any other run.
///
/// Where two runs meet, at a corner or a crossing, a pixel can have an edge of both, and the nearer line alone says too
/// little: two lines that each cover half of it, one across the other, cover three quarters together (2026-12-24).
pub fn Meeting(comptime T: type) type {
    return struct {
        first: WayTo(T) = .far,
        run: T = every(T, -1),
        other: WayTo(T) = .far,

        /// Looks at one more line.
        pub inline fn take(m: *@This(), s: *const StrokeSegment, px: T, py: f32) void {
            var it = s.way(T, px, py);
            // On the line, where the way there has no direction to go by: across it.
            const here = it.square() < every(T, StrokeSegment.on);
            const across = @sqrt(s.per_len2 * StrokeSegment.on);
            it.x = pick(T, here, every(T, if (s.per_len2 > 0) -s.dy * across else 1e-3), it.x);
            it.y = pick(T, here, every(T, s.dx * across), it.y);
            const square = it.square();
            const run = every(T, s.run);
            const nearer = square < m.first.square();
            const same = run == m.run;
            const second = pick(T, nearer, m.first.square(), square) < m.other.square();
            // The nearest of this run stays what it is, or makes way for a nearer one of the same.
            m.other = .which(whichBoth(T, second, whichNot(T, same)), .which(nearer, m.first, it), m.other);
            m.first = .which(nearer, it, m.first);
            m.run = pick(T, nearer, run, m.run);
        }

        /// How much of the pixel they cover together.
        pub inline fn cover(m: @This(), half: f32) T {
            const a = m.first.cover(half);
            const square = m.other.square();
            const beyond = every(T, (half + diagonal) * (half + diagonal));
            const meets = whichBoth(T, square < beyond, a < every(T, 1));
            if (!whichAny(T, meets)) return a;
            const b = m.other.cover(half);
            // How much of it both cover depends on how their edges lie: the same way all of the lesser one, across each
            // other the one's share of the other, opposite ways nothing until the pixel is full.
            const along = (m.first.x * m.other.x + m.first.y * m.other.y) / @sqrt(m.first.square() * square);
            const crossed = a + b - a * b;
            const to = pick(T, along >= every(T, 0), @max(a, b), @min(a + b, every(T, 1)));
            return pick(T, meets, crossed + (to - crossed) * @abs(along), a);
        }
    };
}

/// One segment of a stroke in device pixels, and its bounding box.
pub const StrokeSegment = struct {
    a: [2]f32,
    dx: f32,
    dy: f32,
    /// 1 / its length squared, or 0 for a dot.
    per_len2: f32,
    /// The longer side of its slope, squared, for a length of 1: that of the way across it too.
    long: f32,
    /// How much the edge turns in a pixel at either end (`Near.bend`): round the end of a line, round a corner of
    /// it, and hardly at all where a curve goes on.
    bend: [2]f32,
    /// Which run it belongs to: a line without a corner in it. See `Meeting`.
    run: f32 = 0,
    x0: f32,
    x1: f32,
    y0: f32,
    y1: f32,

    /// The least turn from a segment to the next that is a corner, 45 degrees: a run ends there.
    const corner = 0.765;
    /// Nearer than this, squared, a pixel's middle is on the line, and the way there has no direction to go by.
    const on = 1e-6;

    fn of(a: [2]f32, b: [2]f32, bend: [2]f32) StrokeSegment {
        const dx = b[0] - a[0];
        const dy = b[1] - a[1];
        const len2 = dx * dx + dy * dy;
        return .{
            .a = a,
            .dx = dx,
            .dy = dy,
            .per_len2 = if (len2 > 0) 1 / len2 else 0,
            .long = if (len2 > 0) @max(dx * dx, dy * dy) / len2 else 1,
            .bend = bend,
            .x0 = @min(a[0], b[0]),
            .x1 = @max(a[0], b[0]),
            .y0 = @min(a[1], b[1]),
            .y1 = @max(a[1], b[1]),
        };
    }

    inline fn from(s: *const StrokeSegment, comptime T: type, px: T, py: f32) FromLine(T) {
        const it = s.way(T, px, py);
        const xx = it.x * it.x;
        const yy = it.y * it.y;
        const square = xx + yy;
        const here = square < every(T, on);
        return .{
            .square = pick(T, here, every(T, on), square),
            .long = pick(T, here, every(T, on * s.long), @max(xx, yy)),
            .bend = it.bend,
        };
    }

    /// The way from a pixel's middle to the nearest point of it.
    inline fn way(s: *const StrokeSegment, comptime T: type, px: T, py: f32) WayTo(T) {
        const zero = every(T, 0);
        const one = every(T, 1);
        const t = @max(zero, @min(((px - every(T, s.a[0])) * every(T, s.dx) + every(T, (py - s.a[1]) * s.dy)) * every(T, s.per_len2), one));
        return .{
            .x = every(T, s.a[0]) + every(T, s.dx) * t - px,
            .y = every(T, s.a[1]) + every(T, s.dy) * t - every(T, py),
            .bend = pick(T, t <= zero, every(T, s.bend[0]), pick(T, t >= one, every(T, s.bend[1]), zero)),
        };
    }
};

/// The segments of a stroke's lines, one after the other, in device pixels.
pub const StrokeWalk = struct {
    m: Mapping,
    points: []const [2]f32,
    ends: []const u32,
    closed: bool,
    half: f32,

    contour: []const [2]f32 = &.{},
    start: usize = 0,
    /// The contour's segments, those left out included.
    count: usize = 0,
    /// The one to come, and its direction. `count`: none.
    i: usize = 0,
    way: [2]f32 = undefined,
    /// The first one, which a closed line goes on to at its end.
    first: [2]f32 = undefined,
    /// How far the line turns into the one to come.
    turn: f32 = 0,
    /// The run of the one before. See `StrokeSegment.run`.
    run: f32 = -1,
    /// The contour's first segment has been given.
    begun: bool = false,

    /// A line that ends turns right round.
    const round = 2;

    /// The next straight piece, or null at the end.
    pub fn next(w: *StrokeWalk) ?StrokeSegment {
        while (w.i >= w.count) {
            if (w.ends.len == 0) return null;
            const end = @min(w.ends[0], w.points.len);
            w.ends = w.ends[1..];
            if (end <= w.start) continue;
            w.contour = w.points[w.start..end];
            w.start = end;
            w.count = w.contour.len - 1 + @intFromBool(w.loops());
            w.i = 0;
            w.way = w.skip() orelse {
                // One point, or the same one again and again: a dot.
                w.i = w.count;
                const p = w.at(0);
                var dot: StrokeSegment = .of(p, p, .{ w.bend(round), w.bend(round) });
                w.run += 1;
                dot.run = w.run;
                return dot;
            };
            w.run += 1;
            w.begun = false;
            w.first = w.way;
            w.turn = if (w.loops()) between(w.last(), w.way) else round;
        }
        const a = w.at(w.i);
        const b = w.at(w.i + 1);
        const way = w.way;
        const before = w.turn;
        w.i += 1;
        const after: ?[2]f32 = w.skip() orelse if (w.loops()) w.first else null;
        w.turn = if (after) |then| between(way, then) else round;
        if (after) |then| w.way = then;
        if (w.begun and before > StrokeSegment.corner) w.run += 1;
        w.begun = true;
        var it: StrokeSegment = .of(a, b, .{ w.bend(before), w.bend(w.turn) });
        it.run = w.run;
        return it;
    }

    /// Past segments of no length, and those with a NaN: they draw nothing. The direction of the one it stops at.
    fn skip(w: *StrokeWalk) ?[2]f32 {
        while (w.i < w.count) : (w.i += 1) if (w.direction(w.i)) |way| return way;
        return null;
    }

    fn last(w: *const StrokeWalk) [2]f32 {
        var i = w.count;
        while (i > 0) {
            i -= 1;
            if (w.direction(i)) |way| return way;
        }
        return w.way;
    }

    fn direction(w: *const StrokeWalk, i: usize) ?[2]f32 {
        return wayFrom(w.at(i), w.at(i + 1));
    }

    /// The direction from `a` to `b`. Null when they are the same, or one is a NaN.
    fn wayFrom(a: [2]f32, b: [2]f32) ?[2]f32 {
        const dx = b[0] - a[0];
        const dy = b[1] - a[1];
        const len2 = dx * dx + dy * dy;
        if (!(len2 > 0)) return null;
        const len = @sqrt(len2);
        return .{ dx / len, dy / len };
    }

    fn at(w: *const StrokeWalk, i: usize) [2]f32 {
        return w.m.apply(w.contour[if (i < w.contour.len) i else 0]);
    }

    fn loops(w: *const StrokeWalk) bool {
        return w.closed and w.contour.len > 2;
    }

    /// How far a line turns from one direction to the next: 0 straight on, 2 back the way it came.
    fn between(a: [2]f32, b: [2]f32) f32 {
        const dx = a[0] - b[0];
        const dy = a[1] - b[1];
        return @sqrt(dx * dx + dy * dy);
    }

    /// The outer edge goes round the end of a segment on a circle of `half`, but no further than the line turns.
    fn bend(w: *const StrokeWalk, turn: f32) f32 {
        return @min(turn, 1 / w.half, 1);
    }
};

/// The nearest segment to each pixel of a part of a stroke.
///
/// A segment at a time, on the few pixels it can reach: an icon is some sixty short pieces of curve, and to look for
/// those near each row took longer than to draw them (2026-12-24).
pub const StrokeTile = struct {
    /// The most columns at a time.
    pub const side = 256;
    /// The most pixels at a time, so that they stay in a core's own cache.
    const most = 8 * 1024;

    square: []f32,
    long: []f32,
    bend: []f32,
    /// What there is instead when it has more than one run: the parts of a `Meeting`.
    meeting: ?[7][*]f32 = null,
    /// The columns of each row that a segment reached.
    from: [most / 32]u16 = undefined,
    to: [most / 32]u16 = undefined,
    x0: f32,
    y0: f32,
    w: u32,
    h: u32,
    stride: u32,
    reach: f32,

    fn strideOf(w: u32) u32 {
        // A step may go past the last column.
        return std.mem.alignForward(u32, w, lanes) + lanes;
    }

    /// How many rows fit when it is `w` wide.
    pub fn rowsFor(w: u32) u32 {
        return @min(most / strideOf(w), most / 32);
    }

    /// An empty one at (`x0`, `y0`).
    pub fn init(scratch: *Scratch, x0: u32, y0: u32, w: u32, h: u32, half: f32, runs: bool) StrokeTile {
        const stride = strideOf(w);
        const n = @as(usize, stride) * h;
        var t: StrokeTile = .{
            .square = scratch.mask[0..n],
            .long = scratch.mask[n..][0..n],
            .bend = scratch.mask[2 * n ..][0..n],
            .x0 = @floatFromInt(x0),
            .y0 = @floatFromInt(y0),
            .w = w,
            .h = h,
            .stride = stride,
            // A segment whose box is farther than this from a pixel's middle can't reach it: it is at least as far
            // as the gap along either axis, and a line covers nothing past half its width and `diagonal`. The rest is
            // room for rounding, more of it where an f32 has few digits left after the point.
            .reach = half + if (@max(x0, y0) < 4096) @as(f32, 0.75) else 1.5,
        };
        // The others are written where a segment comes near.
        if (runs) {
            var all: [7][*]f32 = undefined;
            for (&all, 0..) |*part, i| part.* = scratch.mask[i * n ..][0..n].ptr;
            for ([_]usize{ 0, 1, 4, 5 }) |i| @memset(all[i][0..n], std.math.inf(f32));
            @memset(all[3][0..n], -1);
            t.meeting = all;
        } else @memset(t.square, std.math.inf(f32));
        @memset(t.from[0..h], std.math.maxInt(u16));
        @memset(t.to[0..h], 0);
        return t;
    }

    /// The first and the last but one of `n` pixels whose middles lie within `reach` of `lo` to `hi`, from `at` on.
    fn within(lo: f32, hi: f32, reach: f32, at: f32, n: u32) [2]u32 {
        const most_: f32 = @floatFromInt(n);
        // The other way round for a NaN, which reaches nothing.
        const first = @ceil(lo - reach - 0.5 - at);
        const end = @floor(hi + reach - 0.5 - at) + 1;
        if (!(first < most_ and end > 0 and first < end)) return .{ 0, 0 };
        return .{ @trunc(@max(first, 0)), @trunc(@min(end, most_)) };
    }

    /// Puts a segment where it is nearer than what is there.
    pub fn add(t: *StrokeTile, segment: *const StrokeSegment) void {
        // A copy, so that the compiler knows that what is written can't change it.
        const s = segment.*;
        const x0, const x1 = within(s.x0, s.x1, t.reach, t.x0, t.w);
        const y0, const y1 = within(s.y0, s.y1, t.reach, t.y0, t.h);
        if (x0 >= x1) return;
        const first = @as(Floats, @splat(t.x0 + @as(f32, @floatFromInt(x0)))) + @as(Floats, @floatFromInt(std.simd.iota(i32, lanes))) + @as(Floats, @splat(0.5));
        for (y0..y1) |y| {
            t.from[y] = @min(t.from[y], @as(u16, @intCast(x0)));
            t.to[y] = @max(t.to[y], @as(u16, @intCast(x1)));
            const py = t.y0 + @as(f32, @floatFromInt(y)) + 0.5;
            const at = y * t.stride + x0;
            const n = std.mem.alignForward(usize, x1 - x0, lanes);
            const square = t.square[at..][0..n];
            const long = t.long[at..][0..n];
            const bend = t.bend[at..][0..n];
            var px = first;
            var i: usize = 0;
            if (t.meeting) |all| {
                while (i < n) : (i += lanes) {
                    var m = meetingAt(all, at + i);
                    m.take(&s, px, py);
                    px += @splat(lanes);
                    for ([_]Floats{ m.first.x, m.first.y, m.first.bend, m.run, m.other.x, m.other.y, m.other.bend }, all) |v, to| to[at + i ..][0..lanes].* = v;
                }
                continue;
            }
            while (i < n) : (i += lanes) {
                const it = s.from(Floats, px, py);
                px += @splat(lanes);
                const had: Floats = square[i..][0..lanes].*;
                const nearer = it.square < had;
                square[i..][0..lanes].* = @select(f32, nearer, it.square, had);
                long[i..][0..lanes].* = @select(f32, nearer, it.long, @as(Floats, long[i..][0..lanes].*));
                bend[i..][0..lanes].* = @select(f32, nearer, it.bend, @as(Floats, bend[i..][0..lanes].*));
            }
        }
    }

    inline fn meetingAt(all: [7][*]const f32, at: usize) Meeting(Floats) {
        var v: [7]Floats = undefined;
        for (&v, all) |*to, from| to.* = from[at..][0..lanes].*;
        return .{ .first = .{ .x = v[0], .y = v[1], .bend = v[2] }, .run = v[3], .other = .{ .x = v[4], .y = v[5], .bend = v[6] } };
    }

    /// How much of each pixel of row `y` the line covers, from the first column it returns up to the second.
    pub fn covers(t: *const StrokeTile, y: usize, out: *[side + lanes]u8, half: f32) [2]usize {
        const from: usize = t.from[y];
        const to: usize = t.to[y];
        if (from >= to) return .{ 0, 0 };
        const beyond: Floats = @splat((half + diagonal) * (half + diagonal));
        const at = y * t.stride;
        var i = from;
        if (t.meeting) |all| {
            while (i < to) : (i += lanes) {
                const m = meetingAt(all, at + i);
                const near = m.first.square() < beyond;
                out[i..][0..lanes].* = if (@reduce(.Or, near)) @select(u8, near, bytesOf(m.cover(half)), @as(PerPixel, @splat(0))) else @splat(0);
            }
            return .{ from, to };
        }
        while (i < to) : (i += lanes) {
            const square: Floats = t.square[at + i ..][0..lanes].*;
            const near = square < beyond;
            if (!@reduce(.Or, near)) {
                out[i..][0..lanes].* = @splat(0);
                continue;
            }
            // Where no segment came near, the other two were never written.
            const l: FromLine(Floats) = .{ .square = square, .long = t.long[at + i ..][0..lanes].*, .bend = t.bend[at + i ..][0..lanes].* };
            out[i..][0..lanes].* = @select(u8, near, bytesOf(l.cover(half)), @as(PerPixel, @splat(0)));
        }
        return .{ from, to };
    }
};

/// The segments `strokePlain` measures, in its order, or null if there are more than `out` holds. What `StrokeWalk`
/// gives, with each point put in its place once.
pub fn strokeSegments(m: Mapping, points: []const [2]f32, ends: []const u32, closed: bool, half: f32, out: []StrokeSegment) ?[]StrokeSegment {
    const w: StrokeWalk = .{ .m = m, .points = points, .ends = ends, .closed = closed, .half = half };
    const round = w.bend(StrokeWalk.round);
    var n: usize = 0;
    var run: f32 = -1;
    var start: usize = 0;
    for (ends) |end_raw| {
        const end = @min(end_raw, points.len);
        if (end <= start) continue;
        const contour = points[start..end];
        start = end;
        run += 1;
        const loops = closed and contour.len > 2;
        const begin = n;
        const origin = m.apply(contour[0]);
        var a = origin;
        var first: [2]f32 = undefined;
        var before: [2]f32 = undefined;
        for (1..contour.len + @intFromBool(loops)) |i| {
            const b = if (i < contour.len) m.apply(contour[i]) else origin;
            defer a = b;
            const way = StrokeWalk.wayFrom(a, b) orelse continue;
            if (n == out.len or farOff(a, b)) return null;
            const turn = if (n == begin) StrokeWalk.round else StrokeWalk.between(before, way);
            const bend = w.bend(turn);
            if (n == begin) {
                first = way;
            } else {
                out[n - 1].bend[1] = bend;
                if (turn > StrokeSegment.corner) run += 1;
            }
            out[n] = .of(a, b, .{ bend, round });
            out[n].run = run;
            n += 1;
            before = way;
        }
        if (n == begin) {
            // One point, or the same one again and again: a dot.
            if (n == out.len or farOff(origin, origin)) return null;
            out[n] = .of(origin, origin, .{ round, round });
            out[n].run = run;
            n += 1;
        } else if (loops) {
            const bend = w.bend(StrokeWalk.between(before, first));
            out[begin].bend[0] = bend;
            out[n - 1].bend[1] = bend;
        }
    }
    return out[0..n];
}

/// A mapped point too far out for culling: `StrokeSegment.from` finds the near end as `a + (b - a)`,
/// which past about 2^25 lands more than the cull's pixel of room away (a review measured 4 px
/// at 1e8). Strokes with one go the plain way. NaN is not far: the cull keeps NaN segments.
fn farOff(a: [2]f32, b: [2]f32) bool {
    const all: @Vector(4, f32) = .{ a[0], a[1], b[0], b[1] };
    return @reduce(.Or, @abs(all) > @as(@Vector(4, f32), @splat(1 << 22)));
}

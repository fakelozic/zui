//! Where the points of a path lie on the screen, and how a sharp one's straight lines get onto whole pixels.

const geom = @import("geom.zig");

const Rect = geom.Rect;
const DeviceRect = geom.DeviceRect;
const Scale = geom.Scale;

/// From the numbers of a path to device pixels.
pub const Mapping = struct {
    sx: f32,
    sy: f32,
    ox: f32,
    oy: f32,

    /// Where the lines of a sharp path go.
    x: Grid = .{},
    y: Grid = .{},

    /// Where `p` lies on the screen.
    pub fn apply(m: *const Mapping, p: [2]f32) [2]f32 {
        return .{ m.x.move(m.ox + p[0] * m.sx), m.y.move(m.oy + p[1] * m.sy) };
    }

    /// The same with its straight lines on whole pixels: `width` device pixels thick, or the edges of a fill
    /// when 0. `closed` as in `PathStyle`, and true for a fill.
    pub fn sharpened(from: Mapping, points: []const [2]f32, ends: []const u32, closed: bool, width: f32, sharp: f32) Mapping {
        var m = from;
        // First all of it, so that a symbol looks the same wherever it is.
        m.ox += (geom.nearest(m.ox) - m.ox) * sharp;
        m.oy += (geom.nearest(m.oy) - m.oy) * sharp;
        var x: Grid = .{};
        var y: Grid = .{};
        var start: usize = 0;
        for (ends) |end_raw| {
            const end = @min(end_raw, points.len);
            if (end <= start) continue;
            const drawn = points[start..end];
            start = end;
            // A line that comes back to where it began has no end there: a circle's first point is as outermost as its others.
            const back = drawn[drawn.len - 1];
            const ring = drawn.len > 3 and @abs(drawn[0][0] - back[0]) < 1e-3 and @abs(drawn[0][1] - back[1]) < 1e-3;
            const contour = if (ring) drawn[0 .. drawn.len - 1] else drawn;
            const last = if ((closed or ring) and contour.len > 2) contour.len else contour.len - 1;
            for (0..last) |i| {
                const a = m.apply(contour[i]);
                const b = m.apply(contour[(i + 1) % contour.len]);
                const dx = @abs(a[0] - b[0]);
                const dy = @abs(a[1] - b[1]);
                if (dx < Grid.straight and dy >= Grid.long) x.add((a[0] + b[0]) / 2);
                if (dy < Grid.straight and dx >= Grid.long) y.add((a[1] + b[1]) / 2);
                // A curve's outermost point is as a line there, if it is flat enough.
                if (i > 0 or last == contour.len) {
                    const p = m.apply(contour[(i + contour.len - 1) % contour.len]);
                    inline for (.{ &x, &y }, 0..) |g, k| if ((a[k] - p[k]) * (b[k] - a[k]) <= 0 and flatTop(&m, contour, i, k)) g.add(a[k]);
                }
            }
        }
        x.settle(width, sharp);
        y.settle(width, sharp);
        m.x = x;
        m.y = y;
        return m;
    }
};

/// Whether a contour runs along its point `i`, the outermost one in the direction `k`, for `Grid.long` pixels
/// without going more than `Grid.bent` away.
fn flatTop(m: *const Mapping, contour: []const [2]f32, i: usize, k: usize) bool {
    const top = m.apply(contour[i]);
    var far: [2]f32 = @splat(0);
    // Both ways, no further than a curve's few points: a straight line has been seen already.
    for (&far, [_]usize{ 1, contour.len - 1 }) |*f, by| {
        var at = i;
        var fallen: f32 = 0;
        for (0..@min(contour.len - 1, 16)) |_| {
            at = (at + by) % contour.len;
            const p = m.apply(contour[at]);
            const gone = @abs(p[1 - k] - top[1 - k]);
            const fall = @abs(p[k] - top[k]);
            if (!(gone >= f.*)) break;
            if (!(fall <= Grid.bent)) {
                const more = gone - f.*;
                // As far as it goes on this line. One that hardly turns is a piece of a curve, which leaves its top
                // more slowly than the line does: a circle of 24 pieces is as flat there as a round one.
                f.* = if (fall - fallen < Grid.piece * more) @max(f.*, gone * @sqrt(Grid.bent / fall)) else f.* + more * @max(Grid.bent - fallen, 0) / (fall - fallen);
                break;
            }
            f.* = gone;
            fallen = fall;
        }
    }
    return far[0] > 0 and far[1] > 0 and far[0] + far[1] >= Grid.long;
}

/// A stroke's width in whole pixels.
pub fn wholeWidth(width: f32) f32 {
    return @max(@floor(width + 0.5), 1);
}

/// Where a sharp path's straight lines are along one axis, and where they go. All else goes as far as the lines
/// it is between. In device pixels.
pub const Grid = struct {
    from: [most]f32 = undefined,
    to: [most]f32 = undefined,
    n: usize = 0,

    /// Symbols have fewer; further ones move along with their neighbours.
    const most = 16;
    /// How far off its axis a line may be, and how long it has to be.
    const straight = 0.02;
    const long = 1.5;
    /// A curve's flat piece at its very top is a line too, if it bends no more than this: a circle's outermost
    /// pixels are as clear as a square's.
    const bent = 0.08;
    /// How steep a line may leave a top as a piece of a curve: a circle of 16 pieces does so at 0.2.
    const piece = 0.25;
    /// The furthest anything moves, the whole symbol's own move and a stroke's added width included.
    pub const most_moved = 2;

    fn add(g: *Grid, at: f32) void {
        // Not NaN either.
        if (!(@abs(at) < 1 << 20)) return;
        var i: usize = 0;
        while (i < g.n and g.from[i] < at) i += 1;
        if (i < g.n and g.from[i] - at < 0.25) return;
        if (i > 0 and at - g.from[i - 1] < 0.25) return;
        if (g.n == most) return;
        @memmove(g.from[i + 1 .. g.n + 1], g.from[i..g.n]);
        g.from[i] = at;
        g.n += 1;
    }

    fn settle(g: *Grid, width: f32, sharp: f32) void {
        const whole = if (width > 0) wholeWidth(width) else 0;
        // An odd number of pixels has its middle in the middle of one.
        const middle: f32 = if (@mod(whole, 2) == 1) 0.5 else 0;
        var before: f32 = undefined;
        for (g.from[0..g.n], g.to[0..g.n], 0..) |at, *to, i| {
            var put = geom.nearest(at - middle) + middle;
            if (i > 0) {
                // Two lines with a gap between them keep one.
                const gap = at - g.from[i - 1];
                const least = if (gap >= width + 0.5) whole + 1 else 1;
                if (put - before < least and before + least - at <= 1) put = before + least;
                put = @max(put, before);
            }
            before = put;
            to.* = at + (put - at) * sharp;
        }
    }

    fn move(g: *const Grid, v: f32) f32 {
        if (g.n == 0) return v;
        if (!(v > g.from[0])) return v + (g.to[0] - g.from[0]);
        const last = g.n - 1;
        if (v >= g.from[last]) return v + (g.to[last] - g.from[last]);
        var i: usize = 1;
        while (v >= g.from[i]) i += 1;
        const share = (v - g.from[i - 1]) / (g.from[i] - g.from[i - 1]);
        return g.to[i - 1] + share * (g.to[i] - g.to[i - 1]);
    }
};

/// View-box points to device pixels, relative to `origin`'s top-left.
pub fn mapping(scale: Scale, rect: Rect, view: [2]f32, origin: DeviceRect) Mapping {
    const s = scale.factor();
    return .{
        .sx = rect.w * s / view[0],
        .sy = rect.h * s / view[1],
        // A place, which may be rounded: not with the factor, which is a little off at some scales.
        .ox = @floatCast(scale.device(rect.x) - @as(f64, @floatFromInt(origin.x0))),
        .oy = @floatCast(scale.device(rect.y) - @as(f64, @floatFromInt(origin.y0))),
    };
}

test "a sharp symbol in a list that scrolls keeps its lines where they are on the page" {
    const std = @import("std");
    // A plus, a box and a line between the two: some of them lie half way between two pixels at each scale.
    const points = [_][2]f32{ .{ 4, 12 }, .{ 20, 12 }, .{ 12, 4 }, .{ 12, 20 }, .{ 3, 3 }, .{ 21, 3 }, .{ 21, 21 }, .{ 3, 21 }, .{ 6, 7.5 }, .{ 18, 7.5 } };
    const ends = [_]u32{ 2, 4, 8, 10 };
    for ([_]u32{ 90, 120, 126, 140, 150, 160, 168, 180, 200, 210, 216, 240, 270, 300, 360 }) |per120| {
        const scale: Scale = .{ .per120 = per120 };
        for ([_]f32{ 24, 25, 26, 30, 33 }) |high| for ([_]f32{ 0, 1.5 }) |stroke| for (0..12) |row| {
            var first: ?[points.len]f32 = null;
            for (0..200) |px| {
                // As a list has it: the page's place, then row by row down to this one, and the middle of it.
                var y: f32 = @floatCast(130 - @as(f64, @floatFromInt(px * 7)) * 120 / @as(f64, @floatFromInt(per120)));
                for (0..row) |_| y += high;
                const rect: Rect = .{ .x = 8, .y = y + (high - 16) / 2, .w = 16, .h = 16 };
                const m = mapping(scale, rect, .{ 24, 24 }, .{}).sharpened(&points, &ends, false, stroke * scale.factor(), 1);
                var on_page: [points.len]f32 = undefined;
                for (points, &on_page) |p, *to| to.* = m.apply(p)[1] + @as(f32, @floatFromInt(px * 7));
                const before = first orelse {
                    first = on_page;
                    continue;
                };
                for (before, on_page) |a, b| try std.testing.expectApproxEqAbs(a, b, 0.01);
            }
        };
    }
}

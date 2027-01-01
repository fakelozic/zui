//! Shapes of an icon: `Outline` is what a path is, cut into straight lines, and what a stroke along it covers; `Cover` says how
//! much of each pixel a shape covers.
//!
//! The canvas has the same for the small symbols an app draws (`draw.raster`). An icon's file asks for more: holes by either of
//! SVG's two rules, strokes with every kind of end and corner, and shapes that lie over themselves. So here each row of pixels is
//! cut by a number of lines, and on each line it is known exactly where the shape begins and ends.

const std = @import("std");
const draw = @import("draw");
const fit = @import("fit.zig");

/// A point.
pub const Point = [2]f32;

/// Turns, moves and sizes points: `x' = a x + c y + e`, `y' = b x + d y + f`, as in SVG.
pub const Matrix = struct {
    a: f64 = 1,
    b: f64 = 0,
    c: f64 = 0,
    d: f64 = 1,
    e: f64 = 0,
    f: f64 = 0,

    /// Where `p` goes.
    pub fn at(m: Matrix, p: Point) Point {
        const x: f64 = p[0];
        const y: f64 = p[1];
        return .{ small(m.a * x + m.c * y + m.e), small(m.b * x + m.d * y + m.f) };
    }

    /// First `inner`, then `m`.
    pub fn of(m: Matrix, inner: Matrix) Matrix {
        return .{
            .a = m.a * inner.a + m.c * inner.b,
            .b = m.b * inner.a + m.d * inner.b,
            .c = m.a * inner.c + m.c * inner.d,
            .d = m.b * inner.c + m.d * inner.d,
            .e = m.a * inner.e + m.c * inner.f + m.e,
            .f = m.b * inner.e + m.d * inner.f + m.f,
        };
    }

    /// Takes points back to where they came from. Null when everything was pressed into a line.
    pub fn back(m: Matrix) ?Matrix {
        const det = m.a * m.d - m.b * m.c;
        if (!(@abs(det) > 1e-18) or !std.math.isFinite(det)) return null;
        return .{
            .a = m.d / det,
            .b = -m.b / det,
            .c = -m.c / det,
            .d = m.a / det,
            .e = (m.c * m.f - m.d * m.e) / det,
            .f = (m.b * m.e - m.a * m.f) / det,
        };
    }

    /// How much bigger it makes things, the mean of all directions.
    pub fn scale(m: Matrix) f32 {
        return small(@sqrt(@abs(m.a * m.d - m.b * m.c)));
    }

    /// The same in the direction in which it is most.
    pub fn most(m: Matrix) f32 {
        const s = m.a * m.a + m.b * m.b + m.c * m.c + m.d * m.d;
        const det = m.a * m.d - m.b * m.c;
        return small(@sqrt((s + @sqrt(@max(s * s - 4 * det * det, 0))) / 2));
    }
};

fn small(v: f64) f32 {
    // Also what is no number at all.
    return if (@abs(v) < 1e9) @floatCast(v) else 0;
}

/// Where something is, in any units.
pub const Box = struct {
    x0: f32 = std.math.inf(f32),
    y0: f32 = std.math.inf(f32),
    x1: f32 = -std.math.inf(f32),
    y1: f32 = -std.math.inf(f32),

    /// Makes it hold `p`.
    pub fn add(b: *Box, p: Point) void {
        b.x0 = @min(b.x0, p[0]);
        b.y0 = @min(b.y0, p[1]);
        b.x1 = @max(b.x1, p[0]);
        b.y1 = @max(b.y1, p[1]);
    }

    /// Nothing was added.
    pub fn empty(b: Box) bool {
        return !(b.x1 >= b.x0);
    }
};

/// Why a path can't be taken: no memory, or longer than any icon's.
pub const Failure = error{ OutOfMemory, TooMuch };

/// A path, cut into straight lines so finely that nobody sees it. `draw.pen.svg` draws into it.
pub const Outline = struct {
    gpa: std.mem.Allocator,
    points: std.ArrayList(Point) = .empty,
    /// Whether a line bends only a little at each point, because it is one of a curve.
    bends: std.ArrayList(bool) = .empty,
    parts: std.ArrayList(Part) = .empty,
    /// How far a line may be from its curve, in the path's own units.
    slack: f32 = 0.01,
    at: Point = .{ 0, 0 },
    start: Point = .{ 0, 0 },
    open: bool = false,
    failed: ?Failure = null,

    /// One contour: where its points begin in `Outline.points`, and how many there are.
    pub const Part = struct { from: u32, len: u32, closed: bool };
    const most_lines = 1024;
    /// How many points a path may have. The longest of 5,288 real icons has 4,181.
    const most_points = 1 << 20;

    /// Frees it.
    pub fn deinit(o: *Outline) void {
        o.points.deinit(o.gpa);
        o.bends.deinit(o.gpa);
        o.parts.deinit(o.gpa);
    }

    /// Empties it for the next path, and keeps its memory.
    pub fn clear(o: *Outline, slack: f32) void {
        o.points.clearRetainingCapacity();
        o.bends.clearRetainingCapacity();
        o.parts.clearRetainingCapacity();
        o.* = .{ .gpa = o.gpa, .points = o.points, .bends = o.bends, .parts = o.parts, .slack = slack };
    }

    /// Starts a contour at `p`.
    pub fn moveTo(o: *Outline, p: Point) void {
        o.end(false);
        o.at = p;
        o.start = p;
    }

    /// A straight line to `p`.
    pub fn lineTo(o: *Outline, p: Point) void {
        o.begin();
        o.add(p, false);
    }

    /// A curve to `p`, pulled towards `by`.
    pub fn quadTo(o: *Outline, by: Point, p: Point) void {
        const a = o.at;
        o.cubicTo(mix(a, by, 2.0 / 3.0), mix(p, by, 2.0 / 3.0), p);
    }

    /// A curve to `p`: it leaves towards `b` and arrives from `c`.
    pub fn cubicTo(o: *Outline, b: Point, c: Point, p: Point) void {
        if (o.failed != null) return;
        o.begin();
        const a = o.at;
        const bend = @max(length(.{ a[0] - 2 * b[0] + c[0], a[1] - 2 * b[1] + c[1] }), length(.{ b[0] - 2 * c[0] + p[0], b[1] - 2 * c[1] + p[1] }));
        const n = lines(0.75 * bend / o.slack);
        for (1..n) |i| {
            const t = @as(f32, @floatFromInt(i)) / @as(f32, @floatFromInt(n));
            const u = 1 - t;
            const k: [4]f32 = .{ u * u * u, 3 * u * u * t, 3 * u * t * t, t * t * t };
            o.add(.{ k[0] * a[0] + k[1] * b[0] + k[2] * c[0] + k[3] * p[0], k[0] * a[1] + k[1] * b[1] + k[2] * c[1] + k[3] * p[1] }, true);
        }
        o.add(p, false);
    }

    /// A part of an ellipse to `p`, as `draw.Pen.arcTo`.
    pub fn arcTo(o: *Outline, radii: Point, turn: f32, large: bool, clockwise: bool, p: Point) void {
        if (o.failed != null or o.at[0] == p[0] and o.at[1] == p[1]) return;
        const arc = draw.pen.Arc.through(o.at, radii, turn, large, clockwise, p) orelse return o.lineTo(p);
        o.begin();
        const cos = @cos(turn);
        const sin = @sin(turn);
        const n = lines(@max(arc.radii[0], arc.radii[1]) * arc.sweep * arc.sweep / (8 * o.slack));
        for (1..n) |i| {
            const angle = arc.from + arc.sweep * @as(f32, @floatFromInt(i)) / @as(f32, @floatFromInt(n));
            const x = arc.radii[0] * @cos(angle);
            const y = arc.radii[1] * @sin(angle);
            o.add(.{ arc.centre[0] + cos * x - sin * y, arc.centre[1] + sin * x + cos * y }, true);
        }
        o.add(p, false);
    }

    /// Back to where the contour began.
    pub fn close(o: *Outline) void {
        o.begin();
        o.end(true);
        o.at = o.start;
    }

    /// An ellipse, or a circle, as a contour of its own.
    pub fn ellipse(o: *Outline, c: Point, r: Point) void {
        o.moveTo(.{ c[0] + r[0], c[1] });
        o.arcTo(r, 0, false, true, .{ c[0] - r[0], c[1] });
        o.smooth();
        o.arcTo(r, 0, false, true, .{ c[0] + r[0], c[1] });
        o.smooth();
        o.close();
    }

    /// A rectangle with round corners, or sharp ones.
    pub fn rect(o: *Outline, x: f32, y: f32, w: f32, h: f32, r: Point) void {
        // Round one way only is not round.
        const round = r[0] > 0 and r[1] > 0;
        const rx = if (round) @min(r[0], w / 2) else 0;
        const ry = if (round) @min(r[1], h / 2) else 0;
        o.moveTo(.{ x + rx, y });
        o.lineTo(.{ x + w - rx, y });
        if (round) o.arcTo(.{ rx, ry }, 0, false, true, .{ x + w, y + ry });
        o.lineTo(.{ x + w, y + h - ry });
        if (round) o.arcTo(.{ rx, ry }, 0, false, true, .{ x + w - rx, y + h });
        o.lineTo(.{ x + rx, y + h });
        if (round) o.arcTo(.{ rx, ry }, 0, false, true, .{ x, y + h - ry });
        o.lineTo(.{ x, y + ry });
        if (round) o.arcTo(.{ rx, ry }, 0, false, true, .{ x + rx, y });
        o.close();
    }

    /// Call it when all of the path is there.
    pub fn done(o: *Outline) Failure!void {
        o.end(false);
        if (o.failed) |e| return e;
    }

    /// Where all of it is.
    pub fn box(o: *const Outline) Box {
        var b: Box = .{};
        for (o.points.items) |p| b.add(p);
        return b;
    }

    /// The last point is no corner.
    fn smooth(o: *Outline) void {
        if (o.bends.items.len > 0) o.bends.items[o.bends.items.len - 1] = true;
    }

    fn begin(o: *Outline) void {
        if (o.open or o.failed != null) return;
        o.open = true;
        o.parts.append(o.gpa, .{ .from = @intCast(o.points.items.len), .len = 0, .closed = false }) catch |e| {
            o.failed = e;
        };
        o.start = o.at;
        o.push(o.at, false);
    }

    fn add(o: *Outline, p: Point, bend: bool) void {
        if (p[0] == o.at[0] and p[1] == o.at[1]) return;
        o.push(p, bend);
        o.at = p;
    }

    fn push(o: *Outline, p: Point, bend: bool) void {
        if (o.failed != null) return;
        if (o.points.items.len == most_points) {
            o.failed = error.TooMuch;
            return;
        }
        o.points.append(o.gpa, p) catch |e| {
            o.failed = e;
            return;
        };
        o.bends.append(o.gpa, bend) catch |e| {
            o.failed = e;
        };
    }

    fn end(o: *Outline, closed: bool) void {
        if (!o.open) return;
        o.open = false;
        if (o.failed != null) return;
        const part = &o.parts.items[o.parts.items.len - 1];
        part.closed = closed;
        // The line back to the start comes by itself: a last point there would be a corner of no length.
        const first = o.points.items[part.from];
        const last = o.points.items[o.points.items.len - 1];
        if (closed and o.points.items.len - part.from > 1 and last[0] == first[0] and last[1] == first[1]) {
            o.bends.items[part.from] = o.bends.items[o.bends.items.len - 1];
            o.points.items.len -= 1;
            o.bends.items.len -= 1;
        }
        part.len = @intCast(o.points.items.len - part.from);
    }

    fn lines(over: f32) usize {
        if (!(over > 1)) return 1; // also what is no number
        return @intFromFloat(@ceil(@min(@sqrt(over), most_lines)));
    }
};

/// How a stroke looks.
pub const Stroke = struct {
    /// How wide it is.
    width: f32 = 1,
    cap: enum { butt, round, square } = .butt,
    join: enum { miter, round, bevel } = .miter,
    /// How many times as long as the stroke is wide a sharp corner may be, before it is cut off.
    miter: f32 = 4,
    /// Lengths of line and gap in turn. Empty for a whole line.
    dashes: []const f32 = &.{},
    /// How far into them it begins.
    offset: f32 = 0,
};

/// How much of each pixel a shape covers.
pub const Cover = struct {
    gpa: std.mem.Allocator,
    edges: std.ArrayList(Edge) = .empty,
    live: std.ArrayList(Live) = .empty,
    row: []f32 = &.{},
    /// Applied to all points before anything else.
    to: Matrix = .{},
    /// Then this: where edges move to, to lie between pixels.
    fit: ?Fit = null,
    failed: ?Failure = null,

    /// Both ways across, and how many of the pixels here are one of theirs.
    pub const Fit = struct { x: *const fit.Axis, y: *const fit.Axis, fine: f32 };
    const Edge = struct { x: f32, y0: f32, y1: f32, slope: f32, way: i32 };
    const Live = struct { x: f32, edge: u32, way: i32 };
    /// How many edges a shape may have.
    const most_edges = 1 << 20;
    /// The longest side of a picture.
    pub const most_side = 16384;

    /// Frees it.
    pub fn deinit(c: *Cover) void {
        c.edges.deinit(c.gpa);
        c.live.deinit(c.gpa);
        c.gpa.free(c.row);
    }

    /// Forgets the last shape. The next one's points go through `to`, which gives pixels.
    pub fn clear(c: *Cover, to: Matrix) void {
        c.edges.clearRetainingCapacity();
        c.to = to;
        c.failed = null;
    }

    /// What is inside `o`.
    pub fn fill(c: *Cover, o: *const Outline) void {
        for (o.parts.items) |p| c.polygon(o.points.items[p.from..][0..p.len]);
    }

    /// One closed contour.
    pub fn polygon(c: *Cover, points: []const Point) void {
        if (points.len < 2) return;
        var from = c.place(points[points.len - 1]);
        for (points) |p| {
            const at = c.place(p);
            c.line(from, at);
            from = at;
        }
    }

    fn place(c: *const Cover, p: Point) Point {
        const at = c.to.at(p);
        const f = c.fit orelse return at;
        return .{ f.x.map(at[0] / f.fine) * f.fine, f.y.map(at[1] / f.fine) * f.fine };
    }

    fn line(c: *Cover, a: Point, b: Point) void {
        if (a[1] == b[1]) return;
        const down = a[1] < b[1];
        const p, const q = if (down) .{ a, b } else .{ b, a };
        if (c.failed != null) return;
        if (c.edges.items.len == most_edges) {
            c.failed = error.TooMuch;
            return;
        }
        c.edges.append(c.gpa, .{ .x = p[0], .y0 = p[1], .y1 = q[1], .slope = (q[0] - p[0]) / (q[1] - p[1]), .way = if (down) 1 else -1 }) catch |e| {
            c.failed = e;
        };
    }

    /// What a stroke along `o` covers. It is many pieces that lie over each other, all going round the same way: so fill them
    /// with `rows(.any, …)`.
    pub fn stroke(c: *Cover, o: *const Outline, s: Stroke) void {
        if (!(s.width > 0)) return;
        var all: f32 = 0;
        for (s.dashes) |d| all += d;
        for (o.parts.items) |p| {
            if (c.failed != null) return;
            const points = o.points.items[p.from..][0..p.len];
            const bends = o.bends.items[p.from..][0..p.len];
            if (s.dashes.len == 0 or !(all > 0)) c.along(points, bends, p.closed, s) else c.dashed(points, bends, p.closed, s, all);
        }
    }

    fn dashed(c: *Cover, points: []const Point, bends: []const bool, closed: bool, s: Stroke, all: f32) void {
        // A dash so short that there were thousands is a grey line.
        var whole: f32 = 0;
        for (points, 0..) |p, i| if (i + 1 < points.len or closed) {
            const q = points[(i + 1) % points.len];
            whole += length(.{ q[0] - p[0], q[1] - p[1] });
        };
        if (!(whole / all < 4096)) return c.along(points, bends, closed, s);
        var which: usize = 0;
        var left = @mod(s.offset, all * @as(f32, if (s.dashes.len % 2 == 1) 2 else 1));
        // A dash of no length is a dot, if it isn't jumped over.
        while (left > s.dashes[which % s.dashes.len] or (left > 0 and left == s.dashes[which % s.dashes.len])) {
            left -= s.dashes[which % s.dashes.len];
            which += 1;
        }
        left = s.dashes[which % s.dashes.len] - left;
        var part: Outline = .{ .gpa = c.gpa };
        defer part.deinit();
        if (which % 2 == 0) part.moveTo(points[0]);
        const n = if (closed) points.len else points.len - 1;
        for (0..n) |i| {
            const a = points[i];
            const b = points[(i + 1) % points.len];
            const long = length(.{ b[0] - a[0], b[1] - a[1] });
            if (!(long > 0)) continue;
            var at: f32 = 0;
            while (long - at > left) {
                at += left;
                const p = mix(a, b, at / long);
                if (which % 2 == 0) {
                    part.lineTo(p);
                    c.finishDash(&part, s);
                } else part.moveTo(p);
                which += 1;
                left = s.dashes[which % s.dashes.len];
                // Lengths of nothing, one after the other, would never end: `all` is more than nothing.
            }
            left -= long - at;
            if (which % 2 == 0) {
                part.lineTo(b);
                if (bends[(i + 1) % points.len]) part.smooth();
            }
        }
        if (which % 2 == 0) c.finishDash(&part, s);
    }

    fn finishDash(c: *Cover, part: *Outline, s: Stroke) void {
        part.done() catch |e| {
            c.failed = e;
        };
        if (part.parts.items.len > 0 and part.failed == null) c.along(part.points.items, part.bends.items, false, s);
        part.clear(part.slack);
    }

    fn along(c: *Cover, points: []const Point, bends: []const bool, closed: bool, s: Stroke) void {
        const r = s.width / 2;
        if (points.len == 1) {
            // A dot.
            const p = points[0];
            if (s.cap == .round) c.fan(p, r, 0, 2 * std.math.pi);
            if (s.cap == .square) c.piece(&.{ .{ p[0] - r, p[1] - r }, .{ p[0] + r, p[1] - r }, .{ p[0] + r, p[1] + r }, .{ p[0] - r, p[1] + r } });
            return;
        }
        const n = if (closed) points.len else points.len - 1;
        var before: ?Point = if (closed) direction(points[points.len - 1], points[0]) else null;
        for (0..n) |i| {
            if (c.failed != null) return;
            const a = points[i];
            const b = points[(i + 1) % points.len];
            const d = direction(a, b) orelse continue;
            const side: Point = .{ -d[1] * r, d[0] * r };
            var p = a;
            var q = b;
            if (!closed and s.cap == .square) {
                if (i == 0) p = .{ a[0] - d[0] * r, a[1] - d[1] * r };
                if (i == n - 1) q = .{ b[0] + d[0] * r, b[1] + d[1] * r };
            }
            c.piece(&.{ .{ p[0] + side[0], p[1] + side[1] }, .{ p[0] - side[0], p[1] - side[1] }, .{ q[0] - side[0], q[1] - side[1] }, .{ q[0] + side[0], q[1] + side[1] } });
            if (!closed and s.cap == .round) {
                const angle = std.math.atan2(d[1], d[0]);
                if (i == 0) c.fan(a, r, angle + std.math.pi / 2.0, std.math.pi);
                if (i == n - 1) c.fan(b, r, angle - std.math.pi / 2.0, std.math.pi);
            }
            if (before) |e| c.corner(a, e, d, r, bends[i], s);
            before = d;
        }
    }

    fn corner(c: *Cover, p: Point, e: Point, d: Point, r: f32, bend: bool, s: Stroke) void {
        const cross = e[0] * d[1] - e[1] * d[0];
        const dot = e[0] * d[0] + e[1] * d[1];
        if (@abs(cross) < 1e-6 and dot > 0) return;
        // The outer side is the one it turns away from.
        const k: f32 = if (cross > 0) r else -r;
        const a: Point = .{ p[0] + e[1] * k, p[1] - e[0] * k };
        const b: Point = .{ p[0] + d[1] * k, p[1] - d[0] * k };
        if (s.join == .round or (bend and dot < 0.995)) {
            const from = std.math.atan2(a[1] - p[1], a[0] - p[0]);
            return c.fan(p, r, from, std.math.atan2(cross, dot));
        }
        if (s.join == .miter and !bend) {
            // 1 / sin of half the angle between the two lines: how long the tip is, in widths.
            const half = (1 + dot) / 2;
            if (half > 1e-6 and 1 / half <= s.miter * s.miter) {
                const mid: Point = .{ (a[0] + b[0]) / 2 - p[0], (a[1] + b[1]) / 2 - p[1] };
                return c.piece(&.{ p, a, .{ p[0] + mid[0] / half, p[1] + mid[1] / half }, b });
            }
        }
        c.piece(&.{ p, a, b });
    }

    /// A slice of a round, as a polygon.
    fn fan(c: *Cover, p: Point, r: f32, from: f32, sweep: f32) void {
        var points: [130]Point = undefined;
        // Within a 100th of a pixel.
        const px = r * c.to.most();
        const n: usize = @intFromFloat(std.math.clamp(@ceil(@abs(sweep) * @sqrt(px / (8 * 0.01))), 1, 128));
        points[0] = p;
        for (points[1..][0 .. n + 1], 0..) |*q, i| {
            const angle = from + sweep * @as(f32, @floatFromInt(i)) / @as(f32, @floatFromInt(n));
            q.* = .{ p[0] + r * @cos(angle), p[1] + r * @sin(angle) };
        }
        c.piece(points[0 .. n + 2]);
    }

    /// A polygon without corners inwards, always going round the same way.
    fn piece(c: *Cover, points: []const Point) void {
        var twice: f32 = 0;
        for (points, 0..) |p, i| {
            const q = points[(i + 1) % points.len];
            twice += (p[0] - points[0][0]) * (q[1] - points[0][1]) - (q[0] - points[0][0]) * (p[1] - points[0][1]);
        }
        if (twice >= 0) return c.polygon(points);
        var turned: [130]Point = undefined;
        for (points, 0..) |p, i| turned[points.len - 1 - i] = p;
        c.polygon(turned[0..points.len]);
    }

    /// What is inside a shape: `.any` where more lines go round it one way than the other, `.odd` where every second one begins
    /// a hole. SVG calls them nonzero and evenodd.
    pub const Rule = enum { any, odd };

    /// Gives each row of a `width` × `height` picture that the shape is in to `put(ctx, y, x, cover)`: how much is covered from the
    /// pixel `x` on, 0 to 1. Each row is cut by `cuts` lines.
    pub fn rows(c: *Cover, rule: Rule, width: u32, height: u32, cuts: u32, ctx: anytype, comptime put: fn (@TypeOf(ctx), u32, u32, []const f32) void) Failure!void {
        if (c.failed) |e| return e;
        if (c.edges.items.len == 0 or width == 0 or height == 0 or width > most_side or height > most_side) return;
        if (c.row.len < width + 2) {
            c.gpa.free(c.row);
            c.row = &.{};
            c.row = try c.gpa.alloc(f32, width + 2);
        }
        std.mem.sortUnstable(Edge, c.edges.items, {}, struct {
            fn before(_: void, a: Edge, b: Edge) bool {
                return a.y0 < b.y0;
            }
        }.before);
        const edges = c.edges.items;
        var last: f32 = 0;
        for (edges) |e| last = @max(last, e.y1);
        const top: u32 = @intFromFloat(std.math.clamp(@floor(edges[0].y0), 0, @as(f32, @floatFromInt(height))));
        const end: u32 = @intFromFloat(std.math.clamp(@ceil(last), 0, @as(f32, @floatFromInt(height))));
        const right: f32 = @floatFromInt(width);
        const weight = 1 / @as(f32, @floatFromInt(cuts));
        const row = c.row[0 .. width + 2];
        @memset(row, 0);
        c.live.clearRetainingCapacity();
        var next: usize = 0;
        for (top..end) |y| {
            var lo = right;
            var hi: f32 = 0;
            for (0..cuts) |cut| {
                const at = @as(f32, @floatFromInt(y)) + (@as(f32, @floatFromInt(cut)) + 0.5) * weight;
                while (next < edges.len and edges[next].y0 <= at) : (next += 1)
                    if (edges[next].y1 > at) try c.live.append(c.gpa, .{ .x = 0, .edge = @intCast(next), .way = edges[next].way });
                var n: usize = 0;
                var moved: usize = 0;
                for (c.live.items) |l| {
                    const e = &edges[l.edge];
                    if (e.y1 <= at) continue;
                    // They are nearly in order from the line before.
                    const now: Live = .{ .x = e.x + (at - e.y0) * e.slope, .edge = l.edge, .way = l.way };
                    var i = n;
                    if (moved <= 8 * c.live.items.len) {
                        while (i > 0 and c.live.items[i - 1].x > now.x) : (i -= 1) c.live.items[i] = c.live.items[i - 1];
                        moved += n - i;
                    }
                    c.live.items[i] = now;
                    n += 1;
                }
                c.live.items.len = n;
                // So many changed places that it is quicker to begin anew.
                if (moved > 8 * n) std.mem.sortUnstable(Live, c.live.items, {}, struct {
                    fn before(_: void, a: Live, b: Live) bool {
                        return a.x < b.x;
                    }
                }.before);
                var round: i32 = 0;
                var from: f32 = 0;
                for (c.live.items) |l| {
                    const was = inside(rule, round);
                    round += l.way;
                    const is = inside(rule, round);
                    if (was == is) continue;
                    const x = std.math.clamp(l.x, 0, right);
                    if (is) {
                        from = x;
                    } else if (x > from) {
                        step(row, from, weight);
                        step(row, x, -weight);
                        lo = @min(lo, from);
                        hi = @max(hi, x);
                    }
                }
            }
            if (!(hi > lo)) continue;
            const x0: u32 = @intFromFloat(lo);
            const x1: u32 = @min(@as(u32, @intFromFloat(@ceil(hi))), width);
            var sum: f32 = 0;
            var x = x0;
            // Most of a shape is its inside: where no edge is, eight pixels at once.
            while (x + 8 <= x1) : (x += 8) {
                const eight: @Vector(8, f32) = row[x..][0..8].*;
                if (@reduce(.Or, eight != @as(@Vector(8, f32), @splat(0)))) {
                    for (row[x..][0..8]) |*v| {
                        sum += v.*;
                        v.* = std.math.clamp(sum, 0, 1);
                    }
                } else row[x..][0..8].* = @splat(std.math.clamp(sum, 0, 1));
            }
            for (row[x..x1]) |*v| {
                sum += v.*;
                v.* = std.math.clamp(sum, 0, 1);
            }
            put(ctx, @intCast(y), x0, row[x0..x1]);
            @memset(row[x0..@min(x1 + 2, row.len)], 0);
        }
    }

    /// How many times `rows` comes past an edge, about.
    pub fn steps(c: *const Cover, height: u32, cuts: u32) u64 {
        const h: f32 = @floatFromInt(height);
        const k: f32 = @floatFromInt(cuts);
        var all: u64 = 0;
        for (c.edges.items) |e| all += 1 + @as(u64, @intFromFloat(@max(0, std.math.clamp(e.y1, 0, h) - std.math.clamp(e.y0, 0, h)) * k));
        return all;
    }

    fn inside(rule: Rule, round: i32) bool {
        return if (rule == .any) round != 0 else round & 1 != 0;
    }

    /// From `x` on, `by` more is covered.
    fn step(row: []f32, x: f32, by: f32) void {
        const i: usize = @intFromFloat(x);
        const part = x - @as(f32, @floatFromInt(i));
        row[i] += by * (1 - part);
        row[i + 1] += by * part;
    }
};

fn direction(a: Point, b: Point) ?Point {
    const d: Point = .{ b[0] - a[0], b[1] - a[1] };
    const l = length(d);
    return if (l > 0) .{ d[0] / l, d[1] / l } else null;
}

fn mix(a: Point, b: Point, t: f32) Point {
    return .{ a[0] + (b[0] - a[0]) * t, a[1] + (b[1] - a[1]) * t };
}

fn length(p: Point) f32 {
    return @sqrt(p[0] * p[0] + p[1] * p[1]);
}

const testing = std.testing;

/// A picture of what is covered.
const Seen = struct {
    w: u32,
    px: [64 * 64]f32 = @splat(0),

    fn put(s: *Seen, y: u32, x: u32, cover: []const f32) void {
        @memcpy(s.px[y * s.w + x ..][0..cover.len], cover);
    }
    fn sum(s: *const Seen) f32 {
        var n: f32 = 0;
        for (s.px) |v| n += v;
        return n;
    }
};

const Bench = struct {
    o: Outline = .{ .gpa = testing.allocator },
    c: Cover = .{ .gpa = testing.allocator },

    fn deinit(b: *Bench) void {
        b.o.deinit();
        b.c.deinit();
    }
    fn draws(b: *Bench, d: []const u8, rule: Cover.Rule, s: ?Stroke) !Seen {
        b.o.clear(0.01);
        try draw.pen.svg(&b.o, d);
        try b.o.done();
        b.c.clear(.{});
        if (s) |how| b.c.stroke(&b.o, how) else b.c.fill(&b.o);
        var seen: Seen = .{ .w = 64 };
        try b.c.rows(if (s != null) .any else rule, 64, 64, 16, &seen, Seen.put);
        return seen;
    }
};

test "shapes cover what they measure, with holes by either rule" {
    var b: Bench = .{};
    defer b.deinit();
    const ring = "M10 10h20v20h-20z M15 15h10v10h-10z";
    try testing.expectApproxEqAbs(400, (try b.draws(ring, .any, null)).sum(), 0.01);
    try testing.expectApproxEqAbs(300, (try b.draws(ring, .odd, null)).sum(), 0.01);
    try testing.expectApproxEqAbs(300, (try b.draws("M10 10h20v20h-20z M15 15v10h10v-10z", .any, null)).sum(), 0.01);
    const circle = try b.draws("M10 30a20 20 0 1 0 40 0a20 20 0 1 0 -40 0z", .any, null);
    try testing.expectApproxEqAbs(std.math.pi * 400.0, circle.sum(), 1.5);
    // A quarter of a pixel, and a half.
    const box = try b.draws("M1.5 1.5h2v2h-2z", .any, null);
    try testing.expectApproxEqAbs(0.25, box.px[64 + 1], 0.001);
    try testing.expectApproxEqAbs(0.5, box.px[64 + 2], 0.001);
    try testing.expectApproxEqAbs(1, box.px[128 + 2], 0.001);
    // Past every edge: only what is in the picture counts, and a shape that leaves it still covers what is to its right.
    try testing.expectApproxEqAbs(64 * 64, (try b.draws("M-100 -100h300v300h-300z", .any, null)).sum(), 0.01);
}

test "strokes: their ends, their corners, and never twice where they cross" {
    var b: Bench = .{};
    defer b.deinit();
    const line = "M10 20H30";
    try testing.expectApproxEqAbs(80, (try b.draws(line, .any, .{ .width = 4 })).sum(), 0.01);
    try testing.expectApproxEqAbs(96, (try b.draws(line, .any, .{ .width = 4, .cap = .square })).sum(), 0.01);
    try testing.expectApproxEqAbs(80 + std.math.pi * 4, (try b.draws(line, .any, .{ .width = 4, .cap = .round })).sum(), 0.1);
    const corner = "M10 30V10H30";
    try testing.expectApproxEqAbs(18 * 4 * 2 + 16, (try b.draws(corner, .any, .{ .width = 4 })).sum(), 0.01);
    try testing.expectApproxEqAbs(18 * 4 * 2 + 14, (try b.draws(corner, .any, .{ .width = 4, .join = .bevel })).sum(), 0.02);
    try testing.expectApproxEqAbs(18 * 4 * 2 + 12 + std.math.pi, (try b.draws(corner, .any, .{ .width = 4, .join = .round })).sum(), 0.05);
    // A tip too long is cut: as a bevel.
    try testing.expectApproxEqAbs(18 * 4 * 2 + 14, (try b.draws(corner, .any, .{ .width = 4, .miter = 1 })).sum(), 0.02);
    try testing.expectApproxEqAbs(40 * 4 * 2 - 16, (try b.draws("M10 30H50M30 10V50", .any, .{ .width = 4 })).sum(), 0.01);
    try testing.expectApproxEqAbs(24 * 24 - 16 * 16, (try b.draws("M10 10h20v20h-20z", .any, .{ .width = 4 })).sum(), 0.01);
    const ring = try b.draws("M10 30a20 20 0 1 0 40 0a20 20 0 1 0 -40 0z", .any, .{ .width = 4 });
    try testing.expectApproxEqAbs(2 * std.math.pi * 20.0 * 4, ring.sum(), 1.5);
    try testing.expectApproxEqAbs(std.math.pi * 4, (try b.draws("M20 20z", .any, .{ .width = 4, .cap = .round })).sum(), 0.1);
}

test "dashes: as long as they are asked for, from where they begin" {
    var b: Bench = .{};
    defer b.deinit();
    const seen = try b.draws("M10 20H30", .any, .{ .width = 2, .dashes = &.{ 3, 2 } });
    try testing.expectApproxEqAbs(24, seen.sum(), 0.01);
    try testing.expectApproxEqAbs(1, seen.px[64 * 20 + 12], 0.01);
    try testing.expectApproxEqAbs(0, seen.px[64 * 20 + 13], 0.01);
    // One number stands for both; a shift moves them.
    try testing.expectApproxEqAbs(1, (try b.draws("M10 20H30", .any, .{ .width = 2, .dashes = &.{3}, .offset = 3 })).px[64 * 20 + 14], 0.01);
    // Round a corner it bends, and a dash with no length is a dot.
    try testing.expectApproxEqAbs(20 * 2, (try b.draws("M10 20H20V30", .any, .{ .width = 2, .dashes = &.{ 40, 1 } })).sum(), 0.01);
    try testing.expectApproxEqAbs(4 * std.math.pi, (try b.draws("M10 20H30", .any, .{ .width = 2, .cap = .round, .dashes = &.{ 0, 6 } })).sum(), 0.2);
    // So many that nobody could draw them.
    _ = try b.draws("M10 20H30", .any, .{ .width = 2, .dashes = &.{ 1e-7, 1e-7 } });
}

test "a matrix, and the way back" {
    const m: Matrix = .{ .a = 2, .b = 0.5, .c = -1, .d = 3, .e = 7, .f = -4 };
    const p: Point = .{ 3, 5 };
    const q = m.back().?.at(m.at(p));
    try testing.expectApproxEqAbs(p[0], q[0], 1e-5);
    try testing.expectApproxEqAbs(p[1], q[1], 1e-5);
    try testing.expectEqual(null, (Matrix{ .a = 1, .b = 1, .c = 1, .d = 1 }).back());
    try testing.expectApproxEqAbs(5, (Matrix{ .a = 5, .d = 2 }).most(), 1e-5);
}

test "anything at all can be drawn" {
    var b: Bench = .{};
    defer b.deinit();
    var rng: std.Random.DefaultPrng = .init(7);
    const r = rng.random();
    for (0..400) |_| {
        b.o.clear(0.01);
        for (0..r.uintLessThan(usize, 12)) |_| {
            const far: f32 = if (r.uintLessThan(u8, 5) == 0) 1e8 else 80;
            var p: [3]Point = undefined;
            for (&p) |*q| q.* = .{ (r.float(f32) - 0.2) * far, (r.float(f32) - 0.2) * far };
            switch (r.uintLessThan(u8, 6)) {
                0 => b.o.moveTo(p[0]),
                1 => b.o.lineTo(p[0]),
                2 => b.o.cubicTo(p[0], p[1], p[2]),
                3 => b.o.arcTo(p[0], r.float(f32), r.boolean(), r.boolean(), p[1]),
                4 => b.o.close(),
                else => b.o.lineTo(b.o.at),
            }
        }
        try b.o.done();
        b.c.clear(.{ .a = r.float(f32) * 2, .c = r.float(f32) - 0.5 });
        if (r.boolean()) b.c.fill(&b.o) else b.c.stroke(&b.o, .{
            .width = r.float(f32) * 20,
            .cap = r.enumValue(@FieldType(Stroke, "cap")),
            .join = r.enumValue(@FieldType(Stroke, "join")),
            .dashes = if (r.boolean()) &.{ 5, 1, 0 } else &.{},
        });
        var seen: Seen = .{ .w = 64 };
        try b.c.rows(r.enumValue(Cover.Rule), 64, 64, 4, &seen, Seen.put);
        for (seen.px) |v| try testing.expect(v >= 0 and v <= 1);
    }
}

//! Coverage rasteriser: signed-area accumulation, as in font-rs.
//!
//! Lines add their signed area to an accumulation buffer; a running sum along each row then gives
//! each pixel's coverage. It fills glyph outlines (`zui.text`) and icon paths (the canvas).
//!
//! `line` and `finish` are a Zig port of font-rs's `Raster::draw_line` (src/raster.rs) and its
//! scalar `accumulate` (src/accumulate.rs), by way of tomat and lull:
//!
//!     Copyright 2015 Google Inc. All rights reserved. (raster.rs; accumulate.rs is 2018)
//!     Licensed under the Apache License, Version 2.0 (the "License"); you may not use this file
//!     except in compliance with the License. You may obtain a copy of the License at
//!     http://www.apache.org/licenses/LICENSE-2.0
//!     Unless required by applicable law or agreed to in writing, software distributed under the
//!     License is distributed on an "AS IS" BASIS, WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND,
//!     either express or implied. See the License for the specific language governing permissions
//!     and limitations under the License.
//!
//! Upstream: https://github.com/raphlinus/font-rs. THIRD_PARTY.md has the details.
//!
//! Changes from font-rs (as the Apache licence asks us to say): ported to Zig; the accumulator
//! row is two cells wider so lines at the right edge never index out of range (tomat); an
//! out-of-range cell is skipped without also skipping the rest of the row (font-rs `continue`s
//! past `x = xnext`); area left of the buffer is added to its first column, so a shape cut by the
//! left edge still covers the right pixels (zui; font-rs and lull dropped it); non-finite and huge
//! coordinates are refused or clamped (zui, for fuzzed fonts); quadratic flattening as in font-rs's
//! `draw_quad` but finer, and cubic flattening added (zui).

const std = @import("std");

/// The largest coordinate the rasteriser accepts, in pixels. Bigger ones are clamped: no real
/// glyph or icon is millions of pixels wide, and it keeps every float-to-int conversion in range.
const most_coord: f32 = 1 << 22;

/// Coverage accumulation over a caller's buffer. `acc` must hold `cellsFor(width, height, false)` floats.
/// Points given to `moveTo`/`lineTo`/`quadTo`/`cubicTo` are mapped by `scale` and the origin;
/// `line`, `quad` and `cubic` take pixels directly.
pub const Raster = struct {
    acc: []f32,
    width: usize,
    height: usize,
    /// Font units (or any units) to pixels: `x * scale + origin_x`, and `origin_y - y * scale`
    /// when `y_up` (fonts point up), else `origin_y + y * scale`.
    scale: f32 = 1,
    origin_x: f32 = 0,
    origin_y: f32 = 0,
    y_up: bool = true,
    /// How finely curves are split into lines. They stay within 0.25 / sqrt(fineness) pixels of the
    /// curve: 256 within a 64th, which no 8-bit edge can show. font-rs's 3 was 0.14 px off, enough to see
    /// corners in round letters and icons (2026-12-24).
    fineness: f32 = 256,
    pen: [2]f32 = .{ 0, 0 },
    start: [2]f32 = .{ 0, 0 },
    /// The rows of `acc` any edge has touched: the others have no coverage. `inked` has them in pixels.
    top: usize = std.math.maxInt(usize),
    /// The row after the last touched one.
    bottom: usize = 0,
    /// Counts in cells of a quarter pixel. See `initFine`.
    fine: bool = false,
    /// The rows of pixels it works on (`initRows`): from the first, up to but not the second.
    rows: [2]usize,

    /// How many cells a pixel has each way when they are fine.
    const cells_a_side = 4;

    /// A raster over `acc`, cleared. Asserts `acc` is big enough.
    pub fn init(acc: []f32, width: usize, height: usize) Raster {
        return begin(acc, width, height, false);
    }

    /// A raster for shapes that lie over each other. What two of them cover of one pixel is added up, up to all of
    /// it: right inside, too much on an edge that both have, or where one's edge crosses the other's. Here that is
    /// done in each sixteenth of a pixel, so little of it is left. It takes 16 times as many cells.
    pub fn initFine(acc: []f32, width: usize, height: usize) Raster {
        return begin(acc, width, height, true);
    }

    /// How many floats a raster needs.
    pub fn cellsFor(width: usize, height: usize, fine: bool) usize {
        const k: usize = if (fine) cells_a_side else 1;
        return (width * k + 2) * height * k;
    }

    fn begin(acc: []f32, width: usize, height: usize, fine: bool) Raster {
        return initRows(acc, width, height, fine, .{ 0, height });
    }

    /// A raster that works only on some rows of pixels, from `rows[0]` up to but not `rows[1]`, for a shape of which a part is redrawn.
    /// Those come out as they do with all the others, and the others stay as they are.
    pub fn initRows(acc: []f32, width: usize, height: usize, fine: bool, rows: [2]usize) Raster {
        std.debug.assert(acc.len >= cellsFor(width, height, fine) and rows[0] <= rows[1] and rows[1] <= height);
        @memset(acc[cellsFor(width, rows[0], fine)..cellsFor(width, rows[1], fine)], 0);
        return .{ .acc = acc, .width = width, .height = height, .fine = fine, .rows = rows };
    }

    /// The rows of pixels any edge has touched: from the first, up to but not the second.
    pub fn inked(r: *const Raster) [2]usize {
        const k: usize = if (r.fine) cells_a_side else 1;
        return if (r.top < r.bottom) .{ r.top / k, std.math.divCeil(usize, r.bottom, k) catch unreachable } else .{ 0, 0 };
    }

    fn map(r: *const Raster, x: f32, y: f32) [2]f32 {
        return .{ r.origin_x + x * r.scale, if (r.y_up) r.origin_y - y * r.scale else r.origin_y + y * r.scale };
    }

    /// Starts a new contour at a point (mapped).
    pub fn moveTo(r: *Raster, x: f32, y: f32) void {
        r.pen = r.map(x, y);
        r.start = r.pen;
    }

    /// A straight edge to a point (mapped).
    pub fn lineTo(r: *Raster, x: f32, y: f32) void {
        const to = r.map(x, y);
        r.line(r.pen, to);
        r.pen = to;
    }

    /// A quadratic curve through control point `c` to a point (mapped).
    pub fn quadTo(r: *Raster, cx: f32, cy: f32, x: f32, y: f32) void {
        const c = r.map(cx, cy);
        const to = r.map(x, y);
        r.quad(r.pen, c, to);
        r.pen = to;
    }

    /// A cubic curve through control points `c1`, `c2` to a point (mapped).
    pub fn cubicTo(r: *Raster, c1x: f32, c1y: f32, c2x: f32, c2y: f32, x: f32, y: f32) void {
        const c1 = r.map(c1x, c1y);
        const c2 = r.map(c2x, c2y);
        const to = r.map(x, y);
        r.cubic(r.pen, c1, c2, to);
        r.pen = to;
    }

    /// Closes the contour back to its start.
    pub fn close(r: *Raster) void {
        if (r.pen[0] != r.start[0] or r.pen[1] != r.start[1]) r.line(r.pen, r.start);
        r.pen = r.start;
    }

    /// A quadratic curve in pixels, flattened into lines (font-rs `draw_quad`).
    pub fn quad(r: *Raster, p0: [2]f32, p1: [2]f32, p2: [2]f32) void {
        if (r.misses(@min(p0[1], p1[1], p2[1]), @max(p0[1], p1[1], p2[1]))) return;
        const devx = p0[0] - 2 * p1[0] + p2[0];
        const devy = p0[1] - 2 * p1[1] + p2[1];
        const devsq = devx * devx + devy * devy;
        if (!(r.fineness * devsq >= 1)) return r.line(p0, p2); // also NaN
        const n = segments(@sqrt(@sqrt(r.fineness * devsq)));
        const step = 1 / @as(f32, @floatFromInt(n));
        var p = p0;
        var t: f32 = 0;
        for (0..n - 1) |_| {
            t += step;
            const a = lerp(t, p0, p1);
            const b = lerp(t, p1, p2);
            const next = lerp(t, a, b);
            r.line(p, next);
            p = next;
        }
        r.line(p, p2);
    }

    /// A cubic curve in pixels, flattened into lines as finely as `quad` does.
    pub fn cubic(r: *Raster, p0: [2]f32, p1: [2]f32, p2: [2]f32, p3: [2]f32) void {
        if (r.misses(@min(p0[1], p1[1], p2[1], p3[1]), @max(p0[1], p1[1], p2[1], p3[1]))) return;
        const ddx = @max(@abs(p0[0] - 2 * p1[0] + p2[0]), @abs(p1[0] - 2 * p2[0] + p3[0]));
        const ddy = @max(@abs(p0[1] - 2 * p1[1] + p2[1]), @abs(p1[1] - 2 * p2[1] + p3[1]));
        const dd = @sqrt(ddx * ddx + ddy * ddy);
        // A piece of 1/n strays by 0.75 * dd / n² at most.
        const pieces = @sqrt(dd * 3 * @sqrt(r.fineness));
        if (!(pieces >= 1)) return r.line(p0, p3);
        const n = segments(pieces);
        const step = 1 / @as(f32, @floatFromInt(n));
        var p = p0;
        var t: f32 = 0;
        for (0..n - 1) |_| {
            t += step;
            const u = 1 - t;
            const next: [2]f32 = .{
                u * u * u * p0[0] + 3 * u * u * t * p1[0] + 3 * u * t * t * p2[0] + t * t * t * p3[0],
                u * u * u * p0[1] + 3 * u * u * t * p1[1] + 3 * u * t * t * p2[1] + t * t * t * p3[1],
            };
            r.line(p, next);
            p = next;
        }
        r.line(p, p3);
    }

    /// Whether nothing between two heights is in any row.
    fn misses(r: *const Raster, least: f32, most: f32) bool {
        return most <= @as(f32, @floatFromInt(r.rows[0])) or least >= @as(f32, @floatFromInt(r.rows[1]));
    }

    fn segments(v: f32) usize {
        // A bound on the work per curve: a fuzzed font can't make one curve cost seconds.
        return 1 + @as(usize, @intFromFloat(@floor(std.math.clamp(v, 0, 4096))));
    }

    fn lerp(t: f32, a: [2]f32, b: [2]f32) [2]f32 {
        return .{ a[0] + t * (b[0] - a[0]), a[1] + t * (b[1] - a[1]) };
    }

    /// An edge between two points, in pixels (font-rs `draw_line`).
    pub fn line(r: *Raster, from: [2]f32, to: [2]f32) void {
        var all: @Vector(4, f32) = .{ from[0], from[1], to[0], to[1] };
        if (r.fine) all *= @splat(cells_a_side);
        const a: [2]f32 = .{ all[0], all[1] };
        const b: [2]f32 = .{ all[2], all[3] };
        // Said so that a NaN is among the others.
        if (@reduce(.And, @abs(all) <= @as(@Vector(4, f32), @splat(most_coord)))) return r.edge(a, b);
        if (finite(a) and finite(b)) r.edge(clampPoint(a), clampPoint(b));
    }

    fn edge(r: *Raster, a: [2]f32, b: [2]f32) void {
        if (@abs(a[1] - b[1]) <= std.math.floatEps(f32)) return;
        const dir: f32, const p0, const p1 = if (a[1] < b[1]) .{ 1, a, b } else .{ -1, b, a };
        if (p1[1] <= 0) return;
        const k: usize = if (r.fine) cells_a_side else 1;
        const y0: usize = @max(r.rows[0] * k, if (p0[1] < 0) 0 else @as(usize, @intFromFloat(p0[1])));
        const y_end: usize = @min(r.rows[1] * k, @as(usize, @intFromFloat(@ceil(p1[1]))));
        if (y0 >= y_end) return;
        r.top = @min(r.top, y0);
        r.bottom = @max(r.bottom, y_end);
        const stride = r.width * k + 2;
        // An edge that stays clear of both sides, half a pixel more than its steps' rounding, needs no look at each
        // cell: nearly every one of a letter's.
        const least = @min(p0[0], p1[0]);
        const most = @max(p0[0], p1[0]);
        const rows = r.acc[y0 * stride .. y_end * stride];
        if (least >= 0.5 and most <= @as(f32, @floatFromInt(r.width * k)) + 0.5 and stride < 1 << 14)
            walk(true, rows, stride, dir, p0, p1, y0, y_end)
        else
            walk(false, rows, stride, dir, p0, p1, y0, y_end);
    }

    /// The rows of an edge from `p0` down to `p1`. `clear` when every cell it adds to is inside its row.
    fn walk(comptime clear: bool, cells: []f32, stride: usize, dir: f32, p0: [2]f32, p1: [2]f32, y0: usize, y_end: usize) void {
        const Cell = if (clear) i32 else i64;
        const dxdy = (p1[0] - p0[0]) / (p1[1] - p0[1]);
        // Where it begins above the first row, as the row before that would have left it.
        const top: f32 = @floatFromInt(y0);
        var x = if (p0[1] < top) p0[0] + dxdy * (top - p0[1]) else p0[0];
        // Each row's end is worked out from the edge's start: steps added up drift, 2 pixels in 4096 rows
        // (zui review 2026-12-24, D-1).
        const right: i64 = @intCast(stride);
        var row: Row(clear) = .{ .cells = cells.ptr, .n = stride };
        for (y0..y_end) |y| {
            defer row.cells += stride;
            const yf: f32 = @floatFromInt(y);
            const below = @min(yf + 1, p1[1]);
            const dy = below - @max(yf, p0[1]);
            const xnext = p0[0] + dxdy * (below - p0[1]);
            const d = dy * dir;
            const x0 = @min(x, xnext);
            const x1 = @max(x, xnext);
            const x0floor = @floor(x0);
            const x0i: Cell = @intFromFloat(x0floor);
            const x1ceil = @ceil(x1);
            const x1i: Cell = @intFromFloat(x1ceil);
            if (x1i <= x0i + 1) {
                const xmf = 0.5 * (x + xnext) - x0floor;
                row.add(x0i, d - d * xmf);
                row.add(x0i + 1, d * xmf);
            } else {
                const s = 1 / (x1 - x0);
                const x0f = x0 - x0floor;
                const a0 = 0.5 * s * (1 - x0f) * (1 - x0f);
                const x1f = x1 - x1ceil + 1;
                const am = 0.5 * s * x1f * x1f;
                row.add(x0i, d * a0);
                if (x1i == x0i + 2) {
                    row.add(x0i + 1, d * (1 - a0 - am));
                } else {
                    const a1 = s * (1.5 - x0f);
                    row.add(x0i + 1, d * (a1 - a0));
                    // The cells between: each gets `d * s`. Only those inside the row are walked; the
                    // ones left of it are added to the first cell at once.
                    const first = x0i + 2;
                    const last = x1i - 1; // exclusive
                    if (!clear) {
                        const left_count = @max(0, @min(last, 0) - first);
                        if (left_count > 0) row.add(0, d * s * @as(f32, @floatFromInt(left_count)));
                    }
                    var xi = if (clear) first else @max(first, 0);
                    const stop = if (clear) last else @min(last, right);
                    while (xi < stop) : (xi += 1) row.add(xi, d * s);
                    const a2 = a1 + @as(f32, @floatFromInt(x1i - x0i - 3)) * s;
                    row.add(x1i - 1, d * (1 - a2 - am));
                }
                row.add(x1i, d * am);
            }
            x = xnext;
        }
    }

    fn Row(comptime clear: bool) type {
        return struct {
            cells: [*]f32,
            n: usize,

            /// Adds `value` to cell `x`. Area left of the buffer goes to its first cell: the running
            /// sum along the row then still counts it for every pixel to its right.
            inline fn add(row: @This(), x: anytype, value: f32) void {
                if (clear) {
                    std.debug.assert(x >= 0 and x < row.n);
                    row.cells[@intCast(x)] += value;
                } else if (x < @as(i64, @intCast(row.n))) row.cells[if (x < 0) 0 else @intCast(x)] += value;
            }
        };
    }

    /// The coverage of each pixel, 0 to 1, raised into `mask` (`width * height`) where higher. Shapes
    /// drawn one after another into the same mask therefore join, not add.
    pub fn finish(r: *const Raster, mask: []f32) void {
        if (r.fine) return r.finishFine(mask);
        for (@min(r.top, r.bottom)..r.bottom) |y| {
            var sum: f32 = 0;
            const row = r.acc[y * (r.width + 2) ..][0..r.width];
            for (row, mask[y * r.width ..][0..r.width]) |cell, *out| {
                sum += cell;
                out.* = @max(out.*, @min(@abs(sum), 1));
            }
        }
    }

    fn finishFine(r: *const Raster, mask: []f32) void {
        const k = cells_a_side;
        const Side = @Vector(k, f32);
        const stride = r.width * k + 2;
        const from, const to = r.inked();
        for (from..to) |y| {
            var rows: [k][]const f32 = undefined;
            for (&rows, 0..) |*row, i| row.* = r.acc[(y * k + i) * stride ..][0 .. r.width * k];
            var sum: Side = @splat(0);
            var level: f32 = 0; // what a pixel no edge is in has covered
            for (mask[y * r.width ..][0..r.width], 0..) |*out, x| {
                var across: [k]Side = undefined;
                var any: Side = @splat(0);
                for (&across, rows) |*v, row| {
                    v.* = row[x * k ..][0..k].*;
                    any += @abs(v.*);
                }
                if (@reduce(.Max, any) == 0) {
                    out.* = @max(out.*, level);
                    continue;
                }
                var covered: Side = @splat(0);
                inline for (0..k) |i| {
                    var down: Side = undefined;
                    inline for (0..k) |j| down[j] = across[j][i];
                    sum += down;
                    covered += @min(@abs(sum), @as(Side, @splat(1)));
                }
                out.* = @max(out.*, @reduce(.Add, covered) / (k * k));
                level = @reduce(.Add, @min(@abs(sum), @as(Side, @splat(1)))) / k;
            }
        }
    }
};

fn finite(p: [2]f32) bool {
    return std.math.isFinite(p[0]) and std.math.isFinite(p[1]);
}

fn clampPoint(p: [2]f32) [2]f32 {
    return .{ std.math.clamp(p[0], -most_coord, most_coord), std.math.clamp(p[1], -most_coord, most_coord) };
}

fn squareTotal(x0: f32, y0: f32, x1: f32, y1: f32, w: usize, h: usize, mask: []f32, acc: []f32) f32 {
    @memset(mask, 0);
    var r: Raster = .init(acc, w, h);
    r.line(.{ x0, y0 }, .{ x0, y1 });
    r.line(.{ x0, y1 }, .{ x1, y1 });
    r.line(.{ x1, y1 }, .{ x1, y0 });
    r.line(.{ x1, y0 }, .{ x0, y0 });
    r.finish(mask);
    var total: f32 = 0;
    for (mask) |m| total += m;
    return total;
}

test "an edge down thousands of rows ends where it should" {
    const gpa = std.testing.allocator;
    const w = 16000;
    const h = 4096;
    const acc = try gpa.alloc(f32, Raster.cellsFor(w, h, false));
    defer gpa.free(acc);
    var random: std.Random.DefaultPrng = .init(7);
    const r = random.random();
    for (0..6) |_| {
        var a: Raster = .init(acc, w, h);
        const to = @as(f32, w) - 2 * r.float(f32);
        const from = 0.5 + r.float(f32);
        a.line(.{ from, 0 }, .{ to, h });
        // What the last row's cells hold balances where the edge is halfway down it.
        const row = acc[(h - 1) * (w + 2) ..][0 .. w + 2];
        var middle: f64 = 0;
        for (row, 0..) |v, x| middle += v * @as(f64, @floatFromInt(x));
        try std.testing.expectApproxEqAbs(to - (to - from) / h / 2, middle, 0.05);
    }
}

test "a filled square covers exactly its area" {
    var mask: [10 * 10]f32 = undefined;
    var acc: [12 * 10]f32 = undefined;
    try std.testing.expectApproxEqAbs(@as(f32, 16), squareTotal(2.5, 2, 6.5, 6, 10, 10, &mask, &acc), 0.001);
    try std.testing.expectApproxEqAbs(@as(f32, 0.5), mask[3 * 10 + 2], 0.001);
    try std.testing.expectApproxEqAbs(@as(f32, 1), mask[3 * 10 + 3], 0.001);
}

test "shapes that lie over each other are counted once, on their edges too" {
    var mask: [8 * 8]f32 = undefined;
    var acc: [Raster.cellsFor(8, 8, true)]f32 = undefined;
    // Two bars, one across the other. Each covers half of each pixel in the middle: three quarters together.
    const bars = [2][4]f32{ .{ 1, 3.5, 7, 4.5 }, .{ 3.5, 1, 4.5, 7 } };
    for ([_]bool{ false, true }) |fine| {
        var r: Raster = .begin(&acc, 8, 8, fine);
        @memset(&mask, 0);
        for (bars) |b| for ([4][2][2]f32{ .{ .{ b[0], b[1] }, .{ b[0], b[3] } }, .{ .{ b[0], b[3] }, .{ b[2], b[3] } }, .{ .{ b[2], b[3] }, .{ b[2], b[1] } }, .{ .{ b[2], b[1] }, .{ b[0], b[1] } } }) |e| r.line(e[0], e[1]);
        r.finish(&mask);
        try std.testing.expectEqual([2]usize{ 1, 7 }, r.inked());
        try std.testing.expectApproxEqAbs(@as(f32, if (fine) 0.75 else 1), mask[3 * 8 + 3], 0.001);
        try std.testing.expectApproxEqAbs(@as(f32, 0.5), mask[3 * 8 + 1], 0.001);
        try std.testing.expectApproxEqAbs(@as(f32, 0), mask[1 * 8 + 1], 0.001);
        // Raised, not added, as when it is counted plainly.
        r.finish(&mask);
        try std.testing.expectApproxEqAbs(@as(f32, 0.5), mask[3 * 8 + 1], 0.001);
    }
}

test "counted finely, a shape on its own is the same" {
    var prng = std.Random.DefaultPrng.init(24);
    const random = prng.random();
    var plain: [24 * 20]f32 = undefined;
    var fine: [24 * 20]f32 = undefined;
    var acc: [Raster.cellsFor(24, 20, true)]f32 = undefined;
    for (0..200) |_| {
        // A triangle, which can't lie over itself. It may reach past every side.
        var p: [3][2]f32 = undefined;
        for (&p) |*v| v.* = .{ random.float(f32) * 40 - 8, random.float(f32) * 32 - 6 };
        for ([_]*[24 * 20]f32{ &plain, &fine }, [_]bool{ false, true }) |mask, how| {
            @memset(mask, 0);
            var r: Raster = .begin(&acc, 24, 20, how);
            for (0..3) |i| r.line(p[i], p[(i + 1) % 3]);
            r.finish(mask);
        }
        for (plain, fine) |a, b| try std.testing.expectApproxEqAbs(a, b, 0.002);
    }
}

test "a shape cut by the left edge still covers the pixels to its right" {
    // The square spans x = -3.5 .. 2.5: inside the buffer it covers 2.5 columns of 4 rows.
    var mask: [8 * 8]f32 = undefined;
    var acc: [10 * 8]f32 = undefined;
    try std.testing.expectApproxEqAbs(@as(f32, 10), squareTotal(-3.5, 1, 2.5, 5, 8, 8, &mask, &acc), 0.001);
    try std.testing.expectApproxEqAbs(@as(f32, 1), mask[2 * 8 + 0], 0.001);
    try std.testing.expectApproxEqAbs(@as(f32, 0.5), mask[2 * 8 + 2], 0.001);
    // A slanted edge reaching far to the left, which walks the cells between.
    var r: Raster = .init(&acc, 8, 8);
    @memset(&mask, 0);
    r.line(.{ -40, 0 }, .{ 4, 8 });
    r.line(.{ 4, 8 }, .{ 8, 8 });
    r.line(.{ 8, 8 }, .{ 8, 0 });
    r.line(.{ 8, 0 }, .{ -40, 0 });
    r.finish(&mask);
    try std.testing.expectApproxEqAbs(@as(f32, 1), mask[7 * 8 + 7], 0.001);
    try std.testing.expectApproxEqAbs(@as(f32, 1), mask[0 * 8 + 0], 0.01);
}

test "garbage coordinates draw nothing and don't trip" {
    var acc: [6 * 4]f32 = undefined;
    var r: Raster = .init(&acc, 4, 4);
    r.line(.{ std.math.nan(f32), 0 }, .{ 1, 3 });
    r.line(.{ 0, -std.math.inf(f32) }, .{ 1, 3 });
    r.line(.{ -1e30, -1e30 }, .{ 1e30, 1e30 });
    r.quad(.{ 0, 0 }, .{ 1e30, 1e30 }, .{ 2, 3 });
    r.cubic(.{ 0, 0 }, .{ -1e30, 5 }, .{ 1e30, 1e30 }, .{ 2, 3 });
    var mask: [16]f32 = @splat(0);
    r.finish(&mask);
}

test "a cubic quarter circle covers about a quarter of the disc" {
    var mask: [40 * 40]f32 = @splat(0);
    var acc: [42 * 40]f32 = undefined;
    var r: Raster = .init(&acc, 40, 40);
    r.y_up = false;
    const k = 0.5523 * 32.0;
    r.moveTo(0, 0);
    r.lineTo(32, 0);
    r.cubicTo(32, k, k, 32, 0, 32);
    r.close();
    r.finish(&mask);
    var total: f32 = 0;
    for (mask) |m| total += m;
    try std.testing.expectApproxEqAbs(@as(f32, std.math.pi * 32 * 32 / 4.0), total, 2);
}

test "some rows of a shape are the same as with all of them, and the others stay as they were" {
    const w = 31;
    const h = 24;
    var acc: [Raster.cellsFor(w, h, true)]f32 = undefined;
    var random: std.Random.DefaultPrng = .init(3);
    const r = random.random();
    for (0..400) |i| {
        const fine = i % 2 == 0;
        // Out of the picture on every side, too.
        var at: [5][2]f32 = undefined;
        for (&at) |*p| p.* = .{ r.float(f32) * 50 - 10, r.float(f32) * 44 - 10 };
        const first = r.uintAtMost(usize, h);
        const rows: [2]usize = .{ first, r.intRangeAtMost(usize, first, h) };
        var all: [w * h]f32 = @splat(0);
        var some: [w * h]f32 = @splat(0);
        for ([_]*[w * h]f32{ &all, &some }, [_][2]usize{ .{ 0, h }, rows }) |mask, part| {
            // Nothing of what was there before may be counted.
            @memset(&acc, 1000);
            var a: Raster = .initRows(&acc, w, h, fine, part);
            a.line(at[0], at[1]);
            a.quad(at[1], at[2], at[3]);
            a.cubic(at[3], at[4], at[2], at[0]);
            a.finish(mask);
        }
        try std.testing.expectEqualSlices(f32, all[rows[0] * w .. rows[1] * w], some[rows[0] * w .. rows[1] * w]);
        try std.testing.expect(std.mem.allEqual(f32, some[0 .. rows[0] * w], 0) and std.mem.allEqual(f32, some[rows[1] * w ..], 0));
    }
}

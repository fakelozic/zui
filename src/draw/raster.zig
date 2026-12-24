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

/// Coverage accumulation over a caller's buffer. `acc` must hold `(width + 2) * height` floats.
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
    /// The rows any edge has touched: the others have no coverage.
    top: usize = std.math.maxInt(usize),
    /// The row after the last touched one.
    bottom: usize = 0,

    /// A raster over `acc`, cleared. Asserts `acc` is big enough.
    pub fn init(acc: []f32, width: usize, height: usize) Raster {
        std.debug.assert(acc.len >= (width + 2) * height);
        @memset(acc[0 .. (width + 2) * height], 0);
        return .{ .acc = acc, .width = width, .height = height };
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

    fn segments(v: f32) usize {
        // A bound on the work per curve: a fuzzed font can't make one curve cost seconds.
        return 1 + @as(usize, @intFromFloat(@floor(std.math.clamp(v, 0, 4096))));
    }

    fn lerp(t: f32, a: [2]f32, b: [2]f32) [2]f32 {
        return .{ a[0] + t * (b[0] - a[0]), a[1] + t * (b[1] - a[1]) };
    }

    /// An edge between two points, in pixels (font-rs `draw_line`).
    pub fn line(r: *Raster, a: [2]f32, b: [2]f32) void {
        const all: @Vector(4, f32) = .{ a[0], a[1], b[0], b[1] };
        // Said so that a NaN is among the others.
        if (@reduce(.And, @abs(all) <= @as(@Vector(4, f32), @splat(most_coord)))) return r.edge(a, b);
        if (finite(a) and finite(b)) r.edge(clampPoint(a), clampPoint(b));
    }

    fn edge(r: *Raster, a: [2]f32, b: [2]f32) void {
        if (@abs(a[1] - b[1]) <= std.math.floatEps(f32)) return;
        const dir: f32, const p0, const p1 = if (a[1] < b[1]) .{ 1, a, b } else .{ -1, b, a };
        if (p1[1] <= 0) return;
        const y0: usize = if (p0[1] < 0) 0 else @intFromFloat(p0[1]);
        const y_end: usize = @min(r.height, @as(usize, @intFromFloat(@ceil(p1[1]))));
        if (y0 >= y_end) return;
        r.top = @min(r.top, y0);
        r.bottom = @max(r.bottom, y_end);
        const stride = r.width + 2;
        // An edge that stays clear of both sides, half a pixel more than its steps' rounding, needs no look at each
        // cell: nearly every one of a letter's.
        const least = @min(p0[0], p1[0]);
        const most = @max(p0[0], p1[0]);
        const rows = r.acc[y0 * stride .. y_end * stride];
        if (least >= 0.5 and most <= @as(f32, @floatFromInt(r.width)) + 0.5 and stride < 1 << 14)
            walk(true, rows, stride, dir, p0, p1, y0, y_end)
        else
            walk(false, rows, stride, dir, p0, p1, y0, y_end);
    }

    /// The rows of an edge from `p0` down to `p1`. `clear` when every cell it adds to is inside its row.
    fn walk(comptime clear: bool, cells: []f32, stride: usize, dir: f32, p0: [2]f32, p1: [2]f32, y0: usize, y_end: usize) void {
        const Cell = if (clear) i32 else i64;
        const dxdy = (p1[0] - p0[0]) / (p1[1] - p0[1]);
        var x = p0[0];
        if (p0[1] < 0) x -= p0[1] * dxdy;
        const right: i64 = @intCast(stride);
        var row: Row(clear) = .{ .cells = cells.ptr, .n = stride };
        for (y0..y_end) |y| {
            defer row.cells += stride;
            const yf: f32 = @floatFromInt(y);
            const dy = @min(yf + 1, p1[1]) - @max(yf, p0[1]);
            const xnext = x + dxdy * dy;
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
        for (@min(r.top, r.bottom)..r.bottom) |y| {
            var sum: f32 = 0;
            const row = r.acc[y * (r.width + 2) ..][0..r.width];
            for (row, mask[y * r.width ..][0..r.width]) |cell, *out| {
                sum += cell;
                out.* = @max(out.*, @min(@abs(sum), 1));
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

test "a filled square covers exactly its area" {
    var mask: [10 * 10]f32 = undefined;
    var acc: [12 * 10]f32 = undefined;
    try std.testing.expectApproxEqAbs(@as(f32, 16), squareTotal(2.5, 2, 6.5, 6, 10, 10, &mask, &acc), 0.001);
    try std.testing.expectApproxEqAbs(@as(f32, 0.5), mask[3 * 10 + 2], 0.001);
    try std.testing.expectApproxEqAbs(@as(f32, 1), mask[3 * 10 + 3], 0.001);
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

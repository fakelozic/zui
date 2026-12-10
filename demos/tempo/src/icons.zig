//! Studio-grade, optically centered vector icons rasterised once at startup into the shared R8
//! atlas using `raster.zig`'s analytical coverage. Every icon lives on a 24×24 optical grid and
//! unions its strokes/contours with `@max` coverage — zero overlapping translucent double-blending,
//! zero crude stick primitives, razor-sharp at any DPI.

const std = @import("std");
const Raster = @import("raster.zig").Raster;

pub const Id = enum(u8) {
    play,
    pause,
    reset,
    skip,
    clock,
    mini_clock,
    tasks,
    plus,
    close,
    chevron_right,
    chevron_down,
    arrow_right,
    flag,
    trash,
    bell,
    grip,
    sun,
    moon,
    frost,
    check,
};

pub const count = std.enums.values(Id).len;

/// Optical sizes (dp) baked into the atlas. Each icon is rasterised at its natural dp size
/// (or a dedicated size bucket) so it always maps 1:1 to device pixels with zero rescaling blur.
pub fn defaultDp(id: Id) f32 {
    return switch (id) {
        .mini_clock => 13,
        .check => 14,
        .play => 16,
        .pause => 16,
        .chevron_right, .chevron_down => 16,
        .clock, .tasks, .arrow_right, .flag, .trash => 19,
        .grip => 20,
        .close => 18,
        .skip, .reset => 22,
        .sun, .moon, .frost => 22,
        .bell => 21,
        .plus => 24,
    };
}

/// Rasterises `id` into `mask` (`size × size`, values 0..1), clearing `mask` first.
/// `acc` must have length >= `(size + 2) * size`.
pub fn rasterize(id: Id, size: usize, acc: []f32, mask: []f32) void {
    @memset(mask[0 .. size * size], 0);
    const s = @as(f32, @floatFromInt(size)) / 24.0;
    var ctx: Ctx = .{ .acc = acc, .mask = mask, .size = size, .s = s };
    switch (id) {
        .play => {
            // Optically shifted right (+1.15) so the triangle's visual centre of mass sits at (12, 12).
            ctx.fillRoundedTri(.{ 7.2, 4.9 }, .{ 19.1, 12.0 }, .{ 7.2, 19.1 }, 1.6);
        },
        .pause => {
            ctx.fillRoundedRect(6.5, 5.0, 3.8, 14.0, 1.4);
            ctx.fillRoundedRect(13.7, 5.0, 3.8, 14.0, 1.4);
        },
        .reset => {
            // Clean Lucide RotateCcw: 280° arc opening at top-left, crisp CCW chevron at tip.
            ctx.strokeArc(12.2, 12.3, 7.5, -1.98, 2.78, 2.05);
            // Tip sits at angle -1.98 rad (upper-left); tangent points CCW (down-left).
            const tip_x: f32 = 12.2 + @sin(@as(f32, -1.98)) * 7.5;
            const tip_y: f32 = 12.3 - @cos(@as(f32, -1.98)) * 7.5;
            ctx.strokePolyline(&.{
                .{ tip_x - 0.1, tip_y - 4.4 },
                .{ tip_x - 0.1, tip_y + 0.3 },
                .{ tip_x + 4.5, tip_y + 0.3 },
            }, 2.05);
        },
        .skip => {
            // Optically balanced play triangle + matched-height rounded bar.
            ctx.fillRoundedTri(.{ 5.0, 5.4 }, .{ 14.5, 12.0 }, .{ 5.0, 18.6 }, 1.3);
            ctx.fillRoundedRect(16.6, 5.6, 2.5, 12.8, 1.15);
        },
        .clock => {
            ctx.strokeCircle(12.0, 12.0, 8.6, 1.95);
            ctx.strokePolyline(&.{ .{ 12.0, 7.2 }, .{ 12.0, 12.0 }, .{ 15.6, 13.8 } }, 1.95);
        },
        .mini_clock => {
            ctx.strokeCircle(12.0, 12.0, 8.8, 2.2);
            ctx.strokePolyline(&.{ .{ 12.0, 7.0 }, .{ 12.0, 12.0 }, .{ 15.8, 13.8 } }, 2.2);
        },
        .tasks => {
            // Lucide ListChecks-inspired balanced 3-row checklist.
            ctx.strokePolyline(&.{ .{ 3.6, 6.8 }, .{ 5.4, 8.6 }, .{ 8.6, 5.2 } }, 1.9);
            ctx.strokeLine(11.4, 7.0, 20.4, 7.0, 1.95);
            ctx.fillCircle(5.6, 12.3, 1.45);
            ctx.strokeLine(11.4, 12.3, 20.4, 12.3, 1.95);
            ctx.fillCircle(5.6, 17.6, 1.45);
            ctx.strokeLine(11.4, 17.6, 20.4, 17.6, 1.95);
        },
        .plus => {
            ctx.strokeLine(5.4, 12.0, 18.6, 12.0, 2.35);
            ctx.strokeLine(12.0, 5.4, 12.0, 18.6, 2.35);
        },
        .close => {
            ctx.strokeLine(6.6, 6.6, 17.4, 17.4, 2.2);
            ctx.strokeLine(17.4, 6.6, 6.6, 17.4, 2.2);
        },
        .chevron_right => {
            ctx.strokePolyline(&.{ .{ 9.4, 6.0 }, .{ 15.4, 12.0 }, .{ 9.4, 18.0 } }, 2.15);
        },
        .chevron_down => {
            ctx.strokePolyline(&.{ .{ 6.0, 9.4 }, .{ 12.0, 15.4 }, .{ 18.0, 9.4 } }, 2.15);
        },
        .arrow_right => {
            ctx.strokeLine(5.0, 12.0, 18.4, 12.0, 2.0);
            ctx.strokePolyline(&.{ .{ 13.0, 6.6 }, .{ 18.5, 12.0 }, .{ 13.0, 17.4 } }, 2.0);
        },
        .flag => {
            ctx.strokeLine(6.2, 4.2, 6.2, 20.0, 1.95);
            ctx.strokePolyline(&.{
                .{ 6.2, 5.2 },
                .{ 18.2, 5.2 },
                .{ 15.8, 9.4 },
                .{ 18.2, 13.6 },
                .{ 6.2, 13.6 },
            }, 1.9);
        },
        .trash => {
            // Lid + handle + tapered body + 2 clean inner ribs.
            ctx.strokeLine(4.4, 6.8, 19.6, 6.8, 1.85);
            ctx.strokePolyline(&.{ .{ 9.0, 6.8 }, .{ 9.0, 4.5 }, .{ 15.0, 4.5 }, .{ 15.0, 6.8 } }, 1.8);
            ctx.strokePolyline(&.{ .{ 6.5, 6.8 }, .{ 7.4, 19.4 }, .{ 16.6, 19.4 }, .{ 17.5, 6.8 } }, 1.85);
            ctx.strokeLine(10.3, 10.4, 10.5, 16.0, 1.7);
            ctx.strokeLine(13.7, 10.4, 13.5, 16.0, 1.7);
        },
        .bell => {
            // Clean bell silhouette: dome + flared skirt + bottom clapper.
            ctx.strokeArc(12.0, 10.2, 5.6, -std.math.pi / 2.0, std.math.pi / 2.0, 1.9);
            ctx.strokePolyline(&.{ .{ 6.4, 10.2 }, .{ 6.4, 13.8 }, .{ 4.6, 16.2 }, .{ 19.4, 16.2 }, .{ 17.6, 13.8 }, .{ 17.6, 10.2 } }, 1.9);
            ctx.strokeArc(12.0, 17.4, 2.3, std.math.pi * 0.65, std.math.pi * 1.35, 1.9);
        },
        .grip => {
            const xs = [2]f32{ 8.8, 15.2 };
            const ys = [3]f32{ 6.2, 12.0, 17.8 };
            for (ys) |yy| for (xs) |xx| ctx.fillCircle(xx, yy, 1.45);
        },
        .sun => {
            ctx.strokeCircle(12.0, 12.0, 4.2, 1.95);
            const tau = std.math.pi * 2.0;
            for (0..8) |i| {
                const a = @as(f32, @floatFromInt(i)) * tau / 8.0;
                const sn = @sin(a);
                const co = @cos(a);
                ctx.strokeLine(12.0 + sn * 7.2, 12.0 - co * 7.2, 12.0 + sn * 9.6, 12.0 - co * 9.6, 1.95);
            }
        },
        .moon => {
            // Crisp analytical crescent: outer disc minus offset inner disc, optically centered.
            const cx: f32 = 12.4 * s;
            const cy: f32 = 12.0 * s;
            const r_out: f32 = 7.6 * s;
            const ix: f32 = 16.0 * s;
            const iy: f32 = 8.8 * s;
            const r_in: f32 = 6.7 * s;
            for (0..size) |y| for (0..size) |x| {
                const px = @as(f32, @floatFromInt(x)) + 0.5;
                const py = @as(f32, @floatFromInt(y)) + 0.5;
                const d_out = @sqrt((px - cx) * (px - cx) + (py - cy) * (py - cy)) - r_out;
                const d_in = @sqrt((px - ix) * (px - ix) + (py - iy) * (py - iy)) - r_in;
                const d = @max(d_out, -d_in);
                mask[y * size + x] = std.math.clamp(0.5 - d, 0, 1);
            };
        },
        .frost => {
            // Crisp Apple/SF-style Frosted Glass emblem: main 4-point luminous sparkle + subtle mini accent.
            ctx.fillSparkle(10.8, 12.4, 7.6, 2.0);
            ctx.fillSparkle(17.8, 6.4, 3.6, 1.0);
        },
        .check => {
            ctx.strokePolyline(&.{ .{ 5.0, 12.6 }, .{ 9.8, 17.4 }, .{ 19.2, 7.2 } }, 2.65);
        },
    }
}

const Ctx = struct {
    acc: []f32,
    mask: []f32,
    size: usize,
    s: f32,

    fn commit(c: *Ctx, r: *const Raster) void {
        r.finish(c.mask);
    }

    fn initRaster(c: *Ctx) Raster {
        var r: Raster = .init(c.acc, c.size, c.size);
        r.y_up = false;
        r.scale = c.s;
        return r;
    }

    fn fillCircle(c: *Ctx, cx: f32, cy: f32, rad: f32) void {
        var r = c.initRaster();
        addCircle(&r, cx, cy, rad);
        c.commit(&r);
    }

    fn strokeCircle(c: *Ctx, cx: f32, cy: f32, rad: f32, width: f32) void {
        const hw = width * 0.5;
        var r = c.initRaster();
        addCircle(&r, cx, cy, rad + hw);
        addCircleRev(&r, cx, cy, @max(rad - hw, 0.1));
        c.commit(&r);
    }

    fn strokeLine(c: *Ctx, x0: f32, y0: f32, x1: f32, y1: f32, width: f32) void {
        const dx = x1 - x0;
        const dy = y1 - y0;
        const len = @sqrt(dx * dx + dy * dy);
        const hw = width * 0.5;
        if (len < 1e-4) {
            c.fillCircle(x0, y0, hw);
            return;
        }
        const nx = -dy / len * hw;
        const ny = dx / len * hw;
        var r = c.initRaster();
        r.moveTo(x0 + nx, y0 + ny);
        r.lineTo(x1 + nx, y1 + ny);
        r.lineTo(x1 - nx, y1 - ny);
        r.lineTo(x0 - nx, y0 - ny);
        r.close();
        c.commit(&r);
        c.fillCircle(x0, y0, hw);
        c.fillCircle(x1, y1, hw);
    }

    fn strokePolyline(c: *Ctx, pts: []const [2]f32, width: f32) void {
        if (pts.len < 2) return;
        for (0..pts.len - 1) |i| {
            c.strokeLine(pts[i][0], pts[i][1], pts[i + 1][0], pts[i + 1][1], width);
        }
    }

    fn strokeArc(c: *Ctx, cx: f32, cy: f32, rad: f32, a0: f32, a1: f32, width: f32) void {
        const steps: usize = 36;
        var prev: [2]f32 = .{ cx + @sin(a0) * rad, cy - @cos(a0) * rad };
        for (1..steps + 1) |i| {
            const t = @as(f32, @floatFromInt(i)) / @as(f32, @floatFromInt(steps));
            const a = a0 + (a1 - a0) * t;
            const cur: [2]f32 = .{ cx + @sin(a) * rad, cy - @cos(a) * rad };
            c.strokeLine(prev[0], prev[1], cur[0], cur[1], width);
            prev = cur;
        }
    }

    fn fillRoundedRect(c: *Ctx, x: f32, y: f32, w: f32, h: f32, rad_in: f32) void {
        const rad = @min(rad_in, @min(w, h) * 0.5);
        const k: f32 = 0.55228475 * rad;
        const x0 = x;
        const y0 = y;
        const x1 = x + w;
        const y1 = y + h;
        var r = c.initRaster();
        r.moveTo(x0 + rad, y0);
        r.lineTo(x1 - rad, y0);
        r.cubicTo(x1 - rad + k, y0, x1, y0 + rad - k, x1, y0 + rad);
        r.lineTo(x1, y1 - rad);
        r.cubicTo(x1, y1 - rad + k, x1 - rad + k, y1, x1 - rad, y1);
        r.lineTo(x0 + rad, y1);
        r.cubicTo(x0 + rad - k, y1, x0, y1 - rad + k, x0, y1 - rad);
        r.lineTo(x0, y0 + rad);
        r.cubicTo(x0, y0 + rad - k, x0 + rad - k, y0, x0 + rad, y0);
        r.close();
        c.commit(&r);
    }

    /// Exact Euclidean rounded triangle: inset vertices + union with rounded edges & corner discs.
    fn fillRoundedTri(c: *Ctx, a: [2]f32, b: [2]f32, d: [2]f32, rad: f32) void {
        // Compute exact signed distance to triangle (a, b, d) minus `rad` directly in pixel space!
        const p0: [2]f32 = .{ a[0] * c.s, a[1] * c.s };
        const p1: [2]f32 = .{ b[0] * c.s, b[1] * c.s };
        const p2: [2]f32 = .{ d[0] * c.s, d[1] * c.s };
        const rr = rad * c.s;
        // Inset the 3 vertices slightly toward the incentre so the dilated shape fits the original box.
        const e01 = dist(p0, p1);
        const e12 = dist(p1, p2);
        const e20 = dist(p2, p0);
        const per = e01 + e12 + e20;
        const ic: [2]f32 = .{
            (e12 * p0[0] + e20 * p1[0] + e01 * p2[0]) / per,
            (e12 * p0[1] + e20 * p1[1] + e01 * p2[1]) / per,
        };
        const area = @abs((p1[0] - p0[0]) * (p2[1] - p0[1]) - (p2[0] - p0[0]) * (p1[1] - p0[1])) * 0.5;
        const inr = (2.0 * area) / @max(per, 1e-4);
        const shrink = std.math.clamp(rr / @max(inr, 1e-4), 0, 0.85);
        const q0 = mix2(p0, ic, shrink);
        const q1 = mix2(p1, ic, shrink);
        const q2 = mix2(p2, ic, shrink);
        for (0..c.size) |y| for (0..c.size) |x| {
            const p: [2]f32 = .{ @as(f32, @floatFromInt(x)) + 0.5, @as(f32, @floatFromInt(y)) + 0.5 };
            const sd = sdTriangle(p, q0, q1, q2) - rr;
            const cov = std.math.clamp(0.5 - sd, 0, 1);
            c.mask[y * c.size + x] = @max(c.mask[y * c.size + x], cov);
        };
    }

    fn fillSparkle(c: *Ctx, cx: f32, cy: f32, rad: f32, waist: f32) void {
        var r = c.initRaster();
        r.moveTo(cx, cy - rad);
        r.quadTo(cx + waist * 0.45, cy - waist * 0.45, cx + rad, cy);
        r.quadTo(cx + waist * 0.45, cy + waist * 0.45, cx, cy + rad);
        r.quadTo(cx - waist * 0.45, cy + waist * 0.45, cx - rad, cy);
        r.quadTo(cx - waist * 0.45, cy - waist * 0.45, cx, cy - rad);
        r.close();
        c.commit(&r);
    }
};

fn addCircle(r: *Raster, cx: f32, cy: f32, rad: f32) void {
    const k = 0.55228475 * rad;
    r.moveTo(cx, cy - rad);
    r.cubicTo(cx + k, cy - rad, cx + rad, cy - k, cx + rad, cy);
    r.cubicTo(cx + rad, cy + k, cx + k, cy + rad, cx, cy + rad);
    r.cubicTo(cx - k, cy + rad, cx - rad, cy + k, cx - rad, cy);
    r.cubicTo(cx - rad, cy - k, cx - k, cy - rad, cx, cy - rad);
    r.close();
}

fn addCircleRev(r: *Raster, cx: f32, cy: f32, rad: f32) void {
    const k = 0.55228475 * rad;
    r.moveTo(cx, cy - rad);
    r.cubicTo(cx - k, cy - rad, cx - rad, cy - k, cx - rad, cy);
    r.cubicTo(cx - rad, cy + k, cx - k, cy + rad, cx, cy + rad);
    r.cubicTo(cx + k, cy + rad, cx + rad, cy + k, cx + rad, cy);
    r.cubicTo(cx + rad, cy - k, cx + k, cy - rad, cx, cy - rad);
    r.close();
}

fn dist(a: [2]f32, b: [2]f32) f32 {
    const dx = a[0] - b[0];
    const dy = a[1] - b[1];
    return @sqrt(dx * dx + dy * dy);
}

fn mix2(a: [2]f32, b: [2]f32, t: f32) [2]f32 {
    return .{ a[0] + (b[0] - a[0]) * t, a[1] + (b[1] - a[1]) * t };
}

fn dot2(a: [2]f32, b: [2]f32) f32 {
    return a[0] * b[0] + a[1] * b[1];
}

fn sub2(a: [2]f32, b: [2]f32) [2]f32 {
    return .{ a[0] - b[0], a[1] - b[1] };
}

fn sdTriangle(p: [2]f32, p0: [2]f32, p1: [2]f32, p2: [2]f32) f32 {
    const e0 = sub2(p1, p0);
    const e1 = sub2(p2, p1);
    const e2 = sub2(p0, p2);
    const v0 = sub2(p, p0);
    const v1 = sub2(p, p1);
    const v2 = sub2(p, p2);
    const pq0 = sub2(v0, .{ e0[0] * std.math.clamp(dot2(v0, e0) / @max(dot2(e0, e0), 1e-6), 0, 1), e0[1] * std.math.clamp(dot2(v0, e0) / @max(dot2(e0, e0), 1e-6), 0, 1) });
    const pq1 = sub2(v1, .{ e1[0] * std.math.clamp(dot2(v1, e1) / @max(dot2(e1, e1), 1e-6), 0, 1), e1[1] * std.math.clamp(dot2(v1, e1) / @max(dot2(e1, e1), 1e-6), 0, 1) });
    const pq2 = sub2(v2, .{ e2[0] * std.math.clamp(dot2(v2, e2) / @max(dot2(e2, e2), 1e-6), 0, 1), e2[1] * std.math.clamp(dot2(v2, e2) / @max(dot2(e2, e2), 1e-6), 0, 1) });
    const s: f32 = if (e0[0] * e2[1] - e0[1] * e2[0] >= 0) 1 else -1;
    const d0x = dot2(pq0, pq0);
    const d0y = s * (v0[0] * e0[1] - v0[1] * e0[0]);
    const d1x = dot2(pq1, pq1);
    const d1y = s * (v1[0] * e1[1] - v1[1] * e1[0]);
    const d2x = dot2(pq2, pq2);
    const d2y = s * (v2[0] * e2[1] - v2[1] * e2[0]);
    const dx = @min(d0x, @min(d1x, d2x));
    const dy = @min(d0y, @min(d1y, d2y));
    return -@sqrt(dx) * (if (dy >= 0) @as(f32, 1) else -1);
}

test "every vector icon renders non-empty and optically balanced" {
    const size = 60;
    var acc: [(size + 2) * size]f32 = undefined;
    var mask: [size * size]f32 = undefined;
    for (std.enums.values(Id)) |id| {
        rasterize(id, size, &acc, &mask);
        var sum: f32 = 0;
        var cx: f32 = 0;
        var cy: f32 = 0;
        for (0..size) |y| for (0..size) |x| {
            const v = mask[y * size + x];
            sum += v;
            cx += v * (@as(f32, @floatFromInt(x)) + 0.5);
            cy += v * (@as(f32, @floatFromInt(y)) + 0.5);
        };
        try std.testing.expect(sum > 40);
        // Optical centroid stays near the geometric center (within 15% of icon size).
        try std.testing.expect(@abs(cx / sum - @as(f32, size) / 2.0) < @as(f32, size) * 0.16);
        try std.testing.expect(@abs(cy / sum - @as(f32, size) / 2.0) < @as(f32, size) * 0.16);
    }
}

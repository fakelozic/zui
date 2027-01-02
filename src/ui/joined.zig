//! Two boxes that overlap a little, as one shape: a menu and the one that opened from it. Where the edge of one meets the
//! other's there is a curve: the box's own corner, turned inside out.
//!
//! The first box is drawn already, in a window below. `paint` draws the second one with the curves, and as much of the first
//! one's edge as changes. So nothing of the first has to be drawn again.

const std = @import("std");
const draw = @import("draw");

const Rect = draw.Rect;

/// Points on each corner.
const steps = 14;
/// The most points a shape has: eight corners.
pub const most_points = 8 * (steps + 1);

/// Two boxes as one shape, in any pixels. `b` lies beside `a` and over its edge, and may be higher up or lower down.
pub const Shape = struct {
    a: Rect,
    b: Rect,
    /// The corners' radius where there is room.
    radius: f32,
    /// Their exponent.
    exponent: f32,

    /// The curves and corners there is room for.
    const Radii = struct { a_top: f32, b: f32, a_low: f32, in_top: f32, in_low: f32 };

    fn leftward(s: *const Shape) bool {
        return s.b.x < s.a.x;
    }

    fn radii(s: *const Shape) Radii {
        const wide = if (s.leftward()) s.a.x - s.b.x else s.b.right() - s.a.right();
        const b = @max(0, @min(s.radius, @min(wide, s.b.h) / 2));
        // Where the two edges are close together, a corner and a curve share the way between them.
        const top = @min(s.radius, @abs(s.b.y - s.a.y) / 2);
        const low = @min(s.radius, @abs(s.a.bottom() - s.b.bottom()) / 2);
        return .{ .a_top = top, .a_low = low, .b = b, .in_top = @min(top, b), .in_low = @min(low, b) };
    }

    /// The outline, `inset` further in. Gives the part of `buf` it fills.
    pub fn outline(s: *const Shape, buf: *[most_points][2]f32, inset: f32) [][2]f32 {
        var w: Writer = .{ .buf = buf, .inset = inset, .power = 2 / @max(s.exponent, 1), .exponent = @max(s.exponent, 1) };
        const a = s.a;
        const r = s.radii();
        // As if `b` were at the right; turned round at the end.
        const middle = a.x + a.w / 2;
        const b: Rect = if (s.leftward()) .{ .x = 2 * middle - s.b.right(), .y = s.b.y, .w = s.b.w, .h = s.b.h } else s.b;
        const whole = @min(s.radius, @min(a.w, a.h) / 2);
        w.corner(.{ a.x, a.y }, .{ 0, 1 }, .{ 1, 0 }, whole, false);
        if (b.y > a.y) {
            w.corner(.{ a.right(), a.y }, .{ -1, 0 }, .{ 0, 1 }, r.a_top, false);
            w.corner(.{ a.right(), b.y }, .{ 0, -1 }, .{ 1, 0 }, r.in_top, true);
        } else if (b.y < a.y) {
            w.corner(.{ b.x, a.y }, .{ -1, 0 }, .{ 0, -1 }, r.in_top, true);
            w.corner(.{ b.x, b.y }, .{ 0, 1 }, .{ 1, 0 }, @min(r.b, r.a_top), false);
        }
        w.corner(.{ b.right(), b.y }, .{ -1, 0 }, .{ 0, 1 }, r.b, false);
        w.corner(.{ b.right(), b.bottom() }, .{ 0, -1 }, .{ -1, 0 }, r.b, false);
        if (b.bottom() < a.bottom()) {
            w.corner(.{ a.right(), b.bottom() }, .{ 1, 0 }, .{ 0, 1 }, r.in_low, true);
            w.corner(.{ a.right(), a.bottom() }, .{ 0, -1 }, .{ -1, 0 }, r.a_low, false);
        } else if (b.bottom() > a.bottom()) {
            w.corner(.{ b.x, b.bottom() }, .{ 1, 0 }, .{ 0, -1 }, @min(r.b, r.a_low), false);
            w.corner(.{ b.x, a.bottom() }, .{ 0, 1 }, .{ -1, 0 }, r.in_low, true);
        }
        w.corner(.{ a.x, a.bottom() }, .{ 1, 0 }, .{ 0, -1 }, whole, false);
        const out = buf[0..w.len];
        if (s.leftward()) for (out) |*p| {
            p[0] = 2 * middle - p[0];
        };
        return out;
    }

    const Writer = struct {
        buf: *[most_points][2]f32,
        len: usize = 0,
        inset: f32,
        power: f32,
        exponent: f32,

        /// The corner at `at`, from `r` away along `from` to `r` away along `to`. `hollow`: the shape is on its outside.
        fn corner(w: *Writer, at: [2]f32, from: [2]f32, to: [2]f32, r: f32, hollow: bool) void {
            for (0..steps + 1) |i| {
                const t = @as(f32, @floatFromInt(i)) / steps * (std.math.pi / 2.0);
                const u = std.math.pow(f32, @max(@sin(t), 0), w.power);
                const v = std.math.pow(f32, @max(@cos(t), 0), w.power);
                // How far the line stands off the two sides, and which way is out.
                const n = [2]f32{ std.math.pow(f32, u, w.exponent - 1), std.math.pow(f32, v, w.exponent - 1) };
                const long = @sqrt(n[0] * n[0] + n[1] * n[1]);
                const in = if (hollow) -w.inset else w.inset;
                const along = r * (1 - u) + in * n[0] / long;
                const beside = r * (1 - v) + in * n[1] / long;
                w.buf[w.len] = .{ at[0] + from[0] * along + to[0] * beside, at[1] + from[1] * along + to[1] * beside };
                w.len += 1;
            }
        }
    };
};

/// How the shape is drawn.
pub const Look = struct {
    /// Solid: what is below it must not show through.
    fill: draw.Color,
    /// Its edge, inside the outline, or transparent, and how thick that is in logical pixels.
    edge: draw.Color,
    edge_width: f32 = 1,
    radius: f32,
    exponent: f32,
    shadow: ?draw.Shadow,
    /// So much of the first box along its edges holds nothing: the curves are drawn over it there.
    pad: f32,
};

/// Draws `b` and where it meets `a`, over a window that has `a`. Logical pixels; `all` is the window. Nothing is drawn further
/// into `a` than `look.pad`.
pub fn paint(list: *draw.List, scale: draw.Scale, all: Rect, a: Rect, b: Rect, look: Look) error{OutOfMemory}!void {
    const left = b.x < a.x;
    // The first one's shadow is there; the second's falls beside it, not on it.
    if (look.shadow) |shadow| {
        const beyond: Rect = if (left) .{ .x = all.x, .y = all.y, .w = a.x - all.x, .h = all.h } else .{ .x = a.right(), .y = all.y, .w = all.right() - a.right(), .h = all.h };
        for ([_]Rect{ beyond, over(all, a), under(all, a) }) |part| {
            if (!(part.w > 0 and part.h > 0)) continue;
            try list.pushClip(part);
            try list.box(b, .{ .radius = look.radius, .exponent = look.exponent }, shadow);
            try list.popClip();
        }
    }

    // In device pixels, as boxes have them: the lines then go on where the first one's are.
    const k = scale.factor();
    const edge = if (look.edge.isClear()) 0 else scale.line(look.edge_width);
    const shape: Shape = .{ .a = deviceRect(a, scale), .b = .{ .x = b.x * k, .y = b.y * k, .w = b.w * k, .h = b.h * k }, .radius = look.radius * k, .exponent = look.exponent };
    var outer: [most_points][2]f32 = undefined;
    var inner: [most_points][2]f32 = undefined;
    const line = shape.outline(&outer, 0);
    const inside = shape.outline(&inner, edge);
    const view: [2]f32 = .{ all.w * k, all.h * k };
    for (line) |*p| p.* = .{ p[0] - all.x * k, p[1] - all.y * k };
    for (inside) |*p| p.* = .{ p[0] - all.x * k, p[1] - all.y * k };

    for (parts(a, b, look.radius, look.pad)) |part| {
        if (!(part.w > 0 and part.h > 0)) continue;
        try list.pushClip(part);
        if (edge > 0) try list.path(all, view, &.{line}, .{ .fill = look.edge });
        try list.path(all, view, &.{inside}, .{ .fill = look.fill });
        try list.popClip();
    }
}

/// Where the one shape differs from the first box alone: all of `b` and the curves, then what reaches along the top and the
/// bottom of `a`.
fn parts(a: Rect, b: Rect, radius: f32, pad: f32) [3]Rect {
    const left = b.x < a.x;
    const top = b.y - a.y;
    const low = a.bottom() - b.bottom();
    // Nearer than this, the corner of `a` changes too.
    const near = 2 * radius;
    const y0 = if (top > 0 and top < near) a.y - 1 else b.y - radius;
    const y1 = if (low > 0 and low < near) a.bottom() + 1 else b.bottom() + radius;
    var out: [3]Rect = @splat(.{});
    out[0] = if (left) .{ .x = b.x - 1, .y = y0, .w = a.x + pad - b.x + 1, .h = y1 - y0 } else .{ .x = a.right() - pad, .y = y0, .w = b.right() + 1 - a.right() + pad, .h = y1 - y0 };
    // From there on inwards: a curve under or over `a`, and its old corner.
    const reach = radius + 2;
    const x = if (left) a.x + pad else a.right() - pad - reach;
    if (top < near) out[1] = .{ .x = x, .y = a.y - radius - 1, .w = reach, .h = radius + 1 + pad };
    if (low < near) out[2] = .{ .x = x, .y = a.bottom() - pad, .w = reach, .h = radius + 1 + pad };
    return out;
}

fn over(all: Rect, a: Rect) Rect {
    return .{ .x = @max(a.x, all.x), .y = all.y, .w = @min(a.right(), all.right()) - @max(a.x, all.x), .h = a.y - all.y };
}
fn under(all: Rect, a: Rect) Rect {
    return .{ .x = @max(a.x, all.x), .y = a.bottom(), .w = @min(a.right(), all.right()) - @max(a.x, all.x), .h = all.bottom() - a.bottom() };
}

fn deviceRect(r: Rect, scale: draw.Scale) Rect {
    const d = r.snap(scale);
    return .{ .x = @floatFromInt(d.x0), .y = @floatFromInt(d.y0), .w = @floatFromInt(d.x1 - d.x0), .h = @floatFromInt(d.y1 - d.y0) };
}

test "the outline is the same from the left and the right, and stays in its two boxes and their curves" {
    const a: Rect = .{ .x = 100, .y = 50, .w = 140, .h = 180 };
    for ([_]f32{ 0.4, 2, 9, 60, 119 }) |w| for ([_]f32{ -40, -6, 0, 1, 15, 60, 130, 178 }) |y| for ([_]f32{ 24, 52, 180, 300 }) |h| {
        const right: Shape = .{ .a = a, .b = .{ .x = a.right() - 5, .y = a.y + y, .w = w + 5, .h = h }, .radius = 11, .exponent = 3.3 };
        const left: Shape = .{ .a = a, .b = .{ .x = a.x - w, .y = a.y + y, .w = w + 5, .h = h }, .radius = 11, .exponent = 3.3 };
        for ([_]f32{ 0, 1 }) |inset| {
            var one: [most_points][2]f32 = undefined;
            var two: [most_points][2]f32 = undefined;
            const p = right.outline(&one, inset);
            const q = left.outline(&two, inset);
            try std.testing.expectEqual(p.len, q.len);
            for (p, q) |u, v| {
                try std.testing.expectApproxEqAbs(u[0] - a.x, a.right() - v[0], 0.01);
                try std.testing.expectApproxEqAbs(u[1], v[1], 0.01);
                try std.testing.expect(u[0] >= a.x - 0.01 and u[0] <= right.b.right() + 1.01);
                try std.testing.expect(u[1] >= @min(a.y, right.b.y) - 0.01 - inset and u[1] <= @max(a.bottom(), right.b.bottom()) + 0.01 + inset);
            }
        }
    };
}

test "only the edge of the first box is drawn over" {
    const gpa = std.testing.allocator;
    const size = 400;
    const pixels = try gpa.alloc(u32, size * size);
    defer gpa.free(pixels);
    const a: Rect = .{ .x = 130, .y = 100, .w = 140, .h = 180 };
    const look: Look = .{ .fill = .hex(0x262a32), .edge = .hex(0x434955), .radius = 11, .exponent = 3.3, .shadow = .{ .dy = 4, .blur = 14, .color = .hexAlpha(0, 0.4) }, .pad = 5 };
    for ([_]bool{ false, true }) |left| for ([_]f32{ -30, 0, 8, 70, 130 }) |y| {
        const b: Rect = .{ .x = if (left) a.x + 5 - 110 else a.right() - 5, .y = a.y + y, .w = 110, .h = 100 };
        var list: draw.List = .init(gpa);
        defer list.deinit();
        try paint(&list, .one, .{ .w = size, .h = size }, a, b, look);
        var canvas: draw.Canvas = .init(pixels, size, size, .argb8888, .one);
        draw.replayAll(&canvas, &list, .{});
        for (0..size) |py| for (0..size) |px| {
            const in = a.inset(look.pad + 1);
            if (in.contains(@floatFromInt(px), @floatFromInt(py))) try std.testing.expectEqual(0, pixels[py * size + px]);
        };
        // And where they meet there is no line between them.
        const x: usize = @trunc(if (left) a.x else a.right() - 1);
        try std.testing.expectEqual(look.fill.pixel(), pixels[@as(usize, @trunc(@max(a.y, b.y) + 30)) * size + x]);
    };
}

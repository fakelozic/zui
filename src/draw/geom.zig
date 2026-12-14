//! Rectangles and the display scale: logical pixels in, device pixels out.
//!
//! Apps and widgets work in **logical pixels** (`Rect`, floats). The canvas works in **device
//! pixels** (`DeviceRect`, whole numbers), the buffer's own pixels. `Scale` converts between them.
//! Box edges and 1 px borders snap to whole device pixels so they stay sharp at 1.25× and 1.5×
//! (PLAN.md §3); soft things (shadows, corner radii) are scaled but not snapped.
//!
//! `Rect` replaces ryos's `draw.Box` and tape's `gfx.Rect`; `DeviceRect` replaces lull's canvas
//! `Rect` and ryos's `draw.Span`.

const std = @import("std");

/// The display scale in 120ths, as Wayland's fractional-scale protocol sends it: 120 is 1×, 180 is
/// 1.5×. A whole-number `wl_output` scale `n` is `n * 120`.
pub const Scale = struct {
    per120: u32 = 120,

    /// 1×.
    pub const one: Scale = .{ .per120 = 120 };

    /// The scale for a whole-number buffer scale (`wl_surface.preferred_buffer_scale`).
    pub fn whole(n: u32) Scale {
        return .{ .per120 = n * 120 };
    }

    /// The scale as a factor: 1.5 for 180.
    pub fn factor(s: Scale) f32 {
        return @as(f32, @floatFromInt(s.per120)) / 120.0;
    }

    /// A logical length in device pixels, not snapped.
    pub fn px(s: Scale, logical: f32) f32 {
        return logical * s.factor();
    }

    /// A logical coordinate on the nearest device pixel edge.
    pub fn snap(s: Scale, logical: f32) f32 {
        return @round(logical * s.factor());
    }

    /// A line or border width in whole device pixels: 0 stays 0, anything thicker is at least 1, so
    /// a 1 px border is one sharp device pixel at 1.25× rather than a grey blur over two.
    pub fn line(s: Scale, logical: f32) f32 {
        if (!(logical > 0)) return 0;
        return @max(1, @round(logical * s.factor()));
    }

    /// The buffer size for a logical size, rounded as the fractional-scale protocol says (lull's
    /// `sizeAt`): `(n * scale + 60) / 120`.
    pub fn bufferSize(s: Scale, logical_w: u32, logical_h: u32) [2]u32 {
        return .{ (logical_w * s.per120 + 60) / 120, (logical_h * s.per120 + 60) / 120 };
    }
};

/// A rectangle in logical pixels.
pub const Rect = struct {
    x: f32 = 0,
    y: f32 = 0,
    w: f32 = 0,
    h: f32 = 0,

    /// A rectangle from its two corners.
    pub fn fromCorners(x0: f32, y0: f32, x1: f32, y1: f32) Rect {
        return .{ .x = x0, .y = y0, .w = x1 - x0, .h = y1 - y0 };
    }

    /// The right edge.
    pub fn right(r: Rect) f32 {
        return r.x + r.w;
    }

    /// The bottom edge.
    pub fn bottom(r: Rect) f32 {
        return r.y + r.h;
    }

    /// Whether it covers no area.
    pub fn isEmpty(r: Rect) bool {
        return !(r.w > 0 and r.h > 0);
    }

    /// Whether the point is inside (left and top edges in, right and bottom out).
    pub fn contains(r: Rect, px: f32, py: f32) bool {
        return px >= r.x and py >= r.y and px < r.x + r.w and py < r.y + r.h;
    }

    /// Smaller by `d` on every side; never negative.
    pub fn inset(r: Rect, d: f32) Rect {
        return .{ .x = r.x + d, .y = r.y + d, .w = @max(0, r.w - 2 * d), .h = @max(0, r.h - 2 * d) };
    }

    /// Moved by `dx, dy`.
    pub fn offset(r: Rect, dx: f32, dy: f32) Rect {
        return .{ .x = r.x + dx, .y = r.y + dy, .w = r.w, .h = r.h };
    }

    /// The overlap of two rectangles (empty if none).
    pub fn intersect(a: Rect, b: Rect) Rect {
        const x0 = @max(a.x, b.x);
        const y0 = @max(a.y, b.y);
        const x1 = @min(a.x + a.w, b.x + b.w);
        const y1 = @min(a.y + a.h, b.y + b.h);
        return .{ .x = x0, .y = y0, .w = @max(0, x1 - x0), .h = @max(0, y1 - y0) };
    }

    /// The box in device pixels with its edges on whole pixels (tape's `snap`): a box at x = 10.5 would
    /// otherwise have soft, two-pixel edges. Never thinner than one pixel unless it is empty.
    pub fn snap(r: Rect, s: Scale) DeviceRect {
        if (r.isEmpty()) return .{};
        const f = s.factor();
        const x0 = @round(r.x * f);
        const y0 = @round(r.y * f);
        const x1 = @max(@round((r.x + r.w) * f), x0 + 1);
        const y1 = @max(@round((r.y + r.h) * f), y0 + 1);
        return .{ .x0 = toInt(x0), .y0 = toInt(y0), .x1 = toInt(x1), .y1 = toInt(y1) };
    }

    /// Where a box drawn at `r` shows, in logical pixels: `snap`'s edges divided back by the
    /// scale. Centre a label on this, not on `r`. A 48 px circle at x = 219.5 shows from 220
    /// to 268, so text centred on 243.5 sits half a pixel left of the circle's middle.
    pub fn snapped(r: Rect, s: Scale) Rect {
        const d = r.snap(s);
        const f = s.factor();
        return .{
            .x = @as(f32, @floatFromInt(d.x0)) / f,
            .y = @as(f32, @floatFromInt(d.y0)) / f,
            .w = @as(f32, @floatFromInt(d.width())) / f,
            .h = @as(f32, @floatFromInt(d.height())) / f,
        };
    }

    /// Every device pixel the box touches, grown by `pad` device pixels (lull's `cover`). Use it
    /// for damage and paint bounds: it errs on the side of too big.
    pub fn cover(r: Rect, s: Scale, pad: i32) DeviceRect {
        if (r.isEmpty()) return .{};
        const f = s.factor();
        return .{
            .x0 = toInt(@floor(r.x * f)) -| pad,
            .y0 = toInt(@floor(r.y * f)) -| pad,
            .x1 = toInt(@ceil((r.x + r.w) * f)) +| pad,
            .y1 = toInt(@ceil((r.y + r.h) * f)) +| pad,
        };
    }
};

/// A float to a whole device coordinate, kept far inside `i32` so sums of a few never overflow
/// (and NaN becomes 0).
pub fn toInt(v: f32) i32 {
    const limit: f32 = 1 << 28;
    if (!(v == v)) return 0;
    return @intFromFloat(std.math.clamp(v, -limit, limit));
}

/// A rectangle of whole device pixels, end exclusive. The default is empty.
pub const DeviceRect = struct {
    x0: i32 = 0,
    y0: i32 = 0,
    x1: i32 = 0,
    y1: i32 = 0,

    /// The whole of a `w` × `h` buffer.
    pub fn whole(w: usize, h: usize) DeviceRect {
        return .{ .x1 = @intCast(w), .y1 = @intCast(h) };
    }

    /// A rectangle from its position and size.
    pub fn sized(x: i32, y: i32, w: i32, h: i32) DeviceRect {
        return .{ .x0 = x, .y0 = y, .x1 = x + w, .y1 = y + h };
    }

    /// Whether it covers no pixel.
    pub fn isEmpty(r: DeviceRect) bool {
        return r.x1 <= r.x0 or r.y1 <= r.y0;
    }

    /// Width in pixels (0 if empty).
    pub fn width(r: DeviceRect) u32 {
        return if (r.x1 > r.x0) @intCast(r.x1 - r.x0) else 0;
    }

    /// Height in pixels (0 if empty).
    pub fn height(r: DeviceRect) u32 {
        return if (r.y1 > r.y0) @intCast(r.y1 - r.y0) else 0;
    }

    /// How many pixels it covers.
    pub fn area(r: DeviceRect) u64 {
        return @as(u64, r.width()) * r.height();
    }

    /// The smallest rectangle holding both. An empty side is ignored.
    pub fn join(a: DeviceRect, b: DeviceRect) DeviceRect {
        if (a.isEmpty()) return b;
        if (b.isEmpty()) return a;
        return .{ .x0 = @min(a.x0, b.x0), .y0 = @min(a.y0, b.y0), .x1 = @max(a.x1, b.x1), .y1 = @max(a.y1, b.y1) };
    }

    /// The overlap of two rectangles. May be empty (then `isEmpty` is true).
    pub fn meet(a: DeviceRect, b: DeviceRect) DeviceRect {
        return .{ .x0 = @max(a.x0, b.x0), .y0 = @max(a.y0, b.y0), .x1 = @min(a.x1, b.x1), .y1 = @min(a.y1, b.y1) };
    }

    /// Whether the two share at least one pixel.
    pub fn overlaps(a: DeviceRect, b: DeviceRect) bool {
        return !a.meet(b).isEmpty();
    }

    /// Whether `b` lies entirely inside `a`.
    pub fn holds(a: DeviceRect, b: DeviceRect) bool {
        return b.isEmpty() or (b.x0 >= a.x0 and b.y0 >= a.y0 and b.x1 <= a.x1 and b.y1 <= a.y1);
    }

    /// Grown by `d` pixels on every side.
    pub fn grow(r: DeviceRect, d: i32) DeviceRect {
        if (r.isEmpty()) return r;
        return .{ .x0 = r.x0 -| d, .y0 = r.y0 -| d, .x1 = r.x1 +| d, .y1 = r.y1 +| d };
    }

    /// Whether the two are the same (two empty rectangles are equal).
    pub fn eql(a: DeviceRect, b: DeviceRect) bool {
        if (a.isEmpty() and b.isEmpty()) return true;
        return a.x0 == b.x0 and a.y0 == b.y0 and a.x1 == b.x1 and a.y1 == b.y1;
    }
};

test "snapping puts box edges on whole device pixels at fractional scales" {
    const s: Scale = .{ .per120 = 150 }; // 1.25×
    // 10.5 logical at 1.25 is 13.125: the edge lands on 13, not across two pixels.
    const r = (Rect{ .x = 10.5, .y = 3, .w = 20, .h = 8 }).snap(s);
    try std.testing.expectEqual(DeviceRect{ .x0 = 13, .y0 = 4, .x1 = 38, .y1 = 14 }, r);
    // A hairline stays one pixel wide.
    const hair = (Rect{ .x = 5.2, .y = 5.2, .w = 0.2, .h = 0.2 }).snap(.one);
    try std.testing.expectEqual(@as(u32, 1), hair.width());
    try std.testing.expectEqual(@as(u32, 1), hair.height());
}

test "snapped gives where the box shows, so what is centred on it sits in the middle" {
    const r: Rect = .{ .x = 219.5, .y = 158.5, .w = 48, .h = 48 };
    // At 1× the circle shows from 220 to 268: its middle is 244, not 243.5.
    try std.testing.expectEqual(Rect{ .x = 220, .y = 159, .w = 48, .h = 48 }, r.snapped(.one));
    // At 2× the half pixel is a whole device pixel: nothing moves.
    try std.testing.expectEqual(r, r.snapped(.whole(2)));
    // At 1.25× its edges are on device pixels 274 and 334: back in logical pixels.
    const q = r.snapped(.{ .per120 = 150 });
    try std.testing.expectEqual(DeviceRect{ .x0 = 274, .y0 = 198, .x1 = 334, .y1 = 258 }, r.snap(.{ .per120 = 150 }));
    try std.testing.expectApproxEqAbs(@as(f32, 274.0 / 1.25), q.x, 1e-4);
    try std.testing.expectApproxEqAbs(@as(f32, 60.0 / 1.25), q.w, 1e-4);
    try std.testing.expect((Rect{}).snapped(.one).isEmpty());
}

test "a 1 px border is one sharp device pixel at 1.25× and 1.5×, two at 2×" {
    try std.testing.expectEqual(@as(f32, 1), (Scale{ .per120 = 150 }).line(1));
    try std.testing.expectEqual(@as(f32, 2), (Scale{ .per120 = 180 }).line(1)); // 1.5 rounds to 2
    try std.testing.expectEqual(@as(f32, 2), Scale.whole(2).line(1));
    try std.testing.expectEqual(@as(f32, 1), Scale.one.line(0.3));
    try std.testing.expectEqual(@as(f32, 0), Scale.one.line(0));
}

test "cover errs outward and buffer sizes round as the protocol says" {
    const c = (Rect{ .x = 0.4, .y = 0.4, .w = 1, .h = 1 }).cover(.{ .per120 = 180 }, 0);
    try std.testing.expectEqual(DeviceRect{ .x0 = 0, .y0 = 0, .x1 = 3, .y1 = 3 }, c);
    try std.testing.expectEqual([2]u32{ 135, 53 }, (Scale{ .per120 = 150 }).bufferSize(108, 42));
}

test "device rectangles join, meet and treat empties as nothing" {
    const a: DeviceRect = .{ .x0 = 0, .y0 = 0, .x1 = 4, .y1 = 4 };
    const b: DeviceRect = .{ .x0 = 2, .y0 = 2, .x1 = 6, .y1 = 6 };
    try std.testing.expectEqual(DeviceRect{ .x0 = 0, .y0 = 0, .x1 = 6, .y1 = 6 }, a.join(b));
    try std.testing.expectEqual(DeviceRect{ .x0 = 2, .y0 = 2, .x1 = 4, .y1 = 4 }, a.meet(b));
    try std.testing.expect(a.join(.{}).eql(a));
    try std.testing.expect(!a.overlaps(.{ .x0 = 4, .y0 = 0, .x1 = 5, .y1 = 4 }));
}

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

    /// The scale as a factor: 1.5 for 180. Most n/120 aren't exact in a float (140, 7/6, is
    /// 1.1666666, a little under), so whatever rounds to whole device pixels uses `device`.
    pub fn factor(s: Scale) f32 {
        return @as(f32, @floatFromInt(s.per120)) / 120.0;
    }

    /// A logical coordinate in device pixels, exactly enough to round: `logical × per120` is
    /// exact in an f64 (24 + 9 bits), and one division by 120 never moves it across a whole or
    /// half pixel. So `@round` of it is the protocol's `(n × per120 + 60) / 120` for a whole
    /// `n` (`bufferSize`), and `@floor` and `@ceil` are exact too. Every snapping helper here
    /// goes through it, so they agree with each other and with the buffer at every scale.
    pub fn device(s: Scale, logical: f32) f64 {
        return @as(f64, logical) * @as(f64, @floatFromInt(s.per120)) / 120.0;
    }

    /// Whole device pixels back in logical pixels (the inverse of `device`, for `snapped`).
    pub fn fromDevice(s: Scale, device_px: i32) f32 {
        return @floatCast(@as(f64, @floatFromInt(device_px)) * 120.0 / @as(f64, @floatFromInt(s.per120)));
    }

    /// A logical length in device pixels, not snapped.
    pub fn px(s: Scale, logical: f32) f32 {
        return logical * s.factor();
    }

    /// A logical coordinate on the nearest device pixel edge. What lies half way between two always goes to the
    /// right or down, also when a float holds it a little too low: at 125% every other row of a list lies there, and while it
    /// scrolled, a text went up and the box under it down, a pixel apart for a picture or for good.
    pub fn snap(s: Scale, at: f32) f32 {
        return @floatCast(nearest(s.device(at)));
    }

    /// A logical coordinate moved onto the nearest device pixel edge: what is drawn there has a sharp side.
    pub fn onPixel(s: Scale, at: f32) f32 {
        return s.fromDevice(@trunc(s.snap(at)));
    }

    /// A line or border width in whole device pixels: 0 stays 0, anything thicker is at least 1, so
    /// a 1 px border is one sharp device pixel at 1.25× rather than a grey blur over two.
    pub fn line(s: Scale, width: f32) f32 {
        if (!(width > 0)) return 0;
        return @max(1, s.snap(width));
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
    /// Its edges are `Scale.snap`'s, so a window's box at (0, 0) is exactly its buffer
    /// (`Scale.bufferSize`) at every scale.
    pub fn snap(r: Rect, s: Scale) DeviceRect {
        if (r.isEmpty()) return .{};
        const x0 = s.snap(r.x);
        const y0 = s.snap(r.y);
        const x1 = @max(s.snap(r.x + r.w), x0 + 1);
        const y1 = @max(s.snap(r.y + r.h), y0 + 1);
        return .{ .x0 = toInt(x0), .y0 = toInt(y0), .x1 = toInt(x1), .y1 = toInt(y1) };
    }

    /// Where a box drawn at `r` shows, in logical pixels: `snap`'s edges divided back by the
    /// scale. Centre a label on this, not on `r`. A 48 px circle at x = 219.5 shows from 220
    /// to 268, so text centred on 243.5 sits half a pixel left of the circle's middle.
    pub fn snapped(r: Rect, s: Scale) Rect {
        const d = r.snap(s);
        return .{
            .x = s.fromDevice(d.x0),
            .y = s.fromDevice(d.y0),
            .w = s.fromDevice(@intCast(d.width())),
            .h = s.fromDevice(@intCast(d.height())),
        };
    }

    /// Every device pixel the box touches, grown by `pad` device pixels (lull's `cover`). Use it
    /// for damage and paint bounds: it errs on the side of too big.
    pub fn cover(r: Rect, s: Scale, pad: i32) DeviceRect {
        if (r.isEmpty()) return .{};
        return .{
            .x0 = toInt(@floatCast(@floor(s.device(r.x)))) -| pad,
            .y0 = toInt(@floatCast(@floor(s.device(r.y)))) -| pad,
            .x1 = toInt(@floatCast(@ceil(s.device(r.x + r.w)))) +| pad,
            .y1 = toInt(@floatCast(@ceil(s.device(r.y + r.h)))) +| pad,
        };
    }
};

/// How far below the edge between two whole numbers still counts as it: more than an f32 is off in the largest window, and less than the
/// 1/120 by which whole lengths come next to it at any scale.
const leeway = 1.0 / 128.0;

/// The whole number nearest to `device_px`, a half up, also one that a float holds a little too low. The one rule for everything that
/// goes onto whole device pixels by itself, so that it stays together with what it lies on.
pub fn nearest(device_px: anytype) @TypeOf(device_px) {
    return @floor(device_px + 0.5 + leeway);
}

/// Where a letter begins, in quarters of a device pixel. As `Scale.snap`, what lies on the edge of two always goes to the same one.
pub fn quarters(device_px: f32) i32 {
    return toInt(@floor(device_px * 4 + leeway));
}

/// A float to a whole device coordinate, kept far inside `i32` so sums of a few never overflow
/// (and NaN becomes 0).
pub fn toInt(v: f32) i32 {
    const limit: f32 = 1 << 28;
    if (!(v == v)) return 0;
    return @trunc(std.math.clamp(v, -limit, limit));
}

/// A rectangle of whole device pixels, end exclusive. The default is empty.
pub const DeviceRect = struct {
    x0: i32 = 0,
    y0: i32 = 0,
    x1: i32 = 0,
    y1: i32 = 0,

    /// More than any surface: a clip that cuts nothing. Its size still fits an `i32`.
    pub const everything: DeviceRect = .{ .x0 = -(1 << 28), .y0 = -(1 << 28), .x1 = 1 << 28, .y1 = 1 << 28 };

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

test "what lies half way between two pixels goes the same way, above the window's edge too, and however it was added up" {
    const t = std.testing;
    for (1..601) |per120| {
        const s: Scale = .{ .per120 = @intCast(per120) };
        // Lengths that end on a half at this scale, seen from a page that is scrolled by whole pixels.
        for (0..120) |n| {
            if (n * per120 % 120 != 60) continue;
            const at: f32 = @floatFromInt(n);
            const want: i64 = @intCast((n * per120 + 60) / 120);
            try t.expectEqual(@as(f32, @floatFromInt(want)), s.snap(at));
            var down: i64 = -2000;
            while (down <= 2000) : (down += 37) {
                const page: f32 = @floatCast(@as(f64, @floatFromInt(down)) * 120 / @as(f64, @floatFromInt(per120)));
                // Far off a small scale's numbers are large, and then an f32 is further off.
                if (@abs(page) > 16384) continue;
                try t.expectEqual(@as(f32, @floatFromInt(want + down)), s.snap(page + at));
                var up = page;
                for (0..n) |_| up += 1;
                if (@abs(page) < 4096) try t.expectEqual(@as(f32, @floatFromInt(want + down)), s.snap(up));
            }
        }
    }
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

test "a letter that begins on a whole device pixel stays there, wherever its text is" {
    for ([_]u32{ 90, 120, 126, 140, 150, 160, 168, 180, 200, 210, 216, 240, 270, 300, 360 }) |per120| {
        const s: Scale = .{ .per120 = per120 };
        for (0..8000) |px| for ([_]f32{ 1, -1 }) |side| {
            // Where it is comes from two parts, the text's place and the letter's in it.
            const at: f32 = @floatCast(s.fromDevice(@as(i32, @intCast(px))) * side);
            const in_text: f32 = 0.1 * @as(f32, @floatFromInt(px % 97));
            const back = (at - in_text) + in_text;
            try std.testing.expectEqual(@as(i32, @intCast(px * 4)) * @as(i32, @trunc(side)), quarters(back * s.factor()));
        };
    }
}

test "a window's snapped box is its buffer at every scale the protocol can send" {
    // fractional-scale-v1 sends n/120. 140 (7/6) is 1.1666666 as an f32, just under 7/6, and
    // rounding with it made a 603 px window's box 703 device pixels where its buffer is 704.
    // From 60 (half size, `surface.Options.min_scale`) to 4×; below 60 a 1 px window has no buffer.
    var per120: u32 = 60;
    while (per120 <= 480) : (per120 += 1) {
        const s: Scale = .{ .per120 = per120 };
        var size: u32 = 1;
        while (size <= 1200 or size == 4096 or size == 7681) : (size = if (size == 1200) 4096 else if (size == 4096) 7681 else size + 1) {
            errdefer std.debug.print("at {d}/120, {d} px\n", .{ per120, size });
            const n: f32 = @floatFromInt(size);
            const want = s.bufferSize(size, size)[0];
            const box = (Rect{ .w = n, .h = n }).snap(s);
            try std.testing.expectEqual(DeviceRect{ .x1 = @intCast(want), .y1 = @intCast(want) }, box);
            // The other helpers agree: `snap` puts the far edge there too, a line that long is
            // that many pixels, and `cover` holds the box and reaches past it only by what
            // rounding up instead of to the nearest adds: never a whole pixel when the edge is one.
            try std.testing.expectEqual(@as(f32, @floatFromInt(want)), s.snap(n));
            try std.testing.expectEqual(@as(f32, @floatFromInt(@max(want, 1))), s.line(n));
            const cover = (Rect{ .w = n, .h = n }).cover(s, 0);
            const exact = size * per120 % 120 == 0;
            try std.testing.expect(cover.x0 == 0 and cover.x1 >= box.x1 and cover.x1 <= box.x1 + @intFromBool(!exact));
            // And a box placed anywhere inside ends where the buffer does, or one pixel after its
            // own start where it is thinner than a pixel (2 px at 89/120: 0.99 of one).
            if (size >= 2) {
                const inner = (Rect{ .x = n / 3, .y = n / 4, .w = n - n / 3, .h = n - n / 4 }).snap(s);
                try std.testing.expectEqual(@max(@as(i32, @intCast(want)), inner.x0 + 1), inner.x1);
                try std.testing.expectEqual(@max(@as(i32, @intCast(want)), inner.y0 + 1), inner.y1);
            }
        }
    }
}

test "a size that ends half way through a device pixel gets that pixel" {
    // fractional-scale-v1: "For toplevel surfaces, the size is rounded halfway away from zero."
    // 427 at 1.5× is 640.5 device rows: the buffer has 641, the viewport shows it at exactly 427
    // logical rows, and the window's box fills the last one. KWin 6.8 puts a region's edges on
    // the device the same way (a half up, measured), so a blur region that reaches the window's
    // bottom (427) covers that row too.
    const s: Scale = .{ .per120 = 180 };
    try std.testing.expectEqual([2]u32{ 960, 641 }, s.bufferSize(640, 427));
    try std.testing.expectEqual(DeviceRect{ .x1 = 960, .y1 = 641 }, (Rect{ .w = 640, .h = 427 }).snap(s));
    try std.testing.expectEqual(@as(f32, 641), s.snap(427));
    // At 2.5× too: 427 is 1067.5.
    const s25: Scale = .{ .per120 = 300 };
    try std.testing.expectEqual([2]u32{ 1600, 1068 }, s25.bufferSize(640, 427));
    try std.testing.expectEqual(DeviceRect{ .x1 = 1600, .y1 = 1068 }, (Rect{ .w = 640, .h = 427 }).snap(s25));
}

test "device rectangles join, meet and treat empties as nothing" {
    const a: DeviceRect = .{ .x0 = 0, .y0 = 0, .x1 = 4, .y1 = 4 };
    const b: DeviceRect = .{ .x0 = 2, .y0 = 2, .x1 = 6, .y1 = 6 };
    try std.testing.expectEqual(DeviceRect{ .x0 = 0, .y0 = 0, .x1 = 6, .y1 = 6 }, a.join(b));
    try std.testing.expectEqual(DeviceRect{ .x0 = 2, .y0 = 2, .x1 = 4, .y1 = 4 }, a.meet(b));
    try std.testing.expect(a.join(.{}).eql(a));
    try std.testing.expect(!a.overlaps(.{ .x0 = 4, .y0 = 0, .x1 = 5, .y1 = 4 }));
}

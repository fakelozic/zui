//! The corners of boxes, worked out once and kept.

const std = @import("std");
const geom = @import("geom.zig");
const shape_mod = @import("shape.zig");

const DeviceRect = geom.DeviceRect;

const Share = shape_mod.Share;
const Shape = shape_mod.Shape;
const solidRow = shape_mod.solidRow;
const shares = shape_mod.shares;
const cornerDepth = shape_mod.cornerDepth;

/// The corners that strips of a picture lacked (`Canvas.Split.corners`).
pub const Wanted = struct {
    keys: [8]std.atomic.Value(u64) = @splat(.init(0)),

    fn add(w: *Wanted, key: Corners.Key) void {
        const v: u64 = @bitCast(key);
        for (&w.keys) |*slot| {
            const there = slot.cmpxchgStrong(0, v, .monotonic, .monotonic) orelse return;
            if (there == v) return;
        }
    }
};

/// The corners of boxes, worked out once. A box lies on whole pixels, so its four corners are mirrored copies of one,
/// and every box with the same radius, curve and border has the same.
pub const Corners = struct {
    /// How many are kept, 2 KB each at most. The one used longest ago makes room for a new one.
    const kept = 16;
    /// The largest radius, in device pixels.
    const side = 32;

    const Key = packed struct(u64) {
        /// In 64ths of a pixel, as `Shape.init` has it.
        radius: u16,
        border: u16,
        /// The bits of an f32: never 0, so no key is.
        exponent: u32,
    };

    const Row = struct {
        /// The first pixel with any cover, and where the pixels at the edge end: after them it is all fill
        /// (`solid`), or the row is as it is between the corners.
        first: u8,
        end: u8,
        solid: bool,
        parts: [side]Share,
    };

    /// One corner, a pixel at a time.
    pub const Corner = struct {
        rows: [side]Row,
        /// How many rows and columns there are.
        n: u32,

        /// A pixel `cx` from the box's side and `cy` from its top or bottom; null outside the corner.
        pub fn at(k: *const Corner, cx: i32, cy: i32) ?Share {
            if (cx >= k.n or cy >= k.n) return null;
            const row = &k.rows[@intCast(cy)];
            if (cx < row.first) return .{ .cover = 0, .inner = 0 };
            return if (cx < row.end) row.parts[@intCast(cx)] else .{ .cover = 255, .inner = 255 };
        }
    };

    keys: [kept]u64 = @splat(0),
    used: [kept]u32 = @splat(0),
    uses: u32 = 0,
    corners: [kept]Corner = undefined,

    /// What this box's corners are known by. Null for one that isn't kept: too big, too far out for its pixels'
    /// places to be exact, or square.
    pub fn keyOf(s: Shape, outer: DeviceRect, border: f32) ?Key {
        const far = 1 << 20;
        if (!(s.r >= 1 and s.r <= side) or @trunc(border) != border or border > 1024 or
            @max(outer.width(), outer.height()) > 1 << 17 or
            @min(outer.x0, outer.y0) < -far or @max(outer.x1, outer.y1) > far) return null;
        return .{ .radius = @trunc(s.r * 64), .border = @trunc(border), .exponent = @bitCast(s.e) };
    }

    /// Where it is kept, if it is.
    pub fn find(cache: *const Corners, key: Key) ?usize {
        const same = @as(@Vector(kept, u64), cache.keys) == @as(@Vector(kept, u64), @splat(@bitCast(key)));
        return if (std.simd.firstTrue(same)) |i| i else null;
    }

    /// The corner of `key`. With `wanted` nothing may be changed: what is missing is noted there, and null comes back.
    pub fn get(cache: *Corners, key: Key, wanted: ?*Wanted) ?*const Corner {
        const list = wanted orelse return cache.of(key);
        if (cache.find(key)) |i| return &cache.corners[i];
        list.add(key);
        return null;
    }

    /// The corner of `key`, worked out if it isn't kept.
    pub fn of(cache: *Corners, key: Key) *const Corner {
        cache.uses +%= 1;
        const i = cache.find(key) orelse blk: {
            var oldest: usize = 0;
            for (cache.used, 0..) |u, i| if (cache.uses -% u > cache.uses -% cache.used[oldest]) {
                oldest = i;
            };
            cache.keys[oldest] = @bitCast(key);
            build(&cache.corners[oldest], key);
            break :blk oldest;
        };
        cache.used[i] = cache.uses;
        return &cache.corners[i];
    }

    fn build(corner: *Corner, key: Key) void {
        const r = @as(f32, @floatFromInt(key.radius)) / 64;
        const border: f32 = @floatFromInt(key.border);
        const s: Shape = .{ .hw = r, .hh = r, .cx = r, .cy = r, .r = r, .e = @bitCast(key.exponent) };
        const deep = border + cornerDepth(&s);
        corner.n = @trunc(@ceil(r - 0.5));
        for (corner.rows[0..corner.n], 0..) |*row, y| {
            const py = @as(f32, @floatFromInt(y)) + 0.5;
            const solid_ok = solidRow(&s, r - py, deep);
            row.first = @intCast(corner.n);
            row.end = @intCast(corner.n);
            row.solid = false;
            const parts = row.parts[0..corner.n];
            shares(&s, 0, py, border, parts);
            while (row.first > 0 and parts[row.first - 1].cover > 0) row.first -= 1;
            // What is whole at the end is one with the fill between the corners.
            if (solid_ok) {
                row.solid = true;
                while (row.end > row.first and parts[row.end - 1] == Share.whole) row.end -= 1;
            }
        }
    }
};

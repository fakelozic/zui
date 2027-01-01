//! The shadow of a box: a blurred box from a formula, and the masks that are kept of it.

const std = @import("std");
const color_mod = @import("color.zig");
const geom = @import("geom.zig");
const blend_mod = @import("blend.zig");
const many_mod = @import("many.zig");
const shape_mod = @import("shape.zig");

const Color = color_mod.Color;
const DeviceRect = geom.DeviceRect;
const Scale = geom.Scale;

const coverBytes = blend_mod.coverBytes;
const lanes = many_mod.lanes;
const Floats = many_mod.Floats;
const every = many_mod.every;
const pick = many_mod.pick;
const Shape = shape_mod.Shape;
const nearRow = shape_mod.nearRow;
const halfWidthAt = shape_mod.halfWidthAt;

/// A soft shadow, as CSS `box-shadow` describes one (outer shadows only).
pub const Shadow = struct {
    /// How far it is moved, in logical pixels.
    dx: f32 = 0,
    dy: f32 = 0,
    /// The blur radius in logical pixels, as CSS means it: twice the Gaussian's standard deviation.
    blur: f32 = 0,
    /// How much bigger than the box it is, before blurring.
    spread: f32 = 0,
    color: Color = .transparent,
};

/// Where a shadow lies, against the box it belongs to, in device pixels.
pub const Cast = struct {
    /// How far it is moved right and down.
    dx: f32,
    /// See `dx`.
    dy: f32,
    /// How much bigger than the box it is on each side.
    spread: f32,
    /// The Gaussian's standard deviation; 0 for a hard shadow. A little more than the blur asks for: a pixel shows
    /// what falls on all of it, and that blurs as well.
    sigma: f32,

    /// Its places are kept in 64ths of a pixel, which the painter on the card can say exactly too.
    pub const fine = 64;
    /// The farthest it is moved or spread.
    pub const far = 1 << 14;

    /// What `sh` is at `scale`.
    pub fn of(sh: Shadow, scale: Scale) Cast {
        const s = scale.factor();
        const blur = @max(sh.blur, 0) * s / 2;
        return .{
            .dx = kept(sh.dx * s),
            .dy = kept(sh.dy * s),
            .spread = kept(sh.spread * s),
            .sigma = if (blur > 0) @sqrt(@min(blur, far) * @min(blur, far) + 1.0 / 12.0) else 0,
        };
    }

    fn kept(v: f32) f32 {
        return @round(std.math.clamp(if (v == v) v else 0, -far, far) * fine) / fine;
    }

    /// Whether all of it lies under its box, so that none of it is seen.
    pub fn hidden(c: Cast) bool {
        return c.sigma == 0 and @max(@abs(c.dx), @abs(c.dy)) <= -c.spread;
    }

    /// The shape that throws it.
    pub fn shape(c: Cast, box: Shape) Shape {
        const hw = @max(box.hw + c.spread, 0);
        const hh = @max(box.hh + c.spread, 0);
        // As CSS has it: a square corner stays square however far the shadow spreads, and a small radius grows less.
        const by = c.spread;
        const near = if (by > 0) @min(box.r / by, 1) - 1 else 0;
        const r = if (by > 0 and box.r <= 0) 0 else box.r + by * (1 + near * near * near);
        return .{ .cx = box.cx + c.dx, .cy = box.cy + c.dy, .hw = hw, .hh = hh, .r = std.math.clamp(r, 0, @min(hw, hh)), .e = box.e };
    }
};

/// How far from the box it reaches at most, moved or not.
pub fn castReach(c: Cast) f32 {
    return c.spread + 3 * c.sigma;
}

/// A box blurred by a Gaussian: the value at a point is the Gaussian-weighted share of the box
/// around it. Across each row the box is an interval, so that part is exact (the error function);
/// down the rows it is summed in a few steps. The idea is Evan Wallace's ("Fast rounded rectangle
/// shadows", 2020), here with superellipse corners.
pub const Blurred = struct {
    cx: f32,
    cy: f32,
    hw: f32,
    hh: f32,
    r: f32,
    e: f32,
    /// 0 for a hard shadow.
    sigma: f32,
    /// How much the edge of its box hides, in thirds. Only the pixels at that edge depend on it, and thirds are near
    /// enough there: a box that fades in needs four masks, not one a frame.
    solid: u2 = 0,

    const steps = 6;

    /// The blur of `cast`, which lies under `owner`. `solid` as `BoxStyle.solid` has it.
    pub fn of(cast: Cast, owner: Shape, solid: u2) Blurred {
        const s = cast.shape(owner);
        return .{ .cx = s.cx, .cy = s.cy, .hw = s.hw, .hh = s.hh, .r = s.r, .e = s.e, .sigma = cast.sigma, .solid = solid };
    }

    /// What `valueIn` needs that depends only on the row, worked out once per row.
    const Row = struct {
        kind: enum { none, sharp, straight, stepped },
        /// sqrt(1/2) / sigma.
        k: f32 = 0,
        /// Straight rows: erf(hi * k) - erf(lo * k), the Gaussian's share down the column.
        span: f32 = 0,
        /// Stepped rows: the box's half width at each step's row, and how much of the Gaussian that step has. Steps next to
        /// each other of the same width, as all are between the corners, count as one.
        half: [steps]f32 = undefined,
        weight: [steps]f32 = undefined,
        count: usize = 0,
        /// Stepped rows: within `inner_reach` of the centre (across) every step's share across is
        /// exactly 1 (`erf` is ±1 from 4 on, and this keeps a margin), so the value there is
        /// `inner`, summed as `valueIn` sums it. A negative reach: no such pixels.
        inner_reach: f32 = -1,
        inner: f32 = 0,
    };

    /// What all pixels of a row have in common.
    pub fn row(b: *const Blurred, py: f32) Row {
        if (b.sigma == 0) return .{ .kind = .sharp };
        const y = py - b.cy;
        const k = std.math.sqrt1_2 / b.sigma;
        // The Gaussian's offsets t (from the pixel, down) whose rows y - t are inside the box.
        const lo = @max(-3 * b.sigma, y - b.hh);
        const hi = @min(3 * b.sigma, y + b.hh);
        if (hi <= lo) return .{ .kind = .none };
        // All those rows straight (clear of the corners): exact in both directions.
        const straight = b.hh - b.r;
        if (y - hi >= -straight and y - lo <= straight) {
            return .{ .kind = .straight, .k = k, .span = erf(f32, hi * k) - erf(f32, lo * k) };
        }
        const shape: Shape = .{ .cx = b.cx, .cy = b.cy, .hw = b.hw, .hh = b.hh, .r = b.r, .e = b.e };
        var r: Row = .{ .kind = .stepped, .k = k };
        const step = (hi - lo) / steps;
        var t = lo + step / 2;
        var narrowest = b.hw;
        for (0..steps) |_| {
            const half = halfWidthAt(&shape, y - t);
            if (r.count == 0 or r.half[r.count - 1] != half) {
                r.half[r.count] = half;
                r.weight[r.count] = 0;
                r.count += 1;
            }
            r.weight[r.count - 1] += gaussian(t, b.sigma) * step;
            narrowest = @min(narrowest, half);
            t += step;
        }
        // Where (x ± half) * k is at least 4.01 for every step's half, with a pixel to spare.
        r.inner_reach = narrowest - 4.01 / k - 1;
        for (r.weight[0..r.count]) |weight| r.inner += weight;
        return r;
    }

    /// The shadow's value at (`px`, `py`) on row `r`. `T` is an f32 or `Floats`.
    pub inline fn valueIn(b: *const Blurred, comptime T: type, r: *const Row, px: T, py: f32) T {
        const x = px - every(T, b.cx);
        switch (r.kind) {
            .none => return every(T, 0),
            .sharp => {
                const shape: Shape = .{ .cx = b.cx, .cy = b.cy, .hw = b.hw, .hh = b.hh, .r = b.r, .e = b.e };
                return (if (T == f32) shape.near(px, py, 0) else nearRow(&shape, px, py, 0)).cover(0);
            },
            .straight => return across(T, x, b.hw, r.k) * every(T, 0.5 * r.span),
            .stepped => {
                var total = every(T, 0);
                for (r.half[0..r.count], r.weight[0..r.count]) |half, weight| total += across(T, x, half, r.k) * every(T, weight);
                return total;
            },
        }
    }

    /// The shadow beside its box on the row at `py`, from column `x` on. It goes only on the part of a pixel that `owner`
    /// leaves free. But the box is then painted over all of the pixel, as much as it covers of it, and hides some of the
    /// shadow too: there has to be more of it by that. So a pixel of which a solid box covers a part has all of the
    /// shadow, one of a clear box only the free part's, and in the end either looks as if both had been cut exactly.
    /// (Until 2026-12-24 it was the free part's always, a bright seam around solid boxes; and one that moved had a
    /// pixel of shadow showing through it all around.)
    ///
    /// `lanes` pixels at a time. One at a time, with `erf` from a table, was three quarters of a frame in which a box
    /// with a shadow moved or grew (2026-12-24).
    pub fn beside(b: *const Blurred, owner: *const Shape, r: *const Row, x: usize, py: f32, out: []f32) void {
        const clear_row = @abs(py - owner.cy) >= owner.hh + 1;
        var i: usize = 0;
        while (i < out.len) : (i += lanes) {
            const columns = @as(@Vector(lanes, i32), @splat(@intCast(x + i))) + std.simd.iota(i32, lanes);
            const px = @as(Floats, @floatFromInt(columns)) + every(Floats, 0.5);
            // Away from the corners every step of a stepped row has the whole Gaussian: the same value all along.
            const inner = r.kind == .stepped and @reduce(.And, @abs(px - every(Floats, b.cx)) <= every(Floats, r.inner_reach));
            var values = if (inner) every(Floats, r.inner) else b.valueIn(Floats, r, px, py);
            if (!clear_row) {
                // A pixel a whole pixel clear of the box's rectangle has none of the box over it, whatever the corners.
                const off_box = @abs(px - every(Floats, owner.cx)) >= every(Floats, owner.hw + 1);
                if (!@reduce(.And, off_box)) {
                    const covered = pick(Floats, off_box, every(Floats, 0), nearRow(owner, px, py, 0).cover(0));
                    // A hard shadow's edge and the box's run side by side, mostly: what both cover is under the box.
                    const free = if (r.kind == .sharp) @max(values - covered, every(Floats, 0)) else values * (every(Floats, 1) - covered);
                    const hides = every(Floats, @as(f32, @floatFromInt(b.solid)) / 3);
                    values = free / @max(every(Floats, 1) - covered * hides, every(Floats, 1e-6));
                }
            }
            const n = @min(lanes, out.len - i);
            if (n == lanes) out[i..][0..lanes].* = values else @memcpy(out[i..], @as([lanes]f32, values)[0..n]);
        }
    }

    /// How dark it is at one pixel, 0 to 1.
    pub fn value(b: *const Blurred, px: f32, py: f32) f32 {
        const r = b.row(py);
        return b.valueIn(f32, &r, px, py);
    }

    /// The share of a Gaussian across `x` that lies within `-half .. half`.
    inline fn across(comptime T: type, x: T, half: f32, k: f32) T {
        if (half <= 0) return every(T, 0);
        const per = every(T, k);
        return every(T, 0.5) * (erf(T, (x + every(T, half)) * per) - erf(T, (x - every(T, half)) * per));
    }

    fn gaussian(x: f32, sigma: f32) f32 {
        return @exp(-(x * x) / (2 * sigma * sigma)) / (std.math.sqrt2 * @sqrt(std.math.pi) * sigma);
    }
};

/// The coverage of a blurred box, independent of its colour and background.
/// In the straight middle the same column (or row) repeats, so a large panel
/// needs only the four corners and one sample along each straight edge.
/// Boxes that differ only in how long that middle is have the same mask: a window
/// that is resized keeps its own, and cards of many sizes share one.
pub const ShadowTiles = struct {
    const Key = struct {
        owner: Shape,
        blur: Blurred,
        w: u32,
        h: u32,

        /// So many sigmas in from its edge a shadow is as dark as in its middle, to an eighth of a step of 255. (Until 2027 it was 5.7, where
        /// not even an f32 differs. A menu with a soft shadow is narrower than that, and had a mask of its own for every width while it grew.)
        const even = 3.3;

        pub fn across(key: *const Key) Axis {
            const o = key.owner;
            const b = key.blur;
            return .init(key.w, o.cx, o.hw - @max(o.r, 1), b.cx, b.hw - b.r - even * b.sigma);
        }

        pub fn down(key: *const Key) Axis {
            const o = key.owner;
            const b = key.blur;
            // The whole six-sigma interval lies on the straight sides.
            return .init(key.h, o.cy, o.hh - @max(o.r, 1), b.cy, b.hh - b.r - 3 * b.sigma);
        }
    };
    /// A box as its mask has it, and how many columns and rows were taken out of its straight middle for that.
    pub const Short = struct { key: Key, columns: u32, rows: u32 };
    const Tile = struct {
        key: ?Key = null,
        /// When it was last drawn, counted in draws. The one longest ago makes room for a new one.
        used: u64 = 0,
        x: Axis = undefined,
        y: Axis = undefined,
    };
    /// How many small masks are kept.
    pub const few = 24;
    const small = 128 * 1024;
    const large = 512 * 1024;
    /// What each holds is in `masks`, or for the last ones in `wide`: a panel's at 150 to 200%, whose soft part is that
    /// much bigger. Only what is drawn into costs memory: about 8 KB for a card's shadow.
    tiles: [few + 2]Tile = @splat(.{}),
    masks: [few][small]u8 = undefined,
    wide: [2][large]u8 = undefined,
    draws: u64 = 0,

    const Axis = struct {
        first: usize,
        last: usize,
        stride: usize,

        fn init(n: usize, a: f32, inner_a: f32, b: f32, inner_b: f32) Axis {
            // Stay two pixels clear of the limits so rounding of the
            // distance and Gaussian calculations cannot change a sample.
            const start = @max(a - inner_a, b - inner_b) + 2;
            const end = @min(a + inner_a, b + inner_b) - 2;
            const limit: f32 = @floatFromInt(n);
            const left: usize = @trunc(std.math.clamp(@ceil(start), 0, limit));
            const right: usize = @trunc(std.math.clamp(@floor(end), 0, limit));
            if (left >= right) return .{ .first = n, .last = n, .stride = n };
            return .{ .first = left, .last = right, .stride = n - (right - left) + 1 };
        }

        pub fn source(axis: Axis, i: usize) usize {
            if (i < axis.first) return i;
            if (i < axis.last) return axis.first;
            return axis.first + 1 + (i - axis.last);
        }

        fn centre(axis: Axis, i: usize) f32 {
            const pos = if (i <= axis.first) i else axis.last + (i - axis.first - 1);
            return @as(f32, @floatFromInt(pos)) + 0.5;
        }

        /// How much of the middle a mask can do without: all but a few pixels, so that there still is one after rounding.
        fn spare(axis: Axis) u32 {
            return @intCast(axis.last - axis.first -| 4);
        }

        /// The axis of the same box with `n` more in its middle.
        pub fn longer(axis: Axis, n: u32) Axis {
            return .{ .first = axis.first, .last = axis.last + n, .stride = axis.stride };
        }
    };

    /// What a shadow's mask is known by, without the straight middle. Null for one that isn't kept.
    pub fn keyOf(bounds: DeviceRect, owner: Shape, blur: Blurred) ?Short {
        if (blur.sigma == 0 or bounds.width() > 16384 or bounds.height() > 16384 or
            bounds.x1 > 1 << 22 or bounds.y1 > 1 << 22) return null;
        var key: Key = .{ .owner = owner, .blur = blur, .w = bounds.width(), .h = bounds.height() };
        // Only normalise a centre if translating it by whole pixels loses
        // no precision. A fractional shift changes the coverage.
        if (!relative(&key.owner.cx, bounds.x0) or !relative(&key.owner.cy, bounds.y0) or
            !relative(&key.blur.cx, bounds.x0) or !relative(&key.blur.cy, bounds.y0)) return null;
        const columns = key.across().spare();
        const rows = key.down().spare();
        // Halves, taken from what is larger: nothing is rounded.
        const half_w = @as(f32, @floatFromInt(columns)) / 2;
        const half_h = @as(f32, @floatFromInt(rows)) / 2;
        inline for (.{ &key.owner, &key.blur }) |shape| {
            shape.cx -= half_w;
            shape.hw -= half_w;
            shape.cy -= half_h;
            shape.hh -= half_h;
        }
        key.w -= columns;
        key.h -= rows;
        return .{ .key = key, .columns = columns, .rows = rows };
    }

    pub fn maskOf(cache: *ShadowTiles, tile: *const Tile) []u8 {
        const i = tile - &cache.tiles[0];
        return if (i < few) &cache.masks[i] else &cache.wide[i - few];
    }

    fn relative(v: *f32, origin: i32) bool {
        const exact = @as(f64, v.*) - @as(f64, @floatFromInt(origin));
        v.* = @floatCast(exact);
        return @abs(v.*) <= 32768 and @as(f64, v.*) == exact;
    }

    /// The mask of `key`, if it is kept.
    pub fn find(cache: *ShadowTiles, key: Key) ?*Tile {
        for (&cache.tiles) |*tile| if (tile.key) |*k| {
            if (k.w == key.w and k.h == key.h and std.meta.eql(k.*, key)) return tile;
        };
        return null;
    }

    pub fn get(cache: *ShadowTiles, key: Key, build: bool, missed: ?*std.atomic.Value(bool)) ?*const Tile {
        if (missed == null) cache.draws += 1;
        if (cache.find(key)) |tile| {
            // Strips on other threads may say the same of it now.
            @atomicStore(u64, &tile.used, cache.draws, .monotonic);
            return tile;
        }
        if (!build) return null;
        const o = key.owner;
        const b = key.blur;
        const xs = key.across();
        const ys = key.down();
        const need = xs.stride * ys.stride;
        if (need > large) return null;
        const room = if (need > small) cache.tiles[few..] else cache.tiles[0..few];
        if (missed) |one| {
            one.store(true, .monotonic);
            return null;
        }
        var tile = &room[0];
        for (room[1..]) |*t| if (t.used < tile.used) {
            tile = t;
        };
        tile.used = cache.draws;
        tile.x = xs;
        tile.y = ys;
        tile.key = key;
        for (0..ys.stride) |row| {
            const py = ys.centre(row);
            const shade = b.row(py);
            // Its columns are the shadow's own up to the middle, and those after the middle.
            const line = cache.maskOf(tile)[row * xs.stride ..][0..xs.stride];
            const before = @min(xs.first + 1, xs.stride);
            fill(&o, &b, &shade, 0, py, line[0..before]);
            fill(&o, &b, &shade, xs.last, py, line[before..]);
        }
        return tile;
    }

    fn fill(owner: *const Shape, blur: *const Blurred, shade: *const Blurred.Row, x: usize, py: f32, out: []u8) void {
        var done: usize = 0;
        while (done < out.len) {
            var values: [256]f32 = undefined;
            const n = @min(values.len, out.len - done);
            blur.beside(owner, shade, x + done, py, values[0..n]);
            _ = coverBytes(out[done..][0..n], values[0..n]);
            done += n;
        }
    }
};

/// The error function, for an f32 or a vector of them, by multiplying and one division (Abramowitz and Stegun 7.1.28):
/// within 2e-6, a thousandth of what 8-bit colour can show, and exactly ±1 from 4 on.
pub inline fn erf(comptime T: type, x: T) T {
    const a = @min(@abs(x), every(T, 4));
    var s = every(T, 0.0000430638);
    inline for (.{ 0.0002765672, 0.0001520143, 0.0092705272, 0.0422820123, 0.0705230784, 1 }) |k| s = s * a + every(T, k);
    inline for (0..4) |_| s *= s;
    const v = every(T, 1) - every(T, 1) / s;
    return pick(T, x < every(T, 0), -v, v);
}

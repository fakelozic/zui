//! The shadow of a box: a blurred box as a few square ones (`Slices`), and the masks that are kept of it (`ShadowTiles`).

const std = @import("std");
const color_mod = @import("color.zig");
const geom = @import("geom.zig");
const blend_mod = @import("blend.zig");
const many_mod = @import("many.zig");
const shape_mod = @import("shape.zig");

const Color = color_mod.Color;
const DeviceRect = geom.DeviceRect;
const Scale = geom.Scale;

const Products = blend_mod.Products;
const lanes = many_mod.lanes;
const Floats = many_mod.Floats;
const every = many_mod.every;
const pick = many_mod.pick;
const bytesOf = many_mod.bytesOf;
const powE = many_mod.powE;
const Shape = shape_mod.Shape;
const nearRow = shape_mod.nearRow;
const halfWidthAt = shape_mod.halfWidthAt;
const middles = shape_mod.middles;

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

/// A shadow as it lies in the picture: a box blurred by a Gaussian.
pub const Soft = struct {
    shape: Shape,
    /// 0 for a hard shadow.
    sigma: f32,
    /// How much the edge of its box hides, in thirds. Only the pixels at that edge depend on it, and thirds are near
    /// enough there: a box that fades in needs four masks, not one a frame.
    solid: u2 = 0,

    /// The shadow of `cast`, which lies under `owner`. `solid` as `BoxStyle.solid` has it.
    pub fn of(cast: Cast, owner: Shape, solid: u2) Soft {
        return .{ .shape = cast.shape(owner), .sigma = cast.sigma, .solid = solid };
    }

    /// How much of `v` shows on pixels the box covers `covered` of. The shadow goes only on the part of a pixel that the box
    /// leaves free. But the box is then painted over all of the pixel, as much as it covers of it, and hides some of the
    /// shadow too: there has to be more of it by that. So a pixel of which a solid box covers a part has all of the
    /// shadow, one of a clear box only the free part's, and in the end either looks as if both had been cut exactly.
    /// (Until 2026-12-24 it was the free part's always, a bright seam around solid boxes; and one that moved had a
    /// pixel of shadow showing through it all around.)
    inline fn beside(s: *const Soft, comptime T: type, v: T, covered: T) T {
        const one = every(T, 1);
        // A hard shadow's edge and the box's run side by side, mostly: what both cover is under the box.
        const free = if (s.sigma == 0) @max(v - covered, every(T, 0)) else v * (one - covered);
        return free / @max(one - covered * every(T, @as(f32, @floatFromInt(s.solid)) / 3), every(T, 1e-6));
    }

    /// What it is in `area`, beside the box `owner`, given to `to` from the top down: `to.even(rows, x0, x1, v)` for pixels that are
    /// all alike and `to.row(rows, x0, v)` for others, in steps of 255, on the rows from `rows[0]` to `rows[1]`. A pixel is the same whatever
    /// `area` is, and whole pixels further on.
    pub fn paint(s: *const Soft, owner: *const Shape, area: DeviceRect, room: *Room, to: anytype) void {
        if (s.sigma > 0) {
            const slices: Slices = .of(s);
            slices.paint(owner, area, room, to);
        } else s.paintHard(owner, area, room, to);
    }

    fn paintHard(s: *const Soft, owner: *const Shape, area: DeviceRect, room: *Room, to: anytype) void {
        for (@intCast(area.y0)..@intCast(area.y1)) |y| {
            const py = @as(f32, @floatFromInt(y)) + 0.5;
            const under = hidden(owner, py);
            for ([2][2]i32{ .{ area.x0, @min(area.x1, under[0]) }, .{ @max(area.x0, under[1]), area.x1 } }) |part| {
                var x = part[0];
                while (x < part[1]) : (x += room.cover.len) {
                    const n: usize = @min(room.cover.len, @as(usize, @intCast(part[1] - x)));
                    var i: usize = 0;
                    while (i < n) : (i += lanes) {
                        const px = middles(x + @as(i32, @intCast(i)));
                        room.cover[i..][0..lanes].* = bytesOf(s.beside(Floats, nearRow(&s.shape, px, py, 0).cover(0), nearRow(owner, px, py, 0).cover(0)));
                    }
                    to.row(.{ y, y + 1 }, @intCast(x), room.cover[0..n]);
                }
            }
        }
    }
};

/// Columns of the row at `py` that `owner` surely hides whole, as [start, end): none when they are the same. One or two too few,
/// so that no pixel has to be looked at.
fn hidden(owner: *const Shape, py: f32) [2]i32 {
    // The curve only gets narrower towards the top, so a row further out says it for all of this one.
    const half = halfWidthAt(owner, @abs(py - owner.cy) + 1) - 1.5;
    if (!(half > 0)) return .{ std.math.maxInt(i32), std.math.maxInt(i32) };
    return .{ geom.toInt(@ceil(owner.cx - half)), geom.toInt(@floor(owner.cx + half)) };
}

/// What a shadow is worked out in: a number for each column and each row of each slice, and one row of pixels.
pub const Room = struct {
    columns: [@max(8 * 1024, Slices.least_columns)]i16,
    rows: [@max(8 * 1024, Slices.least_rows)]i16,
    cover: [8 * 1024]u8,
};

/// A blurred round box, as a few blurred boxes with square corners that lie on each other: the middle one as wide as the box,
/// and above and below it strips that get narrower, as the corners do. Blurring such a box is how much of the Gaussian lies on it
/// across, times how much does down. So everything is worked out once for each column and once for each row, and it takes
/// the same time wherever between the pixels the box lies.
///
/// Until 2027 each pixel added up six rows of the box, with a formula for each. A shadow that moved was 3 to 5 times the work, and
/// further from the exact one: up to 5 steps of 255, now 2 (zui-stress/shadows-2027-01-02).
pub const Slices = struct {
    soft: Soft,
    /// How many boxes: the last is the middle one.
    n: usize,
    /// Whether it has a middle, across and down, that its far side doesn't reach. Then only the near side counts, so a longer box
    /// has the same edges to the bit.
    clear: [2]bool,
    /// Half of what each is high, with those inside it, and half its width.
    high: [most]f32,
    wide: [most]f32,

    const most = 128;
    /// So many numbers are added at a time.
    const step = lanes * 2;
    /// What a picture one step wide and high needs of a `Room` (`paint`): with less, one could be halved for ever and not fit.
    const least_columns = 2 * (2 * step) * most;
    const least_rows = step * most;
    const Many = @Vector(step, i16);
    /// 1 as a number of 16 bits. They are exact to a hundredth of a step of 255.
    const whole = 32767;
    /// So many sigmas in from its edge a shadow is as dark as in its middle, to an eighth of a step of 255. (Until 2027 it was 5.7, where
    /// not even an f32 differs. A menu with a soft shadow is narrower than that, and had a mask of its own for every width while it grew.)
    const even = 3.3;

    fn of(soft: *const Soft) Slices {
        @setRuntimeSafety(false); // or the two lists are filled first
        const b = &soft.shape;
        var s: Slices = .{ .soft = soft.*, .n = 0, .clear = undefined, .high = undefined, .wide = undefined };
        if (b.r > 0) {
            // So many that the steps between them stay near 2 of 255 in a black shadow, and mostly under 1.
            s.n = @trunc(std.math.clamp(@ceil(1.2 * b.r / soft.sigma), 2, most - 1));
            const per = 1 / @as(f32, @floatFromInt(s.n));
            // Where the strips begin is counted from the edge, in 256ths of a pixel as the box is: or a larger box had other roundings.
            const corner: Shape = .{ .cx = 0, .cy = 0, .hw = b.r, .hh = b.r, .r = b.r, .e = b.e };
            for (0..s.n) |i| {
                // Thin ones at the top, where a round corner goes in fast; even ones where it is cut straight (spacing.py there).
                const bend = 2 - 1 / b.e;
                const a = @as(f32, @floatFromInt(i)) * per;
                s.high[i] = b.hh - fine(b.r * powE(f32, a, bend));
                // As wide as it is in its middle: looked up at more places it came no nearer.
                s.wide[i] = b.hw - fine(b.r - halfWidthAt(&corner, b.r - b.r * powE(f32, a + per / 2, bend)));
            }
        }
        s.high[s.n] = b.hh - b.r;
        s.wide[s.n] = b.hw;
        s.n += 1;
        s.clear = .{ s.evenAcross() > 0, s.evenDown() > 0 };
        return s;
    }

    fn fine(v: f32) f32 {
        return @round(v * 256) / 256;
    }

    /// How far from the centre all columns are alike, whatever the row.
    fn evenAcross(s: *const Slices) f32 {
        return s.wide[0] - even * s.soft.sigma - 1;
    }

    /// How far from the centre all rows are alike, whatever the column.
    fn evenDown(s: *const Slices) f32 {
        return s.high[s.n - 1] - even * s.soft.sigma - 1;
    }

    /// How much of the Gaussian at `at` lies within `half` of 0.
    inline fn within(k: Floats, at: Floats, half: f32, clear: bool) Floats {
        const near = erf(Floats, (every(Floats, half) - @abs(at)) * k);
        const far = if (clear) every(Floats, 1) else erf(Floats, (every(Floats, half) + @abs(at)) * k);
        return every(Floats, 0.5) * (near + far);
    }

    inline fn places(from: f32, i: usize) Floats {
        return every(Floats, from + 0.5) + @as(Floats, @floatFromInt(@as(@Vector(lanes, i32), @splat(@intCast(i))) + std.simd.iota(i32, lanes)));
    }

    inline fn put(out: []i16, v: Floats) void {
        @setRuntimeSafety(false); // 0 to 1, but for what rounding does to it
        const kept = @min(@max(v, every(Floats, 0)), every(Floats, 1));
        out[0..lanes].* = @as(@Vector(lanes, i16), @trunc(kept * every(Floats, whole) + every(Floats, 0.5)));
    }

    /// For `n` columns from `x` on, how much of each box lies across them: a list for each, `stride` apart.
    fn across(s: *const Slices, x: i32, n: usize, stride: usize, out: []i16) void {
        const k = every(Floats, std.math.sqrt1_2 / s.soft.sigma);
        var i: usize = 0;
        while (i < n) : (i += lanes) {
            const at = places(@as(f32, @floatFromInt(x)) - s.soft.shape.cx, i);
            for (s.wide[0..s.n], 0..) |half, j| put(out[j * stride + i ..][0..lanes], within(k, at, half, s.clear[0]));
        }
    }

    /// For `n` rows from `y` on, how much of each box lies down them, without the ones inside it.
    fn down(s: *const Slices, y: i32, n: usize, stride: usize, out: []i16) void {
        const k = every(Floats, std.math.sqrt1_2 / s.soft.sigma);
        var i: usize = 0;
        while (i < n) : (i += lanes) {
            const at = places(@as(f32, @floatFromInt(y)) - s.soft.shape.cy, i);
            var outer = within(k, at, s.high[0], s.clear[1]);
            for (0..s.n) |j| {
                const inner = if (j + 1 < s.n) within(k, at, s.high[j + 1], s.clear[1]) else every(Floats, 0);
                put(out[j * stride + i ..][0..lanes], outer - inner);
                outer = inner;
            }
        }
    }

    /// A row's numbers for the boxes that reach it.
    const Row = struct {
        count: usize = 0,
        box: [most]u8 = undefined,
        share: [most]i16 = undefined,

        fn take(r: *Row, rows: []const i16, stride: usize, n: usize, at: usize) void {
            r.count = 0;
            for (0..n) |j| {
                const share = rows[j * stride + at];
                if (share == 0) continue;
                r.box[r.count] = @intCast(j);
                r.share[r.count] = share;
                r.count += 1;
            }
        }

        /// A row that has nothing but all of box `n`.
        fn only(r: *Row, n: usize) void {
            r.count = 1;
            r.box[0] = @intCast(n);
            r.share[0] = whole;
        }

        /// What all of them are together: the row where it is even.
        fn sum(r: *const Row) i16 {
            var all: i16 = 0;
            for (r.share[0..r.count]) |v| all +|= v;
            return all;
        }
    };

    /// The row of pixels that `columns` and `r` give, from column `at` on: of 32767, or in steps of 255.
    fn line(comptime T: type, r: *const Row, columns: []const i16, stride: usize, at: usize, out: []T) void {
        switch (r.count) {
            inline 1...5 => |n| sumOf(T, n, r, columns, stride, at, out),
            else => sumOf(T, null, r, columns, stride, at, out),
        }
    }

    fn sumOf(comptime T: type, comptime known: ?usize, r: *const Row, columns: []const i16, stride: usize, at: usize, out: []T) void {
        const count = known orelse r.count;
        std.debug.assert(out.len % step == 0);
        for (r.box[0..count]) |j| std.debug.assert(j * stride + at + out.len <= columns.len);
        @setRuntimeSafety(false); // checked above, once for the row
        var from: [known orelse most][*]const i16 = undefined;
        for (from[0..count], r.box[0..count]) |*to, j| to.* = columns.ptr + j * stride + at;
        var share: [known orelse most]Many = undefined;
        for (share[0..count], r.share[0..count]) |*to, v| to.* = @splat(v);
        var i: usize = 0;
        while (i < out.len) : (i += step) {
            var v: Many = @splat(0);
            if (known) |n| {
                inline for (0..n) |j| v +|= Products.rounded(step, from[j][i..][0..step].*, share[j]);
            } else for (from[0..count], share[0..count]) |f, sh| v +|= Products.rounded(step, f[i..][0..step].*, sh);
            out[i..][0..step].* = if (T == u8) @as(@Vector(step, u8), @intCast(Products.rounded(step, v, @splat(255)))) else v;
        }
    }

    /// Like `line` in steps of 255, for pixels the box `owner` may cover a part of: column `at` is the picture's `x`.
    fn edge(s: *const Slices, owner: *const Shape, r: *const Row, columns: []const i16, stride: usize, at: usize, x: i32, py: f32, out: []u8) void {
        var i: usize = 0;
        while (i < out.len) : (i += step) {
            var full: [step]i16 = undefined;
            line(i16, r, columns, stride, at + i, &full);
            var left: [step]u8 = undefined;
            inline for (0..2) |half| {
                const v: Floats = @floatFromInt(@as(@Vector(lanes, i16), full[half * lanes ..][0..lanes].*));
                const covered = nearRow(owner, places(@floatFromInt(x), i + half * lanes), py, 0).cover(0);
                left[half * lanes ..][0..lanes].* = bytesOf(s.soft.beside(Floats, v, covered) * every(Floats, 1.0 / @as(f32, whole)));
            }
            const n = @min(step, out.len - i);
            @memcpy(out[i..][0..n], left[0..n]);
        }
    }

    /// The part of `all` in which everything is alike, `half` or less from `at`, and from `other` `other_half`: none when that is nowhere.
    fn evenPart(all: [2]i32, at: f32, half: f32, other: f32, other_half: f32) [2]i32 {
        const from = @ceil(@max(at - half, other - other_half));
        const to = @floor(@min(at + half, other + other_half));
        if (!(from < to)) return .{ all[1], all[1] };
        const a = std.math.clamp(geom.toInt(from), all[0], all[1]);
        return .{ a, std.math.clamp(geom.toInt(to), a, all[1]) };
    }

    /// `Soft.paint`.
    fn paint(s: *const Slices, owner: *const Shape, area: DeviceRect, room: *Room, to: anytype) void {
        const edge_ = @max(owner.r, 1) + 1;
        // Clear of the corners and sides of the shadow and of the box.
        const mid = evenPart(.{ area.x0, area.x1 }, s.soft.shape.cx, s.evenAcross(), owner.cx, owner.hw - edge_);
        const same = evenPart(.{ area.y0, area.y1 }, s.soft.shape.cy, s.evenDown(), owner.cy, owner.hh - edge_);
        const sides = [2][2]i32{ .{ area.x0, mid[0] }, .{ mid[1], area.x1 } };
        const ends = [2][2]i32{ .{ area.y0, same[0] }, .{ same[1], area.y1 } };
        // A step more, for the last one that starts inside.
        const across_ = std.mem.alignForward(usize, longer(sides), step) + step;
        const down_ = std.mem.alignForward(usize, longer(ends), step);
        if (2 * across_ * s.n > room.columns.len or down_ * s.n > room.rows.len) {
            // In two, until there is room.
            var one = area;
            var two = area;
            if (2 * across_ * s.n > room.columns.len) {
                one.x1 = area.x0 + @divTrunc(area.x1 - area.x0, 2);
                two.x0 = one.x1;
            } else {
                one.y1 = area.y0 + @divTrunc(area.y1 - area.y0, 2);
                two.y0 = one.y1;
            }
            s.paint(owner, one, room, to);
            return s.paint(owner, two, room, to);
        }
        var table: Table = .{ .mid = mid, .sides = sides, .stride = across_, .columns = .{ room.columns[0 .. across_ * s.n], room.columns[across_ * s.n ..][0 .. across_ * s.n] } };
        for (sides, table.columns) |side, out| if (side[0] < side[1]) s.across(side[0], across_, across_, out);
        var r: Row = .{};
        for (ends) |end| if (end[0] < end[1]) {
            s.down(end[0], @intCast(end[1] - end[0]), down_, room.rows[0 .. down_ * s.n]);
            for (@intCast(end[0])..@intCast(end[1])) |y| {
                r.take(&room.rows, down_, s.n, y - @as(usize, @intCast(end[0])));
                if (r.count > 0) s.paintRow(owner, .{ y, y + 1 }, &r, &table, &room.cover, to);
            }
        };
        if (same[0] == same[1]) return;
        r.only(s.n - 1);
        s.paintRow(owner, .{ @intCast(same[0]), @intCast(same[1]) }, &r, &table, &room.cover, to);
    }

    fn longer(parts: [2][2]i32) usize {
        return @intCast(@max(parts[0][1] - parts[0][0], parts[1][1] - parts[1][0]));
    }

    /// What all rows need of the columns.
    const Table = struct {
        /// Those that are alike.
        mid: [2]i32,
        /// Those beside them, and for each the numbers `across` gave.
        sides: [2][2]i32,
        stride: usize,
        columns: [2][]i16,
    };

    /// The rows `rows`, which are all alike.
    fn paintRow(s: *const Slices, owner: *const Shape, rows: [2]usize, r: *const Row, table: *const Table, cover: []u8, to: anytype) void {
        const py = @as(f32, @floatFromInt(rows[0])) + 0.5;
        const beside_box = @abs(py - owner.cy) < owner.hh + 1;
        const under = hidden(owner, py);
        const mid = table.mid;
        if (mid[0] < mid[1] and !(under[0] <= mid[0] and under[1] >= mid[1])) {
            const covered = if (beside_box) owner.near(@as(f32, @floatFromInt(mid[0])) + 0.5, py, 0).cover(0) else 0;
            const v = color_mod.byte(s.soft.beside(f32, @as(f32, @floatFromInt(r.sum())) / whole, covered));
            if (v > 0) to.even(rows, @intCast(mid[0]), @intCast(mid[1]), v);
        }
        for (table.sides, table.columns) |side, columns| for ([2][2]i32{ .{ side[0], @min(side[1], under[0]) }, .{ @max(side[0], under[1]), side[1] } }) |part| {
            if (part[0] >= part[1]) continue;
            const n: usize = @intCast(part[1] - part[0]);
            const at: usize = @intCast(part[0] - side[0]);
            line(u8, r, columns, table.stride, at, cover[0..std.mem.alignForward(usize, n, step)]);
            if (beside_box) {
                // Where the box's edge runs.
                const from = std.math.clamp(geom.toInt(@floor(owner.cx - owner.hw - 1)), part[0], part[1]);
                const until = std.math.clamp(geom.toInt(@ceil(owner.cx + owner.hw + 1)), from, part[1]);
                const in: usize = @intCast(from - part[0]);
                s.edge(owner, r, columns, table.stride, at + in, from, py, cover[in..@intCast(until - part[0])]);
            }
            to.row(rows, @intCast(part[0]), cover[0..n]);
        };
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
        soft: Soft,
        w: u32,
        h: u32,

        pub fn across(key: *const Key) Axis {
            const o = key.owner;
            const s = key.soft.shape;
            return .init(key.w, o.cx, o.hw - @max(o.r, 1), s.cx, s.hw - s.r - Slices.even * key.soft.sigma);
        }

        pub fn down(key: *const Key) Axis {
            const o = key.owner;
            const s = key.soft.shape;
            return .init(key.h, o.cy, o.hh - @max(o.r, 1), s.cy, s.hh - s.r - Slices.even * key.soft.sigma);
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
    pub fn keyOf(bounds: DeviceRect, owner: Shape, soft: Soft) ?Short {
        if (soft.sigma == 0 or bounds.width() > 16384 or bounds.height() > 16384 or
            bounds.x1 > 1 << 22 or bounds.y1 > 1 << 22) return null;
        var key: Key = .{ .owner = owner, .soft = soft, .w = bounds.width(), .h = bounds.height() };
        // Only normalise a centre if translating it by whole pixels loses
        // no precision. A fractional shift changes the coverage.
        if (!relative(&key.owner.cx, bounds.x0) or !relative(&key.owner.cy, bounds.y0) or
            !relative(&key.soft.shape.cx, bounds.x0) or !relative(&key.soft.shape.cy, bounds.y0)) return null;
        const columns = key.across().spare();
        const rows = key.down().spare();
        // Halves, taken from what is larger: nothing is rounded.
        const half_w = @as(f32, @floatFromInt(columns)) / 2;
        const half_h = @as(f32, @floatFromInt(rows)) / 2;
        inline for (.{ &key.owner, &key.soft.shape }) |shape| {
            shape.cx -= half_w;
            shape.hw -= half_w;
            shape.cy -= half_h;
            shape.hh -= half_h;
        }
        key.w -= columns;
        key.h -= rows;
        return .{ .key = key, .columns = columns, .rows = rows };
    }

    /// The room for `tile`'s mask: as many bytes as its kind may have, of which it uses the first.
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

    /// Puts a picture into a mask, its even middle only once.
    const Keep = struct {
        mask: []u8,
        x: Axis,
        y: Axis,

        pub fn even(k: Keep, rows: [2]usize, x0: usize, x1: usize, v: u8) void {
            for (rows[0]..rows[1]) |y| for (x0..x1) |x| k.set(x, y, v);
        }
        pub fn row(k: Keep, rows: [2]usize, x0: usize, v: []const u8) void {
            for (rows[0]..rows[1]) |y| for (v, x0..) |c, x| k.set(x, y, c);
        }
        fn set(k: Keep, x: usize, y: usize, v: u8) void {
            k.mask[k.y.source(y) * k.x.stride + k.x.source(x)] = v;
        }
    };

    /// The mask of `key`. Null when there is none and `build` is false, or it is too large, or others paint with it now (`missed`).
    pub fn get(cache: *ShadowTiles, key: Key, build: bool, missed: ?*std.atomic.Value(bool), room: *Room) ?*const Tile {
        if (missed == null) cache.draws += 1;
        if (cache.find(key)) |tile| {
            // Strips on other threads may say the same of it now.
            @atomicStore(u64, &tile.used, cache.draws, .monotonic);
            return tile;
        }
        if (!build) return null;
        const xs = key.across();
        const ys = key.down();
        const need = xs.stride * ys.stride;
        if (need > large) return null;
        const places = if (need > small) cache.tiles[few..] else cache.tiles[0..few];
        if (missed) |one| {
            one.store(true, .monotonic);
            return null;
        }
        var tile = &places[0];
        for (places[1..]) |*t| if (t.used < tile.used) {
            tile = t;
        };
        tile.used = cache.draws;
        tile.x = xs;
        tile.y = ys;
        tile.key = key;
        const mask = cache.maskOf(tile)[0..need];
        // Under the box there is nothing.
        @memset(mask, 0);
        key.soft.paint(&key.owner, .whole(key.w, key.h), room, Keep{ .mask = mask, .x = xs, .y = ys });
        return tile;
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

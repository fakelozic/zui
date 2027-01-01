//! What of a picture changed, as a few rectangles.

const std = @import("std");
const geom = @import("geom.zig");

const DeviceRect = geom.DeviceRect;

/// A small set of device rectangles. Overlapping ones merge; past `capacity` the two whose join
/// wastes least are merged. Never allocates.
///
/// v0.0.1 kept 16 and, when full, folded each new rectangle into the kept one it grew least. Its
/// joins then snowballed: 64 small changes spread over a 2880×1800 frame damaged 87% of it, and
/// the partial redraw took 20.9 ms against about 25 ms for a whole one (zui review 2026-12-11,
/// ZUI-15). With 64 kept the same frame damages 40,724 px and takes 0.82 ms. Past 64, merging
/// the cheapest pair of all keeps 256 random boxes to 35% of the frame where folding gave 90%;
/// it looks at every pair (about 2,000), a few µs per rectangle added past the cap.
pub const Region = struct {
    /// The most rectangles kept.
    pub const capacity = 64;
    /// One more than `capacity`: room for the newcomer while the cheapest pair is found.
    rects: [capacity + 1]DeviceRect = undefined,
    len: usize = 0,

    /// A region of one rectangle.
    pub fn of(r: DeviceRect) Region {
        var out: Region = .{};
        out.add(r);
        return out;
    }

    /// The rectangles. They never overlap.
    pub fn items(r: *const Region) []const DeviceRect {
        return r.rects[0..r.len];
    }

    /// Whether it covers nothing.
    pub fn isEmpty(r: *const Region) bool {
        return r.len == 0;
    }

    /// Empties it.
    pub fn clear(r: *Region) void {
        r.len = 0;
    }

    /// Adds what of `rect` lies outside `hole`.
    pub fn addOutside(r: *Region, rect: DeviceRect, hole: DeviceRect) void {
        const in = rect.meet(hole);
        if (in.isEmpty()) return r.add(rect);
        r.add(.{ .x0 = rect.x0, .y0 = rect.y0, .x1 = rect.x1, .y1 = in.y0 });
        r.add(.{ .x0 = rect.x0, .y0 = in.y1, .x1 = rect.x1, .y1 = rect.y1 });
        r.add(.{ .x0 = rect.x0, .y0 = in.y0, .x1 = in.x0, .y1 = in.y1 });
        r.add(.{ .x0 = in.x1, .y0 = in.y0, .x1 = rect.x1, .y1 = in.y1 });
    }

    /// The most pixels a join may take in that neither rectangle covers, while there is room to
    /// keep them apart. A scroll bar and the row that came in at its foot would otherwise join to
    /// the whole list.
    const most_waste = 32 * 1024;

    /// Adds a rectangle. One it overlaps is joined with it, or, where that would take in a lot that
    /// neither covers, only what it adds is kept.
    pub fn add(r: *Region, rect: DeviceRect) void {
        if (rect.isEmpty()) return;
        var cur = rect;
        var i: usize = 0;
        while (i < r.len) {
            if (r.rects[i].overlaps(cur)) {
                const other = r.rects[i];
                if (other.holds(cur)) return;
                const waste = cur.join(other).area() + cur.meet(other).area() - cur.area() - other.area();
                if (waste > most_waste and r.len < capacity / 2) return r.addOutside(cur, other);
                cur = cur.join(other);
                r.len -= 1;
                r.rects[i] = r.rects[r.len];
                i = 0; // the grown rectangle may now overlap one already passed
                continue;
            }
            i += 1;
        }
        r.rects[r.len] = cur;
        r.len += 1;
        if (r.len <= capacity) return;
        // Full: merge the pair whose join adds least area, newcomer included, then let the join
        // absorb any others it now overlaps.
        const best_a, const best_b = r.closest();
        const joined = r.rects[best_a].join(r.rects[best_b]);
        // best_b > best_a: take b out first, so a's index still holds.
        r.len -= 1;
        r.rects[best_b] = r.rects[r.len];
        r.len -= 1;
        r.rects[best_a] = r.rects[r.len];
        r.add(joined);
    }

    // Only a full region needs this scratch space. Each area is used in 64 pairs.
    noinline fn closest(r: *const Region) struct { usize, usize } {
        var best_a: usize = 0;
        var best_b: usize = 1;
        var best_waste: u64 = std.math.maxInt(u64);
        var areas: [capacity + 1]u64 = undefined;
        for (r.items(), 0..) |item, j| areas[j] = item.area();
        for (0..r.len) |a| for (a + 1..r.len) |b| {
            const ra = r.rects[a];
            const rb = r.rects[b];
            // The pair doesn't overlap, so their join holds at least both areas.
            const width: u32 = @intCast(@max(ra.x1, rb.x1) - @min(ra.x0, rb.x0));
            const height: u32 = @intCast(@max(ra.y1, rb.y1) - @min(ra.y0, rb.y0));
            const waste = @as(u64, width) * height - areas[a] - areas[b];
            if (waste < best_waste) {
                best_a = a;
                best_b = b;
                best_waste = waste;
                if (waste == 0) return .{ a, b };
            }
        };
        return .{ best_a, best_b };
    }

    /// Adds every rectangle of another region.
    pub fn addRegion(r: *Region, other: *const Region) void {
        for (other.items()) |rect| r.add(rect);
    }

    /// The smallest rectangle holding the whole region.
    pub fn bounds(r: *const Region) DeviceRect {
        var out: DeviceRect = .{};
        for (r.items()) |rect| out = out.join(rect);
        return out;
    }

    /// Pixels covered, counting overlaps once per rectangle (rectangles here don't overlap).
    pub fn area(r: *const Region) u64 {
        var total: u64 = 0;
        for (r.items()) |rect| total += rect.area();
        return total;
    }
};

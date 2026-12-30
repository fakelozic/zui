//! Damage: which device pixels changed since the last frame, worked out from the draw list.
//!
//! Each element of the list (list.zig `element`) gets a fingerprint: a hash of its commands (rects,
//! styles, text, points) and the clip they are drawn under, plus its **paint bounds**: where its
//! pixels can reach, shadows and borders included, cut to its clip. Comparing this frame's
//! fingerprints with the last frame's, by key, gives the dirty rectangles (PLAN.md §4.5):
//!
//! 1. A changed, moved or removed element damages its **old and new** bounds, so its old pixels
//!    don't stay on screen. Two unchanged elements that swap paint order damage where they overlap:
//!    the one on top there changed.
//! 2. Damage uses the **paint bounds**, not the layout rect: shadows and borders spill outside it.
//! 3. Each dirty rectangle is **cleared before replay** (replay.zig), to the background on XRGB and
//!    to transparent on ARGB, so anti-aliased edges and alpha don't build up.
//!
//! A resize, a scale change or `invalidate` (a theme change) damages the whole surface.
//!
//! With two (or more) shm buffers, each buffer must catch up on everything that changed since it
//! was last drawn, not only this frame's damage: `BufferAge` keeps that account.

const std = @import("std");
const geom = @import("geom.zig");
const list_mod = @import("list.zig");
const shift = @import("shift.zig");

const DeviceRect = geom.DeviceRect;
const Scale = geom.Scale;
const List = list_mod.List;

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

/// What a frame changed.
pub const Change = struct {
    /// Everything that may look different, for the compositor.
    region: Region,
    /// How a buffer that showed the last frame comes to show this one.
    todo: shift.Todo,

    /// Nothing moved: all of `region` is drawn again.
    pub fn of(region: Region) Change {
        return .{ .region = region, .todo = .{ .redraw = region } };
    }
};

/// One element's fingerprint.
pub const Summary = struct {
    key: u64,
    hash: u64,
    bounds: DeviceRect,
    /// Its place in paint order: 0 is painted first.
    order: u32 = 0,

    fn lessThan(_: void, a: Summary, b: Summary) bool {
        return a.key < b.key;
    }
};

/// Finds what changed between frames by comparing elements' fingerprints.
pub const Damage = struct {
    gpa: std.mem.Allocator,
    prev: std.ArrayList(Summary) = .empty,
    cur: std.ArrayList(Summary) = .empty,
    /// Scratch for the paint-order check: the unchanged elements of both frames.
    kept: std.ArrayList(Kept) = .empty,
    /// Scratch for the paint-order check: the longest run already in order.
    tails: std.ArrayList(u32) = .empty,
    /// What `changes` compares to find what scrolled.
    shift: shift.Shift,
    /// The smallest change worth looking for a move in, in device pixels.
    least_move: u64 = 64 * 1024,
    have_prev: bool = false,
    everything: bool = true,
    scale: Scale = .one,
    width: usize = 0,
    height: usize = 0,

    /// A tracker whose memory comes from `gpa`. Its first frame damages everything.
    pub fn init(gpa: std.mem.Allocator) Damage {
        return .{ .gpa = gpa, .shift = .init(gpa) };
    }

    /// Frees its memory.
    pub fn deinit(d: *Damage) void {
        d.prev.deinit(d.gpa);
        d.cur.deinit(d.gpa);
        d.kept.deinit(d.gpa);
        d.tails.deinit(d.gpa);
        d.shift.deinit();
        d.* = undefined;
    }

    /// Makes the next frame damage everything (a theme change, a lost buffer).
    pub fn invalidate(d: *Damage) void {
        d.everything = true;
    }

    /// The device rectangles that changed since the last call, for a `width` × `height` buffer at
    /// `scale`. Allocates only while the number of elements grows past its high-water mark.
    pub fn compute(d: *Damage, l: *const List, scale: Scale, width: usize, height: usize) error{OutOfMemory}!Region {
        const c = try d.compare(l, scale, width, height, false);
        return c.region;
    }

    /// `compute`, and the cheapest way to bring a buffer up to date: when a list scrolled, the
    /// pixels that only moved are moved. For a window that hands it on (`Surface.damageChange`, or
    /// `BufferAge` and `movePixels`).
    pub fn changes(d: *Damage, l: *const List, scale: Scale, width: usize, height: usize) error{OutOfMemory}!Change {
        return d.compare(l, scale, width, height, true);
    }

    fn compare(d: *Damage, l: *const List, scale: Scale, width: usize, height: usize, may_move: bool) error{OutOfMemory}!Change {
        const whole: DeviceRect = .whole(width, height);
        // Declared before the `defer`, so it runs after it: a frame whose damage ran out of
        // memory part way is followed by a whole one, not a diff against it.
        errdefer {
            d.everything = true;
            d.shift.forget();
        }
        defer {
            std.mem.swap(std.ArrayList(Summary), &d.prev, &d.cur);
            d.have_prev = true;
            d.everything = false;
            d.scale = scale;
            d.width = width;
            d.height = height;
        }
        try fingerprints(l, scale, whole, d.gpa, &d.cur, &d.shift);
        defer d.shift.keep();
        std.mem.sort(Summary, d.cur.items, {}, Summary.lessThan);
        if (!d.have_prev or d.everything or d.scale.per120 != scale.per120 or d.width != width or d.height != height) {
            return .of(.of(whole));
        }
        var out: Change = .of(try d.differs(whole, .{}));
        if (!may_move or out.region.area() < d.least_move) return out;
        if (try d.shift.find()) |todo| {
            // The shift accounts for everything inside its clip. Compare again only if
            // the first pass found damage outside it, such as a change in a sidebar.
            out.todo = todo;
            const area = todo.move.?.area;
            if (!area.holds(out.region.bounds())) {
                const outside = try d.differs(whole, area);
                out.todo.redraw.addRegion(&outside);
            }
        }
        return out;
    }

    /// Where the elements differ from the last frame's, but for what lies in `hole`.
    fn differs(d: *Damage, whole: DeviceRect, hole: DeviceRect) error{OutOfMemory}!Region {
        var out: Region = .{};
        const old = d.prev.items;
        const new = d.cur.items;
        d.kept.clearRetainingCapacity();
        var i: usize = 0;
        var j: usize = 0;
        while (i < old.len or j < new.len) {
            if (j == new.len or (i < old.len and old[i].key < new[j].key)) {
                out.addOutside(old[i].bounds.meet(whole), hole); // removed
                i += 1;
            } else if (i == old.len or new[j].key < old[i].key) {
                out.addOutside(new[j].bounds.meet(whole), hole); // added
                j += 1;
            } else {
                if (old[i].hash != new[j].hash or !old[i].bounds.eql(new[j].bounds)) {
                    out.addOutside(old[i].bounds.meet(whole), hole);
                    out.addOutside(new[j].bounds.meet(whole), hole);
                } else {
                    try d.kept.append(d.gpa, .{ .old = old[i].order, .new = new[j].order, .bounds = new[j].bounds.meet(whole) });
                }
                i += 1;
                j += 1;
            }
        }
        try d.reordered(&out, hole);
        return out;
    }

    /// Adds where unchanged elements swapped paint order. A pixel's colour depends on the order of
    /// the elements covering it, so it changed only if two of them swapped, and then it lies where
    /// those two overlap. Changed, added and removed elements are damaged whole already.
    ///
    /// The usual frame keeps its order, and that is one pass. Otherwise the longest run of elements
    /// still in their old order stays put; every swapped pair has at least one element outside it,
    /// so only those are checked against the rest.
    fn reordered(d: *Damage, out: *Region, hole: DeviceRect) error{OutOfMemory}!void {
        const kept = d.kept.items;
        std.mem.sort(Kept, kept, {}, Kept.byNew);
        var in_order = true;
        for (kept[0..kept.len -| 1], kept[@min(1, kept.len)..]) |a, b| in_order = in_order and a.old < b.old;
        if (in_order) return;

        // The longest increasing run of old places (patience sorting): `tails[n]` is the element
        // ending the best run of length n + 1 found so far.
        d.tails.clearRetainingCapacity();
        for (kept, 0..) |*k, n| {
            var lo: usize = 0;
            var hi: usize = d.tails.items.len;
            while (lo < hi) {
                const mid = (lo + hi) / 2;
                if (kept[d.tails.items[mid]].old < k.old) lo = mid + 1 else hi = mid;
            }
            k.before = if (lo == 0) Kept.none else d.tails.items[lo - 1];
            if (lo == d.tails.items.len) try d.tails.append(d.gpa, @intCast(n)) else d.tails.items[lo] = @intCast(n);
        }
        var at: u32 = d.tails.items[d.tails.items.len - 1];
        while (at != Kept.none) : (at = kept[at].before) kept[at].still = true;

        // Nearby rows tend to be painted together. Skip a whole run when its bounds
        // miss, without changing the order of the intersections added to the region.
        // At most 1 KiB of bounds, even for a long list. The final run can be short.
        var boxes: [64]DeviceRect = undefined;
        const span = @max(16, 1 + (kept.len - 1) / boxes.len);
        var n: usize = 0;
        var groups = std.mem.window(Kept, kept, span, span);
        while (groups.next()) |group| {
            var bounds: DeviceRect = .{};
            for (group) |k| bounds = bounds.join(k.bounds);
            boxes[n] = bounds;
            n += 1;
        }
        for (kept) |m| {
            if (m.still) continue;
            // A stack of overlapping layers may already be damaged in full. Every
            // intersection below lies inside m, including after cutting out the hole.
            if (out.len == 1 and out.rects[0].holds(m.bounds)) continue;
            for (boxes[0..n], 0..) |bounds, i| {
                if (!bounds.overlaps(m.bounds)) continue;
                for (kept[i * span .. @min(kept.len, (i + 1) * span)]) |k| {
                    // For a shuffled run, disjoint boxes are more predictable than paint order.
                    if (!m.bounds.overlaps(k.bounds)) continue;
                    if ((m.old < k.old) == (m.new < k.new)) continue;
                    out.addOutside(m.bounds.meet(k.bounds), hole);
                }
            }
        }
    }
};

/// An element unchanged between two frames: its old and new paint places.
const Kept = struct {
    old: u32,
    new: u32,
    bounds: DeviceRect,
    /// The element before it in the longest in-order run (`none` for the first).
    before: u32 = none,
    /// Whether it is in that run.
    still: bool = false,

    const none = std.math.maxInt(u32);

    fn byNew(_: void, a: Kept, b: Kept) bool {
        return a.new < b.new;
    }
};

/// Every element's fingerprint, in list order, into `out` (cleared first), and every command's
/// mark into `marks`. A command's pixels follow from its mark and its clip, so one look at the
/// command serves both.
fn fingerprints(l: *const List, scale: Scale, whole: DeviceRect, gpa: std.mem.Allocator, out: *std.ArrayList(Summary), marks: *shift.Shift) error{OutOfMemory}!void {
    out.clearRetainingCapacity();
    try marks.start(l.commands.items.len);
    var clips: list_mod.ClipStack = .init(whole);
    var groups = l.groups();
    while (groups.next()) |g| {
        var h: u64 = 0x7a75_695f_6461_6d67;
        var bounds: DeviceRect = .{};
        for (l.commands.items[g.first..g.end]) |*cmd| {
            switch (cmd.*) {
                .clip_push, .clip_pop => {
                    clips.apply(cmd, scale);
                    continue;
                },
                .blur_region => continue,
                else => {},
            }
            const m = marks.take(l, cmd, scale, clips.top);
            if (m.seen.isEmpty()) continue;
            const place = [6]i32{ m.y, m.clip.x0, m.clip.y0, m.clip.x1, m.clip.y1, 0 };
            h = std.hash.Wyhash.hash(h, std.mem.asBytes(&[4]u64{ m.shape, @bitCast(place[0..2].*), @bitCast(place[2..4].*), @bitCast(place[4..6].*) }));
            bounds = bounds.join(m.seen);
        }
        try out.append(gpa, .{ .key = g.key, .hash = h, .bounds = bounds, .order = @intCast(out.items.len) });
    }
}

/// What each of a surface's buffers still has to catch up on. A buffer that was last drawn two
/// frames ago missed two frames of damage; drawing only this frame's would leave stale pixels.
pub const BufferAge = struct {
    /// The most buffers tracked.
    pub const max_buffers = 4;
    pending: [max_buffers]shift.Todo = @splat(.{}),
    /// A buffer never drawn (or invalidated) is redrawn whole.
    fresh: [max_buffers]bool = @splat(true),

    /// Records what one frame changed against every buffer (`Change.todo`).
    pub fn frame(b: *BufferAge, changed: *const shift.Todo) void {
        for (&b.pending, b.fresh) |*p, fresh| if (!fresh) p.then(changed);
    }

    /// What buffer `index` (a `width` × `height` buffer) needs before it is shown: its move first
    /// (`movePixels`), then the redraw. Marks it caught up.
    pub fn take(b: *BufferAge, index: usize, width: usize, height: usize) shift.Todo {
        defer {
            b.pending[index].clear();
            b.fresh[index] = false;
        }
        if (b.fresh[index]) return .{ .redraw = .of(.whole(width, height)) };
        return b.pending[index];
    }

    /// Every buffer is redrawn whole next time (new buffers after a resize or scale change).
    pub fn invalidate(b: *BufferAge) void {
        b.fresh = @splat(true);
        for (&b.pending) |*p| p.clear();
    }
};

const testing = std.testing;

test "a region merges overlaps and stays within its capacity" {
    var r: Region = .{};
    r.add(.{ .x0 = 0, .y0 = 0, .x1 = 10, .y1 = 10 });
    r.add(.{ .x0 = 5, .y0 = 5, .x1 = 15, .y1 = 15 });
    try testing.expectEqual(@as(usize, 1), r.len);
    try testing.expectEqual(DeviceRect{ .x0 = 0, .y0 = 0, .x1 = 15, .y1 = 15 }, r.rects[0]);
    r.add(.{ .x0 = 100, .y0 = 0, .x1 = 101, .y1 = 1 });
    try testing.expectEqual(@as(usize, 2), r.len);
    for (0..Region.capacity + 16) |k| {
        const x: i32 = @intCast(k * 20 + 200);
        r.add(.{ .x0 = x, .y0 = 0, .x1 = x + 5, .y1 = 5 });
    }
    try testing.expect(r.len <= Region.capacity);
    // Nothing was lost: every rectangle added is still covered.
    for (0..Region.capacity + 16) |k| {
        const x: i32 = @intCast(k * 20 + 200);
        var held = false;
        for (r.items()) |rect| held = held or rect.holds(.{ .x0 = x, .y0 = 0, .x1 = x + 5, .y1 = 5 });
        try testing.expect(held);
    }
}

test "a region past its capacity merges the closest pair, not whatever the newcomer is near" {
    // zui review 2026-12-11, ZUI-15: 96 boxes on a grid; folding each newcomer into its nearest
    // kept rectangle snowballed to a quarter of the frame.
    var r: Region = .{};
    var boxes: u64 = 0;
    const side = 10;
    for (0..side * side) |k| {
        const x: i32 = @intCast(k % side * 288 + 20);
        const y: i32 = @intCast(k / side * 180 + 20);
        const box: DeviceRect = .{ .x0 = x, .y0 = y, .x1 = x + 60, .y1 = y + 30 };
        r.add(box);
        boxes += box.area();
        try testing.expect(r.len <= Region.capacity);
    }
    // Every box is still covered, and no two rectangles overlap.
    for (0..side * side) |k| {
        const x: i32 = @intCast(k % side * 288 + 20);
        const y: i32 = @intCast(k / side * 180 + 20);
        var held = false;
        for (r.items()) |rect| held = held or rect.holds(.{ .x0 = x, .y0 = y, .x1 = x + 60, .y1 = y + 30 });
        try testing.expect(held);
    }
    for (r.items(), 0..) |a, i| for (r.items()[i + 1 ..]) |b| try testing.expect(!a.overlaps(b));
    // 36 pairs of neighbours merge (each 348×30): 426,240 px of the 2880×1800 frame. Folding
    // covered 1,821,240 px with 64 kept and 2,780,640 with v0.0.1's 16 (measured).
    try testing.expect(r.area() < boxes * 6);
    try testing.expect(r.area() < 2880 * 1800 / 10);
}

test "buffer age: each buffer catches up on what it missed" {
    var age: BufferAge = .{};
    const a: shift.Todo = .{ .redraw = .of(.{ .x0 = 0, .y0 = 0, .x1 = 4, .y1 = 4 }) };
    const b: shift.Todo = .{ .redraw = .of(.{ .x0 = 50, .y0 = 50, .x1 = 54, .y1 = 54 }) };
    // First use of each buffer: whole.
    age.frame(&a);
    try testing.expectEqual(@as(u64, 100 * 100), age.take(0, 100, 100).redraw.area());
    age.frame(&b);
    try testing.expectEqual(@as(u64, 100 * 100), age.take(1, 100, 100).redraw.area());
    // Buffer 0 last drew before `b`: it needs `b` too; then buffer 1 needs only what came after.
    age.frame(&a);
    const zero = age.take(0, 100, 100);
    try testing.expectEqual(@as(u64, 32), zero.redraw.area());
    age.frame(&b);
    const one = age.take(1, 100, 100);
    try testing.expectEqual(@as(u64, 32), one.redraw.area());
    age.invalidate();
    try testing.expectEqual(@as(u64, 100 * 100), age.take(1, 100, 100).redraw.area());
}

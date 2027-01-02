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
const Region = @import("region.zig").Region;
const Scale = geom.Scale;
const List = list_mod.List;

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
};

/// Finds what changed between frames by comparing elements' fingerprints.
pub const Damage = struct {
    gpa: std.mem.Allocator,
    /// Both frames' elements, in paint order.
    prev: std.ArrayList(Summary) = .empty,
    cur: std.ArrayList(Summary) = .empty,
    /// Scratch for a frame with other elements than the last, or in another order: where in `prev` a key is, and which were met.
    places: std.ArrayList(u32) = .empty,
    met: std.ArrayList(bool) = .empty,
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
        d.places.deinit(d.gpa);
        d.met.deinit(d.gpa);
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
    /// `scale`. Allocates only while the number of elements grows past its high-water mark,
    /// and the first time one is not where it was in the order.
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

    /// Writes down where each key of the last frame is.
    fn placeAll(d: *Damage) error{OutOfMemory}!void {
        const old = d.prev.items;
        try d.places.resize(d.gpa, std.math.ceilPowerOfTwoAssert(usize, @max(16, 2 * old.len)));
        @memset(d.places.items, none);
        for (old, 0..) |*s, i| {
            var slot = d.slotOf(s.key);
            while (d.places.items[slot] != none) slot = (slot + 1) & (d.places.items.len - 1);
            d.places.items[slot] = @intCast(i);
        }
    }

    fn slotOf(d: *const Damage, key: u64) usize {
        const bits = @ctz(d.places.items.len);
        return @intCast((key *% 0x9E3779B97F4A7C15) >> @intCast(64 - @as(u7, bits)));
    }

    /// Where the last frame has `key`: the first that wasn't met yet.
    fn placeOf(d: *const Damage, key: u64) ?usize {
        var slot = d.slotOf(key);
        while (true) : (slot = (slot + 1) & (d.places.items.len - 1)) {
            const at = d.places.items[slot];
            if (at == none) return null;
            if (d.prev.items[at].key == key and !d.met.items[at]) return at;
        }
    }

    /// Where the elements differ from the last frame's, but for what lies in `hole`.
    fn differs(d: *Damage, whole: DeviceRect, hole: DeviceRect) error{OutOfMemory}!Region {
        var out: Region = .{};
        const old = d.prev.items;
        d.kept.clearRetainingCapacity();
        try d.kept.ensureTotalCapacity(d.gpa, d.cur.items.len);
        try d.met.resize(d.gpa, old.len);
        @memset(d.met.items, false);
        // Most elements come right after the one before them, as they did. The others are looked up.
        var next: usize = 0;
        var placed = false;
        for (d.cur.items, 0..) |*is, j| {
            const i = if (next < old.len and old[next].key == is.key and !d.met.items[next]) next else far: {
                if (!placed) try d.placeAll();
                placed = true;
                break :far d.placeOf(is.key) orelse {
                    out.addOutside(is.bounds.meet(whole), hole); // added
                    continue;
                };
            };
            d.met.items[i] = true;
            next = i + 1;
            const was = &old[i];
            if (was.hash != is.hash or !was.bounds.eql(is.bounds)) {
                out.addOutside(was.bounds.meet(whole), hole);
                out.addOutside(is.bounds.meet(whole), hole);
            } else d.kept.appendAssumeCapacity(.{ .old = @intCast(i), .new = @intCast(j), .bounds = is.bounds.meet(whole) });
        }
        for (old, d.met.items) |*was, met| if (!met) out.addOutside(was.bounds.meet(whole), hole); // removed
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
            k.before = if (lo == 0) none else d.tails.items[lo - 1];
            if (lo == d.tails.items.len) try d.tails.append(d.gpa, @intCast(n)) else d.tails.items[lo] = @intCast(n);
        }
        var at: u32 = d.tails.items[d.tails.items.len - 1];
        while (at != none) : (at = kept[at].before) kept[at].still = true;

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

/// No element.
const none = std.math.maxInt(u32);

/// An element unchanged between two frames: its old and new paint places.
const Kept = struct {
    old: u32,
    new: u32,
    bounds: DeviceRect,
    /// The element before it in the longest in-order run (`none` for the first).
    before: u32 = none,
    /// Whether it is in that run.
    still: bool = false,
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
        try out.append(gpa, .{ .key = g.key, .hash = h, .bounds = bounds });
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

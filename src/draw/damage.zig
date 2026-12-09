//! Damage: which device pixels changed since the last frame, worked out from the draw list.
//!
//! Each element of the list (list.zig `element`) gets a fingerprint: a hash of its commands (rects,
//! styles, text, points) and the clip they are drawn under, plus its **paint bounds**: where its
//! pixels can reach, shadows and borders included, cut to its clip. Comparing this frame's
//! fingerprints with the last frame's, by key, gives the dirty rectangles (PLAN.md §4.5):
//!
//! 1. A changed, moved or removed element damages its **old and new** bounds, so its old pixels
//!    don't stay on screen.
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

const DeviceRect = geom.DeviceRect;
const Scale = geom.Scale;
const List = list_mod.List;

/// A small set of device rectangles. Overlapping ones merge; past `capacity` the two whose join
/// wastes least are merged. Never allocates.
pub const Region = struct {
    /// The most rectangles kept.
    pub const capacity = 16;
    rects: [capacity]DeviceRect = undefined,
    len: usize = 0,

    /// A region of one rectangle.
    pub fn of(r: DeviceRect) Region {
        var out: Region = .{};
        out.add(r);
        return out;
    }

    /// The rectangles.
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

    /// Adds a rectangle, merging it with any it overlaps.
    pub fn add(r: *Region, rect: DeviceRect) void {
        if (rect.isEmpty()) return;
        var cur = rect;
        var i: usize = 0;
        while (i < r.len) {
            if (r.rects[i].overlaps(cur) or r.rects[i].holds(cur)) {
                cur = cur.join(r.rects[i]);
                r.len -= 1;
                r.rects[i] = r.rects[r.len];
                i = 0; // the grown rectangle may now overlap one already passed
                continue;
            }
            i += 1;
        }
        if (r.len == capacity) {
            // Full: fold `cur` into the rectangle it adds least area to, then let that one absorb
            // any others it now overlaps.
            var best: usize = 0;
            var best_waste: u64 = std.math.maxInt(u64);
            for (r.rects[0..r.len], 0..) |o, k| {
                const waste = o.join(cur).area() - o.area();
                if (waste < best_waste) {
                    best = k;
                    best_waste = waste;
                }
            }
            const joined = r.rects[best].join(cur);
            r.len -= 1;
            r.rects[best] = r.rects[r.len];
            return r.add(joined);
        }
        r.rects[r.len] = cur;
        r.len += 1;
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

/// One element's fingerprint.
pub const Summary = struct {
    key: u64,
    hash: u64,
    bounds: DeviceRect,

    fn lessThan(_: void, a: Summary, b: Summary) bool {
        return a.key < b.key;
    }
};

/// Finds what changed between frames by comparing elements' fingerprints.
pub const Damage = struct {
    gpa: std.mem.Allocator,
    prev: std.ArrayList(Summary) = .empty,
    cur: std.ArrayList(Summary) = .empty,
    have_prev: bool = false,
    everything: bool = true,
    scale: Scale = .one,
    width: usize = 0,
    height: usize = 0,

    /// A tracker whose memory comes from `gpa`. Its first frame damages everything.
    pub fn init(gpa: std.mem.Allocator) Damage {
        return .{ .gpa = gpa };
    }

    /// Frees its memory.
    pub fn deinit(d: *Damage) void {
        d.prev.deinit(d.gpa);
        d.cur.deinit(d.gpa);
        d.* = undefined;
    }

    /// Makes the next frame damage everything (a theme change, a lost buffer).
    pub fn invalidate(d: *Damage) void {
        d.everything = true;
    }

    /// The device rectangles that changed since the last call, for a `width` × `height` buffer at
    /// `scale`. Allocates only while the number of elements grows past its high-water mark.
    pub fn compute(d: *Damage, l: *const List, scale: Scale, width: usize, height: usize) error{OutOfMemory}!Region {
        const whole: DeviceRect = .whole(width, height);
        try fingerprints(l, scale, whole, d.gpa, &d.cur);
        std.mem.sort(Summary, d.cur.items, {}, Summary.lessThan);
        defer {
            std.mem.swap(std.ArrayList(Summary), &d.prev, &d.cur);
            d.have_prev = true;
            d.everything = false;
            d.scale = scale;
            d.width = width;
            d.height = height;
        }
        if (!d.have_prev or d.everything or d.scale.per120 != scale.per120 or d.width != width or d.height != height) {
            return .of(whole);
        }
        var out: Region = .{};
        const old = d.prev.items;
        const new = d.cur.items;
        var i: usize = 0;
        var j: usize = 0;
        while (i < old.len or j < new.len) {
            if (j == new.len or (i < old.len and old[i].key < new[j].key)) {
                out.add(old[i].bounds.meet(whole)); // removed
                i += 1;
            } else if (i == old.len or new[j].key < old[i].key) {
                out.add(new[j].bounds.meet(whole)); // added
                j += 1;
            } else {
                if (old[i].hash != new[j].hash or !old[i].bounds.eql(new[j].bounds)) {
                    out.add(old[i].bounds.meet(whole));
                    out.add(new[j].bounds.meet(whole));
                }
                i += 1;
                j += 1;
            }
        }
        return out;
    }
};

/// Every element's fingerprint, in list order, into `out` (cleared first).
pub fn fingerprints(l: *const List, scale: Scale, whole: DeviceRect, gpa: std.mem.Allocator, out: *std.ArrayList(Summary)) error{OutOfMemory}!void {
    out.clearRetainingCapacity();
    var clips: list_mod.ClipStack = .init(whole);
    var groups = l.groups();
    while (groups.next()) |g| {
        var h: std.hash.Wyhash = .init(0x7a75_695f_6461_6d67);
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
            list_mod.hashCommand(l, cmd, &h);
            list_mod.hashValue(&h, clips.top);
            bounds = bounds.join(list_mod.paintBounds(cmd, scale).meet(clips.top));
        }
        try out.append(gpa, .{ .key = g.key, .hash = h.final(), .bounds = bounds });
    }
}

/// What each of a surface's buffers still has to catch up on. A buffer that was last drawn two
/// frames ago missed two frames of damage; drawing only this frame's would leave stale pixels.
pub const BufferAge = struct {
    /// The most buffers tracked.
    pub const max_buffers = 4;
    pending: [max_buffers]Region = @splat(.{}),
    /// A buffer never drawn (or invalidated) is redrawn whole.
    fresh: [max_buffers]bool = @splat(true),

    /// Records one frame's damage against every buffer.
    pub fn frame(b: *BufferAge, changed: *const Region) void {
        for (&b.pending) |*p| p.addRegion(changed);
    }

    /// What must be redrawn in buffer `index` (a `width` × `height` buffer) before it is shown, and
    /// marks it caught up.
    pub fn take(b: *BufferAge, index: usize, width: usize, height: usize) Region {
        defer {
            b.pending[index].clear();
            b.fresh[index] = false;
        }
        if (b.fresh[index]) return .of(.whole(width, height));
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
    for (0..40) |k| {
        const x: i32 = @intCast(k * 20 + 200);
        r.add(.{ .x0 = x, .y0 = 0, .x1 = x + 5, .y1 = 5 });
    }
    try testing.expect(r.len <= Region.capacity);
    // Nothing was lost: every rectangle added is still covered.
    for (0..40) |k| {
        const x: i32 = @intCast(k * 20 + 200);
        var held = false;
        for (r.items()) |rect| held = held or rect.holds(.{ .x0 = x, .y0 = 0, .x1 = x + 5, .y1 = 5 });
        try testing.expect(held);
    }
}

test "buffer age: each buffer catches up on what it missed" {
    var age: BufferAge = .{};
    const a: Region = .of(.{ .x0 = 0, .y0 = 0, .x1 = 4, .y1 = 4 });
    const b: Region = .of(.{ .x0 = 50, .y0 = 50, .x1 = 54, .y1 = 54 });
    // First use of each buffer: whole.
    age.frame(&a);
    try testing.expectEqual(@as(u64, 100 * 100), age.take(0, 100, 100).area());
    age.frame(&b);
    try testing.expectEqual(@as(u64, 100 * 100), age.take(1, 100, 100).area());
    // Buffer 0 last drew before `b`: it needs `b` too; then buffer 1 needs only what came after.
    age.frame(&a);
    const zero = age.take(0, 100, 100);
    try testing.expectEqual(@as(u64, 32), zero.area());
    age.frame(&b);
    const one = age.take(1, 100, 100);
    try testing.expectEqual(@as(u64, 32), one.area());
    age.invalidate();
    try testing.expectEqual(@as(u64, 100 * 100), age.take(1, 100, 100).area());
}

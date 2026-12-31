//! Scrolling: what is on screen already goes up or down, and only the rest is drawn.
//!
//! `find` compares a frame's commands with the last frame's. When many of them lie the same whole
//! number of device pixels higher or lower within one clip, the pixels of that area can be moved in
//! the buffer (`movePixels`). What has to be drawn then is what came in at the edge, what changed,
//! and what stood still over or under it: a scroll bar, a row lit up under the pointer.
//!
//! It keeps to the law of the damage tracker: the buffer ends up byte for byte what a full redraw
//! gives. A pixel is left to the move only when every command that covers it now is the same as one
//! that covered the pixel it comes from, in the same order, and draws the same there. So each kind
//! of command says here what its pixels depend on besides its place (`Mark.of`), and one whose pixels
//! depend on the place itself, such as a gradient with its pattern, is drawn again.
//!
//! Nothing here allocates once its buffers have grown to the size of a frame.

const std = @import("std");
const geom = @import("geom.zig");
const canvas = @import("canvas.zig");
const list_mod = @import("list.zig");
const damage = @import("damage.zig");

const DeviceRect = geom.DeviceRect;
const Scale = geom.Scale;
const List = list_mod.List;
const Region = damage.Region;

/// Pixels that go up or down: those of `area`, `dy` rows down (up when it is negative). What would
/// leave `area` is dropped, and the rows it leaves behind have to be drawn.
pub const Move = struct {
    area: DeviceRect,
    dy: i32,

    /// The part of `area` that gets its pixels from the move.
    pub fn filled(m: Move) DeviceRect {
        return m.area.meet(down(m.area, m.dy));
    }
};

/// Moves the pixels of a buffer whose rows are `stride` long.
pub fn movePixels(pixels: []u32, stride: usize, m: Move) void {
    const to = m.filled();
    if (m.dy == 0 or to.isEmpty()) return;
    const w = to.width();
    const x: usize = @intCast(to.x0);
    const first: usize = @intCast(to.y0);
    const n: usize = to.height();
    // Rows are read before they are written over, so the far end comes first.
    for (0..n) |i| {
        const y = first + if (m.dy > 0) n - 1 - i else i;
        const from: usize = @intCast(@as(i64, @intCast(y)) - m.dy);
        @memcpy(pixels[y * stride + x ..][0..w], pixels[from * stride + x ..][0..w]);
    }
}

/// What a buffer needs: first the move, then the drawing.
pub const Todo = struct {
    move: ?Move = null,
    /// What is drawn again (`draw.replay`), after the move.
    redraw: Region = .{},

    /// Whether there is nothing to do.
    pub fn isEmpty(t: *const Todo) bool {
        return t.move == null and t.redraw.isEmpty();
    }

    /// Forgets everything.
    pub fn clear(t: *Todo) void {
        t.move = null;
        t.redraw.clear();
    }

    /// Roughly how much work it is, in pixels drawn: moving one costs about a third.
    pub fn work(t: *const Todo) u64 {
        return t.redraw.area() + if (t.move) |m| m.area.area() / 3 else 0;
    }

    /// Does `next` too, in one go: a buffer that missed two scrolls moves once, by both. What was
    /// still to be drawn goes along.
    pub fn then(t: *Todo, next: *const Todo) void {
        const m = next.move orelse return t.redraw.addRegion(&next.redraw);
        if (t.move) |before| if (!before.area.eql(m.area)) {
            t.redraw.add(before.area);
            t.move = null;
        };
        var out = next.redraw;
        for (t.redraw.items()) |r| {
            out.addOutside(r, m.area);
            out.add(down(r.meet(m.area), m.dy).meet(m.area));
        }
        const dy = m.dy + if (t.move) |before| before.dy else 0;
        t.move = if (dy == 0 or @abs(dy) >= m.area.height()) null else .{ .area = m.area, .dy = dy };
        t.redraw = out;
    }

    /// Something is painted over the buffer after the replay (a window's cut corners and its
    /// outline, `Edges`), which a move would take along: it is drawn again where it is and where it went.
    pub fn stands(t: *Todo, edges: Edges, width: usize, height: usize) void {
        const m = t.move orelse return;
        const w: i32 = @intCast(width);
        const h: i32 = @intCast(height);
        const k = edges.corner;
        const e = edges.line;
        for ([_]i32{ 0, w - k }) |x| for ([_]i32{ 0, h - k }) |y| addStanding(&t.redraw, m, .sized(x, y, k, k), none);
        for ([_]i32{ 0, h - e }) |y| addStanding(&t.redraw, m, .sized(0, y, w, e), none);
        // Down the sides every row between the corners is alike.
        for ([_]i32{ 0, w - e }) |x| addStanding(&t.redraw, m, .sized(x, 0, e, h), .{ k, h - k });
    }
};

/// What a window's frame paints over the edges of its buffer after each replay, in device pixels.
pub const Edges = struct {
    /// The square at each corner that is cut or drawn over.
    corner: i32 = 0,
    /// The width of the line along all four sides.
    line: i32 = 0,
};

/// Rows none of which look the same.
const none = [2]i32{ 0, 0 };

fn down(r: DeviceRect, dy: i32) DeviceRect {
    if (r.isEmpty()) return .{};
    return .{ .x0 = r.x0, .y0 = r.y0 +| dy, .x1 = r.x1, .y1 = r.y1 +| dy };
}

/// What `m` spoils of something at `r` that stays where it is. Its rows `flat[0]` to `flat[1]` all
/// look the same, so a pixel there that came from there is right already.
fn addStanding(out: *Region, m: Move, r: DeviceRect, flat: [2]i32) void {
    const by: i32 = @intCast(@abs(m.dy));
    if (flat[1] - flat[0] <= by) {
        out.add(r.meet(m.area));
        out.add(down(r.meet(m.area), m.dy).meet(m.area));
        return;
    }
    // Its ends count only where they are inside: a background reaches past the area on both sides.
    const top = @max(flat[0], r.y0);
    const bottom = @min(flat[1], r.y1);
    if (top > m.area.y0) out.add((DeviceRect{ .x0 = r.x0, .y0 = r.y0 -| by, .x1 = r.x1, .y1 = top +| by }).meet(m.area));
    if (bottom < m.area.y1) out.add((DeviceRect{ .x0 = r.x0, .y0 = bottom -| by, .x1 = r.x1, .y1 = r.y1 +| by }).meet(m.area));
}

/// One command, as far as moving it goes.
pub const Mark = struct {
    /// Everything its pixels depend on but which device row it starts at.
    shape: u64,
    /// That row.
    y: i32,
    /// The pixels it can reach within its clip.
    seen: DeviceRect,
    clip: DeviceRect,
    /// The rows that look the same (none when both are equal).
    flat: [2]i32,

    fn of(l: *const List, cmd: *const list_mod.Command, scale: Scale, clip: DeviceRect) Mark {
        const bounds = list_mod.paintBounds(cmd, scale);
        var m: Mark = .{ .shape = 0, .y = 0, .seen = bounds.meet(clip), .clip = clip, .flat = none };
        if (m.seen.isEmpty()) return m;
        const hash = std.hash.Wyhash.hash;
        var h: u64 = 0x7a75_695f_7368_6674;
        // A copy that starts at row 0, in whole device pixels where its pixels follow those.
        var c = cmd.*;
        switch (c) {
            .box => |*b| if (!b.moving) {
                const at = b.rect.snap(scale);
                m.y = at.y0;
                var shaded = false;
                if (b.shadow) |sh| if (!sh.color.isClear()) {
                    shaded = true;
                    const probe: canvas.Canvas = .{ .pixels = &.{}, .width = 0, .height = 0, .stride = 0, .format = .argb8888, .scale = scale, .clip = .{} };
                    const middle = @as(f64, probe.shadowMiddle(b.rect, sh)) - @as(f64, @floatFromInt(m.y));
                    h = hash(h, std.mem.asBytes(&middle));
                    h = hash(h, std.mem.asBytes(&[_]i32{ bounds.y0 - m.y, bounds.y1 - m.y }));
                };
                if (!shaded) {
                    const s = b.style;
                    const curve: i32 = if (s.radius > 0) geom.toInt(@ceil(scale.px(s.radius))) + 1 else 0;
                    const edge = curve + if (s.border.width > 0) geom.toInt(@ceil(scale.line(s.border.width))) + 1 else 0;
                    if (s.border.bottom == null and at.y1 - at.y0 > 2 * edge) m.flat = .{ at.y0 + edge, at.y1 - edge };
                }
                b.rect.y = 0;
                b.rect.h = @floatFromInt(at.height());
            } else if (b.shadow == null and b.style.border.width == 0) {
                // A dot. Its shape is in parts of a pixel that stay exact when whole ones come off.
                const s: canvas.Shape = .between(b.rect, scale, b.style.radius, b.style.exponent);
                const top = @floor(s.cy);
                m.y = geom.toInt(top);
                b.rect.y = s.cy - top;
                b.rect.h = s.hh;
            },
            .text => |*t| if (!t.moving) {
                m.y = geom.toInt(scale.snap(t.baseline));
                t.baseline = 0;
                t.bounds.y = @floatFromInt(bounds.y0 - m.y);
                t.bounds.h = @floatFromInt(bounds.height());
            },
            .image => |*i| {
                m.y = bounds.y0;
                i.rect.y = 0;
                i.rect.h = @floatFromInt(bounds.height());
            },
            .path => |*p| {
                m.y = bounds.y0;
                // As the canvas works it out (`mapping`).
                p.rect.y = scale.px(p.rect.y) - @as(f32, @floatFromInt(m.y));
                h = hash(h, std.mem.asBytes(&bounds.height()));
            },
            // Their pattern stays on the screen when they move.
            .gradient, .dither => {},
            .clip_push, .clip_pop, .blur_region => {},
        }
        m.shape = list_mod.hashCommand(l, &c, h);
        return m;
    }
};

/// Remembers a frame's commands and finds what moved since.
pub const Shift = struct {
    gpa: std.mem.Allocator,
    last: std.ArrayList(Mark) = .empty,
    now: std.ArrayList(Mark) = .empty,
    /// The last frame's marks by their shape: the first of each chain, and after each the next one.
    first: std.ArrayList(u32) = .empty,
    next: std.ArrayList(u32) = .empty,

    const end = std.math.maxInt(u32);

    /// Memory comes from `gpa`; the first frame has nothing to compare with.
    pub fn init(gpa: std.mem.Allocator) Shift {
        return .{ .gpa = gpa };
    }

    /// Frees its memory.
    pub fn deinit(s: *Shift) void {
        s.last.deinit(s.gpa);
        s.now.deinit(s.gpa);
        s.first.deinit(s.gpa);
        s.next.deinit(s.gpa);
        s.* = undefined;
    }

    /// Forgets the last frame.
    pub fn forget(s: *Shift) void {
        s.last.clearRetainingCapacity();
    }

    /// Begins a frame of at most `n` commands. `keep` makes it the one to compare with.
    pub fn start(s: *Shift, n: usize) error{OutOfMemory}!void {
        s.now.clearRetainingCapacity();
        try s.now.ensureTotalCapacity(s.gpa, n);
    }

    /// Takes the frame's next command in, seen through `clip`.
    pub fn take(s: *Shift, l: *const List, cmd: *const list_mod.Command, scale: Scale, clip: DeviceRect) Mark {
        const m: Mark = .of(l, cmd, scale, clip);
        if (!m.seen.isEmpty()) s.now.appendAssumeCapacity(m);
        return m;
    }

    /// Makes the frame taken in the last one.
    pub fn keep(s: *Shift) void {
        std.mem.swap(std.ArrayList(Mark), &s.last, &s.now);
    }

    /// What moved between the last frame and the one taken in, and what is to be drawn within the
    /// area that moved. Null when nothing did, or when moving it would hardly save anything.
    pub fn find(s: *Shift) error{OutOfMemory}!?Todo {
        if (s.last.items.len == 0 or s.now.items.len == 0) return null;
        try s.index();
        const m = s.best() orelse return null;
        var out: Todo = .{ .move = m };
        // The rows left behind.
        const got = m.filled();
        const left: DeviceRect = if (m.dy > 0)
            .{ .x0 = m.area.x0, .y0 = m.area.y0, .x1 = m.area.x1, .y1 = got.y0 }
        else
            .{ .x0 = m.area.x0, .y0 = got.y1, .x1 = m.area.x1, .y1 = m.area.y1 };
        out.redraw.add(left);

        // Both frames in paint order: each command now is one of the last frame's, further on than
        // the one before it, or it is new. A pixel nothing below marks is covered by the same
        // commands in the same order as the one it comes from.
        const last = s.last.items;
        var from: usize = 0;
        var misses: usize = 0;
        for (s.now.items) |*n| {
            // In the rows left behind everything is drawn anyway.
            const seen = n.seen.meet(got);
            if (seen.isEmpty()) continue;
            // One that moved comes before one that stands: in a list of rows that look alike,
            // another row stood where this one is now.
            var stood: ?usize = null;
            // Those before `from` are done with, for every command after this one too.
            const chain = &s.first.items[n.shape & (s.first.items.len - 1)];
            while (chain.* != end and chain.* < from) chain.* = s.next.items[chain.*];
            var k = chain.*;
            const same: ?usize = while (k != end) : (k = s.next.items[k]) {
                const o = &last[k];
                if (o.shape != n.shape) continue;
                if (o.y + m.dy == n.y and down(o.seen, m.dy).meet(got).eql(seen)) break k;
                if (stood == null and o.y == n.y and o.seen.eql(n.seen)) stood = k;
            } else if (stood) |at| if (worthIt(last[from..at], m, seen)) at else null else null;
            const at = same orelse {
                addMiss(&out.redraw, m, seen);
                misses += 1;
                if (misses > most_misses) return null;
                continue;
            };
            for (last[from..at]) |*o| misses += gone(&out.redraw, m, o);
            if (misses > most_misses) return null;
            if (last[at].y == n.y) addStanding(&out.redraw, m, n.seen, n.flat);
            from = at + 1;
        }
        for (last[from..]) |*o| misses += gone(&out.redraw, m, o);
        if (misses > most_misses or out.work() * 5 > m.area.area() * 4) return null;
        return out;
    }

    /// Past this many commands that aren't there in both frames it isn't a scroll, and each costs a
    /// look through the region.
    const most_misses = 256;

    /// Whether something that stood is to be matched, which leaves out what was painted before it
    /// (`over`), or drawn at `seen` instead. The mark on the row under the pointer stands while
    /// the list scrolls by whole rows, but it is painted with another row now: to match it would
    /// have those rows drawn again.
    fn worthIt(over: []const Mark, m: Move, seen: DeviceRect) bool {
        const each = 2048; // what one more rectangle costs, in pixels
        var cost: u64 = 0;
        for (over) |*o| {
            const r = down(o.seen.meet(m.area), m.dy).meet(m.area);
            if (!r.isEmpty()) cost += r.area() + each;
            if (cost > seen.area() + each) return false;
        }
        return true;
    }

    fn gone(out: *Region, m: Move, o: *const Mark) usize {
        const r = down(o.seen.meet(m.area), m.dy).meet(m.area);
        if (r.isEmpty()) return 0;
        addMiss(out, m, r);
        return 1;
    }

    /// Past this many rectangles whole rows are drawn: a region that is full compares all its
    /// pairs for each one more.
    const most_apart = Region.capacity / 2;

    fn addMiss(out: *Region, m: Move, r: DeviceRect) void {
        out.add(if (out.len < most_apart) r else .{ .x0 = m.area.x0, .y0 = r.y0, .x1 = m.area.x1, .y1 = r.y1 });
    }

    fn index(s: *Shift) error{OutOfMemory}!void {
        const n = s.last.items.len;
        const slots = std.math.ceilPowerOfTwoAssert(usize, @max(16, n * 2));
        try s.first.resize(s.gpa, slots);
        try s.next.resize(s.gpa, n);
        @memset(s.first.items, end);
        // From the last one on, so that each chain goes forward.
        var i = n;
        while (i > 0) {
            i -= 1;
            const slot = &s.first.items[s.last.items[i].shape & (slots - 1)];
            s.next.items[i] = slot.*;
            slot.* = @intCast(i);
        }
    }

    /// The move most of the picture agrees on: how far, and the clip it happened in. The whole
    /// clip, though its edges may be bare: it stays the same from frame to frame, so two moves
    /// make one (`Todo.then`).
    fn best(s: *const Shift) ?Move {
        const Vote = struct { dy: i32, clip: DeviceRect, weight: u64 };
        var votes: [16]Vote = undefined;
        var count: usize = 0;
        for (s.now.items) |*n| {
            const at = s.only(n.shape) orelse continue;
            const o = &s.last.items[at];
            const dy = n.y - o.y;
            if (dy == 0 or !o.clip.eql(n.clip) or @abs(dy) >= n.clip.height()) continue;
            for (votes[0..count]) |*v| {
                if (v.dy != dy or !v.clip.eql(n.clip)) continue;
                v.weight += n.seen.area();
                break;
            } else if (count < votes.len) {
                votes[count] = .{ .dy = dy, .clip = n.clip, .weight = n.seen.area() };
                count += 1;
            }
        }
        if (count == 0) return null;
        var top = &votes[0];
        for (votes[1..count]) |*v| if (v.weight > top.weight) {
            top = v;
        };
        return .{ .area = top.clip, .dy = top.dy };
    }

    /// The one command of the last frame with this shape, or null when there are several.
    fn only(s: *const Shift, shape: u64) ?usize {
        var found: ?usize = null;
        var k = s.first.items[shape & (s.first.items.len - 1)];
        while (k != end) : (k = s.next.items[k]) if (s.last.items[k].shape == shape) {
            if (found != null) return null;
            found = k;
        };
        return found;
    }
};

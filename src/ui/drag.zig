//! Drags: what happens between a press on a `Ui.handle` and its release, kept in order with its
//! times until the view takes it.
//!
//! Pointer events come between frames, sometimes a whole drag at once. Each is noted as it comes, so
//! the speed at the release is the pointer's, not what the frames happened to see of it. Moves that
//! wait are joined into one up to the next click: only the last place matters.

const std = @import("std");
const motion = @import("motion");
const id_mod = @import("id.zig");
const event = @import("event.zig");

const Id = id_mod.Id;

/// A draggable area as the view made it this frame: `Ui.handle`.
pub const Handle = struct {
    /// Its id.
    id: Id,
    /// It is being dragged.
    held: bool,
    /// The pointer is over it, and no other control holds the press.
    hovered: bool,
};

/// One thing that happened to a drag.
pub const Drag = struct {
    /// What happened.
    phase: Phase,
    /// When, in the frames' clock. Meaningless unless `timed`.
    at: u64 = 0,
    /// The event came with its time (`Ui.inputAt`).
    timed: bool = false,
    /// Where the pointer is, logical pixels.
    x: f32 = 0,
    /// See `x`.
    y: f32 = 0,
    /// How far it has moved across since the grab.
    dx: f32 = 0,
    /// How far down.
    dy: f32 = 0,
    /// For `.release`: how fast it was going, logical pixels per second, across and down. 0 when it
    /// was held still first, or when the events came without times.
    velocity: [2]f32 = .{ 0, 0 },
    /// The modifiers held when it was grabbed.
    mods: event.Mods = .{},

    /// What can happen to a drag.
    pub const Phase = enum {
        /// Pressed. Whatever it moves stops here.
        grab,
        /// Moved, including a final change of position reported only on release.
        move,
        /// Let go.
        release,
        /// Taken away: by Escape, by the compositor, or because a build didn't ask for what had
        /// happened. Nothing was let go on purpose.
        cancel,
    };
};

/// Presses that follow each other in the same place: two are a double click, and the fourth is a first one again.
pub const Clicks = struct {
    /// 1 to 3; 0 before any.
    count: u8 = 0,
    /// When and where the last one went down.
    at: u64 = 0,
    from: [2]f32 = .{ 0, 0 },

    /// So close to each other in time and place they belong together: what GTK and Qt take.
    pub const near_ns: u64 = 400 * std.time.ns_per_ms;
    /// See `near_ns`: logical pixels, across and down.
    pub const near_px: f32 = 5;

    /// With one more, a `.grab`. With Shift it is always a first one: it picks up to there.
    pub fn with(c: Clicks, d: *const Drag) Clicks {
        const again = d.timed and c.count > 0 and !d.mods.shift and d.at -| c.at <= near_ns and
            @abs(d.x - c.from[0]) <= near_px and @abs(d.y - c.from[1]) <= near_px;
        return .{ .count = if (again) c.count % 3 + 1 else 1, .at = d.at, .from = .{ d.x, d.y } };
    }
};

/// The drag going on in a window, and what the view hasn't taken yet.
pub const Drags = struct {
    id: Id = 0,
    /// A drag is going on.
    held: bool = false,
    start: [2]f32 = .{ 0, 0 },
    last: [2]f32 = .{ 0, 0 },
    across: motion.Grip = .{},
    down: motion.Grip = .{},
    queue: [capacity]Waiting = undefined,
    len: usize = 0,
    /// The drag the view is in the middle of: it took a part of it, and not yet the end.
    open: ?Open = null,
    /// Drags the view was in the middle of when what waited of them was thrown away (`skip`). Each ends
    /// with a `.cancel` once the view asks again.
    owed: [4]Open = undefined,
    owed_len: usize = 0,
    /// Incremented by Ui for each queued click, even if its time is shared or unknown.
    last_click: u64 = 0,
    /// The modifiers held at the last grab.
    mods: event.Mods = .{},

    /// How many things can wait. Five whole drags between two frames; after that the oldest go.
    pub const capacity = 16;

    const Open = struct { id: Id, start: [2]f32 };

    const Waiting = struct { id: Id, after_click: u64, drag: Drag };

    /// A press on the handle `id`.
    pub fn grab(d: *Drags, id: Id, x: f32, y: f32, at: ?u64) void {
        d.id = id;
        d.held = true;
        d.start = .{ x, y };
        d.across.reset();
        d.down.reset();
        d.push(.grab, x, y, at, .{ 0, 0 });
    }

    /// True if the position changed during a drag. An adapter may repeat the position
    /// with a button event. That isn't a new sample of the pointer's speed.
    pub fn move(d: *Drags, x: f32, y: f32, at: ?u64) bool {
        if (!d.held or !isPlace(x, y) or (x == d.last[0] and y == d.last[1])) return false;
        d.push(.move, x, y, at, .{ 0, 0 });
        return true;
    }

    /// An app's own loop can send anything; a view that places things by it would lose them.
    fn isPlace(x: f32, y: f32) bool {
        return std.math.isFinite(x) and std.math.isFinite(y);
    }

    /// The press was let go; true if it was a drag's.
    pub fn release(d: *Drags, x: f32, y: f32, at: ?u64) bool {
        if (!d.held) return false;
        // Some adapters deliver the final position only with the button up.
        // Let the view move there before it starts a fling.
        _ = d.move(x, y, at);
        d.held = false;
        d.push(.release, d.last[0], d.last[1], at, if (at) |t| .{ d.across.velocity(t), d.down.velocity(t) } else .{ 0, 0 });
        return true;
    }

    /// The drag was taken away.
    pub fn cancel(d: *Drags, at: ?u64) void {
        if (!d.held) return;
        d.held = false;
        d.push(.cancel, d.start[0], d.start[1], at, .{ 0, 0 });
    }

    /// The view didn't ask for what waits of `id`: it is thrown away, so that it holds nothing up, and
    /// the drag is over. True if the view was in the middle of it: then it is told, by a `.cancel`,
    /// whenever it asks again.
    pub fn skip(d: *Drags, id: Id) bool {
        d.throwAway(id);
        const o = d.open orelse return false;
        if (o.id != id) return false;
        d.open = null;
        if (d.owed_len == d.owed.len) d.settle(0);
        d.owed[d.owed_len] = o;
        d.owed_len += 1;
        return true;
    }

    /// Whether `id` has a `.cancel` coming from `skip`.
    pub fn owes(d: *const Drags, id: Id) bool {
        for (d.owed[0..d.owed_len]) |o| if (o.id == id) return true;
        return false;
    }

    fn settle(d: *Drags, i: usize) void {
        d.owed_len -= 1;
        @memmove(d.owed[i..d.owed_len], d.owed[i + 1 ..][0 .. d.owed_len - i]);
    }

    /// The handle `id` is gone: so is its drag.
    pub fn drop(d: *Drags, id: Id) void {
        d.throwAway(id);
        if (d.open) |o| if (o.id == id) {
            d.open = null;
        };
        for (d.owed[0..d.owed_len], 0..) |o, i| if (o.id == id) {
            d.settle(i);
            break;
        };
    }

    /// Everything that waits of `id` goes, and the drag, if it is this one's.
    fn throwAway(d: *Drags, id: Id) void {
        if (d.id == id) d.held = false;
        var kept: usize = 0;
        for (d.queue[0..d.len]) |w| if (w.id != id) {
            d.queue[kept] = w;
            kept += 1;
        };
        d.len = kept;
    }

    /// Whether anything waits to be taken.
    pub fn waiting(d: *const Drags) bool {
        return d.len > 0;
    }

    /// Takes the oldest thing that happened to `id`.
    pub fn next(d: *Drags, id: Id) ?Drag {
        for (d.owed[0..d.owed_len], 0..) |o, i| if (o.id == id) {
            d.settle(i);
            return .{ .phase = .cancel, .x = o.start[0], .y = o.start[1] };
        };
        if (d.len == 0 or d.queue[0].id != id) return null;
        const first = d.queue[0].drag;
        d.remove(0);
        d.open = switch (first.phase) {
            .grab, .move => .{ .id = id, .start = .{ first.x - first.dx, first.y - first.dy } },
            .release, .cancel => null,
        };
        return first;
    }

    fn remove(d: *Drags, i: usize) void {
        d.len -= 1;
        @memmove(d.queue[i..d.len], d.queue[i + 1 ..][0 .. d.len - i]);
    }

    fn note(d: *Drags, x: f32, y: f32, at: ?u64) void {
        d.last = .{ x, y };
        const t = at orelse return;
        d.across.add(t, x);
        d.down.add(t, y);
    }

    fn push(d: *Drags, phase: Drag.Phase, x: f32, y: f32, at: ?u64, velocity: [2]f32) void {
        if (phase == .grab or phase == .move) d.note(x, y, at);
        const w: Waiting = .{ .id = d.id, .after_click = d.last_click, .drag = .{
            .phase = phase,
            .at = at orelse 0,
            .timed = at != null,
            .x = x,
            .y = y,
            .dx = x - d.start[0],
            .dy = y - d.start[1],
            .velocity = velocity,
            .mods = d.mods,
        } };
        if (phase == .move and d.len > 0) {
            const last = &d.queue[d.len - 1];
            if (last.id == d.id and last.drag.phase == .move and last.after_click == d.last_click) {
                last.* = w;
                return;
            }
        }
        if (d.len == capacity) d.remove(0);
        d.queue[d.len] = w;
        d.len += 1;
    }
};

test "a drag is told in order, its moves joined, with the speed it was let go at" {
    const t = std.testing;
    const ms = std.time.ns_per_ms;
    var d: Drags = .{};
    try t.expect(!d.move(1, 1, 0) and !d.release(1, 1, 0));
    d.grab(7, 100, 50, 0);
    for (1..6) |i| try t.expect(d.move(100 + @as(f32, @floatFromInt(i)) * 8, 50, i * 8 * ms));
    try t.expect(d.release(140, 50, 40 * ms)); // where the last move was
    try t.expect(d.next(8) == null);
    try t.expectEqual(Drag.Phase.grab, d.next(7).?.phase);
    const moved = d.next(7).?;
    try t.expectEqual(Drag.Phase.move, moved.phase);
    try t.expectEqual(@as(f32, 40), moved.dx);
    const gone = d.next(7).?;
    try t.expectEqual(Drag.Phase.release, gone.phase);
    try t.expectApproxEqRel(@as(f32, 1000), gone.velocity[0], 0.02);
    try t.expectEqual(@as(f32, 0), gone.velocity[1]);
    try t.expect(d.next(7) == null and !d.waiting());
}

test "a release can be the first move, and a stationary release adds no move" {
    const t = std.testing;
    for ([_]?u64{ null, 123 }) |at| {
        var d: Drags = .{};
        d.grab(7, 8, 5, at);
        _ = d.next(7);
        try t.expect(d.release(8, 13, at));
        const m = d.next(7).?;
        try t.expectEqual(Drag.Phase.move, m.phase);
        try t.expectEqual(@as(f32, 8), m.dy);
        try t.expectEqual(at != null, m.timed);
        try t.expectEqual(Drag.Phase.release, d.next(7).?.phase);
        d.grab(7, 1, 1, at);
        _ = d.next(7);
        try t.expect(d.release(1, 1, at));
        try t.expectEqual(Drag.Phase.release, d.next(7).?.phase);
        try t.expect(!d.waiting());
    }
}

test "a drag held still flings nothing; one without times has no speed; a handle that goes takes its drag" {
    const t = std.testing;
    const ms = std.time.ns_per_ms;
    var d: Drags = .{};
    d.grab(7, 0, 0, 0);
    _ = d.move(50, 0, 8 * ms);
    try t.expect(!d.move(50, 0, 100 * ms));
    _ = d.release(50, 0, 100 * ms);
    _ = d.next(7);
    _ = d.next(7);
    try t.expectEqual([2]f32{ 0, 0 }, d.next(7).?.velocity);
    d.grab(7, 0, 0, null);
    _ = d.move(50, 0, null);
    _ = d.release(90, 0, null);
    _ = d.next(7);
    try t.expectEqual(@as(f32, 90), d.next(7).?.dx);
    const last = d.next(7).?;
    try t.expect(!last.timed and last.velocity[0] == 0 and last.dx == 90);
    d.grab(7, 0, 0, 0);
    d.drop(7);
    try t.expect(!d.waiting() and !d.move(1, 1, 1));
    // More than fits: the oldest go, the newest stay.
    for (0..20) |_| {
        d.grab(7, 0, 0, 0);
        d.cancel(0);
    }
    try t.expectEqual(Drags.capacity, d.len);
    try t.expectEqual(Drag.Phase.cancel, d.queue[d.len - 1].drag.phase);
}

test "a place that is no number moves nothing, and a release there is where the last move was" {
    const t = std.testing;
    for ([_]f32{ std.math.nan(f32), std.math.inf(f32) }) |odd| {
        var d: Drags = .{};
        d.grab(7, 10, 10, 0);
        _ = d.next(7);
        try t.expect(!d.move(odd, 20, 1) and !d.move(20, odd, 2));
        try t.expect(d.move(20, 10, 3));
        try t.expect(d.release(odd, odd, 4));
        try t.expectEqual(10, d.next(7).?.dx);
        const gone = d.next(7).?;
        try t.expectEqual(Drag.Phase.release, gone.phase);
        try t.expectEqual([2]f32{ 10, 0 }, .{ gone.dx, gone.dy });
    }
}

test "a drag the view stops asking about ends with a cancel, once it asks again" {
    const t = std.testing;
    var d: Drags = .{};
    // The view never took any of it: nothing to tell.
    d.grab(7, 10, 20, 0);
    try t.expect(!d.skip(7));
    try t.expect(!d.owes(7) and !d.move(1, 1, 1));
    // It took the grab, and then didn't ask about a move.
    d.grab(7, 10, 20, 0);
    try t.expectEqual(Drag.Phase.grab, d.next(7).?.phase);
    try t.expect(d.move(15, 20, 1));
    try t.expect(d.skip(7));
    // Nothing waits, and the rest of the drag goes nowhere.
    try t.expect(!d.waiting() and !d.move(30, 20, 2) and !d.release(30, 20, 3));
    try t.expect(d.owes(7) and d.next(8) == null);
    // Taken hold of again, and not asked about that either: the first one's end still comes.
    d.grab(7, 40, 50, 4);
    try t.expect(!d.skip(7) and d.owes(7));
    // Taken hold of again first: the old drag ends before the new one begins.
    d.grab(7, 40, 50, 4);
    const end = d.next(7).?;
    try t.expectEqual(Drag{ .phase = .cancel, .x = 10, .y = 20 }, end);
    try t.expectEqual(Drag.Phase.grab, d.next(7).?.phase);
    // Its end taken, only a drag the view knows nothing of is left out.
    _ = d.release(40, 50, 5);
    try t.expectEqual(Drag.Phase.release, d.next(7).?.phase);
    d.grab(7, 0, 0, 6);
    try t.expect(!d.skip(7) and !d.owes(7));
    // A handle that goes takes this with it, and of more than fit the oldest go.
    for (1..7) |id| {
        d.grab(id, 0, 0, 0);
        _ = d.next(id);
        d.cancel(0);
        try t.expect(d.skip(id));
    }
    try t.expect(!d.owes(1) and !d.owes(2) and d.owes(3) and d.owes(6));
    d.drop(4);
    try t.expect(d.owes(3) and !d.owes(4) and d.owes(5));
}

//! `Grip`: how fast a finger or pointer was moving when it let go, so a fling starts at that speed.
//!
//! From Tempo's `motion.zig` (zroid-tools, c0e74d55e277, MIT, same author), which follows Android's
//! `VelocityTracker` impulse strategy: the speed whose energy matches the work the finger did over the
//! last 100 ms. It jitters less at the release than a least-squares fit. Added here: a move that comes
//! at the same time as the last one replaces it, and one from before it is left out.

const std = @import("std");
const time = @import("time.zig");

/// The last moves of a drag along one axis. Fixed size; `.{}` is empty.
pub const Grip = struct {
    times: [capacity]u64 = undefined,
    places: [capacity]f32 = undefined,
    /// How many moves it holds.
    len: usize = 0,
    /// Where the next one goes.
    head: usize = 0,

    /// How many moves it remembers: 100 ms of a 200 Hz pointer. A faster one is cut shorter.
    pub const capacity = 20;
    /// Only moves this recent count, ns.
    pub const window: u64 = 100 * std.time.ns_per_ms;
    /// Held still for longer than this, ns, it flings nothing.
    pub const still: u64 = 40 * std.time.ns_per_ms;

    /// Forgets the drag.
    pub fn reset(g: *Grip) void {
        g.len = 0;
        g.head = 0;
    }

    /// The drag is at `place` at `at`. A place that is not a finite number is left out.
    pub fn add(g: *Grip, at: u64, place: f32) void {
        if (!time.usable(place)) return;
        if (g.len > 0) {
            const last = (g.head + capacity - 1) % capacity;
            if (at < g.times[last]) return;
            if (at == g.times[last]) {
                g.places[last] = place;
                return;
            }
        }
        g.times[g.head] = at;
        g.places[g.head] = place;
        g.head = (g.head + 1) % capacity;
        g.len = @min(g.len + 1, capacity);
    }

    /// Its velocity at `now`, per second: 0 once it has been held still, or with fewer than two moves.
    pub fn velocity(g: *const Grip, now: u64) f32 {
        if (g.len < 2) return 0;
        const newest = g.times[(g.head + capacity - 1) % capacity];
        if (now -| newest > still) return 0;
        var work: f64 = 0;
        var before: ?usize = null;
        var steps: usize = 0;
        for (0..g.len) |i| {
            const k = (g.head + capacity - g.len + i) % capacity;
            if (newest - g.times[k] > window) continue;
            defer before = k;
            const b = before orelse continue;
            const speed = (@as(f64, g.places[k]) - g.places[b]) / time.seconds(g.times[b], g.times[k]);
            work += (speed - fromWork(work)) * @abs(speed);
            steps += 1;
            if (steps == 1) work *= 0.5;
        }
        return time.narrow(fromWork(work));
    }

    /// The speed a unit mass has after `work`.
    fn fromWork(work: f64) f64 {
        return std.math.copysign(@sqrt(2 * @abs(work)), work);
    }
};

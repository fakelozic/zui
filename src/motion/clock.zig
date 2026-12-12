//! `Clock`: a timeline's own time, which can be paused, moved and run at another speed.
//!
//! It holds no timer and reads no clock. Every call takes the real time `now`, and the timeline's
//! time is worked out from the last change. Sample a `Timeline` or `Keyframes` at `clock.at(now)`
//! (with origin 0), and turn what they ask for into real time with `clock.wake`.

const std = @import("std");
const time = @import("time.zig");

const Error = time.Error;
const Next = time.Next;

/// A timeline's own time. `.{}` is paused at 0.
pub const Clock = struct {
    /// Running, or paused.
    playing: bool = false,
    /// How many timeline seconds pass in one real second.
    rate: f64 = 1,
    /// The timeline's time at `since`.
    base: u64 = 0,
    /// The real time of the last change.
    since: u64 = 0,

    /// The fastest rate taken.
    pub const max_rate: f64 = 1000;

    /// A clock that has run from 0 since `now`.
    pub fn started(now: u64) Clock {
        return .{ .playing = true, .since = now };
    }

    /// The timeline's time at the real time `now`. Before the last change it is what it was then.
    pub fn at(c: Clock, now: u64) u64 {
        if (!c.playing or now <= c.since) return c.base;
        const gone = now - c.since;
        if (c.rate == 1) return c.base +| gone; // exact, however long it has run
        const local = @floor(@as(f64, @floatFromInt(gone)) * c.rate);
        return c.base +| (if (local >= 0x1p64) std.math.maxInt(u64) else @as(u64, @intFromFloat(local)));
    }

    /// Runs on from where it stands. Nothing if it already runs.
    pub fn play(c: *Clock, now: u64) void {
        if (c.playing) return;
        c.since = @max(now, c.since);
        c.playing = true;
    }

    /// Stops where it is at `now`.
    pub fn pause(c: *Clock, now: u64) void {
        c.hold(now);
        c.playing = false;
    }

    /// Goes to the timeline time `to`, running or paused as it was.
    pub fn seek(c: *Clock, to: u64, now: u64) void {
        c.since = @max(now, c.since);
        c.base = to;
    }

    /// Runs at `rate` from `now` on, without a jump. Use `pause` to stop.
    pub fn setRate(c: *Clock, rate: f64, now: u64) Error!void {
        if (!(rate > 0 and rate <= max_rate)) return error.BadRate;
        c.hold(now);
        c.rate = rate;
    }

    /// What a timeline asks for, in real time: while paused, nothing. At a deadline's real time the
    /// timeline has reached it (`at` gives it or later), to within a few ns.
    pub fn wake(c: Clock, next: Next) Next {
        if (!c.playing) return .rest;
        const due = next.deadline() orelse return next;
        if (due <= c.base) return .{ .at = c.since };
        if (c.rate == 1) return .{ .at = c.since +| (due - c.base) };
        const real = @ceil(@as(f64, @floatFromInt(due - c.base)) / c.rate);
        var t = c.since +| (if (real >= 0x1p64) std.math.maxInt(u64) else @as(u64, @intFromFloat(real)));
        // The division can round to just before it: step over that, by what an f64 can tell apart.
        while (c.at(t) < due and t < std.math.maxInt(u64)) t +|= @max(1, (t - c.since) >> 50);
        return .{ .at = t };
    }

    fn hold(c: *Clock, now: u64) void {
        c.base = c.at(now);
        c.since = @max(now, c.since);
    }
};

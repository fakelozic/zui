//! Motion whose whole course is known when it starts: `Part`s (a start, a length and a curve),
//! `Timeline`s of them, and `Keyframes`.
//!
//! All of it is plain borrowed data. Nothing here knows whether it runs: every sample gets the time
//! it started, `origin`, and the time asked for, `now`. Give a `Clock`'s time and 0, or the real
//! time of the event and of the frame.
//!
//! Between parts, and while a keyframe holds, a sample says until when nothing changes
//! (`Next.at`), so the app can sleep through the gap.
//!
//! **Starting a spring from a timeline.** A spring has no fixed length, so it isn't a part. Give it
//! the time of the moment that starts it, when a frame finds that moment has passed:
//!
//! ```zig
//! if (now >= origin +| pop.start) try badge.to(1, origin +| pop.start);
//! ```
//!
//! It is the same target every frame after, which changes nothing, and a late frame shows the spring
//! already on its way.

const std = @import("std");
const time = @import("time.zig");
const curve_mod = @import("curve.zig");

const Error = time.Error;
const Next = time.Next;
const Sample = time.Sample;
const Curve = curve_mod.Curve;

/// One piece of a timeline: it goes from 0 to 1 between its start and its end. Times are from the
/// timeline's beginning, in ns. Build the next one from the last: `after`, `with`, `overlap`,
/// `stagger`.
pub const Part = struct {
    /// When it starts.
    start: u64 = 0,
    /// How long it takes. 0 is a step.
    length: u64,
    /// How it gets there.
    curve: Curve = .ease_out,

    /// When it ends (saturating; `Timeline.init` refuses one that would).
    pub fn end(p: Part) u64 {
        return p.start +| p.length;
    }

    /// A part of `length` that starts `gap` after this one ends.
    pub fn after(p: Part, gap: u64, length: u64) Part {
        return .{ .start = p.end() +| gap, .length = length, .curve = p.curve };
    }

    /// A part of `length` that starts with this one.
    pub fn with(p: Part, length: u64) Part {
        return .{ .start = p.start, .length = length, .curve = p.curve };
    }

    /// A part of `length` that starts `by` before this one ends, but not before this one starts.
    pub fn overlap(p: Part, by: u64, length: u64) Part {
        return .{ .start = @max(p.end() -| by, p.start), .length = length, .curve = p.curve };
    }

    /// The same part for item `i` of a row, each starting `step` after the one before.
    pub fn stagger(p: Part, i: usize, step: u64) Part {
        return .{ .start = p.start +| (@as(u64, i) *| step), .length = p.length, .curve = p.curve };
    }

    /// How far it has got at `now`, 0 to 1, when the timeline started at `origin`. Exactly 0 before
    /// it starts and exactly 1 from its end on.
    pub fn sample(p: Part, origin: u64, now: u64) Sample {
        const begin = origin +| p.start;
        if (now < begin) return .{ .value = 0, .next = .{ .at = begin } };
        const gone = now - begin;
        if (gone >= p.length) return .{ .value = 1 };
        if (p.curve == .hold) return .{ .value = 0, .next = .{ .at = begin +| p.length } };
        const whole = time.seconds(0, p.length);
        const t = time.seconds(begin, now) / whole;
        return .{ .value = time.narrow(p.curve.at(t)), .velocity = time.narrow(p.curve.slope(t) / whole), .next = .frame };
    }
};

/// When the round that runs at `now` began, for what comes round again every `every` ns since `origin`: a spinner, light that runs over an
/// empty place. Give it to parts and keyframes as their origin. Before `origin` it is `origin`, and 0 ns make one round that never ends.
///
/// A round that has come to rest needs a picture again when the next one begins, at `round(...) +| every`.
pub fn round(origin: u64, every: u64, now: u64) u64 {
    if (every == 0 or now <= origin) return origin;
    return now - (now - origin) % every;
}

/// Parts that belong together: checked once, then asked as one whether anything still moves. The
/// parts are borrowed and must outlive it.
pub const Timeline = struct {
    /// Its parts, in any order.
    parts: []const Part,
    /// When the last one ends, from the beginning.
    length: u64,

    /// Checks `parts`: at least one (`Empty`), and none ending past the last time there is
    /// (`TooLong`).
    pub fn init(parts: []const Part) Error!Timeline {
        if (parts.len == 0) return error.Empty;
        var length: u64 = 0;
        for (parts) |p| length = @max(length, std.math.add(u64, p.start, p.length) catch return error.TooLong);
        return .{ .parts = parts, .length = length };
    }

    /// Part `i` at `now`, when the timeline started at `origin`.
    pub fn sample(t: Timeline, i: usize, origin: u64, now: u64) Sample {
        return t.parts[i].sample(origin, now);
    }

    /// What the whole timeline needs after `now`: a frame while any part moves, else the next part's
    /// start, else nothing.
    pub fn next(t: Timeline, origin: u64, now: u64) Next {
        var n: Next = .rest;
        for (t.parts) |p| {
            n = n.sooner(p.sample(origin, now).next);
            if (n == .frame) break;
        }
        return n;
    }

    /// Whether every part has ended.
    pub fn done(t: Timeline, origin: u64, now: u64) bool {
        return now >= origin +| t.length;
    }
};

/// A value at a time, and how it got there from the one before.
pub const Key = struct {
    /// When, from the beginning, ns.
    at: u64,
    /// The value it has then.
    value: f32,
    /// How it comes here from the key before. `.hold` keeps the old value until `at`, then jumps.
    /// The first key's isn't used.
    curve: Curve = .ease_in_out,
};

/// A value through a row of keys. The keys are borrowed and must outlive it.
pub const Keyframes = struct {
    /// In strictly rising order of time.
    keys: []const Key,

    /// Checks `keys`: at least one (`Empty`), each later than the one before (`BadOrder`), every
    /// value usable (`BadValue`).
    pub fn init(keys: []const Key) Error!Keyframes {
        if (keys.len == 0) return error.Empty;
        for (keys, 0..) |k, i| {
            if (!time.usable(k.value)) return error.BadValue;
            if (i > 0 and k.at <= keys[i - 1].at) return error.BadOrder;
        }
        return .{ .keys = keys };
    }

    /// When the last key is.
    pub fn length(k: Keyframes) u64 {
        return k.keys[k.keys.len - 1].at;
    }

    /// The value at `now`, when the track started at `origin`: the first key's value before it, the
    /// last one's after it. On a key it is exactly that key's value.
    pub fn sample(k: Keyframes, origin: u64, now: u64) Sample {
        const local = now -| origin;
        // The key it is heading for: the first one later than now.
        var lo: usize = 0;
        var hi: usize = k.keys.len;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            if (now >= origin and k.keys[mid].at <= local) lo = mid + 1 else hi = mid;
        }
        if (lo == k.keys.len) return .{ .value = k.keys[lo - 1].value };
        if (lo == 0) return .{ .value = k.keys[0].value, .next = k.changes(1, origin) };
        const from = k.keys[lo - 1];
        const to = k.keys[lo];
        if (from.value == to.value or to.curve == .hold) return .{ .value = from.value, .next = k.changes(lo, origin) };
        const whole = time.seconds(from.at, to.at);
        const t = time.seconds(from.at, local) / whole;
        const way = @as(f64, to.value) - from.value;
        return .{
            .value = time.narrow(from.value + way * to.curve.at(t)),
            .velocity = time.narrow(way * to.curve.slope(t) / whole),
            .next = .frame,
        };
    }

    /// When the value next changes, with nothing changing before key `i`'s segment.
    fn changes(k: Keyframes, i: usize, origin: u64) Next {
        for (@max(i, 1)..k.keys.len) |n| {
            if (k.keys[n].value == k.keys[n - 1].value) continue;
            return .{ .at = origin +| (if (k.keys[n].curve == .hold) k.keys[n].at else k.keys[n - 1].at) };
        }
        return .rest;
    }
};

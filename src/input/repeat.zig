//! Key repeat: Wayland leaves it to the client. The compositor says the delay and the rate
//! (`wl_keyboard.repeat_info`, v4); the app holds one repeating key at a time and fires it at
//! the times this says. All times are monotonic nanoseconds passed in, so tests use exact
//! times, not sleeps.
//!
//! **Who repeats.** From `wl_keyboard` v10 a compositor may repeat keys itself: it then sends
//! `repeat_info` with a rate of 0 and later `key` events in the "repeated" state. A rate of 0
//! stops client repeat, and a "repeated" key marks the compositor as the one repeating, so a
//! key is never repeated twice.
//!
//! **Timing.** The first repeat comes `delay` after the press, then one every `1 s / rate`.
//! Each repeat is scheduled from the last one's due time, so a punctual app keeps the exact
//! rhythm; an app that wakes late gets one repeat, not a burst, and the rhythm restarts from
//! then (lull, ryos and tape all rescheduled from "now").
//!
//! From lull's `repeatDue`, ryos's `Keyboard.repeat`/`untilRepeat` (rate and delay clamped; here
//! to the top of KDE's settings) and
//! tape's `repeatNow` (rate 0 stops a held repeat).

const std = @import("std");

/// The rate without `repeat_info` (a keyboard older than v4): 25 a second, as lull and ryos.
pub const default_rate: u32 = 25;
/// The delay without `repeat_info`: 600 ms, as lull and ryos.
pub const default_delay_ms: u32 = 600;
/// The fastest rate taken, in repeats a second; faster ones are clamped (a broken compositor
/// can't flood the app). The top of KDE's keyboard settings (plasma-desktop
/// `kcms/keyboard/ui/main.qml`: 0.2 to 200 a second), so no rate a person chose there is cut.
pub const max_rate: u32 = 200;
/// The longest delay taken, in ms: the top of KDE's settings (100 to 5000 ms), and ryos's limit.
pub const max_delay_ms: u32 = 5000;

/// The repeat timer for one keyboard.
pub const Repeat = struct {
    /// Repeats a second; 0: no repeat.
    rate: u32 = default_rate,
    /// Milliseconds from the press to the first repeat.
    delay_ms: u32 = default_delay_ms,
    /// The compositor repeats keys itself (it sent a key in the v10 "repeated" state).
    by_compositor: bool = false,
    /// The repeating key's evdev code, if one is held.
    code: ?u32 = null,
    /// The serial of its press.
    serial: u32 = 0,
    /// When it next fires (monotonic ns).
    next: u64 = 0,

    /// Takes a `repeat_info`. Negative values are illegal; they count as 0. A rate of 0 stops
    /// any repeat and turns it off; a rate above 0 hands repeating back to the client.
    pub fn setInfo(r: *Repeat, rate: i32, delay_ms: i32) void {
        r.rate = @intCast(std.math.clamp(rate, 0, @as(i32, max_rate)));
        r.delay_ms = @intCast(std.math.clamp(delay_ms, 0, @as(i32, max_delay_ms)));
        if (r.rate == 0) r.stop() else r.by_compositor = false;
    }

    /// The compositor sent a "repeated" key: it repeats from now on, and so client repeat stops.
    pub fn compositorRepeats(r: *Repeat) void {
        r.by_compositor = true;
        r.stop();
    }

    /// Key `code` was pressed at `now` and repeats: it becomes the repeating key (replacing any
    /// other). Nothing happens while repeat is off or the compositor repeats.
    pub fn start(r: *Repeat, code: u32, serial: u32, now: u64) void {
        if (r.rate == 0 or r.by_compositor) return r.stop();
        r.code = code;
        r.serial = serial;
        r.next = now +| @as(u64, r.delay_ms) * std.time.ns_per_ms;
    }

    /// Stops the repeat, whichever key it was.
    pub fn stop(r: *Repeat) void {
        r.code = null;
    }

    /// Key `code` was released: its repeat stops (another key's goes on).
    pub fn released(r: *Repeat, code: u32) void {
        if (r.code == code) r.stop();
    }

    /// The time between repeats, in ns.
    pub fn interval(r: *const Repeat) u64 {
        return std.time.ns_per_s / @max(r.rate, 1);
    }

    /// When the next repeat is due, or null when no key repeats: give it to `Loop.wakeAt`.
    pub fn deadline(r: *const Repeat) ?u64 {
        return if (r.code != null) r.next else null;
    }

    /// The key to repeat if one is due at `now`, scheduling the one after; null otherwise.
    pub fn due(r: *Repeat, now: u64) ?u32 {
        const code = r.code orelse return null;
        if (now < r.next) return null;
        r.next +|= r.interval();
        // Woken late: one repeat now, then the rhythm again from here (no burst).
        if (r.next <= now) r.next = now +| r.interval();
        return code;
    }
};

const ms = std.time.ns_per_ms;

test "a held key repeats after the delay, then at the rate, until released" {
    var r: Repeat = .{};
    r.setInfo(25, 600);
    r.start(30, 7, 1000 * ms);
    try std.testing.expectEqual(@as(?u64, 1600 * ms), r.deadline());
    try std.testing.expectEqual(@as(?u32, null), r.due(1599 * ms));
    try std.testing.expectEqual(@as(?u32, 30), r.due(1600 * ms));
    try std.testing.expectEqual(@as(?u64, 1640 * ms), r.deadline());
    try std.testing.expectEqual(@as(?u32, null), r.due(1639 * ms));
    // Punctual wakes keep the exact rhythm even when each is a little late.
    try std.testing.expectEqual(@as(?u32, 30), r.due(1641 * ms));
    try std.testing.expectEqual(@as(?u64, 1680 * ms), r.deadline());
    try std.testing.expectEqual(@as(u32, 7), r.serial);
    r.released(31); // another key's release changes nothing
    try std.testing.expect(r.deadline() != null);
    r.released(30);
    try std.testing.expectEqual(@as(?u64, null), r.deadline());
    try std.testing.expectEqual(@as(?u32, null), r.due(5000 * ms));
}

test "an app woken late gets one repeat, not a burst" {
    var r: Repeat = .{};
    r.setInfo(50, 200);
    r.start(30, 1, 0);
    try std.testing.expectEqual(@as(?u32, 30), r.due(5000 * ms));
    try std.testing.expectEqual(@as(?u32, null), r.due(5000 * ms));
    try std.testing.expectEqual(@as(?u64, 5020 * ms), r.deadline());
}

test "rate 0 turns repeat off; a compositor that repeats itself is never doubled" {
    var r: Repeat = .{};
    r.start(30, 1, 0);
    r.setInfo(0, 500);
    try std.testing.expectEqual(@as(?u64, null), r.deadline());
    r.start(30, 2, 0);
    try std.testing.expectEqual(@as(?u64, null), r.deadline());
    // A v10 compositor: rate 0, then "repeated" keys of its own.
    r.setInfo(25, 600);
    r.start(30, 3, 0);
    r.compositorRepeats();
    try std.testing.expect(r.by_compositor);
    try std.testing.expectEqual(@as(?u64, null), r.deadline());
    r.start(31, 4, 0);
    try std.testing.expectEqual(@as(?u64, null), r.deadline());
    // A new non-zero rate hands repeating back.
    r.setInfo(30, 100);
    try std.testing.expect(!r.by_compositor);
    r.start(31, 5, 0);
    try std.testing.expectEqual(@as(?u64, 100 * ms), r.deadline());
}

test "illegal and extreme repeat_info values are clamped" {
    var r: Repeat = .{};
    r.setInfo(-5, -1);
    try std.testing.expectEqual(@as(u32, 0), r.rate);
    try std.testing.expectEqual(@as(u32, 0), r.delay_ms);
    r.setInfo(std.math.maxInt(i32), std.math.maxInt(i32));
    try std.testing.expectEqual(@as(u32, 200), r.rate);
    try std.testing.expectEqual(@as(u32, 5000), r.delay_ms);
    try std.testing.expectEqual(@as(u64, 5 * ms), r.interval());
    // The top of KDE's settings passes unchanged; past it is clamped.
    r.setInfo(200, 5000);
    try std.testing.expectEqual(@as(u32, 200), r.rate);
    try std.testing.expectEqual(@as(u32, 5000), r.delay_ms);
    r.setInfo(201, 5001);
    try std.testing.expectEqual(@as(u32, 200), r.rate);
    try std.testing.expectEqual(@as(u32, 5000), r.delay_ms);
    // A press near the end of time doesn't overflow.
    r.start(30, 1, std.math.maxInt(u64) - 1);
    try std.testing.expectEqual(@as(?u64, std.math.maxInt(u64)), r.deadline());
    try std.testing.expectEqual(@as(?u32, 30), r.due(std.math.maxInt(u64)));
    // A second key replaces the first.
    r.start(31, 2, 0);
    try std.testing.expectEqual(@as(?u32, 31), r.code);
    r.stop();
    try std.testing.expectEqual(@as(?u32, null), r.code);
}

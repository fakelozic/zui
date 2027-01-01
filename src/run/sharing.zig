//! How many threads paint a window: one, and more only while one comes too late.
//!
//! One is the rule: it needs the least memory, and for small changes it is done at once. But a processor lowers its clock while little is
//! asked of it, down to a fifth, and then a window painted whole takes five times as long. At 120 pictures a second such a picture comes
//! too late. Then the app waits for the next beat, asks even less of the processor, and the clock stays where it is: the window sticks at
//! half the rate. Shared, the picture is done in time at that clock too, for nearly the same work.
//!
//! So: after a large picture that took longer than there was time for, one thread more paints the next ones, until there were none for
//! a second.

const std = @import("std");
const draw = @import("draw");

/// Decides it for one window. `.{}` is one that has painted nothing yet.
///
/// ```zig
/// app.crew.most = app.sharing.threads(frame.redraw.area(), start);
/// zui.draw.replay(&canvas, &list, frame.redraw.items(), .{ .text = words, .helpers = .of(&app.crew) });
/// app.sharing.painted(frame.redraw.area(), start, zui.os.sys.monoNs(), surface.beat());
/// ```
pub const Sharing = struct {
    /// So many paint the next large picture.
    count: u8 = 1,
    /// When the last large one was done.
    last: u64 = 0,

    const ms = std.time.ns_per_ms;
    /// What the desktop needs of each beat to take a window of `pixels`, to make a picture of its own, and for the two to hear of each
    /// other. ryo-cage at 120 Hz: a window of 1920 × 1080 painted in 3.7 ms was in time, one in 4.4 ms never. At 60 Hz: one of
    /// 3840 × 2160 in 7.4 ms was in time, one in 8.0 ms not (2027-01-01).
    fn desktop(pixels: u64) u64 {
        return 4 * ms + pixels * 7 / 10;
    }
    /// Without a large picture for this long, one thread paints again. The helpers are gone then too (`os.Crew.rest_ns`).
    const rest = std.time.ns_per_s;
    /// The beat where nobody says it.
    const usual = std.time.ns_per_s / 60;

    /// How many threads are to paint `pixels` at `at`.
    pub fn threads(s: *Sharing, pixels: u64, at: u64) u8 {
        if (pixels < draw.replay_mod.split_area) return 1;
        if (at -| s.last > rest) s.count = 1;
        return s.count;
    }

    /// `pixels` were painted from `from` to `to`, on a screen that shows a picture every `beat` ns (`Surface.beat`).
    pub fn painted(s: *Sharing, pixels: u64, from: u64, to: u64, beat: ?u64) void {
        if (pixels < draw.replay_mod.split_area) return;
        s.last = to;
        if (to -| from > room(beat orelse usual, pixels)) s.count = @min(s.count + 1, draw.Helpers.max);
    }

    fn room(beat: u64, pixels: u64) u64 {
        // On very fast screens the desktop has to do with less as well.
        return @max(beat -| desktop(pixels), beat / 5);
    }
};

test "after a large picture that took too long one more paints the next ones, until a second without any" {
    const t = std.testing;
    const all = 1920 * 1080;
    const beat = std.time.ns_per_s / 120;
    var s: Sharing = .{};
    var at: u64 = 50 * std.time.ns_per_s;
    try t.expectEqual(1, s.threads(all, at));
    // In time.
    s.painted(all, at, at + 2 * Sharing.ms, beat);
    try t.expectEqual(1, s.threads(all, at + beat));
    // As long is fine at 60, and where nobody knows.
    s.painted(all, at, at + 6 * Sharing.ms, 2 * beat);
    s.painted(all, at, at + 6 * Sharing.ms, null);
    try t.expectEqual(1, s.threads(all, at + beat));
    // Something small may take as long as it likes: a picture that is decoded, say.
    s.painted(1000, at, at + 6 * Sharing.ms, beat);
    try t.expectEqual(1, s.threads(all, at + beat));
    s.painted(all, at, at + 6 * Sharing.ms, beat);
    // Done sooner now, and it stays so.
    for (0..300) |_| {
        at += beat;
        try t.expectEqual(2, s.threads(all, at));
        try t.expectEqual(1, s.threads(1000, at));
        s.painted(all, at, at + Sharing.ms, beat);
    }
    // Not enough yet: one more, and never more than can help.
    for ([_]u8{ 3, 3, 3 }) |n| {
        s.painted(all, at, at + 6 * Sharing.ms, beat);
        try t.expectEqual(n, s.threads(all, at + beat));
    }
    try t.expectEqual(1, s.threads(all, at + 2 * std.time.ns_per_s));
}

test "there is always some room, however fast the screen" {
    for ([_]u64{ 30, 60, 120, 144, 165, 240, 360, 1000 }) |hz| {
        const beat = std.time.ns_per_s / hz;
        for ([_]u64{ draw.replay_mod.split_area, 1920 * 1080, 3840 * 2160, 1 << 32 }) |pixels| {
            const room = Sharing.room(beat, pixels);
            try std.testing.expect(room >= beat / 5 and room < beat);
        }
    }
}

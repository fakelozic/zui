//! Stops one repeated event from filling the day's log and pushing out the line that explains a crash.
//! A loop that logs on every pass must not fill the disk, and in lull any program can make it
//! log over D-Bus. Pure. From lull and tape, which were identical; zui adds the eviction below.
//! When every slot is in use, a new event takes the slot seen least recently, as journald drops
//! its oldest group (decision 2026-12-09). In lull and tape a new event then went unlimited.

const std = @import("std");

/// Lines of one event allowed in one window.
const burst: u32 = 30;
/// The window, in ms (one minute).
const window_ms: u64 = 60_000;
/// Event names tracked at once. There are fewer than this in the code.
const events = 96;
/// Event names are short constants in the code; longer ones are tracked by their start.
const name_len = 40;

const Seen = struct {
    name: [name_len]u8,
    len: u8,
    since: u64,
    count: u32,
    /// When it was last seen: the slot seen least recently goes to a new event.
    last: u64,
};

/// Counts recent lines by event. Fixed size: it never allocates.
pub const Limit = struct {
    seen: [events]Seen = undefined,
    used: usize = 0,

    /// null to drop this line. A number to write it, after saying that many like it were dropped before it.
    pub fn check(self: *Limit, event: []const u8, now_ms: u64) ?u32 {
        const key = event[0..@min(event.len, name_len)];
        for (self.seen[0..self.used]) |*one| {
            if (!std.mem.eql(u8, one.name[0..one.len], key)) continue;
            one.last = now_ms;
            if (now_ms -| one.since >= window_ms or now_ms < one.since) {
                const dropped = one.count -| burst;
                one.since = now_ms;
                one.count = 1;
                return dropped;
            }
            one.count +|= 1;
            return if (one.count <= burst) 0 else null;
        }
        var one: Seen = .{ .name = undefined, .len = @intCast(key.len), .since = now_ms, .count = 1, .last = now_ms };
        @memcpy(one.name[0..key.len], key);
        if (self.used < events) {
            self.seen[self.used] = one;
            self.used += 1;
        } else {
            var stalest: usize = 0;
            for (self.seen[1..], 1..) |seen, i| {
                if (seen.last < self.seen[stalest].last) stalest = i;
            }
            self.seen[stalest] = one;
        }
        return 0;
    }
};

test "a flood of one event leaves room for the others" {
    var limit: Limit = .{};
    var written: usize = 0;
    var at: u64 = 0;
    while (at < 10_000) : (at += 1) {
        if (limit.check("glass.failed", at) != null) written += 1;
    }
    try std.testing.expectEqual(@as(usize, 30), written);
    try std.testing.expectEqual(@as(?u32, 0), limit.check("window.crashed", 10_000));
    try std.testing.expectEqual(@as(?u32, 10_000 - burst), limit.check("glass.failed", 60_000));
    try std.testing.expectEqual(@as(?u32, 0), limit.check("glass.failed", 60_001));
}

test "with every slot in use, a new event takes the stalest slot and is still limited" {
    var limit: Limit = .{};
    var name: [8]u8 = undefined;
    for (0..events) |i| _ = limit.check(try std.fmt.bufPrint(&name, "e{d}", .{i}), i);
    // e0 was seen again, so e1 is now the stalest.
    _ = limit.check("e0", events);
    var written: usize = 0;
    var at: u64 = events + 1;
    while (at < events + 1000) : (at += 1) {
        if (limit.check("flood", at) != null) written += 1;
    }
    try std.testing.expectEqual(@as(usize, burst), written);
    var has_e0 = false;
    var has_e1 = false;
    for (limit.seen[0..limit.used]) |seen| {
        has_e0 = has_e0 or std.mem.eql(u8, seen.name[0..seen.len], "e0");
        has_e1 = has_e1 or std.mem.eql(u8, seen.name[0..seen.len], "e1");
    }
    try std.testing.expect(has_e0 and !has_e1);
}

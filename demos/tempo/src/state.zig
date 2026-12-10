//! What Tempo remembers: the timer (as a wall-clock end time, so it keeps running while the app
//! is away), session lengths, today's tally, the TickTick-style reminders list (with priorities,
//! tags, due times, and alert state) and the theme. A plain extern struct, saved whole to the
//! app's private folder atomically. Pure logic: tested on the PC.

const std = @import("std");

pub const Mode = enum(u8) { focus = 0, short = 1, long = 2 };
pub const Run = enum(u8) { idle = 0, running = 1, paused = 2 };
pub const Tab = enum(u8) { focus = 0, tasks = 1 };
pub const Priority = enum(u8) { none = 0, low = 1, medium = 2, high = 3 };
pub const Tag = enum(u8) { inbox = 0, work = 1, personal = 2 };

pub const max_tasks = 24;
pub const title_cap = 56;

pub const Task = extern struct {
    title: [title_cap]u8 = @splat(0),
    title_len: u8 = 0,
    /// Sessions planned, and done.
    est: u8 = 1,
    sessions: u8 = 0,
    done: u8 = 0,
    priority: Priority = .none,
    tag: Tag = .inbox,
    /// 1 once the in-app reminder alert fired for the current `due_ms`.
    alerted: u8 = 0,
    _pad: u8 = 0,
    /// Wall-clock ms when reminder is due (0 = unscheduled / anytime today).
    due_ms: i64 = 0,

    pub fn name(t: *const Task) []const u8 {
        return t.title[0..t.title_len];
    }

    pub fn make(s: []const u8, est: u8, done: bool, priority: Priority, tag: Tag, due_ms: i64) Task {
        var t: Task = .{
            .est = est,
            .done = @intFromBool(done),
            .priority = priority,
            .tag = tag,
            .due_ms = due_ms,
        };
        const n = @min(s.len, title_cap);
        @memcpy(t.title[0..n], s[0..n]);
        t.title_len = @intCast(n);
        return t;
    }
};

pub const State = extern struct {
    magic: u32 = magic_value,
    minutes: [3]u8 = .{ 25, 5, 15 },
    mode: Mode = .focus,
    run: Run = .idle,
    dark: u8 = 0,
    tab: Tab = .focus,
    /// The task focus sessions count towards (-1: none).
    current: i8 = 0,
    task_count: u8 = 0,
    /// 0 = All, 1 = Inbox, 2 = Work, 3 = Personal.
    filter_tag: u8 = 0,
    /// 1 = Completed section expanded, 0 = collapsed.
    completed_open: u8 = 1,
    _pad0: [2]u8 = .{ 0, 0 },
    /// Wall-clock ms when a running session ends, and what was left when paused.
    end_ms: i64 = 0,
    left_ms: i64 = 0,
    /// yyyymmdd of the tally below.
    day: i32 = 0,
    sessions: u8 = 0,
    goal: u8 = 8,
    /// Focus sessions since the last long break.
    cycle: u8 = 0,
    _pad1: u8 = 0,
    focus_ms: i64 = 0,
    tasks: [max_tasks]Task = @splat(.{}),

    pub const magic_value: u32 = 0x544D5005;

    pub fn seeded(now_ms: i64) State {
        var s: State = .{};
        const min_ms: i64 = 60_000;
        const hr_ms: i64 = 60 * min_ms;
        const day_ms: i64 = 24 * hr_ms;
        const seed = [_]struct { []const u8, u8, bool, Priority, Tag, i64 }{
            .{ "Draft the Q1 roadmap narrative", 3, false, .high, .work, now_ms + 25 * min_ms },
            .{ "Review onboarding copy with design team", 2, false, .medium, .work, now_ms + 2 * hr_ms },
            .{ "Refactor glyph atlas packing", 2, false, .high, .work, 0 },
            .{ "Pick up espresso beans on the way home", 1, false, .low, .personal, now_ms + 4 * hr_ms },
            .{ "Benchmark 120 Hz frame budget on Nothing", 2, false, .medium, .work, now_ms + day_ms },
            .{ "Call Mom about Sunday dinner", 1, false, .low, .personal, now_ms + day_ms + 3 * hr_ms },
            .{ "Read: Designing Data-Intensive Apps, ch. 5", 2, false, .none, .inbox, now_ms + 2 * day_ms },
            .{ "Reply to the launch-timing thread", 1, true, .none, .work, 0 },
            .{ "Plan tomorrow's deep-work blocks", 1, true, .low, .inbox, 0 },
        };
        for (seed, 0..) |t, i| s.tasks[i] = .make(t[0], t[1], t[2], t[3], t[4], t[5]);
        s.task_count = seed.len;
        return s;
    }

    pub fn durationMs(s: *const State) i64 {
        return @as(i64, s.minutes[@backingInt(s.mode)]) * 60_000;
    }

    /// Milliseconds left in the session, at wall-clock `now`.
    pub fn remainingMs(s: *const State, now: i64) i64 {
        return switch (s.run) {
            .idle => s.durationMs(),
            .running => @max(s.end_ms - now, 0),
            .paused => s.left_ms,
        };
    }

    pub fn start(s: *State, now: i64) void {
        switch (s.run) {
            .idle => s.end_ms = now + s.durationMs(),
            .paused => s.end_ms = now + s.left_ms,
            .running => return,
        }
        s.run = .running;
    }

    pub fn pause(s: *State, now: i64) void {
        if (s.run != .running) return;
        s.left_ms = @max(s.end_ms - now, 0);
        s.run = .paused;
    }

    pub fn reset(s: *State) void {
        s.run = .idle;
        s.left_ms = 0;
    }

    pub fn setMode(s: *State, m: Mode) void {
        s.mode = m;
        s.reset();
    }

    /// A running session that reached its end: true once, when it finishes it.
    pub fn due(s: *const State, now: i64) bool {
        return s.run == .running and now >= s.end_ms;
    }

    /// Ends the current session: counted when `completed` (a focus session that ran its course
    /// adds to today's tally and the current task), then moves on to what comes next.
    pub fn finish(s: *State, completed: bool) void {
        const was = s.mode;
        if (was == .focus and completed) {
            s.sessions +|= 1;
            s.focus_ms += s.durationMs();
            s.cycle +|= 1;
            if (s.current >= 0 and s.current < s.task_count) {
                const t = &s.tasks[@intCast(s.current)];
                t.sessions +|= 1;
            }
        }
        s.reset();
        s.mode = switch (was) {
            .focus => if (s.cycle >= 4) .long else .short,
            .short, .long => .focus,
        };
        if (s.mode == .long) s.cycle = 0;
    }

    /// A new day starts a new tally.
    pub fn rollDay(s: *State, today: i32) void {
        if (s.day == today) return;
        s.day = today;
        s.sessions = 0;
        s.focus_ms = 0;
        s.cycle = 0;
    }

    pub fn doneCount(s: *const State) usize {
        var n: usize = 0;
        for (s.tasks[0..s.task_count]) |t| n += t.done;
        return n;
    }

    pub fn activeCount(s: *const State) usize {
        return s.task_count - s.doneCount();
    }

    /// Inserts a new reminder at the top of the list (index 0). Returns its index, or null if full.
    pub fn addTask(s: *State, title: []const u8, priority: Priority, tag: Tag, due_ms: i64) ?usize {
        const trimmed = std.mem.trim(u8, title, " \t\r\n");
        if (trimmed.len == 0 or s.task_count >= max_tasks) return null;
        var k: usize = s.task_count;
        while (k > 0) : (k -= 1) s.tasks[k] = s.tasks[k - 1];
        s.tasks[0] = Task.make(trimmed, 1, false, priority, tag, due_ms);
        s.task_count += 1;
        if (s.current >= 0) s.current += 1;
        return 0;
    }

    pub fn removeTask(s: *State, i: usize) void {
        if (i >= s.task_count) return;
        var k = i;
        while (k + 1 < s.task_count) : (k += 1) s.tasks[k] = s.tasks[k + 1];
        s.task_count -= 1;
        s.tasks[s.task_count] = .{};
        const ci: i32 = s.current;
        if (ci == @as(i32, @intCast(i))) s.current = -1 else if (ci > @as(i32, @intCast(i))) s.current -= 1;
    }

    /// A finished task is no focus target: `current` moves to the first open task (or none).
    pub fn fixCurrent(s: *State) void {
        if (s.current >= 0 and s.current < s.task_count and s.tasks[@intCast(s.current)].done == 0) return;
        s.current = -1;
        for (s.tasks[0..s.task_count], 0..) |t, i| if (t.done == 0) {
            s.current = @intCast(i);
            return;
        };
    }

    /// Moves task at `from` to `to`, keeping `current` tracking the same task.
    pub fn moveTask(s: *State, from: usize, to: usize) void {
        if (from >= s.task_count or to >= s.task_count or from == to) return;
        const item = s.tasks[from];
        if (from < to) {
            var k = from;
            while (k < to) : (k += 1) s.tasks[k] = s.tasks[k + 1];
        } else {
            var k = from;
            while (k > to) : (k -= 1) s.tasks[k] = s.tasks[k - 1];
        }
        s.tasks[to] = item;
        if (s.current >= 0) {
            const c: usize = @intCast(s.current);
            if (c == from) {
                s.current = @intCast(to);
            } else if (from < to and c > from and c <= to) {
                s.current -= 1;
            } else if (to < from and c >= to and c < from) {
                s.current += 1;
            }
        }
    }

    /// Removes all completed tasks; returns how many were cleared.
    pub fn clearCompleted(s: *State) usize {
        var cleared: usize = 0;
        var i: usize = 0;
        while (i < s.task_count) {
            if (s.tasks[i].done == 1) {
                s.removeTask(i);
                cleared += 1;
            } else {
                i += 1;
            }
        }
        return cleared;
    }

    pub fn snoozeTask(s: *State, i: usize, new_due_ms: i64) void {
        if (i >= s.task_count) return;
        s.tasks[i].due_ms = new_due_ms;
        s.tasks[i].alerted = 0;
    }

    pub fn cyclePriority(s: *State, i: usize) Priority {
        if (i >= s.task_count) return .none;
        const next: Priority = switch (s.tasks[i].priority) {
            .none => .low,
            .low => .medium,
            .medium => .high,
            .high => .none,
        };
        s.tasks[i].priority = next;
        return next;
    }

    /// First incomplete task whose reminder just became due and hasn't alerted yet.
    pub fn nextDueTask(s: *const State, now_ms: i64) ?usize {
        for (0..s.task_count) |i| {
            const t = &s.tasks[i];
            if (t.done == 0 and t.due_ms > 0 and t.alerted == 0 and now_ms >= t.due_ms) return i;
        }
        return null;
    }

    /// Applies the notification buttons pressed while Tempo was away. Alarm.java writes one line
    /// per press: `done <index> <due_ms>` or `snooze <index> <due_ms> <new_due_ms>`. A line counts
    /// only while task `index` is not done and still has that due time, so a stale, repeated or
    /// garbled line changes nothing; chained snoozes match one after the other. Returns how many
    /// lines were applied.
    pub fn applyActions(s: *State, text: []const u8) usize {
        var applied: usize = 0;
        var lines = std.mem.tokenizeScalar(u8, text, '\n');
        while (lines.next()) |line| {
            var f = std.mem.tokenizeScalar(u8, line, ' ');
            const verb = f.next() orelse continue;
            const i = std.fmt.parseInt(usize, f.next() orelse continue, 10) catch continue;
            const due_ms = std.fmt.parseInt(i64, f.next() orelse continue, 10) catch continue;
            if (i >= s.task_count) continue;
            const t = &s.tasks[i];
            if (t.done != 0 or t.due_ms != due_ms) continue;
            if (std.mem.eql(u8, verb, "done")) {
                t.done = 1;
            } else if (std.mem.eql(u8, verb, "snooze")) {
                const next = std.fmt.parseInt(i64, f.next() orelse continue, 10) catch continue;
                s.snoozeTask(i, next);
            } else continue;
            applied += 1;
        }
        return applied;
    }

    /// Milliseconds until the soonest future unalerted incomplete reminder.
    pub fn nextReminderMs(s: *const State, now_ms: i64) ?i64 {
        var best: ?i64 = null;
        for (0..s.task_count) |i| {
            const t = &s.tasks[i];
            if (t.done == 0 and t.due_ms > now_ms and t.alerted == 0) {
                const wait = t.due_ms - now_ms;
                best = if (best) |b| @min(b, wait) else wait;
            }
        }
        return best;
    }
};

const testing = std.testing;

test "a session runs on the wall clock, pauses and resumes" {
    var s: State = .seeded(1_000_000);
    s.start(1_000);
    try testing.expectEqual(@as(i64, 25 * 60_000), s.remainingMs(1_000));
    s.pause(61_000);
    try testing.expectEqual(@as(i64, 24 * 60_000), s.remainingMs(500_000));
    s.start(100_000);
    try testing.expectEqual(@as(i64, 24 * 60_000 - 1000), s.remainingMs(101_000));
    try testing.expect(s.due(100_000 + 24 * 60_000));
}

test "finishing focus counts it and offers a break; the fourth earns a long one" {
    var s: State = .seeded(1_000_000);
    s.current = 0;
    for (0..3) |_| {
        s.finish(true);
        try testing.expectEqual(Mode.short, s.mode);
        s.finish(true);
        try testing.expectEqual(Mode.focus, s.mode);
    }
    s.finish(true);
    try testing.expectEqual(Mode.long, s.mode);
    try testing.expectEqual(@as(u8, 4), s.sessions);
    try testing.expectEqual(@as(u8, 4), s.tasks[0].sessions);
    try testing.expectEqual(@as(i64, 100 * 60_000), s.focus_ms);
}

test "removing, adding and reordering tasks keeps current pointing at the same task" {
    var s: State = .seeded(1_000_000);
    s.current = 3;
    const orig = s.tasks[3].name();
    var copy: [title_cap]u8 = undefined;
    @memcpy(copy[0..orig.len], orig);
    const saved = copy[0..orig.len];

    _ = s.addTask("New reminder", .high, .personal, 2_000_000);
    try testing.expectEqual(@as(i8, 4), s.current);
    try testing.expectEqualStrings(saved, s.tasks[@intCast(s.current)].name());

    s.moveTask(4, 1);
    try testing.expectEqual(@as(i8, 1), s.current);
    try testing.expectEqualStrings(saved, s.tasks[@intCast(s.current)].name());

    s.moveTask(0, 3);
    try testing.expectEqual(@as(i8, 0), s.current);
    try testing.expectEqualStrings(saved, s.tasks[@intCast(s.current)].name());

    const cleared = s.clearCompleted();
    try testing.expectEqual(@as(usize, 2), cleared);
    try testing.expectEqualStrings(saved, s.tasks[@intCast(s.current)].name());
}

test "the focus target is never a finished task" {
    var s: State = .{};
    s.task_count = 3;
    s.tasks[0].done = 1;
    s.current = 0;
    s.fixCurrent();
    try testing.expectEqual(@as(i8, 1), s.current);
    s.tasks[1].done = 1;
    s.tasks[2].done = 1;
    s.fixCurrent();
    try testing.expectEqual(@as(i8, -1), s.current);
}

test "due reminder detection and snooze reset" {
    var s: State = .seeded(1_000_000);
    try testing.expectEqual(@as(?usize, null), s.nextDueTask(1_000_000));
    try testing.expectEqual(@as(?usize, 0), s.nextDueTask(1_000_000 + 25 * 60_000));
    s.tasks[0].alerted = 1;
    try testing.expectEqual(@as(?usize, null), s.nextDueTask(1_000_000 + 25 * 60_000));
    s.snoozeTask(0, 1_000_000 + 40 * 60_000);
    try testing.expectEqual(@as(?usize, 0), s.nextDueTask(1_000_000 + 40 * 60_000));
}

test "notification actions apply only to the task they were made for" {
    var s: State = .seeded(1_000_000);
    const due0 = s.tasks[0].due_ms;
    const due1 = s.tasks[1].due_ms;
    try testing.expect(due0 > 0);
    var buf: [256]u8 = undefined;
    // Snoozed twice from the notification, then done from the second snooze's notification.
    const text = try std.fmt.bufPrint(&buf, "snooze 0 {d} 5000000\nsnooze 0 5000000 6000000\ndone 0 6000000\n", .{due0});
    try testing.expectEqual(@as(usize, 3), s.applyActions(text));
    try testing.expectEqual(@as(u8, 1), s.tasks[0].done);
    try testing.expectEqual(@as(i64, 6_000_000), s.tasks[0].due_ms);

    // Stale due time, another index, garbage, unknown verbs and out-of-range indexes do nothing.
    const before = s;
    const junk = try std.fmt.bufPrint(&buf, "done 1 {d}\nsnooze 0 {d} 1\nfly 1 {d}\ndone 99 {d}\ndone x y\n\ndone 1\n", .{ due1 + 1, due0, due1, due1 });
    try testing.expectEqual(@as(usize, 0), s.applyActions(junk));
    try testing.expectEqualSlices(u8, std.mem.asBytes(&before), std.mem.asBytes(&s));

    // A snooze clears the alert, so the reminder comes again.
    s.tasks[1].alerted = 1;
    const one = try std.fmt.bufPrint(&buf, "snooze 1 {d} 7000000", .{due1});
    try testing.expectEqual(@as(usize, 1), s.applyActions(one));
    try testing.expectEqual(@as(u8, 0), s.tasks[1].alerted);
    try testing.expectEqual(@as(i64, 7_000_000), s.tasks[1].due_ms);
}

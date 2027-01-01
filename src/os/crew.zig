//! A few helper threads for one large piece of work now and then: a whole window repainted, say.
//!
//! `each` splits the work into parts, does them on the calling thread and the helpers together, and
//! returns when all are done. The helpers are started by the first call that needs them, sleep
//! between calls, and end by themselves after a second with nothing to do. So an app that only sits
//! there has no extra threads, and nothing ever polls.
//!
//! Waking a sleeping thread takes tens of microseconds: split only what takes much longer.

const std = @import("std");
const builtin = @import("builtin");
const sync = @import("sync.zig");
const sys = @import("sys.zig");
const signals = @import("signals.zig");
const linux = std.os.linux;

/// The calling thread and its helpers. `.{}` is ready to use. Threads point into it: don't move it
/// after the first `each`, and end it with `deinit`.
pub const Crew = struct {
    /// The most threads that work at once, the caller's included. Painting, a fourth waits for
    /// memory more than it helps (see `draw.replay`).
    pub const max = 3;

    /// How many may work at once, the caller's included: at most `max`, and never more than the
    /// processor has. 1 never starts a thread. Like `rest_ns` it may be changed at any time by the thread that calls `each`, and counts
    /// from the next piece of work on.
    most: u8 = max,
    /// How long a helper waits for more work before it ends.
    rest_ns: u64 = std.time.ns_per_s,
    /// Called on the last helper as it ends, for memory that was only used with helpers (`draw.replay_mod.giveBack`).
    ended: ?*const fn () void = null,

    /// Guards everything below but the two words threads sleep on, which change under it too.
    mutex: sync.Mutex = .{},
    /// Goes up with every piece of work. Helpers sleep on it.
    round: u32 = 0,
    /// How many parts are done. The caller sleeps on it.
    done: u32 = 0,
    parts: u32 = 0,
    next: u32 = 0,
    work: Work = undefined,
    ctx: *anyopaque = undefined,
    quit: bool = false,
    /// `rest_ns` as the helpers read it.
    rest: u64 = 0,
    /// The process the helpers are in: a copy of it made with `fork` has none of them.
    home: linux.pid_t = 0,
    hands: [max - 1]Hand = @splat(.{}),
    /// What the processor has, once asked.
    cores: u8 = 0,

    const Hand = struct { thread: ?std.Thread = null, gone: bool = false };

    /// Does part `part`, on worker `who`: 0 is the calling thread, the helpers are 1 and up. No two
    /// parts are done by one worker at the same time.
    pub const Work = *const fn (ctx: *anyopaque, who: usize, part: usize) void;

    /// Does `work` for every part from 0 to `parts`, each once, in any order and several at a time.
    /// Returns when all are done. One thread at a time may call it.
    pub fn each(crew: *Crew, parts: usize, ctx: *anyopaque, work: Work) void {
        const helpers = @min(parts, crew.workers()) -| 1;
        if (helpers == 0) {
            for (0..parts) |i| work(ctx, 0, i);
            return;
        }
        crew.leaveBehind();
        crew.mutex.lock();
        crew.home = linux.getpid();
        crew.rest = crew.rest_ns;
        crew.work = work;
        crew.ctx = ctx;
        crew.next = 0;
        crew.parts = @intCast(parts);
        @atomicStore(u32, &crew.done, 0, .release);
        @atomicStore(u32, &crew.round, crew.round +% 1, .release);
        for (crew.hands[0..helpers], 1..) |*h, who| {
            if (h.gone) {
                // It has nothing left to do but end.
                h.thread.?.join();
                h.* = .{};
            }
            // Without a helper the others do its share.
            if (h.thread == null) h.thread = signals.thread(.{ .stack_size = 1 << 20 }, help, .{ crew, who }) catch break;
        }
        crew.mutex.unlock();
        wake(&crew.round, @intCast(helpers));
        crew.mutex.lock();
        while (crew.next < crew.parts) crew.step(0);
        crew.mutex.unlock();
        // The last parts are nearly done: look a moment before going to sleep over them.
        var looks: u32 = 0;
        while (true) {
            const now = @atomicLoad(u32, &crew.done, .acquire);
            if (now == parts) break;
            looks += 1;
            if (looks < 500) std.atomic.spinLoopHint() else _ = sleep(&crew.done, now, null);
        }
        // Whoever counted the last part has let go of the lock when this has it.
        crew.mutex.lock();
        crew.parts = 0;
        crew.next = 0;
        crew.mutex.unlock();
    }

    /// Ends the helpers and waits for them. The crew is as new afterwards.
    pub fn deinit(crew: *Crew) void {
        crew.leaveBehind();
        crew.mutex.lock();
        crew.quit = true;
        @atomicStore(u32, &crew.round, crew.round +% 1, .release);
        crew.mutex.unlock();
        wake(&crew.round, max);
        for (&crew.hands) |*h| if (h.thread) |t| t.join();
        crew.renew();
    }

    /// In a process made with `fork` the helpers stayed in the other one, and waiting for them would never end.
    fn leaveBehind(crew: *Crew) void {
        if (crew.home != 0 and crew.home != linux.getpid()) crew.renew();
    }

    fn renew(crew: *Crew) void {
        crew.* = .{ .most = crew.most, .rest_ns = crew.rest_ns, .ended = crew.ended, .cores = crew.cores };
    }

    /// How many can work at once, the caller's thread included.
    pub fn workers(crew: *Crew) usize {
        if (crew.cores == 0) crew.cores = @intCast(std.math.clamp(std.Thread.getCpuCount() catch 1, 1, max));
        return @min(crew.most, crew.cores);
    }

    /// Takes one part and does it. Called with the lock, which it lets go of meanwhile.
    fn step(crew: *Crew, who: usize) void {
        const part = crew.next;
        crew.next += 1;
        const work = crew.work;
        const ctx = crew.ctx;
        const parts = crew.parts;
        crew.mutex.unlock();
        work(ctx, who, part);
        crew.mutex.lock();
        const now = crew.done + 1;
        @atomicStore(u32, &crew.done, now, .release);
        if (now == parts and who != 0) wake(&crew.done, 1);
    }

    fn help(crew: *Crew, who: usize) void {
        crew.mutex.lock();
        while (true) {
            if (crew.next < crew.parts) {
                crew.step(who);
                continue;
            }
            if (crew.quit) break;
            const seen = crew.round;
            const rest = crew.rest;
            crew.mutex.unlock();
            const slept_out = !sleep(&crew.round, seen, rest);
            crew.mutex.lock();
            if (slept_out and crew.round == seen) break;
        }
        crew.hands[who - 1].gone = true;
        const last = for (crew.hands) |h| {
            if (h.thread != null and !h.gone) break false;
        } else true;
        const ended = crew.ended;
        crew.mutex.unlock();
        if (last) if (ended) |f| f();
        releaseStack();
    }

    fn wake(word: *const u32, most_woken: u31) void {
        _ = linux.futex_3arg(word, .{ .cmd = .WAKE, .private = true }, most_woken);
    }

    /// Sleeps while `word` is `seen`. False when `limit_ns` passed.
    fn sleep(word: *const u32, seen: u32, limit_ns: ?u64) bool {
        const limit: linux.timespec = if (limit_ns) |ns| .{ .sec = @intCast(ns / std.time.ns_per_s), .nsec = @intCast(ns % std.time.ns_per_s) } else undefined;
        return linux.errno(linux.futex_4arg(word, .{ .cmd = .WAIT, .private = true }, seen, if (limit_ns != null) &limit else null)) != .TIMEDOUT;
    }
};

/// Gives the part of this thread's stack that is not in use back to the system. A stack keeps all
/// the memory that was ever written to it. For the main thread, once the app has started: finding
/// the fonts goes deeper than anything later (`surface` does this at a window's first picture). And as the last thing any other
/// thread does: glibc keeps an ended thread's stack for the next one, some 300 KB for a helper that
/// painted. (Other C libraries unmap it.) Takes a few µs.
pub noinline fn releaseStack() void {
    const page = std.heap.pageSize();
    const here = std.mem.alignBackward(usize, @frameAddress(), page);
    // Below this function and what it calls.
    const to = here -| 4 * page;
    if (linux.gettid() == linux.getpid()) {
        // Looking its end up means reading /proc. But the kernel keeps 1 MiB below it free
        // (`stack_guard_gap`), so nothing else can be in this range.
        const from = here -| (1 << 20) + page;
        // The part that isn't mapped is an error that changes nothing.
        _ = linux.madvise(@ptrFromInt(from), to - from, linux.MADV.DONTNEED);
        return;
    }
    if (comptime !(builtin.link_libc and builtin.target.abi.isGnu())) return;
    var attr: std.c.pthread_attr_t = undefined;
    if (pthread_getattr_np(std.c.pthread_self(), &attr) != 0) return;
    defer _ = std.c.pthread_attr_destroy(&attr);
    var low: *anyopaque = undefined;
    var size: usize = 0;
    if (pthread_attr_getstack(&attr, &low, &size) != 0) return;
    const from = std.mem.alignForward(usize, @intFromPtr(low), page);
    if (to > from) _ = linux.madvise(@ptrFromInt(from), to - from, linux.MADV.DONTNEED);
}
extern "c" fn pthread_getattr_np(std.c.pthread_t, *std.c.pthread_attr_t) c_int;
extern "c" fn pthread_attr_getstack(*const std.c.pthread_attr_t, **anyopaque, *usize) c_int;

const testing = std.testing;

test "the main thread's stack is whole after the unused part is given back" {
    const T = struct {
        fn dig(n: usize) usize {
            var b: [4096]u8 = undefined;
            @memset(&b, @truncate(n));
            std.mem.doNotOptimizeAway(&b);
            const below = if (n == 0) 0 else dig(n - 1);
            if (n == 20) releaseStack();
            for (b) |x| if (x != @as(u8, @truncate(n))) return 1 << 30;
            return below + 1;
        }
    };
    for (0..3) |_| try testing.expectEqual(101, T.dig(100));
}

test "a thread that ends keeps no stack memory" {
    if (comptime !builtin.link_libc) return error.SkipZigTest;
    // ThreadSanitizer has shadow memory for every stack.
    if (comptime builtin.sanitize_thread) return error.SkipZigTest;
    const T = struct {
        fn dig(n: usize) u8 {
            var b: [4096]u8 = undefined;
            @memset(&b, @truncate(n));
            std.mem.doNotOptimizeAway(&b);
            return if (n == 0) b[0] else b[7] +% dig(n - 1);
        }
        fn run(at: *usize) void {
            at.* = @frameAddress();
            std.mem.doNotOptimizeAway(dig(100));
            releaseStack();
        }
        /// How many of the pages in the 400 KB below `at` are in memory.
        fn resident(at: usize) !usize {
            const page = std.heap.pageSize();
            const top = std.mem.alignBackward(usize, at, page);
            var in: [100]u8 = undefined;
            const n = @min(in.len, 400 * 1024 / page);
            _ = try sys.check(linux.mincore(@ptrFromInt(top - n * page), n * page, &in));
            var count: usize = 0;
            for (in[0..n]) |x| count += x & 1;
            return count;
        }
    };
    var at: usize = 0;
    const t: std.Thread = try .spawn(.{ .stack_size = 1 << 20 }, T.run, .{&at});
    t.join();
    // Where the C library unmaps the stack there is nothing left to look at.
    const left = T.resident(at) catch return;
    try testing.expect(left <= 8);
}

const Tally = struct {
    counts: [200]u32 = @splat(0),
    busy: [Crew.max]bool = @splat(false),
    who: [200]u8 = undefined,
    pause_ns: u64 = 0,

    fn work(ctx: *anyopaque, who: usize, part: usize) void {
        const t: *Tally = @ptrCast(@alignCast(ctx));
        // One worker, one part at a time.
        std.debug.assert(!t.busy[who]);
        t.busy[who] = true;
        // Plain writes: ThreadSanitizer would tell if two threads had the same part.
        t.counts[part] += 1;
        t.who[part] = @intCast(who);
        if (t.pause_ns > 0) sys.sleepNs(t.pause_ns);
        t.busy[who] = false;
    }
};

test "every part is done once, whatever their number, over and over" {
    var crew: Crew = .{};
    defer crew.deinit();
    for (0..300) |n| {
        var t: Tally = .{};
        const parts = n * 7 % 200;
        crew.each(parts, &t, Tally.work);
        for (t.counts, 0..) |c, i| try testing.expectEqual(@intFromBool(i < parts), c);
    }
}

test "helpers share the work, end when there is none, and come back" {
    var crew: Crew = .{ .rest_ns = 20 * std.time.ns_per_ms };
    defer crew.deinit();
    if (crew.workers() < 2) return error.SkipZigTest;
    for (0..3) |_| {
        var t: Tally = .{ .pause_ns = 2 * std.time.ns_per_ms };
        crew.each(40, &t, Tally.work);
        var seen: [Crew.max]bool = @splat(false);
        for (t.who[0..40]) |who| seen[who] = true;
        try testing.expect(seen[0] and seen[1]);
        // They end by themselves.
        for (0..500) |_| {
            crew.mutex.lock();
            var left: usize = 0;
            for (crew.hands) |h| left += @intFromBool(h.thread != null and !h.gone);
            crew.mutex.unlock();
            if (left == 0) break;
            sys.sleepNs(10 * std.time.ns_per_ms);
        } else return error.HelpersStayed;
    }
}

test "one worker is the caller alone" {
    var crew: Crew = .{ .most = 1 };
    defer crew.deinit();
    var t: Tally = .{};
    crew.each(9, &t, Tally.work);
    for (t.who[0..9]) |who| try testing.expectEqual(0, who);
    for (crew.hands) |h| try testing.expect(h.thread == null);
}

test "in a copy of the process the helpers aren't waited for, and new ones come" {
    // It can't start threads in a copy of a process that had some.
    if (comptime builtin.sanitize_thread) return error.SkipZigTest;
    var crew: Crew = .{};
    defer crew.deinit();
    if (crew.workers() < 2) return error.SkipZigTest;
    var t: Tally = .{};
    crew.each(40, &t, Tally.work);
    const copy: linux.pid_t = @intCast(try sys.check(linux.fork()));
    if (copy == 0) {
        // Waiting for ever would end it too.
        _ = linux.syscall1(.alarm, 10);
        t = .{};
        crew.each(40, &t, Tally.work);
        crew.deinit();
        linux.exit_group(@intFromBool(!std.mem.allEqual(u32, t.counts[0..40], 1)));
    }
    var status: i32 = 0;
    _ = try sys.check(linux.waitpid(copy, &status, 0));
    try testing.expectEqual(0, status);
}

test "how many work and how long they stay may change while they live" {
    var crew: Crew = .{};
    defer crew.deinit();
    for (0..200) |i| {
        crew.most = @intCast(1 + i % Crew.max);
        crew.rest_ns = i * 1000;
        var t: Tally = .{};
        crew.each(20, &t, Tally.work);
        for (t.who[0..20]) |who| try testing.expect(who < Crew.max);
    }
}

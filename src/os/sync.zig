//! What the threads share: a lock and a fixed-size queue that can wake a `poll`.
//! Zig 0.17 moved its mutex into `std.Io`, which wants an Io instance threaded through every call,
//! so this is a small futex lock instead (Drepper's three-state mutex, "Futexes Are Tricky").
//! Identical in lull and tape. zui adds `openWake`, `closeWake` and `drainWake` to the queue: the
//! worker-to-loop pattern tape uses (a worker pushes, the push wakes the UI thread's `poll`).
//! From still (the Android camera): `Queue.popNewest`, `Bell` (one thread rings, another polls or
//! waits) and `Counter` (wait until a number reaches a value), which its main-thread handoff uses.

const std = @import("std");
const sys = @import("sys.zig");
const linux = std.os.linux;

/// A lock between threads of one process. Not recursive. `.{}` is unlocked.
pub const Mutex = struct {
    /// 0 free, 1 taken, 2 taken and someone waits.
    state: u32 = 0,

    /// Takes the lock, sleeping in the kernel while another thread holds it.
    pub fn lock(m: *Mutex) void {
        if (@cmpxchgStrong(u32, &m.state, 0, 1, .acquire, .monotonic) == null) return;
        while (@atomicRmw(u32, &m.state, .Xchg, 2, .acquire) != 0) {
            _ = linux.futex_4arg(&m.state, .{ .cmd = .WAIT, .private = true }, 2, null);
        }
    }

    /// Gives the lock back, waking one waiter if there is one.
    pub fn unlock(m: *Mutex) void {
        if (@atomicRmw(u32, &m.state, .Sub, 1, .release) != 1) {
            @atomicStore(u32, &m.state, 0, .release);
            _ = linux.futex_3arg(&m.state, .{ .cmd = .WAKE, .private = true }, 1);
        }
    }
};

/// A first-in first-out queue of at most `capacity` items, never allocating. Any thread may push
/// and pop. With a wake descriptor (`openWake`), every push wakes whoever polls it: put
/// `wake_fd` in the loop's `poll`, and on a wake call `drainWake`, then `pop` until null.
pub fn Queue(comptime T: type, comptime capacity: usize) type {
    return struct {
        const Self = @This();

        mutex: Mutex = .{},
        items: [capacity]T = undefined,
        head: usize = 0,
        len: usize = 0,
        /// An eventfd that each push wakes, or -1 for none.
        wake_fd: sys.fd_t = -1,

        /// Makes the wake descriptor (an eventfd, close-on-exec, nonblocking).
        pub fn openWake(self: *Self) sys.Error!void {
            self.mutex.lock();
            defer self.mutex.unlock();
            if (self.wake_fd < 0) self.wake_fd = try sys.eventFd();
        }

        /// Closes the wake descriptor. A push from then on wakes nobody.
        pub fn closeWake(self: *Self) void {
            self.mutex.lock();
            defer self.mutex.unlock();
            if (self.wake_fd >= 0) sys.close(self.wake_fd);
            self.wake_fd = -1;
        }

        /// Clears a wake, so the next `poll` sleeps again. Call it before popping, so a push that
        /// lands between the pops and the next `poll` still wakes it.
        pub fn drainWake(self: *Self) void {
            if (self.wake_fd >= 0) sys.drain(self.wake_fd);
        }

        /// Adds `item` only while fewer than `limit` are waiting (and the queue has room): with
        /// `limit` waiting it refuses. False if it didn't fit.
        pub fn pushBelow(self: *Self, item: T, limit: usize) bool {
            self.mutex.lock();
            defer self.mutex.unlock();
            if (self.len >= @min(limit, capacity)) return false;
            self.items[(self.head + self.len) % capacity] = item;
            self.len += 1;
            // Under the lock: after it, `closeWake` may have closed this number and another thread
            // opened something else as it (zui review 2026-12-24, OW-4). An eventfd never blocks here.
            if (self.wake_fd >= 0) sys.wake(self.wake_fd);
            return true;
        }

        /// Adds `item` at the back. False if the queue is full.
        pub fn push(self: *Self, item: T) bool {
            return self.pushBelow(item, capacity);
        }

        /// Takes the front item, or null when the queue is empty.
        pub fn pop(self: *Self) ?T {
            self.mutex.lock();
            defer self.mutex.unlock();
            if (self.len == 0) return null;
            const item = self.items[self.head];
            self.head = (self.head + 1) % capacity;
            self.len -= 1;
            return item;
        }

        /// Takes the back item (the one pushed last), or null when the queue is empty. For a
        /// queue where the newest is the one to undo, such as a shutter press that was refused.
        pub fn popNewest(self: *Self) ?T {
            self.mutex.lock();
            defer self.mutex.unlock();
            if (self.len == 0) return null;
            self.len -= 1;
            return self.items[(self.head + self.len) % capacity];
        }

        /// How many items are waiting.
        pub fn count(self: *Self) usize {
            self.mutex.lock();
            defer self.mutex.unlock();
            return self.len;
        }
    };
}

/// An eventfd one thread rings and another polls or blocks on: a wake with no data. Rings before
/// the wait aren't lost, and several rings before a `take` count as one.
pub const Bell = struct {
    fd: sys.fd_t,

    /// Makes the eventfd (close-on-exec, nonblocking).
    pub fn open() sys.Error!Bell {
        return .{ .fd = try sys.eventFd() };
    }

    /// Closes it. Nobody may ring it afterwards.
    pub fn close(b: Bell) void {
        sys.close(b.fd);
    }

    /// Wakes whoever polls or waits on it.
    pub fn ring(b: Bell) void {
        sys.wake(b.fd);
    }

    /// Clears it without waiting; true if it had rung. For a loop that polls `fd`.
    pub fn take(b: Bell) bool {
        var n: u64 = 0;
        // A nonblocking eventfd that hasn't rung fails the read (EAGAIN) rather than give 0.
        return linux.errno(linux.read(b.fd, std.mem.asBytes(&n), 8)) == .SUCCESS;
    }

    /// Blocks until it rings, then clears it. For a thread with nothing else to watch. A
    /// caught signal ends `poll` early whatever `SA_RESTART` says (signal(7)), so it waits
    /// again until the ring is really taken (zui review 2026-12-11, ZUI-13). `error.Failed`
    /// for a bell that was closed.
    pub fn wait(b: Bell) sys.Error!void {
        while (true) {
            var fds = [1]linux.pollfd{.{ .fd = b.fd, .events = linux.POLL.IN, .revents = 0 }};
            try sys.poll(&fds, null);
            if (fds[0].revents & (linux.POLL.NVAL | linux.POLL.ERR) != 0) {
                sys.last = .BADF;
                return error.Failed;
            }
            if (b.take()) return;
        }
    }
};

/// A number that only goes up, which threads can wait on until it reaches a value. One thread
/// counts what it has handled; another posts work and waits until its item is counted.
///
/// It is 32 bits (a futex) and wraps after 2^32 adds, so it is compared as tickets are: a target
/// counts as reached once the count is at it or less than 2^31 past it. Wait only for targets
/// less than 2^31 ahead (zui review 2026-12-11, ZUI-20: v0.0.1 compared with `>=`, so a waiter
/// for a target near the top never woke once the count wrapped).
pub const Counter = struct {
    value: u32 = 0,

    /// Adds one (wrapping) and wakes every waiter.
    pub fn add(c: *Counter) void {
        _ = @atomicRmw(u32, &c.value, .Add, 1, .release);
        _ = linux.futex_3arg(&c.value, .{ .cmd = .WAKE, .private = true }, std.math.maxInt(i32));
    }

    /// Whether `now` has reached `target`, as tickets compare: at it, or less than 2^31 past.
    pub fn reached(now: u32, target: u32) bool {
        return now -% target < 1 << 31;
    }

    /// Blocks until the count reaches `target` (see `reached`).
    pub fn waitFor(c: *Counter, target: u32) void {
        while (true) {
            const now = @atomicLoad(u32, &c.value, .acquire);
            if (reached(now, target)) return;
            _ = linux.futex_4arg(&c.value, .{ .cmd = .WAIT, .private = true }, now, null);
        }
    }

    /// `waitFor` for a count another thread keeps, which may end: false when it did first. That thread
    /// sets `ended` and then calls `add` once more, to wake who waits.
    pub fn waitUnless(c: *Counter, target: u32, ended: *const std.atomic.Value(bool)) bool {
        while (true) {
            const now = @atomicLoad(u32, &c.value, .acquire);
            // Before the count: the last `add` counts nothing.
            if (ended.load(.acquire)) return false;
            if (reached(now, target)) return true;
            _ = linux.futex_4arg(&c.value, .{ .cmd = .WAIT, .private = true }, now, null);
        }
    }

    /// The count now.
    pub fn get(c: *const Counter) u32 {
        return @atomicLoad(u32, &c.value, .acquire);
    }
};

test "popNewest takes the back item and leaves the order of the rest" {
    var q: Queue(u32, 4) = .{};
    // Wrapped round the end of the ring, so the back isn't at the array's end.
    for (0..3) |i| try std.testing.expect(q.push(@intCast(i)));
    _ = q.pop();
    _ = q.pop();
    for (3..6) |i| try std.testing.expect(q.push(@intCast(i)));
    try std.testing.expectEqual(@as(?u32, 5), q.popNewest());
    try std.testing.expectEqual(@as(?u32, 2), q.pop());
    try std.testing.expectEqual(@as(?u32, 4), q.popNewest());
    try std.testing.expectEqual(@as(?u32, 3), q.pop());
    try std.testing.expectEqual(@as(?u32, null), q.popNewest());
}

test "waiting for a count ends when the thread that keeps it does" {
    const Keeper = struct {
        count: Counter = .{},
        ended: std.atomic.Value(bool) = .init(false),
        fn run(k: *@This()) void {
            k.count.add();
            @import("sys.zig").sleepNs(5 * std.time.ns_per_ms);
            k.ended.store(true, .release);
            k.count.add();
        }
    };
    var k: Keeper = .{};
    const t = try std.Thread.spawn(.{}, Keeper.run, .{&k});
    // The second is never counted.
    try std.testing.expect(!k.count.waitUnless(2, &k.ended));
    t.join();
    try std.testing.expect(!k.count.waitUnless(1, &k.ended));
    var none: std.atomic.Value(bool) = .init(false);
    try std.testing.expect(k.count.waitUnless(1, &none));
}

test "a bell rung before the wait isn't lost, and rings since the last take count once" {
    const bell = try Bell.open();
    defer bell.close();
    try std.testing.expect(!bell.take());
    bell.ring();
    bell.ring();
    try std.testing.expect(bell.take());
    try std.testing.expect(!bell.take());
    bell.ring();
    try bell.wait(); // rang already: returns at once
    try std.testing.expect(!bell.take());
    const thread = try std.Thread.spawn(.{ .stack_size = 512 * 1024 }, Bell.ring, .{bell});
    try bell.wait();
    thread.join();
}

fn ignoreSignal(_: linux.SIG) callconv(.c) void {}

fn interruptThenRing(tid: linux.pid_t, bell: Bell, rung: *std.atomic.Value(bool)) void {
    sys.sleepNs(30 * std.time.ns_per_ms);
    _ = linux.tgkill(linux.getpid(), tid, .USR2);
    sys.sleepNs(100 * std.time.ns_per_ms);
    rung.store(true, .release);
    bell.ring();
}

test "a caught signal doesn't end a bell's wait before it rings" {
    // A handler without SA_RESTART: poll comes back with EINTR (zui review 2026-12-11, ZUI-13).
    const action: linux.Sigaction = .{ .handler = .{ .handler = ignoreSignal }, .mask = linux.sigemptyset(), .flags = 0 };
    var old: linux.Sigaction = undefined;
    _ = try sys.check(linux.sigaction(.USR2, &action, &old));
    defer _ = linux.sigaction(.USR2, &old, null);
    const bell = try Bell.open();
    defer bell.close();
    var rung = std.atomic.Value(bool).init(false);
    const thread = try std.Thread.spawn(.{ .stack_size = 512 * 1024 }, interruptThenRing, .{ linux.gettid(), bell, &rung });
    defer thread.join();
    try bell.wait();
    try std.testing.expect(rung.load(.acquire));
}

test "a counter compares as tickets do, across the wrap" {
    try std.testing.expect(Counter.reached(5, 5));
    try std.testing.expect(Counter.reached(6, 5));
    try std.testing.expect(!Counter.reached(4, 5));
    // zui review 2026-12-11, ZUI-20: the count wrapped past the top to 0; the target was the top.
    try std.testing.expect(Counter.reached(0, std.math.maxInt(u32)));
    try std.testing.expect(Counter.reached(3, std.math.maxInt(u32) - 1));
    try std.testing.expect(!Counter.reached(std.math.maxInt(u32), 0));
    var c: Counter = .{ .value = std.math.maxInt(u32) };
    c.add();
    try std.testing.expectEqual(@as(u32, 0), c.get());
    c.waitFor(std.math.maxInt(u32)); // reached already: returns at once
}

test "a counter wakes a waiter once it reaches the target, and not before" {
    var handled: Counter = .{};
    var seen = std.atomic.Value(u32).init(0);
    const Waiter = struct {
        fn run(c: *Counter, out: *std.atomic.Value(u32)) void {
            c.waitFor(3);
            out.store(c.get(), .release);
        }
    };
    const thread = try std.Thread.spawn(.{ .stack_size = 512 * 1024 }, Waiter.run, .{ &handled, &seen });
    handled.add();
    handled.add();
    // Time for a waiter that wrongly woke early to say so.
    sys.sleepNs(20 * std.time.ns_per_ms);
    try std.testing.expectEqual(@as(u32, 0), seen.load(.acquire));
    handled.add();
    thread.join();
    try std.testing.expect(seen.load(.acquire) >= 3);
    handled.waitFor(2); // already past: returns at once
}

test "the queue keeps order, refuses past its limit and survives two threads" {
    var q: Queue(u32, 8) = .{};
    for (0..8) |i| try std.testing.expect(q.push(@intCast(i)));
    try std.testing.expect(!q.push(99));
    try std.testing.expectEqual(@as(?u32, 0), q.pop());
    try std.testing.expect(!q.pushBelow(5, 4));

    var big: Queue(u64, 64) = .{};
    const Pusher = struct {
        fn run(queue: *Queue(u64, 64)) void {
            var i: u64 = 0;
            while (i < 20_000) {
                if (queue.push(i)) i += 1;
            }
        }
    };
    const thread = try std.Thread.spawn(.{}, Pusher.run, .{&big});
    var expected: u64 = 0;
    while (expected < 20_000) {
        if (big.pop()) |got| {
            try std.testing.expectEqual(expected, got);
            expected += 1;
        }
    }
    thread.join();
}

test "a push wakes the poll of another thread, and the drain puts it back to sleep" {
    var q: Queue(u32, 4) = .{};
    try q.openWake();
    defer q.closeWake();
    var fds = [_]linux.pollfd{.{ .fd = q.wake_fd, .events = linux.POLL.IN, .revents = 0 }};
    try sys.poll(&fds, 0);
    try std.testing.expectEqual(@as(i16, 0), fds[0].revents);
    const thread = try std.Thread.spawn(.{ .stack_size = 512 * 1024 }, struct {
        fn run(queue: *Queue(u32, 4)) void {
            _ = queue.push(7);
        }
    }.run, .{&q});
    try sys.poll(&fds, null);
    thread.join();
    try std.testing.expect(fds[0].revents & linux.POLL.IN != 0);
    q.drainWake();
    try std.testing.expectEqual(@as(?u32, 7), q.pop());
    fds[0].revents = 0;
    try sys.poll(&fds, 0);
    try std.testing.expectEqual(@as(i16, 0), fds[0].revents);
}

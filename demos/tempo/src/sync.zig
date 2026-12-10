//! What the threads share. Zig 0.17 moved its mutex into `std.Io`, which wants an Io instance
//! threaded through every call, so this is a small futex lock (Drepper's three-state mutex,
//! "Futexes Are Tricky") and a counter one thread can wait on.

const std = @import("std");
const linux = std.os.linux;

pub const Mutex = struct {
    /// 0 free, 1 taken, 2 taken and someone waits.
    state: u32 = 0,

    pub fn lock(m: *Mutex) void {
        if (@cmpxchgStrong(u32, &m.state, 0, 1, .acquire, .monotonic) == null) return;
        while (@atomicRmw(u32, &m.state, .Xchg, 2, .acquire) != 0) {
            _ = linux.futex_4arg(&m.state, .{ .cmd = .WAIT, .private = true }, 2, null);
        }
    }

    pub fn unlock(m: *Mutex) void {
        if (@atomicRmw(u32, &m.state, .Sub, 1, .release) != 1) {
            @atomicStore(u32, &m.state, 0, .release);
            _ = linux.futex_3arg(&m.state, .{ .cmd = .WAKE, .private = true }, 1);
        }
    }
};

/// A number that only goes up; threads can wait for it to reach a value.
pub const Counter = struct {
    value: u32 = 0,

    pub fn add(self: *Counter) void {
        _ = @atomicRmw(u32, &self.value, .Add, 1, .release);
        _ = linux.futex_3arg(&self.value, .{ .cmd = .WAKE, .private = true }, std.math.maxInt(i32));
    }

    pub fn waitFor(self: *Counter, target: u32) void {
        while (true) {
            const now = @atomicLoad(u32, &self.value, .acquire);
            if (now >= target) return;
            _ = linux.futex_4arg(&self.value, .{ .cmd = .WAIT, .private = true }, now, null);
        }
    }
};

/// A first-in first-out queue of at most `capacity` items, never allocating.
pub fn Queue(comptime T: type, comptime capacity: usize) type {
    return struct {
        const Self = @This();

        mutex: Mutex = .{},
        items: [capacity]T = undefined,
        head: usize = 0,
        len: usize = 0,

        /// False if it was full.
        pub fn push(self: *Self, item: T) bool {
            self.mutex.lock();
            defer self.mutex.unlock();
            if (self.len == capacity) return false;
            self.items[(self.head + self.len) % capacity] = item;
            self.len += 1;
            return true;
        }

        pub fn pop(self: *Self) ?T {
            self.mutex.lock();
            defer self.mutex.unlock();
            if (self.len == 0) return null;
            const item = self.items[self.head];
            self.head = (self.head + 1) % capacity;
            self.len -= 1;
            return item;
        }

        pub fn popNewest(self: *Self) ?T {
            self.mutex.lock();
            defer self.mutex.unlock();
            if (self.len == 0) return null;
            self.len -= 1;
            return self.items[(self.head + self.len) % capacity];
        }
    };
}

/// An eventfd: one thread rings it, another polls or blocks on it.
pub const Bell = struct {
    fd: i32,

    pub fn open() !Bell {
        const rc = linux.eventfd(0, linux.EFD.CLOEXEC | linux.EFD.NONBLOCK);
        if (linux.errno(rc) != .SUCCESS) return error.EventFd;
        return .{ .fd = @intCast(rc) };
    }

    pub fn close(self: Bell) void {
        _ = linux.close(self.fd);
    }

    pub fn ring(self: Bell) void {
        const one: u64 = 1;
        _ = linux.write(self.fd, std.mem.asBytes(&one), 8);
    }

    /// Clears it; true if it had rung.
    pub fn take(self: Bell) bool {
        var n: u64 = 0;
        const rc = linux.read(self.fd, std.mem.asBytes(&n), 8);
        return linux.errno(rc) == .SUCCESS and n > 0;
    }

    /// Blocks until it rings (for threads with nothing else to watch).
    pub fn wait(self: Bell) void {
        var pfd = [1]linux.pollfd{.{ .fd = self.fd, .events = linux.POLL.IN, .revents = 0 }};
        _ = linux.poll(&pfd, 1, -1);
        _ = self.take();
    }
};

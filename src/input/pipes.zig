//! Bytes between two apps, through a pipe, without either keeping the other waiting: `Out` gives what we copied
//! to whoever asks, and a `Reading` takes what another app has. The clipboard and the picked words both use it.

const std = @import("std");
const os = @import("os");

const sys = os.sys;
const linux = std.os.linux;

/// How long the app we paste from may do nothing before the paste is given up. An app that reads what
/// we copied may take its time: it only loses its place to another one, and only after this long.
pub const patience_ns: u64 = 2 * std.time.ns_per_s;

/// Bytes others may read: what the app copied may be replaced while another app still reads it.
pub const Blob = struct {
    /// Who still needs them: the app, and each one reading.
    users: u32 = 1,
    bytes: []const u8,

    /// A copy of `bytes`, with one user.
    pub fn make(gpa: std.mem.Allocator, bytes: []const u8) !*Blob {
        const b = try gpa.create(Blob);
        errdefer gpa.destroy(b);
        b.* = .{ .bytes = try gpa.dupe(u8, bytes) };
        return b;
    }

    /// One user less. The last one frees them.
    pub fn drop(b: *Blob, gpa: std.mem.Allocator) void {
        b.users -= 1;
        if (b.users > 0) return;
        gpa.free(b.bytes);
        gpa.destroy(b);
    }
};

/// One app reading what we copied.
const Send = struct {
    fd: sys.fd_t = -1,
    blob: *Blob = undefined,
    /// How much of it is written.
    done: usize = 0,
    /// When it last took something.
    moved: u64 = 0,
};
/// The most reads at once. Some apps ask for every type there is at the same time, five for a text: that
/// is room for three of them. One more takes the place of whoever has read nothing for longest.
const max_sends = 16;

/// What other apps are reading of ours.
pub const Out = struct {
    gpa: std.mem.Allocator,
    sends: [max_sends]Send = @splat(.{}),
    /// Readable when one of them can take more; never ready while nothing is sent.
    fd: sys.fd_t = -1,

    /// Nothing is read yet.
    pub fn init(gpa: std.mem.Allocator) sys.Error!Out {
        return .{ .gpa = gpa, .fd = @intCast(try sys.check(linux.epoll_create1(linux.EPOLL.CLOEXEC))) };
    }

    /// Cuts short whoever still reads.
    pub fn deinit(o: *Out) void {
        for (&o.sends) |*s| if (s.fd >= 0) o.stop(s);
        if (o.fd >= 0) sys.close(o.fd);
        o.fd = -1;
    }

    /// An app asks for `blob`, to be written into `fd`, which is ours to close. Most of the time the pipe takes it all at once.
    pub fn give(o: *Out, blob: *Blob, fd: sys.fd_t, now: u64) void {
        const s = o.freeSend(now) orelse return sys.close(fd);
        sys.setNonblocking(fd, true) catch return sys.close(fd);
        blob.users += 1;
        s.* = .{ .fd = fd, .blob = blob, .moved = now };
        if (!o.write(s, now)) return;
        var event: linux.epoll_event = .{ .events = linux.EPOLL.OUT, .data = .{ .fd = fd } };
        _ = sys.check(linux.epoll_ctl(o.fd, linux.EPOLL.CTL_ADD, fd, &event)) catch o.stop(s);
    }

    /// A place for one more app to read from. When all are taken, whoever took nothing for longest gives
    /// its place up if that is past `patience_ns`: it hangs, or was forgotten.
    fn freeSend(o: *Out, now: u64) ?*Send {
        var idle = &o.sends[0];
        for (&o.sends) |*s| {
            if (s.fd < 0) return s;
            if (s.moved < idle.moved) idle = s;
        }
        if (now -| idle.moved < patience_ns) return null;
        o.stop(idle);
        return idle;
    }

    /// Writes what the other app has room for. False once it is over: all written, or the app
    /// gone. One that only waits (a pager, a slow remote desktop) isn't cut off for it: it would take
    /// the part it has for the whole. It costs a descriptor, and `fd` says when it goes. Only when
    /// every place is taken does the one that waited longest give up its own (`freeSend`).
    fn write(o: *Out, s: *Send, now: u64) bool {
        while (s.done < s.blob.bytes.len) {
            const n = sys.write(s.fd, s.blob.bytes[s.done..]) catch |err| switch (err) {
                error.Interrupted => continue,
                error.WouldBlock => return true,
                else => break,
            };
            s.done += n;
            s.moved = now;
        }
        o.stop(s);
        return false;
    }

    fn stop(o: *Out, s: *Send) void {
        // Taken out by hand: the app that sent us this end may still have it open, and then
        // closing ours alone leaves it in the set. (Fails when it was never put in, which is fine.)
        _ = linux.epoll_ctl(o.fd, linux.EPOLL.CTL_DEL, s.fd, null);
        sys.close(s.fd);
        s.blob.drop(o.gpa);
        s.* = .{};
    }

    /// Carries on with what other apps are reading. Call it on every update; it does nothing while
    /// nothing is being read.
    pub fn step(o: *Out, now: u64) void {
        for (&o.sends) |*s| if (s.fd >= 0) {
            _ = o.write(s, now);
        };
    }

    /// How many are still reading what we copied.
    pub fn sending(o: *const Out) usize {
        var n: usize = 0;
        for (&o.sends) |*s| n += @intFromBool(s.fd >= 0);
        return n;
    }
};

/// The two ends of a pipe to paste through: where we read, which never waits, and where the other app writes.
pub fn open() sys.Error![2]sys.fd_t {
    var ends: [2]sys.fd_t = undefined;
    _ = try sys.check(linux.pipe2(&ends, .{ .CLOEXEC = true }));
    // Only our end: the other app's is a pipe as it expects one, which waits.
    sys.setNonblocking(ends[0], true) catch |err| {
        for (ends) |fd| sys.close(fd);
        return err;
    };
    return ends;
}

/// Data on its way from another app, which writes it into `fd` and closes its end when done. The
/// app's loop waits on `fd` until `until`, and calls `step` each time it wakes. To drop a paste
/// that is no longer wanted, `deinit` it.
pub const Reading = struct {
    gpa: std.mem.Allocator,
    /// The reading end of the pipe, for `poll`; the Reading closes it.
    fd: sys.fd_t,
    /// What has arrived so far.
    got: std.ArrayList(u8) = .empty,
    /// The most bytes taken: past them `step` fails with `TooBig`.
    most: usize,
    /// When it is given up, monotonic ns, unless more arrives: then `step` fails with `TimedOut`.
    until: u64,

    /// Reads from `fd`, which is its own from here on.
    pub fn init(gpa: std.mem.Allocator, fd: sys.fd_t, most: usize) Reading {
        return .{ .gpa = gpa, .fd = fd, .most = most, .until = sys.monoNs() + patience_ns };
    }

    /// What `step` can fail with. After any of them there is nothing to paste.
    pub const Error = sys.Error || error{ OutOfMemory, TooBig, TimedOut };

    /// Ends it, whole or not, wipes what arrived (it may be a password) and frees it.
    pub fn deinit(r: *Reading) void {
        if (r.fd >= 0) sys.close(r.fd);
        r.fd = -1;
        std.crypto.secureZero(u8, r.got.items);
        r.got.deinit(r.gpa);
        r.got = .empty;
    }

    /// Makes room for `n` bytes more. What moves to a larger place is wiped in the old one: a list that grows by itself leaves it there.
    fn room(r: *Reading, n: usize) error{OutOfMemory}!void {
        const old = r.got.allocatedSlice();
        if (old.len - r.got.items.len >= n) return;
        var new: std.ArrayList(u8) = try .initCapacity(r.gpa, 2 * old.len + n);
        new.appendSliceAssumeCapacity(r.got.items);
        std.crypto.secureZero(u8, r.got.items);
        r.gpa.free(old);
        r.got = new;
    }

    /// Takes what has arrived, without waiting. True once it is all in `got`.
    pub fn step(r: *Reading, now: u64) Error!bool {
        while (true) {
            try r.room(4096);
            const n = sys.read(r.fd, r.got.unusedCapacitySlice()) catch |err| switch (err) {
                error.WouldBlock => return if (now >= r.until) error.TimedOut else false,
                error.Interrupted => continue,
                else => return err,
            };
            if (n == 0) return true;
            r.got.items.len += n;
            r.until = now +| patience_ns;
            if (r.got.items.len > r.most) return error.TooBig;
        }
    }
};

test "a pasted password that came in pieces is nowhere in the memory afterwards" {
    // Memory that is made larger by moving it, as most of it is: the old place stays as it was.
    const Moving = struct {
        all: std.heap.FixedBufferAllocator,

        fn alloc(ctx: *anyopaque, len: usize, a: std.mem.Alignment, at: usize) ?[*]u8 {
            const m: *@This() = @ptrCast(@alignCast(ctx));
            return m.all.allocator().rawAlloc(len, a, at);
        }
        fn resize(_: *anyopaque, _: []u8, _: std.mem.Alignment, _: usize, _: usize) bool {
            return false;
        }
        fn remap(ctx: *anyopaque, memory: []u8, a: std.mem.Alignment, len: usize, at: usize) ?[*]u8 {
            const new = alloc(ctx, len, a, at) orelse return null;
            @memcpy(new[0..@min(len, memory.len)], memory[0..@min(len, memory.len)]);
            return new;
        }
        fn free(_: *anyopaque, _: []u8, _: std.mem.Alignment, _: usize) void {}
    };
    const gpa = std.testing.allocator;
    const buffer = try gpa.alloc(u8, 1 << 20);
    defer gpa.free(buffer);
    @memset(buffer, 0);
    var moving: Moving = .{ .all = .init(buffer) };
    const ends = try open();
    var r: Reading = .init(.{ .ptr = &moving, .vtable = &.{ .alloc = Moving.alloc, .resize = Moving.resize, .remap = Moving.remap, .free = Moving.free } }, ends[0], 1 << 20);
    for (0..800) |_| {
        _ = try sys.write(ends[1], "correct horse battery staple ");
        try std.testing.expect(!try r.step(sys.monoNs()));
    }
    sys.close(ends[1]);
    try std.testing.expect(try r.step(sys.monoNs()));
    try std.testing.expectEqual(800 * 29, r.got.items.len);
    try std.testing.expect(std.mem.endsWith(u8, r.got.items, "battery staple "));
    r.deinit();
    try std.testing.expectEqual(null, std.mem.find(u8, buffer, "horse"));
}

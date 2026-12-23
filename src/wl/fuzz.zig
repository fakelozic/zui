//! Fuzzing the event decoder: whatever bytes the compositor sends, `Conn.next` and the decoders
//! must return an error or a message, never crash, read out of bounds or leak an fd.
//!
//! `zig build test-wl` runs the corpus and a few thousand mutated inputs from a fixed seed;
//! `zig build fuzz-wl --fuzz=1M` runs the fuzzer in earnest.

const std = @import("std");
const wire = @import("wire.zig");
const types = @import("types.zig");
const sys = @import("sys.zig");
const p = @import("protocol");

/// Interfaces of the objects the fuzzed connection has, chosen to cover every argument type:
/// strings (registry), fds (keyboard), fixed (pointer), arrays (toplevel), new ids (data device).
const Objects = .{ p.wl_registry, p.wl_keyboard, p.wl_pointer, p.xdg_toplevel, p.wl_data_device, p.wl_data_offer, p.wl_callback };

/// Ids of those objects: 2, 3, ... in that order; the display is 1.
fn idOf(comptime index: usize) u32 {
    return index + 2;
}

/// Feeds `input` to a client connection as if the server had sent it, and decodes whatever
/// comes out every way there is. Returns how many messages decoded cleanly.
fn exercise(input: []const u8) !usize {
    var c: wire.Conn = .{ .fd = -1 };
    defer c.deinit();
    c.objects[1] = .{ .interface = &p.wl_display.interface, .version = 1 };
    inline for (Objects, 0..) |I, i| {
        try std.testing.expectEqual(idOf(i), try c.create(&I.interface, I.version));
    }
    // A few real fds, as if they had come with the bytes, so fd arguments get decoded too.
    for (0..3) |_| {
        c.in_fds[c.in_fd_len] = try sys.sharedMemory("zui-fuzz", 0);
        c.in_fd_len += 1;
    }
    const len = @min(input.len, c.in.len);
    @memcpy(c.in[0..len], input[0..len]);
    c.in_end = len;

    var rounds: usize = 0;
    var decoded: usize = 0;
    // The fd is -1, so once the buffer is used up the read fails with Closed and this ends.
    while (c.next() catch null) |m| : (rounds += 1) {
        if (rounds > c.in.len) return error.TooManyMessages;
        var text: [256]u8 = undefined;
        var w: std.Io.Writer = .fixed(&text);
        w.print("{f}", .{m}) catch {};
        inline for (Objects) |I| {
            if (m.as(I) catch null) |event| {
                closeFds(I, event);
                decoded += 1;
            }
        }
        // The generic decoder sees the same bytes; it gets no fds once a typed decode took them.
        var args: [16]types.Arg = undefined;
        if (m.args(&args)) |list| {
            for (list) |a| if (a == .fd) sys.close(@backingInt(a.fd));
        } else |_| {}
        try std.testing.expect(c.in_start <= c.in_end and c.in_end <= c.in.len);
        try std.testing.expect(c.in_fd_len <= c.in_fds.len);
    }
    return decoded;
}

/// Closes the fds a decoded event carries.
fn closeFds(comptime I: type, event: I.Event) void {
    switch (event) {
        inline else => |payload| inline for (@typeInfo(@TypeOf(payload)).@"struct".field_names) |name| {
            if (@TypeOf(@field(payload, name)) == types.Fd) sys.close(@backingInt(@field(payload, name)));
        },
    }
}

/// `words` as bytes, behind the 4-byte length `Smith.slice` reads outside fuzz mode.
fn entry(comptime words: []const u32) []const u8 {
    comptime {
        var bytes: [4 + words.len * 4]u8 = undefined;
        std.mem.writeInt(u32, bytes[0..4], words.len * 4, .little);
        for (words, 0..) |word, i| std.mem.writeInt(u32, bytes[4 + i * 4 ..][0..4], word, .little);
        const out = bytes;
        return &out;
    }
}

/// Valid messages for the objects above, to start the fuzzer from.
const corpus = [_][]const u8{
    // wl_registry.global(7, "wl_output", 4), then global_remove(7)
    entry(&.{ 2, (32 << 16) | 0, 7, 10, 0x6f5f6c77, 0x75707475, 0x74, 4, 2, (12 << 16) | 1, 7 }),
    // wl_keyboard.keymap(1, fd, 64), then enter(serial, surface, keys [1, 2])
    entry(&.{ 3, (16 << 16) | 0, 1, 64, 3, (28 << 16) | 1, 5, 9, 8, 1, 2 }),
    // wl_pointer.motion(time, 1.5, -2.0)
    entry(&.{ 4, (20 << 16) | 2, 100, 384, 0xfffffe00 }),
    // xdg_toplevel.configure(640, 480, states [4])
    entry(&.{ 5, (24 << 16) | 0, 640, 480, 4, 4 }),
    // wl_data_device.data_offer(new 0xff000000), then wl_data_offer.offer("a/b") on it
    entry(&.{ 6, (12 << 16) | 0, 0xff000000, 0xff000000, (16 << 16) | 0, 4, 0x622f61 }),
    // wl_callback.done, then wl_display.delete_id and error
    entry(&.{ 8, (12 << 16) | 0, 1, 1, (12 << 16) | 1, 8, 1, (24 << 16) | 0, 5, 3, 4, 0x00646162 }),
};

fn testOne(_: void, smith: *std.testing.Smith) anyerror!void {
    var buf: [8192]u8 = undefined;
    const len = smith.slice(&buf);
    _ = try exercise(buf[0..len]);
}

test "fuzz: the event decoder" {
    try std.testing.fuzz({}, testOne, .{ .corpus = &corpus });
}

/// How many fds this process has open, from /proc/self/fd.
fn openFds() !usize {
    const dir: sys.fd_t = @intCast(try sys.check(std.os.linux.open("/proc/self/fd", .{ .DIRECTORY = true, .CLOEXEC = true }, 0)));
    defer sys.close(dir);
    var buf: [4096]u8 align(8) = undefined;
    var count: usize = 0;
    while (true) {
        const n = try sys.check(std.os.linux.getdents64(dir, &buf, buf.len));
        if (n == 0) break;
        var at: usize = 0;
        while (at < n) {
            const reclen = std.mem.readInt(u16, buf[at + 16 ..][0..2], .little);
            count += 1;
            at += reclen;
        }
    }
    // ".", ".." and the directory itself.
    return count - 3;
}

test "fuzz: mutated messages, a few thousand rounds from a fixed seed" {
    const fds_before = try openFds();
    // Every corpus entry decodes whole as it is (delete_id and error are the display's own).
    for (corpus, [_]usize{ 2, 2, 1, 1, 2, 1 }) |one, messages| try std.testing.expectEqual(messages, try exercise(one[4..]));
    var decoded: usize = 0;
    var prng: std.Random.DefaultPrng = .init(0x7a75692d776c);
    const random = prng.random();
    var buf: [1024]u8 = undefined;
    for (0..4000) |_| {
        const seed = corpus[random.uintLessThan(usize, corpus.len)][4..];
        var len: usize = @min(seed.len, buf.len);
        @memcpy(buf[0..len], seed[0..len]);
        for (0..1 + random.uintLessThan(usize, 4)) |_| {
            switch (random.uintLessThan(u8, 5)) {
                // Flip a bit; most often in a header or a length.
                0 => if (len > 0) {
                    buf[random.uintLessThan(usize, len)] ^= @as(u8, 1) << random.int(u3);
                },
                // Cut the end.
                1 => len = random.uintLessThan(usize, len + 1),
                // Put in an edge value as a whole word.
                2 => if (len >= 4) {
                    const at = random.uintLessThan(usize, len / 4) * 4;
                    const edges = [_]u32{ 0, 1, 0xffff, 0x10000, 0xffffffff, 0x7fffffff, 0xff000000, 8 << 16, 4096 << 16 };
                    std.mem.writeInt(u32, buf[at..][0..4], edges[random.uintLessThan(usize, edges.len)], .little);
                },
                // Repeat the start.
                3 => if (len > 0 and len * 2 <= buf.len) {
                    @memcpy(buf[len .. len * 2], buf[0..len]);
                    len *= 2;
                },
                // Random bytes at the end.
                else => if (len + 8 <= buf.len) {
                    random.bytes(buf[len..][0..8]);
                    len += 8;
                },
            }
        }
        decoded += try exercise(buf[0..len]);
    }
    // Most damage leaves some messages whole: the rounds reach the decoders, not just the header check.
    try std.testing.expect(decoded > 2000);
    // Every fd a decode took was closed, and every fd nobody decoded too.
    try std.testing.expectEqual(fds_before, try openFds());
}

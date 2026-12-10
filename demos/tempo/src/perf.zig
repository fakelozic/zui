//! Frame timing: what each frame cost on the CPU (building the instance list, uploading and
//! issuing the draw) and on the GPU (timer queries), the frame rate, and every heap allocation
//! the app makes, so a steady frame can prove it made none. Fixed-size rings: no allocation.

const std = @import("std");

pub const ring = 256;

pub const Perf = struct {
    cpu_us: [ring]f32 = @splat(0),
    gpu_us: [ring]f32 = @splat(0),
    /// Frame (vsync) times, for the frame rate.
    at: [ring]u64 = @splat(0),
    head: usize = 0,
    len: usize = 0,
    gpu_len: usize = 0,
    frames: u64 = 0,
    instances: usize = 0,
    draw_calls: u32 = 1,
    /// Allocations made inside frames since the app started drawing (should stay 0).
    frame_allocs: u64 = 0,
    /// Since the last report to the log.
    window_frames: u32 = 0,
    window_start: u64 = 0,

    pub fn record(p: *Perf, vsync: u64, cpu_ns: u64, gpu_ns: ?u64, instances: usize) void {
        p.cpu_us[p.head] = @as(f32, @floatFromInt(cpu_ns)) / 1000;
        p.gpu_us[p.head] = if (gpu_ns) |g| @as(f32, @floatFromInt(g)) / 1000 else -1;
        p.at[p.head] = vsync;
        p.head = (p.head + 1) % ring;
        p.len = @min(p.len + 1, ring);
        p.frames += 1;
        p.instances = instances;
        p.window_frames += 1;
    }

    /// The i-th most recent frame's CPU time, µs (0 is the newest).
    pub fn recentCpu(p: *const Perf, i: usize) f32 {
        if (i >= p.len) return 0;
        return p.cpu_us[(p.head + ring - 1 - i) % ring];
    }

    /// The i-th most recent frame's GPU time, µs (negative when no timing arrived for it).
    pub fn recentGpu(p: *const Perf, i: usize) f32 {
        if (i >= p.len) return -1;
        return p.gpu_us[(p.head + ring - 1 - i) % ring];
    }

    /// Frames shown in the second before `now`.
    pub fn fps(p: *const Perf, now: u64) f32 {
        var n: u32 = 0;
        var oldest: u64 = now;
        for (0..p.len) |i| {
            const t = p.at[(p.head + ring - 1 - i) % ring];
            if (now -| t > std.time.ns_per_s) break;
            n += 1;
            oldest = t;
        }
        if (n < 2) return 0;
        const span = @as(f32, @floatFromInt(now -| oldest)) / 1e9;
        // n frames over the span plus one frame interval.
        return @as(f32, @floatFromInt(n)) / @max(span + span / @as(f32, @floatFromInt(n - 1)), 1e-3);
    }

    /// Among the recent frames, how many came one or more vsyncs late: a gap to the frame
    /// before of 1.5 to 6 periods (longer gaps are idle pauses, not drops).
    pub fn missed(p: *const Perf, period_ns: u64) struct { late: u32, n: u32 } {
        var late: u32 = 0;
        var n: u32 = 0;
        if (p.len < 2 or period_ns == 0) return .{ .late = 0, .n = 0 };
        for (1..p.len) |i| {
            const t = p.at[(p.head + ring - i) % ring];
            const prev = p.at[(p.head + ring - 1 - i) % ring];
            const gap = t -| prev;
            if (gap > 6 * period_ns) continue;
            n += 1;
            if (gap * 2 > 3 * period_ns) late += 1;
        }
        return .{ .late = late, .n = n };
    }

    pub const Stats = struct { median: f32, p95: f32, n: usize };

    /// Median and 95th percentile of the last `most` frames' CPU (or GPU) times, µs.
    pub fn stats(p: *const Perf, gpu_side: bool, most: usize) Stats {
        var tmp: [ring]f32 = undefined;
        var n: usize = 0;
        for (0..@min(p.len, most)) |i| {
            const v = (if (gpu_side) p.gpu_us else p.cpu_us)[(p.head + ring - 1 - i) % ring];
            if (v < 0) continue;
            tmp[n] = v;
            n += 1;
        }
        if (n == 0) return .{ .median = 0, .p95 = 0, .n = 0 };
        std.mem.sort(f32, tmp[0..n], {}, std.sort.asc(f32));
        return .{ .median = tmp[n / 2], .p95 = tmp[@min(n - 1, (n * 95) / 100)], .n = n };
    }
};

/// An allocator that counts what passes through it.
pub const Counting = struct {
    child: std.mem.Allocator,
    count: u64 = 0,

    pub fn allocator(self: *Counting) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free } };
    }

    fn alloc(ctx: *anyopaque, len: usize, a: std.mem.Alignment, ra: usize) ?[*]u8 {
        const self: *Counting = @ptrCast(@alignCast(ctx));
        _ = @atomicRmw(u64, &self.count, .Add, 1, .monotonic);
        return self.child.rawAlloc(len, a, ra);
    }

    fn resize(ctx: *anyopaque, m: []u8, a: std.mem.Alignment, n: usize, ra: usize) bool {
        const self: *Counting = @ptrCast(@alignCast(ctx));
        _ = @atomicRmw(u64, &self.count, .Add, 1, .monotonic);
        return self.child.rawResize(m, a, n, ra);
    }

    fn remap(ctx: *anyopaque, m: []u8, a: std.mem.Alignment, n: usize, ra: usize) ?[*]u8 {
        const self: *Counting = @ptrCast(@alignCast(ctx));
        _ = @atomicRmw(u64, &self.count, .Add, 1, .monotonic);
        return self.child.rawRemap(m, a, n, ra);
    }

    fn free(ctx: *anyopaque, m: []u8, a: std.mem.Alignment, ra: usize) void {
        const self: *Counting = @ptrCast(@alignCast(ctx));
        self.child.rawFree(m, a, ra);
    }
};

test "stats of a known spread" {
    var p: Perf = .{};
    for (0..100) |i| p.record(i * 11_111_111, (i + 1) * 1000, null, 0);
    const s = p.stats(false, 100);
    try std.testing.expectApproxEqAbs(@as(f32, 51), s.median, 0.01);
    try std.testing.expectApproxEqAbs(@as(f32, 96), s.p95, 0.01);
    try std.testing.expectApproxEqAbs(@as(f32, 90), p.fps(99 * 11_111_111), 1.5);
}

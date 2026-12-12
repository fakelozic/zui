//! Shared-memory buffers for drawing on the CPU: one `wl_shm` pool cut into a few buffers of one
//! size, with release tracking and buffer age.
//!
//! Merged from ryos `shm.zig` (a pool of one or two buffers, released by id), lull's window
//! (`newBuffers`: XRGB, a stale rectangle per buffer, the pool destroyed once its buffers exist) and
//! lull's glass (ARGB, everything destroyed and made again on a resize). New here: up to four
//! buffers, both formats in one type, and buffer age through `zui.draw.BufferAge`, which replaces
//! lull's per-buffer stale rectangle: a buffer's damage is everything that changed since it was
//! last shown (PLAN.md §4.5).
//!
//! Memory: one memfd, mapped once. Its pages cost nothing until drawn on, so a second buffer that
//! is never needed costs nothing either.

const std = @import("std");
const os = @import("os");
const wl = @import("wl");
const draw = @import("draw");

const p = wl.protocol;

/// The most buffers in one pool (as many as `draw.BufferAge` tracks).
pub const max_buffers = draw.BufferAge.max_buffers;

/// What creating or resizing buffers can fail with.
pub const Error = wl.Error || os.sys.Error || error{
    /// A size of 0, or one whose bytes don't fit the protocol's 31-bit sizes.
    BadSize,
};

/// One `wl_buffer` in the pool.
pub const Buffer = struct {
    /// The `wl_buffer` id; 0 when there is none.
    id: u32 = 0,
    /// Attached and not yet released by the compositor: don't draw into it.
    busy: bool = false,
};

/// The `wl_shm` format code for a canvas format.
pub fn formatCode(format: draw.Format) u32 {
    return switch (format) {
        .xrgb8888 => p.wl_shm.Format.xrgb8888,
        .argb8888 => p.wl_shm.Format.argb8888,
    };
}

/// A pool of `count` buffers of one size and format. `.{}` holds none; `resize` makes them.
pub const Pool = struct {
    /// All the buffers' pixels, one after another.
    memory: []align(std.heap.page_size_min) u8 = &.{},
    /// The buffers; the first `count` are in use.
    buffers: [max_buffers]Buffer = @splat(.{}),
    /// How many buffers there are (0 until `resize`).
    count: u8 = 0,
    /// Each buffer's size in pixels.
    width: u32 = 0,
    /// Each buffer's height in pixels.
    height: u32 = 0,
    /// The pixel format of every buffer.
    format: draw.Format = .xrgb8888,
    /// What each buffer still has to catch up on (see `take`).
    age: draw.BufferAge = .{},

    /// Makes `count` buffers of `width` × `height` pixels in `format` (destroying any it had).
    /// Every buffer starts "fresh": the first frame drawn into each is drawn whole. On failure the
    /// pool holds none, and nothing it made is left on the connection.
    pub fn resize(pool: *Pool, c: *wl.Conn, shm: u32, width: u32, height: u32, format: draw.Format, count: u8) Error!void {
        if (width == 0 or height == 0 or count == 0 or count > max_buffers) return error.BadSize;
        const stride = std.math.mul(u32, width, 4) catch return error.BadSize;
        const one = std.math.mul(u32, stride, height) catch return error.BadSize;
        const total = std.math.mul(u32, one, count) catch return error.BadSize;
        if (total > std.math.maxInt(i32)) return error.BadSize;
        pool.deinit(c);

        const fd = try os.sys.sharedMemory("zui-shm", total);
        const memory = os.sys.mapShared(fd, total) catch |err| {
            os.sys.close(fd);
            return err;
        };
        errdefer os.sys.unmap(memory);
        // The connection closes the descriptor once it is sent; the mapping stays.
        const id = try p.wl_shm.create_pool(c, shm, @fromBackingInt(fd), @intCast(total));
        // The pool request may be queued already, so the compositor would keep the pool and its
        // memory until disconnect if a buffer below fails (zui review 2026-12-11, ZUI-04).
        errdefer p.wl_shm_pool.destroy(c, id) catch {};
        var made: [max_buffers]Buffer = @splat(.{});
        errdefer for (made[0..count]) |b| if (b.id != 0) p.wl_buffer.destroy(c, b.id) catch {};
        for (made[0..count], 0..) |*b, i| {
            b.id = try p.wl_shm_pool.create_buffer(c, id, @intCast(i * one), @intCast(width), @intCast(height), @intCast(stride), formatCode(format));
        }
        // The buffers keep the memory alive; the pool object itself isn't needed any more.
        try p.wl_shm_pool.destroy(c, id);
        pool.* = .{ .memory = memory, .buffers = made, .count = count, .width = width, .height = height, .format = format };
    }

    /// Destroys the buffers and unmaps the memory. A buffer still on screen stays on screen until
    /// the next commit: the compositor keeps what it needs.
    pub fn deinit(pool: *Pool, c: *wl.Conn) void {
        for (pool.buffers[0..pool.count]) |b| p.wl_buffer.destroy(c, b.id) catch {};
        os.sys.unmap(pool.memory);
        pool.* = .{};
    }

    /// Whether the pool holds buffers of this size and format.
    pub fn fits(pool: *const Pool, width: u32, height: u32, format: draw.Format) bool {
        return pool.count > 0 and pool.width == width and pool.height == height and pool.format == format;
    }

    /// A buffer the compositor isn't using, or null while every one is busy (a release event
    /// frees one). Of the free ones, the one with least to catch up on.
    pub fn acquire(pool: *const Pool) ?u8 {
        var best: ?u8 = null;
        var best_area: u64 = std.math.maxInt(u64);
        for (pool.buffers[0..pool.count], 0..) |b, i| {
            if (b.busy) continue;
            const area: u64 = if (pool.age.fresh[i]) std.math.maxInt(u64) - 1 else pool.age.pending[i].area();
            if (area < best_area) {
                best = @intCast(i);
                best_area = area;
            }
        }
        return best;
    }

    /// What buffer `index` must redraw before it is shown, if `changed` (device pixels) is this
    /// frame's damage: everything that changed since it was last shown, or the whole buffer the
    /// first time. Changes nothing, so a frame given up on can ask again; `shown` records it.
    pub fn needs(pool: *const Pool, index: u8, changed: *const draw.Region) draw.Region {
        if (pool.age.fresh[index]) return .of(.whole(pool.width, pool.height));
        var out = pool.age.pending[index];
        out.addRegion(changed);
        return out;
    }

    /// Records that buffer `index` was shown with `changed` redrawn: every other buffer missed
    /// `changed`, and this one is caught up.
    pub fn shown(pool: *Pool, index: u8, changed: *const draw.Region) void {
        pool.age.frame(changed);
        _ = pool.age.take(index, pool.width, pool.height);
    }

    /// `needs` and `shown` at once, for a frame that is sure to be shown.
    pub fn take(pool: *Pool, index: u8, changed: *const draw.Region) draw.Region {
        const out = pool.needs(index, changed);
        pool.shown(index, changed);
        return out;
    }

    /// Buffer `index`'s pixels, `width * height` of them, row after row.
    pub fn pixels(pool: *const Pool, index: u8) []u32 {
        const n = @as(usize, pool.width) * pool.height;
        const all: [*]u32 = @ptrCast(pool.memory.ptr);
        return all[index * n ..][0..n];
    }

    /// Marks buffer `index` as attached: it stays busy until the compositor releases it.
    pub fn markBusy(pool: *Pool, index: u8) void {
        pool.buffers[index].busy = true;
    }

    /// Takes a `wl_buffer.release` for one of this pool's buffers. True when it was one.
    pub fn handle(pool: *Pool, m: wl.Message) bool {
        if (!m.is(p.wl_buffer)) return false;
        for (pool.buffers[0..pool.count]) |*b| {
            if (b.id != m.id) continue;
            b.busy = false;
            return true;
        }
        return false;
    }
};

test "a pool's buffers are made, released by id, and caught up by age" {
    var c: wl.Conn = .{ .fd = -1 };
    defer c.deinit();
    c.objects[1] = .{ .interface = &p.wl_display.interface, .version = 1 };
    const shm = try c.create(&p.wl_shm.interface, 1);
    var pool: Pool = .{};
    try pool.resize(&c, shm, 8, 4, .argb8888, 2);
    defer pool.deinit(&c);
    try std.testing.expect(pool.fits(8, 4, .argb8888));
    try std.testing.expect(!pool.fits(8, 4, .xrgb8888));
    try std.testing.expectEqual(@as(usize, 32), pool.pixels(1).len);
    // The two buffers lie one after the other in one mapping.
    try std.testing.expectEqual(@intFromPtr(pool.pixels(0).ptr) + 32 * 4, @intFromPtr(pool.pixels(1).ptr));

    const first = pool.acquire().?;
    const whole = pool.take(first, &.{});
    try std.testing.expectEqual(@as(u64, 32), whole.area());
    pool.markBusy(first);
    const second = pool.acquire().?;
    try std.testing.expect(second != first);
    const small: draw.Region = .of(.{ .x0 = 0, .y0 = 0, .x1 = 2, .y1 = 2 });
    try std.testing.expectEqual(@as(u64, 32), pool.take(second, &small).area());
    pool.markBusy(second);
    try std.testing.expect(pool.acquire() == null);

    // A release frees only its own buffer, and only a wl_buffer message counts.
    const release: wl.Message = .{ .id = pool.buffers[first].id, .interface = &p.wl_buffer.interface, .opcode = 0, .body = &.{}, .conn = &c };
    try std.testing.expect(pool.handle(release));
    var other = release;
    other.id = 999;
    try std.testing.expect(!pool.handle(other));
    other = release;
    other.interface = &p.wl_callback.interface;
    try std.testing.expect(!pool.handle(other));
    try std.testing.expectEqual(first, pool.acquire().?);
    // The first buffer missed the small change while the second was drawn: it catches up on it.
    const catch_up = pool.take(first, &.{});
    try std.testing.expectEqual(@as(u64, 4), catch_up.area());
}

test "a resize that runs out of ids leaves no pool behind on the connection" {
    var c: wl.Conn = .{ .fd = -1 };
    defer c.deinit();
    c.objects[1] = .{ .interface = &p.wl_display.interface, .version = 1 };
    const shm = try c.create(&p.wl_shm.interface, 1);
    // Room for the pool and one buffer, not two (zui review 2026-12-11, ZUI-04).
    const last = c.objects.len - 1;
    for (c.objects[shm + 1 .. last - 1]) |*slot| slot.* = .{ .interface = &p.wl_callback.interface, .version = 1 };
    var pool: Pool = .{};
    try std.testing.expectError(error.TooManyObjects, pool.resize(&c, shm, 4, 4, .xrgb8888, 2));
    try std.testing.expectEqual(@as(u8, 0), pool.count);
    // Both the pool and the one buffer made were destroyed: their ids wait for delete_id.
    for ([_]usize{ last - 1, last }) |id| {
        try std.testing.expect(c.objects[id].interface != null);
        try std.testing.expect(c.objects[id].gone);
    }
}

test "a pool refuses sizes the protocol can't carry" {
    var c: wl.Conn = .{ .fd = -1 };
    var pool: Pool = .{};
    try std.testing.expectError(error.BadSize, pool.resize(&c, 2, 0, 4, .xrgb8888, 2));
    try std.testing.expectError(error.BadSize, pool.resize(&c, 2, 4, 4, .xrgb8888, 0));
    try std.testing.expectError(error.BadSize, pool.resize(&c, 2, 4, 4, .xrgb8888, max_buffers + 1));
    try std.testing.expectError(error.BadSize, pool.resize(&c, 2, 40_000, 40_000, .xrgb8888, 1));
    try std.testing.expectEqual(@as(u8, 0), pool.count);
    try std.testing.expectEqual(@as(u32, p.wl_shm.Format.xrgb8888), formatCode(.xrgb8888));
    try std.testing.expectEqual(@as(u32, p.wl_shm.Format.argb8888), formatCode(.argb8888));
}

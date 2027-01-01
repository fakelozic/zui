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
//! is never needed costs nothing either. `reclaim` gives back the pages of buffers nobody needs while
//! a surface is hidden (after Ghostty, which frees its swap chain then); the file keeps its size and
//! the `wl_buffer`s stay as they are, so the compositor is told nothing.

const std = @import("std");
const os = @import("os");
const wl = @import("wl");
const draw = @import("draw");

const p = wl.protocol;
const linux = std.os.linux;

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
    /// It is of the size before the last `resize` and still on the screen: it goes when the compositor
    /// releases it.
    old: bool = false,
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
    /// The `wl_shm_pool`, to cut buffers of another size from the same memory; 0 when there is none.
    id: u32 = 0,
    /// How far apart the buffers lie, in bytes: at least one's size.
    slot: usize = 0,
    /// How much of each slot has been drawn on, in bytes: more than one's size after the window shrank.
    drawn: [max_buffers]usize = @splat(0),
    /// How many pictures in a row were shown at this size.
    steady: u8 = 0,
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
    /// The buffer handed out to draw into and not shown yet (`Surface.begin` sets it, `shown`
    /// clears it): `reclaim` leaves it alone.
    drawing: ?u8 = null,
    /// The buffer shown last: `reclaim` leaves it alone, released or not. It has the least to catch
    /// up on, so where the compositor releases at once (Mutter) the next frame stays a small one.
    last_shown: ?u8 = null,

    /// Makes `count` buffers of `width` × `height` pixels in `format` (in place of any it had).
    /// Every buffer starts "fresh": the first frame drawn into each is drawn whole. On failure the
    /// pool holds none, and nothing it made is left on the connection.
    ///
    /// The memory is kept where it can be: while a window is being resized, every page of new memory is
    /// one the kernel has to find and clear, which took longer than drawing the window (3.1 ms a picture
    /// instead of 1.3 at 1800 × 1000, KWin 6.8.4, 2026-12-30).
    pub fn resize(pool: *Pool, c: *wl.Conn, shm: u32, width: u32, height: u32, format: draw.Format, count: u8) Error!void {
        if (width == 0 or height == 0 or count == 0 or count > max_buffers) return error.BadSize;
        const stride = std.math.mul(u32, width, 4) catch return error.BadSize;
        const one = std.math.mul(u32, stride, height) catch return error.BadSize;
        const total = std.math.mul(u32, one, count) catch return error.BadSize;
        if (total > std.math.maxInt(i32)) return error.BadSize;
        if (pool.recut(c, width, height, format, count, one)) |done| {
            if (done) return;
        } else |err| {
            pool.deinit(c);
            return err;
        }
        // It grew before and grows again: room for more of that. Pages nobody draws on cost nothing.
        const roomy = std.mem.alignForward(usize, one + one / 2, std.heap.pageSize());
        const slot = if (pool.count > 0 and one > pool.slot and roomy * count <= std.math.maxInt(i32)) roomy else one;
        pool.deinit(c);

        const all = slot * count;
        const fd = try os.sys.sharedMemory("zui-shm", all);
        const memory = os.sys.mapShared(fd, all) catch |err| {
            os.sys.close(fd);
            return err;
        };
        errdefer os.sys.unmap(memory);
        // The connection closes the descriptor once it is sent; the mapping stays.
        const id = try p.wl_shm.create_pool(c, shm, @fromBackingInt(fd), @intCast(all));
        // The pool request may be queued already, so the compositor would keep the pool and its
        // memory until disconnect if a buffer below fails (zui review 2026-12-11, ZUI-04).
        errdefer p.wl_shm_pool.destroy(c, id) catch {};
        var made: [max_buffers]Buffer = @splat(.{});
        errdefer for (made[0..count]) |b| if (b.id != 0) p.wl_buffer.destroy(c, b.id) catch {};
        for (made[0..count], 0..) |*b, i| {
            b.id = try p.wl_shm_pool.create_buffer(c, id, @intCast(i * slot), @intCast(width), @intCast(height), @intCast(stride), formatCode(format));
        }
        pool.* = .{ .memory = memory, .id = id, .slot = slot, .buffers = made, .count = count, .width = width, .height = height, .format = format };
    }

    /// `resize` in the memory there is. False: it doesn't fit, would keep more than twice what is needed, or the
    /// compositor still has every buffer.
    fn recut(pool: *Pool, c: *wl.Conn, width: u32, height: u32, format: draw.Format, count: u8, one: usize) Error!bool {
        if (pool.count != count or pool.id == 0 or one > pool.slot) return false;
        if (one < @as(usize, pool.width) * pool.height * 4 / 2) return false;
        const free = for (pool.buffers[0..count]) |b| {
            if (!b.busy) break true;
        } else false;
        if (!free) return false;
        pool.width = width;
        pool.height = height;
        pool.format = format;
        pool.age = .{};
        pool.drawing = null;
        pool.last_shown = null;
        pool.steady = 0;
        for (pool.buffers[0..count], 0..) |*b, i| {
            // What is on the screen stays there, untouched, until something else is.
            if (b.busy) {
                b.old = true;
                continue;
            }
            const was = b.id;
            b.* = .{};
            if (was != 0) try p.wl_buffer.destroy(c, was);
            try pool.make(c, @intCast(i));
        }
        return true;
    }

    /// Makes sure slot `index` has a buffer of the pool's size: one that was `old` has none once it is released.
    pub fn make(pool: *Pool, c: *wl.Conn, index: u8) Error!void {
        const b = &pool.buffers[index];
        if (b.id != 0) return;
        b.* = .{ .id = try p.wl_shm_pool.create_buffer(c, pool.id, @intCast(index * pool.slot), @intCast(pool.width), @intCast(pool.height), @intCast(pool.width * 4), formatCode(pool.format)) };
    }

    /// Gives back what the buffers drew on when they were larger. `shown` does it once the size stays: again each
    /// time, as one that was still on the screen comes back later.
    pub fn trim(pool: *Pool) void {
        const page = std.heap.pageSize();
        const one = pool.size();
        for (pool.buffers[0..pool.count], pool.drawn[0..pool.count], 0..) |b, *drawn, i| {
            if (b.old or drawn.* <= one) continue;
            const start = std.mem.alignForward(usize, i * pool.slot + one, page);
            // The next slot may begin inside this one's last page.
            const end = std.mem.alignBackward(usize, i * pool.slot + drawn.*, page);
            drawn.* = one;
            if (start < end) _ = linux.madvise(pool.memory[start..].ptr, end - start, linux.MADV.REMOVE);
        }
    }

    /// Destroys the buffers and unmaps the memory. A buffer still on screen stays on screen until
    /// the next commit: the compositor keeps what it needs.
    pub fn deinit(pool: *Pool, c: *wl.Conn) void {
        for (pool.buffers[0..pool.count]) |b| if (b.id != 0) p.wl_buffer.destroy(c, b.id) catch {};
        if (pool.id != 0) p.wl_shm_pool.destroy(c, pool.id) catch {};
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
        var least: u64 = std.math.maxInt(u64);
        for (pool.buffers[0..pool.count], 0..) |b, i| {
            if (b.busy) continue;
            const work: u64 = if (pool.age.fresh[i]) std.math.maxInt(u64) - 1 else pool.age.pending[i].work();
            if (work < least) {
                best = @intCast(i);
                least = work;
            }
        }
        return best;
    }

    /// Records what `changed` (device pixels) since the last call, for every buffer.
    pub fn record(pool: *Pool, changed: *const draw.Todo) void {
        pool.age.frame(changed);
    }

    /// Copies the picture on the screen into the buffer `empty` names. The next change is then drawn as small as it is.
    /// Without this the first change after a start, a click say, drew the whole window into memory the kernel had yet to hand
    /// out: 10.7 ms instead of 0.3 at 1800 × 1000 (KWin 6.8.4, 2026-12-30). So it is for a quiet moment; a frame that
    /// can't wait for one still gains a third by it.
    pub fn prepare(pool: *Pool) void {
        const to = pool.empty() orelse return;
        const from = pool.last_shown.?;
        const one = pool.size();
        const page = std.heap.pageSize();
        var at: usize = 0;
        while (at < one) {
            const n = @min(one - at, batch);
            const start = to * pool.slot + at;
            // Where it was never drawn on, the kernel hands out its memory for a batch at a time, which takes a fifth to a third
            // less than page after page. Refused, they come one by one.
            if (at + n > pool.drawn[to]) {
                const first = std.mem.alignBackward(usize, start, page);
                _ = linux.madvise(pool.memory[first..].ptr, start + n - first, populate_write);
            }
            @memcpy(pool.memory[start..][0..n], pool.memory[from * pool.slot + at ..][0..n]);
            at += n;
        }
        pool.age.pending[to] = pool.age.pending[from];
        pool.age.fresh[to] = false;
        pool.drawn[to] = @max(pool.drawn[to], one);
    }

    /// The buffer the next frame would have to draw whole, where the compositor keeps the one it shows (KWin). Null where
    /// one is ready.
    pub fn empty(pool: *const Pool) ?u8 {
        const from = pool.last_shown orelse return null;
        if (!pool.buffers[from].busy or pool.age.fresh[from] or pool.drawing != null) return null;
        var found: ?u8 = null;
        for (pool.buffers[0..pool.count], 0..) |b, i| if (!b.busy) {
            if (!pool.age.fresh[i]) return null;
            if (found == null) found = @intCast(i);
        };
        return found;
    }

    /// The bytes of one buffer.
    fn size(pool: *const Pool) usize {
        return @as(usize, pool.width) * pool.height * 4;
    }

    /// Copied at a time: small enough that the memory is still in the processor's cache when it is written.
    const batch = 256 * 1024;
    /// `MADV_POPULATE_WRITE` (Linux 5.14), which std doesn't name.
    const populate_write = 23;

    /// Readies buffer `index` to be drawn: moves the pixels that only scrolled since it was last
    /// shown, and returns what must be redrawn, the whole buffer the first time. Until `shown` it
    /// goes on asking for that, so a frame given up on loses nothing.
    pub fn ready(pool: *Pool, index: u8) draw.Region {
        pool.drawn[index] = @max(pool.drawn[index], pool.size());
        if (pool.age.fresh[index]) return .of(.whole(pool.width, pool.height));
        const todo = &pool.age.pending[index];
        if (todo.move) |m| draw.movePixels(pool.pixels(index), pool.width, m);
        todo.move = null;
        return todo.redraw;
    }

    /// Records that buffer `index` was shown, with what `changed` since `ready` drawn too: every
    /// other buffer missed that, and this one is caught up.
    pub fn shown(pool: *Pool, index: u8, changed: *const draw.Todo) void {
        pool.age.frame(changed);
        _ = pool.age.take(index, pool.width, pool.height);
        pool.last_shown = index;
        pool.drawing = null;
        pool.steady +|= 1;
        if (pool.steady >= 2) pool.trim();
    }

    /// `record`, `ready` and `shown` at once, for a frame that is sure to be shown.
    pub fn take(pool: *Pool, index: u8, changed: *const draw.Todo) draw.Region {
        pool.record(changed);
        const out = pool.ready(index);
        pool.shown(index, &.{});
        return out;
    }

    /// Buffer `index`'s pixels, `width * height` of them, row after row.
    pub fn pixels(pool: *const Pool, index: u8) []u32 {
        const n = @as(usize, pool.width) * pool.height;
        const all: [*]u32 = @ptrCast(pool.memory.ptr);
        return all[index * (pool.slot / 4) ..][0..n];
    }

    /// Whether `reclaim` has something to give back.
    pub fn reclaimable(pool: *const Pool) bool {
        for (0..pool.count) |i| if (pool.spare(@intCast(i)) != null) return true;
        return false;
    }

    /// Gives back the memory of every spare buffer: drawn on, released by the compositor, not the
    /// one shown last and not being drawn. Each is drawn whole when next used. Only pages wholly
    /// inside a buffer go, as neighbours can share one. `prepare` fills one again. Returns the bytes given back.
    pub fn reclaim(pool: *Pool) usize {
        var bytes: usize = 0;
        for (0..pool.count) |i| {
            const pages = pool.spare(@intCast(i)) orelse continue;
            // Marked first, whatever the kernel answers: a refusal then costs one whole redraw, never
            // a wrong pixel, and isn't tried again until the buffer has been drawn.
            pool.age.fresh[i] = true;
            pool.age.pending[i].clear();
            pool.drawn[i] = 0;
            // The mapping is shared: this empties the file's pages, not only our view of them.
            if (linux.errno(linux.madvise(pages.ptr, pages.len, linux.MADV.REMOVE)) == .SUCCESS) bytes += pages.len;
        }
        return bytes;
    }

    /// The whole pages inside buffer `i`, when it is one `reclaim` may empty.
    fn spare(pool: *const Pool, i: u8) ?[]align(std.heap.page_size_min) u8 {
        if (pool.buffers[i].busy or pool.drawn[i] == 0 or pool.drawing == i or pool.last_shown == i) return null;
        // The kernel's page size, which can be larger than the target's smallest (arm64: 4 to 64 KiB).
        const page = std.heap.pageSize();
        const one = pool.size();
        const start = std.mem.alignForward(usize, i * pool.slot, page);
        // All it ever drew on, when it was larger.
        const end = std.mem.alignBackward(usize, i * pool.slot + @max(one, pool.drawn[i]), page);
        return if (start < end) @alignCast(pool.memory[start..end]) else null;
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
            if (b.old) {
                // Of a size gone by. `make` cuts the new one when it is needed.
                p.wl_buffer.destroy(m.conn, b.id) catch {};
                b.* = .{};
            }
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
    const small: draw.Todo = .{ .redraw = .of(.{ .x0 = 0, .y0 = 0, .x1 = 2, .y1 = 2 }) };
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

    // A scroll by one row, in a frame that is given up on twice: its pixels move once, and what is
    // left to draw is asked for until the buffer is shown.
    const px = pool.pixels(first);
    for (px, 0..) |*q, i| q.* = @intCast(i);
    const last_row: draw.DeviceRect = .{ .x0 = 0, .y0 = 3, .x1 = 8, .y1 = 4 };
    pool.record(&.{ .move = .{ .area = .whole(8, 4), .dy = -1 }, .redraw = .of(last_row) });
    for (0..3) |_| {
        const left = pool.ready(first);
        try std.testing.expectEqualSlices(draw.DeviceRect, &.{last_row}, left.items());
        for (px[0..24], 8..) |q, i| try std.testing.expectEqual(@as(u32, @intCast(i)), q);
    }
    pool.shown(first, &.{});
    try std.testing.expect(pool.ready(first).isEmpty());
}

/// How many pages of `memory` hold something (shared memory's pages go when a hole is made in them).
fn resident(memory: []align(std.heap.page_size_min) const u8) !usize {
    var seen: [4096]u8 = undefined;
    const n = std.math.divCeil(usize, memory.len, std.heap.pageSize()) catch unreachable;
    if (linux.errno(linux.syscall3(.mincore, @intFromPtr(memory.ptr), memory.len, @intFromPtr(&seen))) != .SUCCESS) return error.Failed;
    var count: usize = 0;
    for (seen[0..n]) |s| count += s & 1;
    return count;
}

test "reclaim empties only whole pages of spare buffers, at odd sizes, and never a busy, shown or drawn one" {
    const page = std.heap.pageSize();
    var c: wl.Conn = .{ .fd = -1 };
    defer c.deinit();
    c.objects[1] = .{ .interface = &p.wl_display.interface, .version = 1 };
    const shm = try c.create(&p.wl_shm.interface, 1);
    // Buffers that end inside a page, one that ends on one, and one smaller than a page.
    for ([_][2]u32{ .{ 333, 257 }, .{ 501, 301 }, .{ 256, 256 }, .{ 7, 5 } }) |size| {
        var pool: Pool = .{};
        try pool.resize(&c, shm, size[0], size[1], .xrgb8888, 4);
        defer pool.deinit(&c);
        try std.testing.expect(!pool.reclaimable()); // nothing drawn yet
        // All four shown in turn; 3 last. 0 is with the compositor and 1 handed out again.
        for (0..4) |i| {
            _ = pool.ready(@intCast(i));
            @memset(pool.pixels(@intCast(i)), 0xff000001 + @as(u32, @intCast(i)));
            pool.shown(@intCast(i), &.{ .redraw = .of(.whole(size[0], size[1])) });
        }
        pool.markBusy(0);
        pool.drawing = 1;
        const full = try resident(pool.memory);

        const one = @as(usize, size[0]) * size[1] * 4;
        const start = std.mem.alignForward(usize, 2 * one, page);
        const end = std.mem.alignBackward(usize, 3 * one, page);
        const expected = if (end > start) end - start else 0;
        try std.testing.expectEqual(expected > 0, pool.reclaimable());
        try std.testing.expectEqual(expected, pool.reclaim());
        try std.testing.expectEqual(full - expected / page, try resident(pool.memory));
        // The others keep every pixel, also in the pages they share with the emptied one.
        for ([_]u8{ 0, 1, 3 }) |i| {
            for (pool.pixels(i)) |v| try std.testing.expectEqual(0xff000001 + @as(u32, i), v);
            try std.testing.expect(!pool.age.fresh[i]);
        }
        // Emptied once: nothing more to do until it has been drawn and shown again.
        try std.testing.expect(!pool.reclaimable());
        try std.testing.expectEqual(@as(usize, 0), pool.reclaim());
        try std.testing.expectEqual(expected > 0, pool.age.fresh[2]);
        if (expected > 0) try std.testing.expectEqual(@as(u64, size[0]) * size[1], pool.ready(2).area());

        // Shown, a buffer is no longer being drawn; another one shown makes it spare in turn.
        pool.shown(1, &.{});
        try std.testing.expect(pool.drawing == null and pool.last_shown == 1);
        try std.testing.expectEqual(expected > 0, pool.reclaimable()); // 3 now
    }
}

test "a reclaim also takes what a buffer drew on when the window was larger" {
    var c: wl.Conn = .{ .fd = -1 };
    defer c.deinit();
    c.objects[1] = .{ .interface = &p.wl_display.interface, .version = 1 };
    const shm = try c.create(&p.wl_shm.interface, 1);
    var pool: Pool = .{};
    defer pool.deinit(&c);
    try pool.resize(&c, shm, 512, 512, .xrgb8888, 2);
    _ = pool.ready(0);
    @memset(pool.pixels(0), 1);
    pool.shown(0, &.{});
    try pool.resize(&c, shm, 480, 480, .xrgb8888, 2);
    // Only the other one is shown at the new size.
    _ = pool.ready(1);
    @memset(pool.pixels(1), 1);
    pool.shown(1, &.{});
    try std.testing.expectEqual(@as(usize, 512 * 512 * 4), pool.reclaim());
    try std.testing.expect(!pool.reclaimable() and pool.age.fresh[0]);
}

test "a reclaim the kernel refuses costs a whole redraw and isn't tried again" {
    var c: wl.Conn = .{ .fd = -1 };
    defer c.deinit();
    c.objects[1] = .{ .interface = &p.wl_display.interface, .version = 1 };
    const shm = try c.create(&p.wl_shm.interface, 1);
    var pool: Pool = .{};
    try pool.resize(&c, shm, 128, 64, .xrgb8888, 2);
    defer pool.deinit(&c);
    for (0..2) |i| {
        _ = pool.ready(@intCast(i));
        @memset(pool.pixels(@intCast(i)), 0xff00ff00);
        pool.shown(@intCast(i), &.{});
    }
    // Locked pages can't be taken away (madvise(2): EINVAL).
    if (linux.errno(linux.mlock(pool.memory.ptr, pool.memory.len)) != .SUCCESS) return error.SkipZigTest;
    try std.testing.expectEqual(@as(usize, 0), pool.reclaim());
    try std.testing.expect(pool.age.fresh[0] and !pool.reclaimable());
    for (pool.pixels(0)) |v| try std.testing.expectEqual(@as(u32, 0xff00ff00), v);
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

test "trim gives back what a larger size drew on, and nothing that is in use" {
    const slot = 200 * 200 * 4;
    const fd = try os.sys.sharedMemory("trim", slot * 2);
    defer os.sys.close(fd);
    const memory = try os.sys.mapShared(fd, slot * 2);
    defer os.sys.unmap(memory);
    @memset(memory, 7);
    var pool: Pool = .{ .memory = memory, .slot = slot, .count = 2, .width = 100, .height = 100, .drawn = @splat(slot) };
    pool.buffers[1].old = true; // still on the screen, at the larger size
    pool.trim();
    for (pool.pixels(0)) |v| try std.testing.expectEqual(@as(u32, 0x07070707), v);
    try std.testing.expectEqual(@as(u8, 0), memory[slot - 2 * std.heap.pageSize()]);
    for (memory[slot..]) |v| try std.testing.expectEqual(@as(u8, 7), v);
    pool.buffers[1].old = false;
    pool.trim();
    for (pool.pixels(1)) |v| try std.testing.expectEqual(@as(u32, 0x07070707), v);
    try std.testing.expectEqual(@as(u8, 0), memory[slot * 2 - 2 * std.heap.pageSize()]);
}

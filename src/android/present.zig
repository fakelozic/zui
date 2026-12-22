//! Putting a CPU frame in an Android window.
//!
//! zui draws into a back buffer of its own words (0xAARRGGBB: bytes B, G, R, A in memory) that
//! always holds the whole current frame, and redraws only a frame's damage there. Getting it on
//! screen is the expensive part, and there are two ways:
//!
//! - **Layer** (Android 16+): a child `ASurfaceControl` of the window shows three
//!   `AHardwareBuffer`s of our own, in turn. Each buffer remembers what has changed since it was
//!   last shown (`Buffer.stale`), so a frame copies just that from the back buffer, and tells
//!   SurfaceFlinger the damage. Android 16's `ASurfaceTransaction_setBufferWithRelease` says when
//!   each buffer is free again, so none is written while the screen still reads it.
//! - **Lock** (before 16): `ANativeWindow_lock` with the damage's bounds. It is simple, but
//!   Android copies the whole previous frame into each buffer it hands out: on a 1084 × 2412
//!   phone (Android 17, 2026-12-14) the lock took 3.4 ms a frame for a press that changed 85,000
//!   pixels, against 0.14 ms for our own copy.
//!
//! With the phone on its side the layer's buffers are laid out along the panel, not the way they
//! are seen (`Quarter`): the display then has nothing to turn. Left to turn a whole 2412 x 1084
//! frame itself, it held each buffer so long that 5 to 19 of 100 frames came late; ready turned, 1
//! to 4 of 130 (Android 17, 120 Hz, 2026-12-22). The lock has no such choice.
//!
//! Both buffers are RGBX (the formats every device must support for the CPU are RGBA and RGBX;
//! the NDK has no BGRA), so the copy swaps red and blue on the way.

const std = @import("std");
const os = @import("os");
const draw = @import("draw");
const ndk = @import("ndk.zig");

const DeviceRect = draw.DeviceRect;
const linux = std.os.linux;

/// Copies `area` of `src` (zui's words) into `dst` (RGBX words), swapping red and blue. Both
/// strides are in pixels; `area` must lie inside both.
pub fn copySwizzled(dst: []u32, dst_stride: usize, src: []const u32, src_stride: usize, area: DeviceRect) void {
    if (area.isEmpty()) return;
    const x0: usize = @intCast(area.x0);
    const w: usize = @intCast(area.x1 - area.x0);
    var y: usize = @intCast(area.y0);
    while (y < @as(usize, @intCast(area.y1))) : (y += 1) {
        swizzleRow(dst[y * dst_stride + x0 ..][0..w], src[y * src_stride + x0 ..][0..w]);
    }
}

/// How far the screen is turned from the way it is built (`Surface.ROTATION_*`), for the quarter
/// turns. The display reads its rows along the panel, so on its side a frame laid out the way it
/// is seen has to be turned by the display hardware on every frame, and that holds on to the
/// buffers longer. A buffer that is laid out along the panel already is scanned out as it is.
pub const Quarter = enum {
    none,
    /// `ROTATION_90`: the phone turned anticlockwise.
    left,
    /// `ROTATION_270`: the phone turned clockwise.
    right,

    /// From Android's hint for the window (`SurfaceControl.BUFFER_TRANSFORM_*`), which is the turn
    /// the display will make: 90 at `ROTATION_90`, so the buffer is turned the other way. Upside
    /// down needs no turn: the rows still run along the panel.
    pub fn fromHint(hint: i32) Quarter {
        return switch (hint) {
            ndk.transform_rotate_90 => .left,
            ndk.transform_rotate_270 => .right,
            else => .none,
        };
    }

    /// Where `area` of a `w` x `h` frame lies in a buffer laid out along the panel.
    fn place(q: Quarter, area: DeviceRect, w: u32, h: u32) DeviceRect {
        const fw: i32 = @intCast(w);
        const fh: i32 = @intCast(h);
        return switch (q) {
            .none => area,
            .left => .{ .x0 = fh - area.y1, .y0 = area.x0, .x1 = fh - area.y0, .y1 = area.x1 },
            .right => .{ .x0 = area.y0, .y0 = fw - area.x1, .x1 = area.y1, .y1 = fw - area.x0 },
        };
    }

    /// What turns such a buffer back to how it is seen.
    fn transform(q: Quarter) i32 {
        return switch (q) {
            .none => 0,
            .left => ndk.transform_rotate_270,
            .right => ndk.transform_rotate_90,
        };
    }
};

/// `copySwizzled` into a buffer laid out along the panel: `area` is of the `w` x `h` frame `src`
/// (its rows `w` pixels apart), and lands at `q.place(area)` in `dst`.
pub fn copyTurned(q: Quarter, dst: []u32, dst_stride: usize, src: []const u32, w: u32, h: u32, area: DeviceRect) void {
    if (q == .none) return copySwizzled(dst, dst_stride, src, w, area);
    if (area.isEmpty()) return;
    const to = q.place(area, w, h);
    const n: usize = @intCast(to.x1 - to.x0);
    var y: i32 = to.y0;
    while (y < to.y1) : (y += 1) {
        const row = dst[@as(usize, @intCast(y)) * dst_stride + @as(usize, @intCast(to.x0)) ..][0..n];
        // A row of the buffer is a column of the frame, read upwards or downwards.
        switch (q) {
            .none => unreachable,
            .left => {
                var from = @as(usize, @intCast(area.y1 - 1)) * w + @as(usize, @intCast(y));
                for (row, 0..) |*d, i| {
                    d.* = swizzle(src[from]);
                    if (i + 1 < n) from -= w;
                }
            },
            .right => {
                var from = @as(usize, @intCast(area.y0)) * w + (w - 1 - @as(usize, @intCast(y)));
                for (row) |*d| {
                    d.* = swizzle(src[from]);
                    from += w;
                }
            },
        }
    }
}

/// One row: 0xAARRGGBB to 0xAABBGGRR (the alpha byte is kept; RGBX ignores it).
pub fn swizzleRow(dst: []u32, src: []const u32) void {
    const n = 8;
    const V = @Vector(n, u32);
    var i: usize = 0;
    while (i + n <= src.len) : (i += n) {
        const s: V = src[i..][0..n].*;
        dst[i..][0..n].* = (s & @as(V, @splat(0xff00ff00))) | ((s >> @splat(16)) & @as(V, @splat(0xff))) | ((s & @as(V, @splat(0xff))) << @splat(16));
    }
    while (i < src.len) : (i += 1) dst[i] = swizzle(src[i]);
}

/// One pixel of `swizzleRow`.
pub fn swizzle(s: u32) u32 {
    return (s & 0xff00ff00) | ((s >> 16) & 0xff) | ((s & 0xff) << 16);
}

/// What a present did.
pub const Result = enum {
    /// On its way to the screen.
    shown,
    /// Every buffer is still on screen or queued: try again next vsync (nothing is lost).
    busy,
    /// The window wouldn't take it (it is going away).
    failed,
};

/// The Android 16 and 13 functions the layer needs, looked up at run time.
const Api = struct {
    set_buffer: ndk.SetBufferWithRelease,
    set_frame_timeline: ?ndk.SetFrameTimeline,

    fn load() ?Api {
        const lib = std.c.dlopen("libandroid.so", .{ .NOW = true }) orelse return null;
        return .{
            .set_buffer = @ptrCast(@alignCast(std.c.dlsym(lib, "ASurfaceTransaction_setBufferWithRelease") orelse return null)),
            .set_frame_timeline = @ptrCast(@alignCast(std.c.dlsym(lib, "ASurfaceTransaction_setFrameTimeline"))),
        };
    }
};

/// One of the layer's buffers.
const Buffer = struct {
    hb: *ndk.AHardwareBuffer,
    /// Pixels per row.
    stride: u32,
    /// Handed to SurfaceFlinger and not yet released. Cleared by the release callback.
    queued: std.atomic.Value(bool) = .init(false),
    /// The release fence (wait for it before writing), or -1.
    fence: std.atomic.Value(i32) = .init(-1),
    /// What changed since this buffer was last written (app thread only).
    stale: draw.Region = .{},
    /// When SurfaceFlinger last gave it back, in the order releases came (0: never queued).
    released: std.atomic.Value(u64) = .init(0),

    /// Releases so far, to order them.
    var releases: std.atomic.Value(u64) = .init(0);

    fn onRelease(context: ?*anyopaque, fence: c_int) callconv(.c) void {
        const b: *Buffer = @ptrCast(@alignCast(context.?));
        const old = b.fence.swap(fence, .acq_rel);
        if (old >= 0) os.sys.close(old);
        b.released.store(releases.fetchAdd(1, .monotonic) + 1, .release);
        b.queued.store(false, .release);
    }
};

/// Three buffers of one size. SurfaceFlinger may hold one on screen and one queued; the third is
/// written.
const Ring = struct {
    buffers: [3]Buffer,
    /// The frame's size; the buffers' own is the other way round with a quarter turn.
    width: u32,
    height: u32,
    quarter: Quarter,

    fn create(gpa: std.mem.Allocator, w: u32, h: u32, quarter: Quarter) !*Ring {
        const ring = try gpa.create(Ring);
        errdefer gpa.destroy(ring);
        ring.width = w;
        ring.height = h;
        ring.quarter = quarter;
        var made: usize = 0;
        errdefer for (ring.buffers[0..made]) |b| ndk.AHardwareBuffer_release(b.hb);
        for (&ring.buffers) |*b| {
            const desc: ndk.AHardwareBuffer_Desc = .{
                .width = if (quarter == .none) w else h,
                .height = if (quarter == .none) h else w,
                .layers = 1,
                .format = @intCast(ndk.format_rgbx_8888),
                .usage = ndk.hardware_buffer_usage_cpu_write_often | ndk.hardware_buffer_usage_gpu_sampled_image | ndk.hardware_buffer_usage_composer_overlay,
            };
            var hb: ?*ndk.AHardwareBuffer = null;
            if (ndk.AHardwareBuffer_allocate(&desc, &hb) != 0) return error.NoBuffer;
            var real: ndk.AHardwareBuffer_Desc = undefined;
            ndk.AHardwareBuffer_describe(hb.?, &real);
            b.* = .{ .hb = hb.?, .stride = real.stride };
            b.stale.add(.whole(w, h));
            made += 1;
        }
        return ring;
    }

    fn idle(ring: *const Ring) bool {
        for (&ring.buffers) |*b| if (b.queued.load(.acquire)) return false;
        return true;
    }

    /// Frees it; only once it is idle (the release callbacks point into it).
    fn destroy(ring: *Ring, gpa: std.mem.Allocator) void {
        for (&ring.buffers) |*b| {
            const f = b.fence.swap(-1, .acq_rel);
            if (f >= 0) os.sys.close(f);
            ndk.AHardwareBuffer_release(b.hb);
        }
        gpa.destroy(ring);
    }
};

/// A child surface of the window and the ring it shows.
const Layer = struct {
    sc: *ndk.ASurfaceControl,
    api: Api,
    ring: ?*Ring = null,
    /// Rings of an old size, freed once SurfaceFlinger has let go of them.
    retired: [4]?*Ring = @splat(null),
    first: bool = true,

    fn retire(l: *Layer, gpa: std.mem.Allocator, ring: *Ring) void {
        for (&l.retired) |*slot| if (slot.* == null) {
            slot.* = ring;
            return;
        };
        // Four resizes in flight: wait for the oldest.
        if (waitIdle(l.retired[0].?)) l.retired[0].?.destroy(gpa) else std.log.warn("zui: a buffer ring was never released", .{});
        l.retired[0] = ring;
    }

    fn reap(l: *Layer, gpa: std.mem.Allocator) void {
        for (&l.retired) |*slot| if (slot.*) |r| if (r.idle()) {
            r.destroy(gpa);
            slot.* = null;
        };
    }
};

/// Waits (up to a quarter second) for SurfaceFlinger to release a ring's buffers.
fn waitIdle(ring: *const Ring) bool {
    var waited: u32 = 0;
    while (!ring.idle()) : (waited += 1) {
        if (waited == 125) return false;
        os.sys.sleepNs(2 * std.time.ns_per_ms);
    }
    return true;
}

/// Waits for a release fence and closes it. It has nearly always signalled already.
fn waitFence(fd: i32) void {
    if (fd < 0) return;
    var fds = [1]linux.pollfd{.{ .fd = fd, .events = linux.POLL.IN, .revents = 0 }};
    _ = linux.poll(&fds, 1, 1000);
    os.sys.close(fd);
}

/// A window and the back buffer zui draws into.
pub const Window = struct {
    window: ?*ndk.ANativeWindow = null,
    /// The back buffer: `width` × `height` words, the whole current frame.
    back: []u32 = &.{},
    width: u32 = 0,
    height: u32 = 0,
    layer: ?Layer = null,
    /// How the screen is turned, for the layer (`Quarter`).
    quarter: Quarter = .none,
    /// Use the lock even where the layer would work (to compare them).
    force_lock: bool = false,
    /// Frames put on screen, and pixels copied for them (to measure).
    presents: u64 = 0,
    copied: u64 = 0,
    /// The window has its own one-pixel buffer under the layer (see `base`).
    based: bool = false,

    /// Takes `w` (acquired; released in `detach`) and sizes the back buffer to it.
    pub fn attach(win: *Window, gpa: std.mem.Allocator, w: *ndk.ANativeWindow) !void {
        ndk.ANativeWindow_acquire(w);
        win.window = w;
        if (!win.force_lock) if (Api.load()) |api| {
            if (ndk.ASurfaceControl_createFromWindow(w, "zui")) |sc| win.layer = .{ .sc = sc, .api = api };
        };
        _ = try win.refreshSize(gpa);
    }

    /// Which way frames reach the screen.
    pub fn way(win: *const Window) []const u8 {
        return if (win.layer != null) "layer" else "lock";
    }

    /// Lets the window go, and the layer with it. The back buffer is kept: the next window is
    /// usually the same size.
    pub fn detach(win: *Window, gpa: std.mem.Allocator) void {
        if (win.layer) |*l| {
            if (ndk.ASurfaceTransaction_create()) |t| {
                ndk.ASurfaceTransaction_reparent(t, l.sc, null);
                ndk.ASurfaceTransaction_apply(t);
                ndk.ASurfaceTransaction_delete(t);
            }
            ndk.ASurfaceControl_release(l.sc);
            if (l.ring) |r| l.retire(gpa, r);
            for (&l.retired) |*slot| if (slot.*) |r| {
                // A ring SurfaceFlinger never lets go of is leaked rather than freed under it.
                if (waitIdle(r)) r.destroy(gpa) else std.log.warn("zui: a buffer ring was never released", .{});
                slot.* = null;
            };
            win.layer = null;
        }
        win.based = false;
        if (win.window) |w| ndk.ANativeWindow_release(w);
        win.window = null;
    }

    /// Frees the back buffer.
    pub fn deinit(win: *Window, gpa: std.mem.Allocator) void {
        win.detach(gpa);
        gpa.free(win.back);
        win.* = .{};
    }

    /// Reads the window's size again; true if it changed (the back buffer is then blank and the
    /// next frame must draw everything).
    pub fn refreshSize(win: *Window, gpa: std.mem.Allocator) !bool {
        const w = win.window orelse return false;
        // The window's own size (a base set below would otherwise answer 1 × 1).
        _ = ndk.ANativeWindow_setBuffersGeometry(w, 0, 0, ndk.format_rgbx_8888);
        const ww = ndk.ANativeWindow_getWidth(w);
        const wh = ndk.ANativeWindow_getHeight(w);
        if (ww <= 0 or wh <= 0) return false;
        const nw: u32 = @intCast(ww);
        const nh: u32 = @intCast(wh);
        const same = nw == win.width and nh == win.height and win.back.len == @as(usize, nw) * nh;
        if (win.layer != null and (!same or !win.based)) win.base(w, nw, nh);
        if (same) return false;
        const back = try gpa.alloc(u32, @as(usize, nw) * nh);
        gpa.free(win.back);
        win.back = back;
        @memset(win.back, 0xff000000);
        win.width = nw;
        win.height = nh;
        return true;
    }

    /// Gives the window a buffer of its own under the layer, the window's size, black. Android
    /// needs it twice over: it reads the area a window takes touches in from the window's surface,
    /// and SurfaceFlinger crops a surface's children (the layer) to the surface. With no buffer
    /// the window gets no touches (`dumpsys input`: `frame=[0,0][0,0]`, `touchableRegion=<empty>`);
    /// with a smaller one the layer is cut to it. RGB 565 halves its memory (5 MB on a 1084 × 2412
    /// phone), and the opaque layer over it keeps it from ever being composed.
    fn base(win: *Window, w: *ndk.ANativeWindow, width: u32, height: u32) void {
        if (ndk.ANativeWindow_setBuffersGeometry(w, @intCast(width), @intCast(height), ndk.format_rgb_565) != 0) return;
        var buf: ndk.ANativeWindow_Buffer = undefined;
        if (ndk.ANativeWindow_lock(w, &buf, null) != 0) return;
        if (buf.bits) |b| if (buf.stride > 0 and buf.height > 0) {
            const bytes: [*]u8 = @ptrCast(b);
            @memset(bytes[0 .. @as(usize, @intCast(buf.stride)) * @as(usize, @intCast(buf.height)) * 2], 0);
        };
        win.based = ndk.ANativeWindow_unlockAndPost(w) == 0;
    }

    /// A canvas over the back buffer.
    pub fn canvas(win: *Window, scale: draw.Scale) draw.Canvas {
        return .init(win.back, win.width, win.height, .xrgb8888, scale);
    }

    /// Shows the back buffer: what changed (`changed`, device pixels) and whatever else the
    /// buffer being written lacks. `vsync_id` is the frame timeline it was built for (Android
    /// 13+), or null.
    pub fn present(win: *Window, gpa: std.mem.Allocator, changed: []const DeviceRect, vsync_id: ?i64) Result {
        if (win.window == null) return .failed;
        if (win.layer) |*l| return win.presentLayer(gpa, l, changed, vsync_id);
        var bounds: DeviceRect = .{};
        for (changed) |r| bounds = bounds.join(r);
        return win.presentLock(bounds);
    }

    fn presentLayer(win: *Window, gpa: std.mem.Allocator, l: *Layer, changed: []const DeviceRect, vsync_id: ?i64) Result {
        l.reap(gpa);
        const quarter = win.quarter;
        if (l.ring) |r| if (r.width != win.width or r.height != win.height or r.quarter != quarter) {
            l.retire(gpa, r);
            l.ring = null;
        };
        const ring = l.ring orelse blk: {
            const r = Ring.create(gpa, win.width, win.height, quarter) catch |e| {
                std.log.err("zui: no buffers ({t})", .{e});
                return .failed;
            };
            l.ring = r;
            break :blk r;
        };
        const whole: DeviceRect = .whole(win.width, win.height);
        for (&ring.buffers) |*b| for (changed) |r| b.stale.add(r.meet(whole));
        // The free buffer SurfaceFlinger gave back first: its release fence has had the longest
        // to signal. The one given back last is usually still being scanned out until the next
        // vsync, and writing it means waiting for that (5 ms a frame, measured on a 120 Hz phone).
        var pick: ?*Buffer = null;
        for (&ring.buffers) |*b| {
            if (b.queued.load(.acquire)) continue;
            if (pick == null or b.released.load(.acquire) < pick.?.released.load(.acquire)) pick = b;
        }
        const b = pick orelse return .busy;
        const stale = b.stale.items();
        if (stale.len == 0) return .shown;
        waitFence(b.fence.swap(-1, .acq_rel));

        const bounds = quarter.place(b.stale.bounds(), win.width, win.height);
        const rect: ndk.ARect = .{ .left = bounds.x0, .top = bounds.y0, .right = bounds.x1, .bottom = bounds.y1 };
        var addr: ?*anyopaque = null;
        if (ndk.AHardwareBuffer_lock(b.hb, ndk.hardware_buffer_usage_cpu_write_often, -1, &rect, &addr) != 0) return .failed;
        const dst = @as([*]u32, @ptrCast(@alignCast(addr.?)))[0 .. @as(usize, b.stride) * (if (quarter == .none) win.height else win.width)];
        var rects: [draw.Region.capacity + 1]ndk.ARect = undefined;
        for (stale, 0..) |r, i| {
            copyTurned(quarter, dst, b.stride, win.back, win.width, win.height, r);
            win.copied += r.area();
            rects[i] = .{ .left = r.x0, .top = r.y0, .right = r.x1, .bottom = r.y1 };
        }
        var ready: i32 = -1;
        if (ndk.AHardwareBuffer_unlock(b.hb, &ready) != 0) return .failed;

        const t = ndk.ASurfaceTransaction_create() orelse {
            if (ready >= 0) os.sys.close(ready);
            return .failed;
        };
        defer ndk.ASurfaceTransaction_delete(t);
        if (l.first) ndk.ASurfaceTransaction_setBufferTransparency(t, l.sc, ndk.transparency_opaque);
        // Queued before it is handed over: the release can come as soon as `apply`.
        b.queued.store(true, .release);
        l.api.set_buffer(t, l.sc, b.hb, ready, b, Buffer.onRelease);
        ndk.ASurfaceTransaction_setBufferTransform(t, l.sc, quarter.transform());
        if (quarter == .none) ndk.ASurfaceTransaction_setDamageRegion(t, l.sc, &rects, @intCast(stale.len));
        if (vsync_id) |id| if (l.api.set_frame_timeline) |f| f(t, id);
        ndk.ASurfaceTransaction_apply(t);
        b.stale.clear();
        l.first = false;
        win.presents += 1;
        return .shown;
    }

    fn presentLock(win: *Window, changed: DeviceRect) Result {
        const w = win.window.?;
        const whole: DeviceRect = .whole(win.width, win.height);
        const want = changed.meet(whole);
        if (want.isEmpty()) return .shown;
        var dirty: ndk.ARect = .{ .left = want.x0, .top = want.y0, .right = want.x1, .bottom = want.y1 };
        var buf: ndk.ANativeWindow_Buffer = undefined;
        if (ndk.ANativeWindow_lock(w, &buf, &dirty) != 0) return .failed;
        defer _ = ndk.ANativeWindow_unlockAndPost(w);
        const bits = buf.bits orelse return .shown;
        if (buf.width <= 0 or buf.height <= 0 or buf.stride < buf.width) return .shown;
        const bw: u32 = @intCast(buf.width);
        const bh: u32 = @intCast(buf.height);
        const stride: usize = @intCast(buf.stride);
        const dst = @as([*]u32, @ptrCast(@alignCast(bits)))[0 .. stride * bh];
        // The buffer can be another size for a moment while the window is being resized: copy
        // only what both hold.
        const both: DeviceRect = .whole(@min(bw, win.width), @min(bh, win.height));
        const need = (DeviceRect{ .x0 = dirty.left, .y0 = dirty.top, .x1 = dirty.right, .y1 = dirty.bottom }).meet(both);
        copySwizzled(dst, stride, win.back, win.width, need);
        win.presents += 1;
        if (!need.isEmpty()) win.copied += need.area();
        return .shown;
    }
};

test "swizzle swaps red and blue and keeps green and alpha" {
    try std.testing.expectEqual(@as(u32, 0xff332211), swizzle(0xff112233));
    try std.testing.expectEqual(@as(u32, 0x000000ff), swizzle(0x00ff0000));
    var src: [19]u32 = undefined;
    for (&src, 0..) |*p, i| p.* = 0xff000000 | @as(u32, @intCast(i)) << 16 | 0x8000 | @as(u32, @intCast(i * 3));
    var dst: [19]u32 = undefined;
    swizzleRow(&dst, &src);
    for (src, dst) |s, d| try std.testing.expectEqual(swizzle(s), d);
}

test "copySwizzled touches only the area" {
    const w = 10;
    var src: [w * 6]u32 = @splat(0xffff0000);
    var dst: [16 * 6]u32 = @splat(7);
    copySwizzled(&dst, 16, &src, w, .{ .x0 = 2, .y0 = 1, .x1 = 9, .y1 = 4 });
    for (0..6) |y| for (0..16) |x| {
        const inside = x >= 2 and x < 9 and y >= 1 and y < 4;
        try std.testing.expectEqual(if (inside) @as(u32, 0xff0000ff) else 7, dst[y * 16 + x]);
    };
}

test "copyTurned lays a frame along the panel" {
    // A 5 x 3 frame whose pixels say where they are, turned both ways: a quarter turn back gives
    // the frame again, whole or a part at a time.
    const w = 5;
    const h = 3;
    var src: [w * h]u32 = undefined;
    for (0..h) |y| for (0..w) |x| {
        src[y * w + x] = @intCast(0xff000000 | x << 8 | y);
    };
    const stride = 4;
    for ([_]Quarter{ .left, .right }) |q| for ([_]DeviceRect{ .whole(w, h), .{ .x0 = 1, .y0 = 1, .x1 = 4, .y1 = 3 }, .{ .x0 = 2, .y0 = 0, .x1 = 3, .y1 = 1 } }) |area| {
        var dst: [stride * w]u32 = @splat(7);
        copyTurned(q, &dst, stride, &src, w, h, area);
        var written: usize = 0;
        for (dst) |d| written += @intFromBool(d != 7);
        try std.testing.expectEqual(@as(usize, @intCast(area.area())), written);
        for (@intCast(area.y0)..@intCast(area.y1)) |y| for (@intCast(area.x0)..@intCast(area.x1)) |x| {
            // `left` is shown a quarter turn anticlockwise: the frame's top is the buffer's right.
            const bx = if (q == .left) h - 1 - y else y;
            const by = if (q == .left) x else w - 1 - x;
            try std.testing.expectEqual(swizzle(src[y * w + x]), dst[by * stride + bx]);
        };
    };
    // The same as the plain copy when there is no turn.
    var plain: [w * h]u32 = @splat(7);
    var none: [w * h]u32 = @splat(7);
    copySwizzled(&plain, w, &src, w, .whole(w, h));
    copyTurned(.none, &none, w, &src, w, h, .whole(w, h));
    try std.testing.expectEqualSlices(u32, &plain, &none);
}

test "Quarter follows Android's hint" {
    try std.testing.expectEqual(Quarter.none, Quarter.fromHint(0));
    try std.testing.expectEqual(Quarter.left, Quarter.fromHint(4));
    try std.testing.expectEqual(Quarter.right, Quarter.fromHint(7));
    // Upside down (3), or something newer than this list.
    try std.testing.expectEqual(Quarter.none, Quarter.fromHint(3));
}

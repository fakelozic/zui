//! Strips: a scrolling pane the desktop moves, instead of one picture of the whole window that is
//! copied and sent again for every step.
//!
//! The pane is cut into strips, each with a `wl_surface` of its own. To scroll, the strips are given
//! other places; no pixel is drawn or sent but for the strip that comes into view. What doesn't
//! scroll (a header, a scroll bar) is a picture of its own beside the pane, a `piece`.
//!
//! The window's own surface is one see-through pixel stretched over all of it: it takes the pointer,
//! and the strips and pieces lie under it: Mutter sends no frame callbacks for a surface that is
//! wholly covered (it stopped after 17 pictures, 2026-12-31). Only on KWin do they lie over it, and
//! let the pointer through. KWin 6.8.4 rounds the lower corners of a window that has its title bar,
//! but of what lies under the window's own surface it rounds nothing: it looks for the corner lower
//! down, by the height of the title bar.
//!
//! Every change of the strips waits for the window's commit (they are synchronized), so what is on
//! the screen always belongs together.
//!
//! **Sharp at every scale.** Places are whole logical pixels. At 125% five device pixels are four of
//! those, so a strip can only be put on every fifth pixel; the steps between are made by showing
//! each strip from a pixel further down. For that a strip has a few more rows than its height.
//!
//! **When not.** `present` says `.flat` where it can't or shouldn't: no viewporter or subsurfaces, no
//! graphics card (`hasCard`), a scale without small steps, a shadow around the window, a resize under
//! way, a small pane. Then `leave`, and draw the window as always. Something over the content that
//! lets it through (glass) needs that too.
//!
//! **The light under the pointer** should wait until a scroll is over. A change in a strip is a new
//! picture for the desktop, and ryo-cage takes 3 ms for each (2026-12-31).
//!
//! It belongs to this example until an app needs it. docs/research-2026-12-31-strips.md says what it costs and saves.

const std = @import("std");
const zui = @import("zui");

const draw = zui.draw;
const os = zui.os;
const surface = zui.surface;
const wl = zui.wl;
const p = wl.protocol;

/// About how high a strip is, in device pixels.
const strip_rows = 128;
/// The most device pixels in a step the desktop can place, and the most strips on the screen.
const most_step = 32;
const most_strips = 40;
/// The most pieces around the pane.
pub const most_pieces = 4;
/// How long after the last picture the memory of strips that aren't needed goes back.
const rest_ns = 250 * std.time.ns_per_ms;
/// How many strips' memory is kept then, for the next step.
const kept_at_rest = 2;

/// A rectangle in logical pixels of the window: x, y, width, height.
pub const Area = [4]u32;

/// Where things are. The pane and the pieces cover the whole window and don't overlap.
pub const Layout = struct {
    pane: Area,
    pieces: []const Area,
};

/// The pane and the pieces begin on a multiple of this many logical pixels, or `present` says `.flat`.
pub fn grid(scale: draw.Scale) u32 {
    return Step.of(scale).logical;
}

/// Whether the desktop puts its picture together with a graphics card. Without one, moving a strip makes it paint all
/// of the pane itself: at full HD, Mutter needed 116 ms for each picture instead of 61 (2026-12-31). A desktop that has a card says
/// which, and that takes version 4 of this interface: KWin 6.8, Mutter 51 and ryo-cage offer 5 or 6 with a card, and
/// 3 or nothing without.
fn hasCard(globals: *const wl.Globals) bool {
    const offer = globals.find(struct {
        pub const name = "zwp_linux_dmabuf_v1";
    }) orelse return false;
    return offer.version >= 4;
}

/// The smallest step that is whole both in device and in logical pixels: 5 and 4 at 125%.
const Step = struct {
    device: u32,
    logical: u32,

    fn of(scale: draw.Scale) Step {
        const g = std.math.gcd(scale.per120, 120);
        return .{ .device = scale.per120 / g, .logical = 120 / g };
    }

    /// Logical pixels in whole device pixels, rounded as `Surface.bufferSize` does. A desktop puts the edge of a window
    /// that ends within a pixel on a whole one; a picture of any other size would be stretched, and its text soft.
    fn px(s: Step, v: u32) u32 {
        return @intCast((@as(u64, v) * s.device * 2 + s.logical) / (2 * s.logical));
    }
};

/// A surface of the window beside its own, with a viewport.
const Child = struct {
    id: u32 = 0,
    sub: u32 = 0,
    view: u32 = 0,

    /// Shows the part of the picture that begins at row `y` as `w` × `h` logical pixels.
    fn crop(ch: Child, c: *wl.Conn, step: Step, y: u32, w: u32, h: u32) !void {
        try p.wp_viewport.set_source(c, ch.view, .fromInt(0), .fromInt(@intCast(y)), .fromInt(@intCast(step.px(w))), .fromInt(@intCast(step.px(h))));
        try p.wp_viewport.set_destination(c, ch.view, @intCast(w), @intCast(h));
    }

    fn deinit(ch: *Child, c: *wl.Conn) void {
        if (ch.view != 0) p.wp_viewport.destroy(c, ch.view) catch {};
        if (ch.sub != 0) p.wl_subsurface.destroy(c, ch.sub) catch {};
        if (ch.id != 0) p.wl_surface.destroy(c, ch.id) catch {};
        ch.* = .{};
    }
};

/// A strip's place on the screen: strip `k` of the content is always in place `k % count`.
const Place = struct {
    child: Child = .{},
    /// The strip it shows, and the buffer that was drawn for it. A desktop that copies pictures (ryo-cage, Mutter)
    /// gives the buffer back at once, and it may hold another strip by now.
    strip: ?u64 = null,
    buffer: usize = 0,
    /// The rows that changed since.
    stale: Stale = .none,
    /// The first row shown, how many logical pixels are, and where. Null: hidden under the others.
    shown: ?struct { row: u32, high: u32, y: u32 } = null,
};

/// Rows of a strip that are out of date.
const Stale = struct {
    from: u32,
    to: u32,

    const none: Stale = .{ .from = 0, .to = 0 };

    fn isEmpty(t: Stale) bool {
        return t.from >= t.to;
    }

    fn add(t: *Stale, more: Stale) void {
        if (more.isEmpty()) return;
        t.* = if (t.isEmpty()) more else .{ .from = @min(t.from, more.from), .to = @max(t.to, more.to) };
    }

    fn rect(t: Stale, wide: u32) draw.DeviceRect {
        return .{ .x0 = 0, .y0 = @intCast(t.from), .x1 = @intCast(wide), .y1 = @intCast(t.to) };
    }
};

/// Memory for one strip.
const Buffer = struct {
    id: u32 = 0,
    busy: bool = false,
    /// It has pages.
    drawn: bool = false,
    /// The strip in it, and the rows that changed since it was drawn.
    strip: ?u64 = null,
    stale: Stale = .none,
};

const Piece = struct {
    child: Child = .{},
    pool: surface.shm.Pool = .{},
    changed: bool = true,
};

/// The strips of one window. Make it with `init`; it asks the desktop for nothing until `present`.
pub const Strips = struct {
    window: *surface.Toplevel,
    subcompositor: ?u32 = null,
    /// What is on the screen is ours.
    on: bool = false,

    // What it was made for.
    size: [2]u32 = .{ 0, 0 },
    scale: draw.Scale = .one,
    step: Step = .{ .device = 1, .logical = 1 },
    pane: Area = @splat(0),
    piece_areas: [most_pieces]Area = @splat(@splat(0)),
    piece_count: usize = 0,

    /// The window's one see-through pixel.
    pixel: surface.shm.Pool = .{},
    pieces: [most_pieces]Piece = @splat(.{}),
    places: [most_strips]Place = @splat(.{}),
    /// How many places there are, for the strips that can be seen at once and one more.
    count: usize = 0,
    /// The surface under all the others, where a hidden strip goes.
    lowest: u32 = 0,

    memory: []align(std.heap.page_size_min) u8 = &.{},
    pool: u32 = 0,
    buffers: [2 * most_strips]Buffer = @splat(.{}),
    /// Bytes from one buffer to the next: whole pages, so that each can go back alone.
    slot: usize = 0,
    /// A strip's width, its height, and its rows with the few more it has.
    wide: u32 = 0,
    high: u32 = 0,
    rows: u32 = 0,
    rest_at: ?u64 = null,

    /// `window` is where the strips go. Give the desktop's messages to `handle`.
    pub fn init(window: *surface.Toplevel) Strips {
        return .{ .window = window };
    }

    /// After the window's own `deinit`, so that it leaves the screen in one piece.
    pub fn deinit(s: *Strips) void {
        const c = s.conn();
        for (&s.places) |*place| place.child.deinit(c);
        for (&s.pieces) |*piece| {
            piece.child.deinit(c);
            piece.pool.deinit(c);
        }
        s.pixel.deinit(c);
        s.freeBuffers();
        if (s.subcompositor) |id| if (id != 0) p.wl_subcompositor.destroy(c, id) catch {};
        s.* = undefined;
    }

    fn conn(s: *Strips) *wl.Conn {
        return &s.window.surface.display.conn;
    }

    /// Takes the releases of its own buffers. True when `m` was one.
    pub fn handle(s: *Strips, m: wl.Message) bool {
        if (!m.is(p.wl_buffer)) return false;
        for (s.buffers[0 .. 2 * s.count]) |*b| if (b.id == m.id) {
            b.busy = false;
            return true;
        };
        for (s.pieces[0..s.piece_count]) |*piece| if (piece.pool.handle(m)) return true;
        return s.pixel.handle(m);
    }

    /// The content's rows `from` to `to` (device pixels) look different.
    pub fn changed(s: *Strips, from: u64, to: u64) void {
        for (s.places[0..s.count]) |*place| if (place.strip) |k| place.stale.add(s.within(k, from, to));
        for (s.buffers[0 .. 2 * s.count]) |*b| if (b.strip) |k| b.stale.add(s.within(k, from, to));
    }

    /// The content's rows `from` to `to` as rows of strip `k`.
    fn within(s: *const Strips, k: u64, from: u64, to: u64) Stale {
        const start = k * s.high;
        const out: Stale = .{ .from = @intCast(@min(from -| start, s.rows)), .to = @intCast(@min(to -| start, s.rows)) };
        return if (out.isEmpty()) .none else out;
    }

    /// Piece `i` looks different.
    pub fn changedPiece(s: *Strips, i: usize) void {
        s.pieces[i].changed = true;
    }

    /// Everything looks different.
    pub fn changedAll(s: *Strips) void {
        s.changed(0, std.math.maxInt(u64));
        for (&s.pieces) |*piece| piece.changed = true;
    }

    /// Shows the content from row `top` (device pixels) on. `painter` draws what is missing:
    ///
    /// - `paintRows(canvas, clip, row)`: the content into `clip`, whose first row is the content's `row`.
    /// - `paintPiece(canvas, i)`: piece `i`, which fills the canvas.
    ///
    /// `.flat`: it can't be done now; `leave`, and draw the window as always. `.later`: the desktop
    /// still has the memory; it will send a message.
    pub fn present(s: *Strips, layout: Layout, top: u64, painter: anytype) !enum { shown, later, flat } {
        const window = s.window;
        const own = &window.surface;
        if (!own.configured or own.waiting()) return .later;
        if (!try s.fit(layout)) return .flat;

        const c = s.conn();
        const step = s.step;
        const part: u32 = @intCast(top % step.device);
        const first_row = top / step.device * step.logical;
        const strip_high = s.high / step.device * step.logical;
        const first = first_row / strip_high;
        const last = (first_row + s.pane[3] - 1) / strip_high;
        for (first..last + 1) |k| {
            const place = &s.places[k % s.count];
            const from = @max(k * strip_high, first_row);
            const to = @min((k + 1) * strip_high, first_row + s.pane[3]);
            const now: @typeInfo(@FieldType(Place, "shown")).optional.child = .{
                .row = @as(u32, @intCast(from - k * strip_high)) / step.logical * step.device + part,
                .high = @intCast(to - from),
                .y = s.pane[1] + @as(u32, @intCast(from - first_row)),
            };
            const drew = s.picture(place, k, first, last, painter) catch |err| switch (err) {
                error.Busy => return .later,
                else => return err,
            };
            const was = place.shown;
            const cut = was == null or was.?.row != now.row or was.?.high != now.high;
            if (cut) try place.child.crop(c, step, now.row, s.pane[2], now.high);
            if (was == null or was.?.y != now.y) try p.wl_subsurface.set_position(c, place.child.sub, @intCast(s.pane[0]), @intCast(now.y));
            if (cut or drew) try p.wl_surface.commit(c, place.child.id);
            place.shown = now;
        }
        // One that isn't seen keeps its picture, or the desktop would have to make room for it anew. It goes under the
        // others, where the pane hides it.
        for (s.places[0..s.count]) |*place| if (place.strip) |k| if ((k < first or k > last) and place.shown != null) {
            try place.child.crop(c, step, 0, s.pane[2], step.logical);
            try p.wl_subsurface.set_position(c, place.child.sub, @intCast(s.pane[0]), @intCast(s.pane[1]));
            if (s.lowest != place.child.id) try p.wl_subsurface.place_below(c, place.child.sub, s.lowest);
            s.lowest = place.child.id;
            try p.wl_surface.commit(c, place.child.id);
            place.shown = null;
        };
        for (s.pieces[0..s.piece_count], 0..) |*piece, i| if (piece.changed) {
            const b = piece.pool.acquire() orelse return .later;
            const whole: draw.DeviceRect = .whole(piece.pool.width, piece.pool.height);
            _ = piece.pool.take(b, &.{ .redraw = .of(whole) });
            var canvas: draw.Canvas = .init(piece.pool.pixels(b), piece.pool.width, piece.pool.height, .xrgb8888, s.scale);
            try painter.paintPiece(&canvas, i);
            try attach(c, piece.child.id, piece.pool.buffers[b].id, whole);
            try p.wl_surface.commit(c, piece.child.id);
            piece.pool.markBusy(b);
            piece.changed = false;
        };

        // All of it appears with the window's own commit.
        if (!s.on) {
            own.pool.deinit(c);
            try attach(c, own.id, s.pixel.buffers[0].id, .whole(1, 1));
            try own.setOpaqueRegion(null);
        }
        own.scale = s.scale;
        try own.sendScale();
        const place = window.windowRect();
        if (window.geometry_last) |was| if (!std.meta.eql(was, place)) {
            try p.xdg_surface.set_window_geometry(c, window.xdg_surface, place[0], place[1], place[2], place[3]);
            window.geometry_last = place;
        };
        try own.commit(own.options.frame_callbacks);
        if (window.picked) |*pick| if (pick.shown == null and std.meta.eql(pick.size, window.window)) {
            pick.shown = os.sys.monoNs();
        };
        own.damage.clear();
        own.todo.clear();
        own.damage_all = false;
        own.must_commit = false;
        own.shown = true;
        s.on = true;
        s.rest_at = os.sys.monoNs() + rest_ns;
        return .shown;
    }

    /// Before the window is drawn as always again: takes the strips away with that picture, and gives their memory back.
    pub fn leave(s: *Strips) !void {
        if (s.size[0] == 0) return;
        try s.clear();
        s.pixel.deinit(s.conn());
        s.on = false;
        s.size = .{ 0, 0 };
        s.window.surface.damageAll();
    }

    /// When `check` has something to do (monotonic ns).
    pub fn deadline(s: *const Strips) ?u64 {
        return if (s.spare() != null) s.rest_at else null;
    }

    /// Gives back the memory of strips that aren't needed, once nothing has moved for a while.
    pub fn check(s: *Strips, now: u64) void {
        if (now < s.rest_at orelse return) return;
        while (s.spare()) |i| {
            _ = std.os.linux.madvise(s.memory[i * s.slot ..].ptr, s.slot, std.os.linux.MADV.REMOVE);
            s.buffers[i] = .{ .id = s.buffers[i].id };
        }
    }

    /// A buffer whose memory can go back.
    fn spare(s: *const Strips) ?usize {
        var kept: usize = 0;
        for (s.buffers[0 .. 2 * s.count], 0..) |b, i| if (b.drawn and !b.busy) {
            if (kept == kept_at_rest) return i;
            kept += 1;
        };
        return null;
    }

    /// Makes sure `place` has strip `k` as it looks now. True when it got another picture.
    fn picture(s: *Strips, place: *Place, k: u64, first: u64, last: u64, painter: anytype) !bool {
        const same = place.strip == k;
        if (same and place.stale.isEmpty()) return false;
        const whole: Stale = .{ .from = 0, .to = s.rows };
        const i = s.free(k, first, last) orelse return error.Busy;
        const b = &s.buffers[i];
        const px = s.pixels(i);
        const c = s.conn();
        if (b.id == 0) b.id = try p.wl_shm_pool.create_buffer(c, s.pool, @intCast(i * s.slot), @intCast(s.wide), @intCast(s.rows), @intCast(s.wide * 4), xrgb);
        if (b.strip != k) {
            // What the desktop still holds has all but the changed rows.
            const kept = same and s.buffers[place.buffer].strip == k;
            if (kept) @memcpy(px, s.pixels(place.buffer));
            b.stale = if (kept) place.stale else whole;
        }
        if (!b.stale.isEmpty()) {
            var canvas: draw.Canvas = .init(px, s.wide, s.rows, .xrgb8888, s.scale);
            try painter.paintRows(&canvas, b.stale.rect(s.wide), k * s.high + b.stale.from);
        }
        try attach(c, place.child.id, b.id, (if (same) place.stale else whole).rect(s.wide));
        b.* = .{ .id = b.id, .busy = true, .drawn = true, .strip = k };
        place.strip = k;
        place.buffer = i;
        place.stale = .none;
        return true;
    }

    /// A buffer the desktop doesn't hold, for strip `k`: the one that has it, else one whose strip isn't seen, else any
    /// with memory, and only then new memory.
    fn free(s: *const Strips, k: u64, first: u64, last: u64) ?usize {
        var best: ?usize = null;
        var least: u8 = 4;
        for (s.buffers[0 .. 2 * s.count], 0..) |b, i| {
            if (b.busy) continue;
            const cost: u8 = if (!b.drawn) 3 else if (b.strip) |other| (if (other == k) 0 else if (other < first or other > last) 1 else 2) else 1;
            if (cost < least) {
                best = i;
                least = cost;
            }
        }
        return best;
    }

    fn pixels(s: *const Strips, i: usize) []u32 {
        const all: [*]u32 = @ptrCast(s.memory.ptr);
        return all[i * (s.slot / 4) ..][0 .. @as(usize, s.wide) * s.rows];
    }

    /// Makes the pieces and places for this size, scale and layout. False: it can't be done.
    fn fit(s: *Strips, layout: Layout) !bool {
        const window = s.window;
        const own = &window.surface;
        const scale = own.wanted();
        if (window.states.resizing) return false;
        if (std.meta.eql(s.size, own.size) and s.scale.per120 == scale.per120 and std.meta.eql(s.pane, layout.pane) and
            s.piece_count == layout.pieces.len and for (layout.pieces, s.piece_areas[0..s.piece_count]) |a, b|
        {
            if (!std.meta.eql(a, b)) break false;
        } else true) return true;

        const d = own.display;
        const c = &d.conn;
        // A picture the desktop stretches itself would show where the strips meet.
        if (own.viewport == 0 or scale.per120 != own.fractional_scale orelse own.whole * 120) return false;
        if (!window.marginNow().isZero() or layout.pieces.len > most_pieces) return false;
        const step: Step = .of(scale);
        if (step.device > most_step) return false;
        for (layout.pieces) |a| if (a[0] % step.logical != 0 or a[1] % step.logical != 0 or a[2] == 0 or a[3] == 0) return false;
        const pane = layout.pane;
        if (pane[0] % step.logical != 0 or pane[1] % step.logical != 0 or pane[2] == 0) return false;
        const high = strip_rows / step.device * step.device;
        const strip_high = high / step.device * step.logical;
        if (pane[3] < 2 * strip_high) return false;
        const count = std.math.divCeil(u32, pane[3], strip_high) catch unreachable;
        const wide = step.px(pane[2]);
        const rows = high + step.device - 1;
        const slot = std.mem.alignForward(usize, @as(usize, wide) * rows * 4, std.heap.pageSize());
        if (count + 1 > most_strips or slot * 2 * (count + 1) > std.math.maxInt(i32)) return false;
        const subs = s.subcompositor orelse if (hasCard(&d.globals)) try d.globals.bind(c, p.wl_subcompositor, 1) orelse 0 else 0;
        s.subcompositor = subs;
        if (subs == 0) return false;

        try s.clear();
        if (s.pixel.count == 0) {
            try s.pixel.resize(c, d.shm, 1, 1, .argb8888, 1);
            s.pixel.pixels(0)[0] = 0;
        }
        for (s.pieces[0..layout.pieces.len], layout.pieces) |*piece, a| {
            try s.make(&piece.child);
            try piece.pool.resize(c, d.shm, step.px(a[2]), step.px(a[3]), .xrgb8888, 2);
            try piece.child.crop(c, step, 0, a[2], a[3]);
            try p.wl_subsurface.set_position(c, piece.child.sub, @intCast(a[0]), @intCast(a[1]));
            piece.changed = true;
        }
        @memcpy(s.piece_areas[0..layout.pieces.len], layout.pieces);
        s.piece_count = layout.pieces.len;
        for (s.places[0 .. count + 1]) |*place| try s.make(&place.child);
        s.count = count + 1;

        const all = slot * 2 * s.count;
        const fd = try os.sys.sharedMemory("zui-strips", all);
        s.memory = os.sys.mapShared(fd, all) catch |err| {
            os.sys.close(fd);
            return err;
        };
        // The connection closes the descriptor once it is sent.
        s.pool = try p.wl_shm.create_pool(c, d.shm, @fromBackingInt(fd), @intCast(all));
        s.slot = slot;
        s.wide = wide;
        s.high = high;
        s.rows = rows;
        s.size = own.size;
        s.scale = scale;
        s.step = step;
        s.pane = pane;
        return true;
    }

    /// A surface under the window's own, or on KWin over it, that takes no input.
    fn make(s: *Strips, child: *Child) !void {
        if (child.id != 0) return;
        const own = &s.window.surface;
        const d = own.display;
        const c = &d.conn;
        errdefer child.deinit(c);
        child.id = try p.wl_compositor.create_surface(c, d.compositor);
        child.sub = try p.wl_subcompositor.get_subsurface(c, s.subcompositor.?, child.id, own.id);
        child.view = try p.wp_viewporter.get_viewport(c, d.viewporter, child.id);
        if (!d.kwin) try p.wl_subsurface.place_below(c, child.sub, own.id);
        if (s.lowest == 0) s.lowest = child.id;
        const none = try d.region(&.{});
        defer p.wl_region.destroy(c, none) catch {};
        try p.wl_surface.set_input_region(c, child.id, none);
    }

    /// Takes every picture off its surface, with the window's next commit, and lets go of the memory.
    fn clear(s: *Strips) !void {
        const c = s.conn();
        for (&s.places) |*place| if (place.strip != null) {
            try p.wl_surface.attach(c, place.child.id, 0, 0, 0);
            try p.wl_surface.commit(c, place.child.id);
            place.* = .{ .child = place.child };
        };
        for (&s.pieces) |*piece| if (piece.pool.count > 0) {
            try p.wl_surface.attach(c, piece.child.id, 0, 0, 0);
            try p.wl_surface.commit(c, piece.child.id);
            piece.pool.deinit(c);
        };
        s.freeBuffers();
    }

    /// The desktop keeps what it still shows until it lets go of it.
    fn freeBuffers(s: *Strips) void {
        const c = s.conn();
        for (&s.buffers) |*b| {
            if (b.id != 0) p.wl_buffer.destroy(c, b.id) catch {};
            b.* = .{};
        }
        if (s.pool != 0) p.wl_shm_pool.destroy(c, s.pool) catch {};
        os.sys.unmap(s.memory);
        s.pool = 0;
        s.memory = &.{};
        s.count = 0;
    }
};

const xrgb = p.wl_shm.Format.xrgb8888;

fn attach(c: *wl.Conn, to: u32, buffer: u32, damage: draw.DeviceRect) !void {
    try p.wl_surface.attach(c, to, buffer, 0, 0);
    try p.wl_surface.damage_buffer(c, to, damage.x0, damage.y0, @intCast(damage.width()), @intCast(damage.height()));
}

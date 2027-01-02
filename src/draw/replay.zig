//! Replays a draw list onto the CPU canvas, only inside the dirty rectangles.
//!
//! Each dirty rectangle starts with the background, usually transparent on ARGB, or with the last opaque
//! box or gradient that covers all of it: what lies under that isn't painted. Commands draw clipped to
//! the rectangle. Since every pixel depends only on the commands that touch it, this gives the same pixels
//! as drawing the whole frame, and drawing the same rectangle twice gives the same pixels as once (no
//! alpha build-up).

const meter = @import("metrics");
const std = @import("std");
const color_mod = @import("color.zig");
const geom = @import("geom.zig");
const canvas_mod = @import("canvas.zig");
const list_mod = @import("list.zig");
const dither = @import("dither.zig");

const Color = color_mod.Color;
const DeviceRect = geom.DeviceRect;
const Canvas = canvas_mod.Canvas;
const List = list_mod.List;
const Smaller = @import("smaller.zig").Smaller;

/// Draws text runs. `zui.draw` doesn't know fonts; `zui.text` provides this (its `Renderer`). The
/// run is drawn onto `canvas`, whose clip is already set.
pub const TextRenderer = struct {
    ctx: *anyopaque,
    drawRun: *const fn (ctx: *anyopaque, canvas: *Canvas, run: *const list_mod.Text, words: []const u8) void,
    /// `drawRun` from what is already known, changing nothing: called from several threads at once.
    /// False when something is missing; the run is then drawn again with `drawRun`. Without this, a
    /// list with text is painted on one thread.
    drawKnown: ?*const fn (ctx: *const anyopaque, canvas: *Canvas, run: *const list_mod.Text, words: []const u8) bool = null,
};

/// Threads that help with a large repaint: `.of(&crew)` for a `zui.os.Crew`.
pub const Helpers = struct {
    ctx: *anyopaque,
    /// How many threads work at once, the caller's included: at most `max`.
    workers: usize,
    /// Does `work` for every part from 0 to `parts` and returns when all are done. `who` is a
    /// worker's number, below `workers`; each does one part at a time.
    each: *const fn (ctx: *anyopaque, parts: usize, job: *anyopaque, work: Work) void,

    /// What a helper does for each part.
    pub const Work = *const fn (job: *anyopaque, who: usize, part: usize) void;

    /// The most there may be. A fourth saved a sixth more time for a third more processor time, with
    /// hardly a pause between frames.
    pub const max = 3;

    /// From a pointer to anything with `workers()` and `each(parts, job, work)`.
    pub fn of(crew: anytype) Helpers {
        const Ptr = @TypeOf(crew);
        return .{ .ctx = crew, .workers = crew.workers(), .each = struct {
            fn each(ctx: *anyopaque, parts: usize, job: *anyopaque, work: Work) void {
                @as(Ptr, @ptrCast(@alignCast(ctx))).each(parts, job, work);
            }
        }.each };
    }
};

/// How a replay starts each dirty rectangle, and who draws text.
pub const Options = struct {
    /// What each dirty rectangle is cleared to first: the window's colour, on XRGB always solid; usually
    /// transparent on ARGB.
    background: Color = .transparent,
    /// Text runs are skipped without one.
    text: ?TextRenderer = null,
    /// Keeps big pictures at the small size they are drawn at. The pixels are the same with and without.
    smaller: ?*Smaller = null,
    /// Repaints of `split_area` pixels and more are shared with these threads. The pixels are the
    /// same with and without.
    helpers: ?Helpers = null,
};

/// The smallest repaint that is worth waking other threads for, in device pixels. Even above it they
/// help only when repaints follow each other with hardly a pause: 1.2 ms instead of 2.7 at
/// 2560 × 1440 with 1 ms between frames, but 3.1 instead of 3.4 at a real 144 Hz pace, with more
/// frames over 5 ms (docs/concepts/drawing.md, i5-12400F, 2026-12-23).
pub const split_area = 512 * 1024;

/// The most pixels in a strip: half a megabyte of them stays in a core's own cache until the strip
/// is done.
const strip_area = 128 * 1024;

/// Whether a command paints every pixel of `area` in a colour that lets nothing through: then nothing before it shows
/// there. Of a box it is the middle that does, between its border and its corners.
pub fn covers(cmd: *const list_mod.Command, area: DeviceRect, scale: geom.Scale) bool {
    switch (cmd.*) {
        .box => |*b| {
            const solid = Solid.of(b, scale) orelse return false;
            return solid.rows().holds(area) or solid.columns().holds(area);
        },
        .gradient => |g| {
            if (g.radius != 0 or g.stop_count == 0 or !std.math.isFinite(g.angle * std.math.pi)) return false;
            for (g.stops[0..@min(g.stop_count, g.stops.len)]) |s| {
                if (s.color.a != 1 or !(s.at >= 0 and s.at <= 1)) return false;
            }
            const r = g.rect.snap(scale);
            // Half-pixel centres must still be exact in f32.
            return r.holds(area) and r.x0 >= -1048576 and r.y0 >= -1048576 and r.x1 <= 1048576 and r.y1 <= 1048576;
        },
        else => return false,
    }
}

/// What of a box lets nothing through: all between its borders but for the corners, which are squares as large as the radius.
const Solid = struct {
    inner: DeviceRect,
    corner: i32,

    fn of(b: *const list_mod.Box, scale: geom.Scale) ?Solid {
        if (b.style.fill.a != 1) return null;
        const outer = b.rect.snap(scale);
        const width = scale.line(b.style.border.width);
        const radius = scale.px(b.style.radius);
        // Most often the window's own ground.
        if (width == 0 and radius == 0 and !b.moving) return .{ .inner = outer, .corner = 0 };
        if (!(width < 1 << 20 and radius < 1 << 20)) return null;
        // One that moves lies up to a pixel further in than its whole pixels.
        const in = @as(i32, @trunc(@ceil(@max(width, 0)))) + @as(i32, if (b.moving) 2 else 0);
        return .{ .inner = outer.grow(-in), .corner = @as(i32, @trunc(@ceil(@max(radius, 0)))) + 1 };
    }

    /// The rows between the corners.
    fn rows(s: Solid) DeviceRect {
        return .{ .x0 = s.inner.x0, .y0 = s.inner.y0 +| s.corner, .x1 = s.inner.x1, .y1 = s.inner.y1 -| s.corner };
    }

    fn columns(s: Solid) DeviceRect {
        return .{ .x0 = s.inner.x0 +| s.corner, .y0 = s.inner.y0, .x1 = s.inner.x1 -| s.corner, .y1 = s.inner.y1 };
    }
};

/// What later boxes hide of an area: what lies under them needn't be painted. A page of cards was filled twice before, and filling
/// memory is most of the work in a large window.
const Hides = struct {
    /// The largest ones, in no order.
    spots: [most]Spot = undefined,
    len: usize = 0,

    const Spot = struct { at: DeviceRect, by: usize };
    const most = 24;
    /// Smaller areas are painted before this is worked out.
    const worth = 64 * 1024;
    /// A box with round corners or a border takes longer for each row of each piece. So it is only cut up in a picture of so many
    /// pixels: those of a smaller one stay near the processor, where they are filled fast.
    const worth_round = 1536 * 1024;
    /// A hole that is smaller, or less than this part of what is painted, costs more to paint around than to paint.
    const hole = 16 * 1024;
    const part = 64;

    fn least(area: DeviceRect) u64 {
        return @max(hole, area.area() / part);
    }

    fn find(h: *Hides, l: *const List, from: usize, area: DeviceRect, scale: geom.Scale, whole: DeviceRect, lands: ?[]const DeviceRect) void {
        var clips: list_mod.ClipStack = .init(whole);
        const enough = least(area);
        const roughly: f32 = @floatFromInt(enough);
        const per_point = scale.factor() * scale.factor();
        for (l.commands.items, 0..) |*cmd, i| switch (cmd.*) {
            .clip_push, .clip_pop => if (lands == null) clips.apply(cmd, scale),
            .box => |*b| if (i > from) {
                // Most boxes of a page are small, and not looked at further. Snapping makes none of these larger by more than this.
                if (!(b.rect.w * b.rect.h * per_point * 1.1 >= roughly)) continue;
                const solid = Solid.of(b, scale) orelse continue;
                const at = solid.rows().meet(if (lands) |all| all[i] else clips.top).meet(area);
                if (at.isEmpty() or at.area() < enough) continue;
                h.keep(.{ .at = at, .by = i });
            },
            else => {},
        };
    }

    fn keep(h: *Hides, s: Spot) void {
        if (h.len < most) {
            h.spots[h.len] = s;
            h.len += 1;
            return;
        }
        var smallest: usize = 0;
        for (h.spots[1..], 1..) |*o, i| if (o.at.area() < h.spots[smallest].at.area()) {
            smallest = i;
        };
        if (h.spots[smallest].at.area() < s.at.area()) h.spots[smallest] = s;
    }

    /// Calls `to.part` with each piece of `area` that nothing after command `i` hides.
    fn around(h: *const Hides, i: usize, area: DeviceRect, to: anytype) void {
        aroundFrom(h.spots[0..h.len], i, area, least(area), to);
    }

    fn aroundFrom(spots: []const Spot, i: usize, area: DeviceRect, enough: u64, to: anytype) void {
        for (spots, 1..) |*s, next| {
            if (s.by <= i) continue;
            const in = s.at.meet(area);
            if (in.isEmpty() or in.area() < enough) continue;
            const others = spots[next..];
            for ([_]DeviceRect{
                .{ .x0 = area.x0, .y0 = area.y0, .x1 = area.x1, .y1 = in.y0 },
                .{ .x0 = area.x0, .y0 = in.y0, .x1 = in.x0, .y1 = in.y1 },
                .{ .x0 = in.x1, .y0 = in.y0, .x1 = area.x1, .y1 = in.y1 },
                .{ .x0 = area.x0, .y0 = in.y1, .x1 = area.x1, .y1 = area.y1 },
            }) |piece| if (!piece.isEmpty()) aroundFrom(others, i, piece, enough, to);
            return;
        }
        to.part(area);
    }
};

/// Redraws `dirty` (device rectangles) from `l`. The canvas's own clip still applies and is left as
/// it was.
pub fn replay(c: *Canvas, l: *const List, dirty: []const DeviceRect, opts: Options) void {
    const timer = meter.start();
    defer meter.finish(.replay, timer);
    if (dirty.len == 0) return;
    if (opts.smaller) |s| s.prepare(l, c.clip.meet(c.whole()), c.scale, dirty);
    if (dirty.len > 1 and l.commands.items.len <= most_places) replaySeveral(c, l, dirty, opts) else replayIn(c, l, dirty, opts, null);
}

/// The longest list for which it is worked out once where each command lands.
const most_places = 2048;

/// Several rectangles walk the list several times: where each command lands is worked out once. On its own, as a safe build fills
/// these 32 KB each time they are made, and most pictures have one rectangle.
noinline fn replaySeveral(c: *Canvas, l: *const List, dirty: []const DeviceRect, opts: Options) void {
    var buf: [most_places]DeviceRect = undefined;
    replayIn(c, l, dirty, opts, placesOf(l, c, &buf));
}

fn replayIn(c: *Canvas, l: *const List, dirty: []const DeviceRect, opts: Options, lands: ?[]const DeviceRect) void {
    const saved = c.clip;
    defer c.clip = saved;
    for (dirty) |raw| {
        const area = raw.meet(saved).meet(c.whole());
        if (area.isEmpty()) continue;
        if (opts.helpers) |h| if (area.area() >= split_area and paintSplit(c, l, area, opts, h)) continue;
        // On a large redraw, finish each strip while its background is hot in cache.
        // Keep the normal single pass for small damage and cold or complex scenes.
        if (area.area() >= 4 * 1024 * 1024 and canBand(c, l)) {
            paintBands(c, l, area, opts);
        } else paintArea(c, l, area, opts, lands);
    }
}

/// The device pixels each command can reach inside its clips.
fn placesOf(l: *const List, c: *const Canvas, buf: []DeviceRect) []const DeviceRect {
    const out = buf[0..l.commands.items.len];
    var clips: list_mod.ClipStack = .init(c.whole());
    for (l.commands.items, out) |*cmd, *at| switch (cmd.*) {
        .clip_push, .clip_pop => clips.apply(cmd, c.scale),
        else => at.* = list_mod.paintBounds(cmd, c.scale).meet(clips.top),
    };
    return out;
}

// What a shared repaint needs. Untouched pages cost nothing, and one repaint at a time has it.
var shared_taken: std.atomic.Mutex = .unlocked;
/// Path scratch for the helpers.
var shared_scratch: [Helpers.max - 1]canvas_mod.Scratch = @splat(.{});
/// Where each command lands (`placesOf`), worked out once for all strips. A longer list each strip walks for itself.
var shared_places: [16 * 1024]DeviceRect = undefined;

/// Gives back what shared repaints used, up to 2 MB for each helper that drew large shapes. For when the helpers are gone
/// (`os.Crew.ended`). Any thread may call it: while a repaint is being shared, it does nothing.
pub fn giveBack() void {
    if (!shared_taken.tryLock()) return;
    defer shared_taken.unlock();
    // Nothing in it is kept from one repaint to the next.
    canvas_mod.forget(std.mem.asBytes(&shared_scratch));
    canvas_mod.forget(std.mem.asBytes(&shared_places));
}

/// For a window nobody sees (`surface.Event.resting`): gives back what drawing keeps between pictures: up to 4 MB of shadows,
/// and up to 2 MB for each thread that draws. The next picture is the same, and takes a little longer. On the thread that draws; `zui.run` does it.
pub fn rest() void {
    giveBack();
    canvas_mod.giveBack();
}

/// After this many repaints in a row that had to be done again (`PaintCache.missed`), the next 250 aren't shared.
const most_missed = 4;

/// A repaint shared between threads: rows of the picture, each strip painted by whoever is free.
const Strips = struct {
    c: *const Canvas,
    l: *const List,
    area: DeviceRect,
    opts: Options,
    lands: ?[]const DeviceRect,
    rows: u32,
    missed: std.atomic.Value(bool) = .init(false),
    corners: canvas_mod.PaintCache.Wanted = .{},

    fn work(ctx: *anyopaque, who: usize, part: usize) void {
        const s: *Strips = @ptrCast(@alignCast(ctx));
        if (s.missed.load(.monotonic)) return;
        var c = s.c.*;
        if (who > 0) c.scratch = &shared_scratch[who - 1];
        c.split = .{ .missed = &s.missed, .corners = &s.corners, .clip = s.area };
        var strip = s.area;
        strip.y0 += @intCast(part * s.rows);
        strip.y1 = @min(strip.y1, strip.y0 + @as(i32, @intCast(s.rows)));
        paintArea(&c, s.l, strip, s.opts, s.lands);
    }
};

/// Paints `area` with the helpers. They only read the caches: when a glyph or a shadow isn't
/// there yet, all of it is painted again on this thread, which remembers what was missing,
/// so the next repaint has it. False when that is still to be done.
fn paintSplit(c: *Canvas, l: *const List, area: DeviceRect, opts: Options, helpers: Helpers) bool {
    const workers = helpers.workers;
    std.debug.assert(workers <= Helpers.max);
    if (workers < 2 or c.split != null) return false;
    // At least a few strips each, so that nobody waits long for the one with the most in it.
    const parts = @min(@max(workers * 4, area.area() / strip_area), area.height() / 32);
    if (parts < 2) return false;
    if (opts.text) |t| if (t.drawKnown == null) for (l.commands.items) |*cmd| if (cmd.* == .text) return false;
    if (!shared_taken.tryLock()) return false;
    defer shared_taken.unlock();
    if (c.cache) |cache| {
        if (!cache.busy.tryLock()) return false;
        if (cache.missed >= most_missed) {
            cache.missed +%= 1;
            cache.busy.unlock();
            return false;
        }
        cache.shadows.draws += 1;
    }
    defer if (c.cache) |cache| cache.busy.unlock();
    const rows = @divCeil(area.height(), @as(u32, @intCast(parts)));
    const lands = if (l.commands.items.len <= shared_places.len) placesOf(l, c, &shared_places) else null;
    var strips: Strips = .{ .c = c, .l = l, .area = area, .opts = opts, .lands = lands, .rows = rows };
    helpers.each(helpers.ctx, @divCeil(area.height(), rows), &strips, Strips.work);
    const whole = !strips.missed.load(.monotonic);
    if (c.cache) |cache| {
        cache.addCorners(&strips.corners);
        cache.missed = if (whole) 0 else cache.missed + 1;
    }
    return whole;
}

fn canBand(c: *const Canvas, l: *const List) bool {
    // Bound the cost of walking the list again. Never split application callbacks
    // or repeat the setup of a path, image or uncached shadow on every strip.
    if (l.commands.items.len < 2 or l.commands.items.len > 256) return false;
    for (l.commands.items) |*cmd| switch (cmd.*) {
        .box => |b| if (b.shadow) |sh| {
            // The shadow of one that moves is never kept.
            if (b.moving or !c.shadowCached(b.rect, b.style, sh)) return false;
        },
        .gradient, .dither, .clip_push, .clip_pop, .blur_region => {},
        .text, .path, .image => return false,
    };
    return true;
}

fn paintBands(c: *Canvas, l: *const List, area: DeviceRect, opts: Options) void {
    // Aim for at most 1 MiB of pixels per strip, with at least 32 rows of useful work.
    const rows: i32 = @intCast(@max(32, (256 * 1024) / area.width()));
    var strip = area;
    while (strip.y0 < area.y1) : (strip.y0 = strip.y1) {
        strip.y1 = @min(area.y1, strip.y0 +| rows);
        paintArea(c, l, strip, opts, null);
    }
}

/// The last command that paints all of `area` by itself, whatever was there. While a caret blinks in a field on a card on
/// a page, that is the field.
fn lastCover(l: *const List, area: DeviceRect, scale: geom.Scale, whole: DeviceRect) ?usize {
    var clips: list_mod.ClipStack = .init(whole);
    var last: ?usize = null;
    for (l.commands.items, 0..) |*cmd, i| switch (cmd.*) {
        .clip_push, .clip_pop => clips.apply(cmd, scale),
        .box, .gradient => if (covers(cmd, area, scale) and clips.top.holds(area)) {
            last = i;
        },
        else => {},
    };
    return last;
}

/// `lastCover` when it is known where each command lands: what fills `area` and lands on all of it is cut by no clip.
fn lastCoverAt(l: *const List, area: DeviceRect, scale: geom.Scale, lands: []const DeviceRect) ?usize {
    var i = l.commands.items.len;
    while (i > 0) {
        i -= 1;
        const cmd = &l.commands.items[i];
        switch (cmd.*) {
            .box, .gradient => if (lands[i].holds(area) and covers(cmd, area, scale)) return i,
            else => {},
        }
    }
    return null;
}

const Clears = struct {
    c: *Canvas,
    ground: Color,
    fn part(to: Clears, area: DeviceRect) void {
        to.c.clear(area, to.ground);
    }
};

const Draws = struct {
    c: *Canvas,
    l: *const List,
    cmd: *const list_mod.Command,
    opts: *const Options,
    fn part(to: Draws, area: DeviceRect) void {
        to.c.clip = area;
        draw(to.c, to.l, to.cmd, to.opts.*);
    }
};

/// `lands` is `placesOf` the list, when it is known.
fn paintArea(c: *Canvas, l: *const List, area: DeviceRect, opts: Options, lands: ?[]const DeviceRect) void {
    c.clip = area;
    // For a strip, the area it is part of.
    const split_whole = if (c.split) |split| split.clip else area;
    const cover = if (lands) |all| lastCoverAt(l, area, c.scale, all) else lastCover(l, area, c.scale, c.whole());
    var hides: Hides = .{};
    if (area.area() >= Hides.worth) hides.find(l, cover orelse 0, area, c.scale, c.whole(), lands);
    if (cover == null) {
        const clear_timer = meter.start();
        // The ground lies under the first command too.
        hides.around(0, area, Clears{ .c = c, .ground = opts.background });
        meter.painted();
        meter.finish(.clear, clear_timer);
    }
    var clips: list_mod.ClipStack = .init(c.whole());
    for (l.commands.items, 0..) |*cmd, i| {
        switch (cmd.*) {
            .clip_push, .clip_pop => {
                if (lands == null) clips.apply(cmd, c.scale);
                continue;
            },
            .blur_region => continue,
            else => if (i < cover orelse 0) continue,
        }
        const seen = if (lands) |all| all[i] else list_mod.paintBounds(cmd, c.scale).meet(clips.top);
        const reach = seen.meet(area);
        if (reach.isEmpty()) continue;
        c.clip = reach;
        if (c.split) |*split| {
            if (split.missed.load(.monotonic)) return;
            split.clip = seen.meet(split_whole);
        }
        const command_timer = meter.start();
        const worth: u64 = if (hides.len == 0) std.math.maxInt(u64) else switch (cmd.*) {
            .box => |*b| blk: {
                const round = b.style.radius != 0 or b.style.border.width != 0;
                break :blk if (b.shadow != null or (round and c.whole().area() < Hides.worth_round)) std.math.maxInt(u64) else Hides.worth;
            },
            .gradient => Hides.worth,
            else => std.math.maxInt(u64),
        };
        if (reach.area() >= worth) {
            hides.around(i, reach, Draws{ .c = c, .l = l, .cmd = cmd, .opts = &opts });
        } else draw(c, l, cmd, opts);
        meter.painted();
        meter.command(std.meta.activeTag(cmd.*), command_timer);
    }
}

/// Redraws the whole buffer from `l`.
pub fn replayAll(c: *Canvas, l: *const List, opts: Options) void {
    const all = [_]DeviceRect{c.whole()};
    replay(c, l, &all, opts);
}

fn draw(c: *Canvas, l: *const List, cmd: *const list_mod.Command, opts: Options) void {
    switch (cmd.*) {
        .box => |b| {
            if (b.moving) return c.boxBetween(b.rect, b.style, b.shadow);
            if (b.shadow) |s| c.shadowOf(b.rect, b.style, s);
            c.box(b.rect, b.style);
        },
        .gradient => |g| c.gradient(g),
        .text => |*t| if (opts.text) |r| {
            if (c.split) |split| {
                if (!r.drawKnown.?(r.ctx, c, t, l.textOf(t))) split.missed.store(true, .monotonic);
            } else r.drawRun(r.ctx, c, t, l.textOf(t));
        },
        .image => |i| {
            const known = if (opts.smaller) |s| s.look(i.image, i.image.place(i.rect, c.scale)) else null;
            c.image(i.rect, i.radius, i.exponent, known orelse i.image, i.opacity);
        },
        .path => |*p| {
            const pts = l.pointsOf(p);
            const ends = l.endsOf(p);
            c.symbol(p.rect, p.view, pts, ends, p.style);
        },
        .dither => |*d| switch (d.effect) {
            .burst => |b| dither.burst(c, d.rect, b.radius, b.exponent, b.light),
            .glow => |g| dither.glow(c, d.glowArea(c.scale), l.nearOf(d), g.light),
            .wipe => |w| dither.wipe(c, d.rect, w),
        },
        .clip_push, .clip_pop, .blur_region => {},
    }
}

/// The blur region's rectangles (in logical surface coordinates, for `ext-background-effect`): what
/// shows of every `blur_region` in `l` once the clips around it are applied. Returns the part of
/// `out` used, or an error when it holds too few: part of a region would leave a panel sharp behind.
pub fn blurRegion(l: *const List, out: []DeviceRect) error{NoSpaceLeft}![]DeviceRect {
    var clips: list_mod.ClipStack = .init(.everything);
    var n: usize = 0;
    for (l.commands.items) |*cmd| switch (cmd.*) {
        .blur_region => |b| {
            var rows: canvas_mod.ShapeRows = .init(b.rect, b.radius, b.exponent, clips.top);
            while (rows.next()) |r| {
                if (n == out.len) return error.NoSpaceLeft;
                out[n] = r;
                n += 1;
            }
        },
        // Regions are whole logical pixels, so the clips are too.
        else => clips.apply(cmd, .one),
    };
    return out[0..n];
}

test "strips match a single uncached pass across clips, shadows and the last short strip" {
    const t = std.testing;
    const w = 1029;
    const h = 541;
    const pixels = try t.allocator.alloc(u32, w * h);
    defer t.allocator.free(pixels);
    const want = try t.allocator.alloc(u32, w * h);
    defer t.allocator.free(want);
    const cache = try t.allocator.create(canvas_mod.PaintCache);
    defer t.allocator.destroy(cache);
    var list = List.init(t.allocator);
    defer list.deinit();
    const rect: geom.Rect = .{ .x = 35.5, .y = 31, .w = 714, .h = 371 };
    var g: canvas_mod.Gradient = .{ .rect = rect, .angle = 47, .stop_count = 2 };
    g.stops[0] = .{ .at = 0, .color = .hex(0x2a3052) };
    g.stops[1] = .{ .at = 1, .color = .hex(0x3a4161) };
    try list.gradient(g);
    try list.pushClip(.{ .x = 40, .y = 1, .w = 768, .h = 421 });
    try list.box(rect, .{ .radius = 12, .fill = .hexAlpha(0x447755, 0.3) }, .{
        .dy = 2,
        .blur = 8,
        .color = .hexAlpha(0x123456, 0.4),
    });
    try list.popClip();
    const area = DeviceRect.sized(2, 3, 1024, 531);
    for ([_]canvas_mod.Format{ .argb8888, .xrgb8888 }) |format| {
        var c = Canvas.init(pixels, w, h, format, .{ .per120 = 150 });
        cache.* = .{};
        c.cache = cache;
        var ref = c;
        ref.pixels = want;
        ref.cache = null;
        @memset(want, 0xff345678);
        @memcpy(pixels, want);
        try t.expect(!canBand(&c, &list));
        paintArea(&ref, &list, area, .{}, null);
        paintArea(&c, &list, area, .{}, null);
        try t.expectEqualSlices(u32, want, pixels);
        try t.expect(canBand(&c, &list));
        @memset(pixels, 0xff345678);
        paintBands(&c, &list, area, .{});
        try t.expectEqualSlices(u32, want, pixels);
        try t.expect(!canBand(&ref, &list));
    }
    // A custom text renderer must still be called once for the whole run.
    try list.text(.{ .bounds = rect, .x = 0, .baseline = 100, .face = 0, .size = 18, .color = .white }, "abc");
    var mixed = Canvas.init(pixels, w, h, .xrgb8888, .{ .per120 = 150 });
    mixed.cache = cache;
    try t.expect(!canBand(&mixed, &list));
}

test "only a covering opaque rectangle skips the clear, even at fractional scale" {
    const t = std.testing;
    var list = List.init(t.allocator);
    defer list.deinit();
    var pixels: [37 * 23]u32 = undefined;
    var want: [pixels.len]u32 = undefined;
    const bg = Color.hexAlpha(0x123456, 0.35);
    const area = DeviceRect.sized(3, 4, 30, 16);
    for ([_]canvas_mod.Format{ .argb8888, .xrgb8888 }) |format| {
        var c = Canvas.init(&pixels, 37, 23, format, .{ .per120 = 150 });
        var ref = Canvas.init(&want, 37, 23, format, c.scale);
        ref.clip = area;
        for (0..6) |i| {
            var rect: geom.Rect = .{ .x = 2, .y = 3, .w = 24, .h = 13 };
            var style: canvas_mod.BoxStyle = .{ .fill = .hex(0x303844) };
            var shadow: ?canvas_mod.Shadow = null;
            switch (i) {
                1 => style.radius = 4,
                2 => style.fill.a = 0.8,
                3 => style.border.width = 1,
                4 => rect.w -= 1,
                5 => shadow = .{ .blur = 2, .color = .black },
                else => {},
            }
            list.reset();
            try list.box(rect, style, shadow);
            // Nor does a shadow show under its own box.
            try t.expectEqual(i == 0 or i == 5, covers(&list.commands.items[0], area, c.scale));
            @memset(&want, 0xff883311);
            pixels = want;
            ref.clear(area, bg);
            if (shadow) |s| ref.shadowOf(rect, style, s);
            ref.box(rect, style);
            replay(&c, &list, &.{area}, .{ .background = bg });
            try t.expectEqualSlices(u32, &want, &pixels);
        }
    }
}

test "what an opaque box hides isn't painted, and nobody can tell" {
    const t = std.testing;
    const side = 160;
    var list = List.init(t.allocator);
    defer list.deinit();
    const Pixels = [side * side]u32;
    const got = try t.allocator.create(Pixels);
    defer t.allocator.destroy(got);
    const want = try t.allocator.create(Pixels);
    defer t.allocator.destroy(want);
    var rng: std.Random.DefaultPrng = .init(24);
    const r = rng.random();
    var hidden: usize = 0;
    for (0..if (@import("builtin").mode == .debug) 300 else 1500) |_| {
        list.reset();
        const scale: geom.Scale = .{ .per120 = ([_]u32{ 120, 150, 160, 180, 240 })[r.uintLessThan(usize, 5)] };
        const span = side / scale.factor();
        for (0..6) |_| {
            const clipped = r.uintLessThan(u8, 5) == 0;
            if (clipped) try list.pushClip(.{ .x = r.float(f32) * span / 3, .y = r.float(f32) * span / 3, .w = span / 2, .h = span / 2 });
            const style: canvas_mod.BoxStyle = .{
                .fill = .hexAlpha(r.int(u24), if (r.boolean()) 1 else 0.6),
                .radius = if (r.boolean()) r.float(f32) * 20 else 0,
                .exponent = 2 + r.float(f32) * 3,
                .border = if (r.boolean()) .{ .width = r.float(f32) * 3, .color = .hexAlpha(r.int(u24), 0.5) } else .{},
            };
            const rect: geom.Rect = .{ .x = r.float(f32) * 20 - 5, .y = r.float(f32) * 20 - 5, .w = span * (0.4 + r.float(f32)), .h = span * (0.4 + r.float(f32)) };
            const shadow: ?canvas_mod.Shadow = if (r.boolean()) .{ .blur = r.float(f32) * 12, .dy = 2, .color = .hexAlpha(0, 0.5) } else null;
            try list.add(.{ .box = .{ .rect = rect, .style = style, .shadow = shadow, .moving = r.uintLessThan(u8, 4) == 0 } });
            if (clipped) try list.popClip();
        }
        const area: DeviceRect = .sized(r.uintLessThan(u31, side - 40), r.uintLessThan(u31, side - 40), 1 + r.uintLessThan(u31, 40), 1 + r.uintLessThan(u31, 40));
        var c = Canvas.init(got, side, side, .argb8888, scale);
        var ref = Canvas.init(want, side, side, .argb8888, scale);
        for (got, want) |*a, *b| {
            a.* = r.int(u32) | 0xff000000;
            b.* = a.*;
        }
        hidden += @intFromBool(lastCover(&list, area, scale, c.whole()) != null);
        replay(&c, &list, &.{area}, .{});
        ref.clear(area, .transparent);
        var clips: list_mod.ClipStack = .init(ref.whole());
        for (list.commands.items) |*cmd| switch (cmd.*) {
            .clip_push, .clip_pop => clips.apply(cmd, scale),
            else => {
                ref.clip = clips.top.meet(area);
                if (!ref.clip.isEmpty()) draw(&ref, &list, cmd, .{});
            },
        };
        try t.expectEqualSlices(u32, want, got);
    }
    try t.expect(hidden > 60);
}

test "an opaque background replaces the clear only when it covers the whole dirty rectangle" {
    const testing = std.testing;
    var l = List.init(testing.allocator);
    defer l.deinit();
    var g: canvas_mod.Gradient = .{ .rect = .{ .w = 192, .h = 56 }, .angle = 134, .stop_count = 2 };
    g.stops[0] = .{ .at = 0, .color = .hex(0x182739) };
    g.stops[1] = .{ .at = 1, .color = .hex(0x142833) };
    var a: [192 * 56]u32 = undefined;
    var b: [192 * 56]u32 = undefined;
    for ([_]canvas_mod.Format{ .argb8888, .xrgb8888 }) |format| {
        var fast = Canvas.init(&a, 192, 56, format, .one);
        var plain = Canvas.init(&b, 192, 56, format, .one);
        for (0..6) |i| {
            var grad = g;
            switch (i) {
                1 => grad.radius = 12,
                2 => grad.stops[1].color.a = 0.7,
                3 => grad.rect.w = 180,
                4 => grad.stop_count = 0,
                5 => {
                    // A high-contrast gradient takes the vector and scalar paths.
                    grad.stops[0].at = 0.1;
                    grad.stops[1] = .{ .at = 0.9, .color = .white };
                },
                else => {},
            }
            l.reset();
            try l.gradient(grad);
            try testing.expectEqual(i == 0 or i == 5, covers(&l.commands.items[0], fast.whole(), fast.scale));
            @memset(&a, 0xee997733);
            const bg = Color.hexAlpha(0x214379, 0.5);
            plain.clear(plain.whole(), bg);
            plain.gradient(grad);
            replayAll(&fast, &l, .{ .background = bg });
            try testing.expectEqualSlices(u32, &b, &a);
        }
    }
}

test "dithered light replays the same in dirty pieces as whole, and a new t is new damage" {
    const t = std.testing;
    const w = 300;
    const h = 220;
    const scale: geom.Scale = .{ .per120 = 315 };
    var list = List.init(t.allocator);
    defer list.deinit();
    const key: geom.Rect = .{ .x = 10.3, .y = 7.6, .w = 60, .h = 50 };
    try list.box(key, .{ .radius = 15, .exponent = 4, .fill = .hex(0x1c1c1c) }, null);
    try list.dithered(key, .{ .burst = .{ .radius = 15, .exponent = 4, .light = .{ .from = .{ 20, 15 }, .t = 0.2, .color = .white } } });
    // A glow's mask: a ramp, as a blurred stroke would give.
    const gw = 60;
    const gh = 40;
    var near: [gw * gh]u8 = undefined;
    for (&near, 0..) |*n, i| n.* = @intCast((i % gw) * 4);
    try list.glow(.{ .x = 5, .y = 60, .w = 30, .h = 20 }, .{ .t = 0.1, .color = .hex(0xff8000) }, gw, gh, &near);
    try list.dithered(.{ .x = 0, .y = 0, .w = 114, .h = 83 }, .{ .wipe = .{ .t = 0.5, .under = .hex(0x050505), .edge = .hex(0xff8000), .round = true, .dot = 4 } });

    const whole = try t.allocator.alloc(u32, w * h);
    defer t.allocator.free(whole);
    const pieces = try t.allocator.alloc(u32, w * h);
    defer t.allocator.free(pieces);
    var a = Canvas.init(whole, w, h, .xrgb8888, scale);
    replayAll(&a, &list, .{ .background = .hex(0x050505) });
    var b = Canvas.init(pieces, w, h, .xrgb8888, scale);
    @memset(pieces, 0xff0000ff);
    // Odd-sized pieces that cut through dots, covering the buffer.
    var y: i32 = 0;
    while (y < h) : (y += 37) {
        var x: i32 = 0;
        while (x < w) : (x += 29) replay(&b, &list, &.{DeviceRect.sized(x, y, 29, 37)}, .{ .background = .hex(0x050505) });
    }
    try t.expectEqualSlices(u32, whole, pieces);
    var lit: usize = 0;
    for (whole) |p| lit += @intFromBool(p != 0xff050505 and p != 0xff1c1c1c);
    try t.expect(lit > 100);

    // The damage tracker sees the next step of an animation.
    var g2 = list.commands.items[2];
    g2.dither.effect.glow.light.t = 0.2;
    try t.expect(list_mod.hashCommand(&list, &list.commands.items[2], 0) != list_mod.hashCommand(&list, &g2, 0));
    try t.expect(!list_mod.paintBounds(&list.commands.items[2], scale).isEmpty());
}

test "leaving out what later boxes hide changes no pixel, whatever lies on what" {
    const t = std.testing;
    const w = 900;
    const h = 600;
    const a = try t.allocator.alloc(u32, w * h);
    defer t.allocator.free(a);
    const b = try t.allocator.alloc(u32, w * h);
    defer t.allocator.free(b);
    var l: List = .init(t.allocator);
    defer l.deinit();
    var found: usize = 0;
    for (0..60) |seed| {
        var prng: std.Random.DefaultPrng = .init(seed);
        const rng = prng.random();
        l.reset();
        const format: canvas_mod.Format = if (seed % 2 == 0) .argb8888 else .xrgb8888;
        if (seed % 3 > 0) try l.box(.{ .w = w, .h = h }, .{ .fill = .hexAlpha(0x203040, if (seed % 3 == 1) 1 else 0.5) }, null);
        for (0..1 + rng.uintLessThan(usize, 40)) |i| {
            const r: geom.Rect = .{ .x = rng.float(f32) * 700 - 60, .y = rng.float(f32) * 500 - 60, .w = 20 + rng.float(f32) * 420, .h = 20 + rng.float(f32) * 300 };
            const fill: Color = .{ .r = rng.float(f32), .g = rng.float(f32), .b = rng.float(f32), .a = if (rng.uintLessThan(u8, 3) > 0) 1 else rng.float(f32) };
            if (i % 5 == 1) try l.pushClip(r);
            if (i % 7 == 2) {
                var g: canvas_mod.Gradient = .{ .rect = r, .angle = 50, .stop_count = 2, .radius = if (i % 2 == 0) 12 else 0 };
                g.stops[0] = .{ .at = 0, .color = fill };
                g.stops[1] = .{ .at = 1, .color = .white };
                try l.gradient(g);
            } else try l.box(r, .{ .fill = fill, .radius = rng.float(f32) * 40, .exponent = 2 + rng.float(f32) * 4, .border = .{ .width = @floatFromInt(rng.uintLessThan(u8, 4)), .color = .hexAlpha(0xffffff, 0.4) } }, if (i % 4 == 0) .{ .dy = 4, .blur = 12, .color = .hexAlpha(0, 0.4) } else null);
            if (rng.boolean()) switch (l.commands.items[l.commands.items.len - 1]) {
                .box => |*x| x.moving = true,
                else => {},
            };
            if (i % 5 == 3 and i > 1) try l.popClip();
        }
        @memset(a, 0x80123456);
        @memset(b, 0x80123456);
        var ca: Canvas = .init(a, w, h, format, .{ .per120 = 150 });
        var cb: Canvas = .init(b, w, h, format, .{ .per120 = 150 });
        const opts: Options = .{ .background = .hexAlpha(0x0c2238, 0.6) };
        replayAll(&ca, &l, opts);
        // Areas too small to look for anything hidden.
        var y: i32 = 0;
        while (y < h) : (y += 100) {
            var x: i32 = 0;
            while (x < w) : (x += 100) replay(&cb, &l, &.{.sized(x, y, 100, 100)}, opts);
        }
        try t.expectEqualSlices(u32, b, a);
        var hides: Hides = .{};
        hides.find(&l, 0, ca.whole(), ca.scale, ca.whole(), null);
        found += hides.len;
    }
    // Or the test would say nothing.
    try t.expect(found > 200);
}

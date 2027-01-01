//! What every surface role shares: the `wl_surface`, its buffers, its scale, its damage, frame
//! pacing by frame callbacks, and lull's "unseen" rule.
//!
//! **Scale.** With `wp_fractional_scale_v1` and `wp_viewporter`, buffers are drawn at the scale the
//! compositor prefers in 120ths and shown at the logical size through the viewport; the buffer
//! scale stays 1. Without them, the whole-number `wl_surface.preferred_buffer_scale` (v6) is used
//! with `set_buffer_scale`, and the buffer is exactly the logical size times it. The whole scale is
//! kept even when fractional scaling is offered: that one may never say anything (lull). A
//! `wl_compositor` older than v6 never says a preferred scale, so the whole scale is then the
//! largest scale of the outputs the surface is on (`wl_surface.enter`/`leave`, and each output's
//! `scale`), as GTK and Qt do; before the first `enter` it is 1 (zui review 2026-12-11, ZUI-07).
//!
//! **Frames.** Every `present` asks for a frame callback, and the next frame waits for it, so a
//! surface draws at most once per refresh and not at all while the compositor isn't showing it.
//! A configure may be answered at once, callback or not; that frame keeps the callback still out
//! instead of asking for another, so there is never more than one. A configure that changes
//! nothing the buffer shows (same size, same scale, a buffer already up) is answered by `answer` with a bare
//! commit, not a new frame: KWin re-configures a window when it gains focus, and drawing that
//! frame into the second buffer made its pages resident for nothing. If an asked-for callback hasn't come
//! after `unseen_ns`, the surface counts as unseen (lull: the compositor stops frame callbacks for
//! a window nobody can see) and says so once; the callback's arrival makes it seen again.
//!
//! Two options change what happens at the edges of that (docs/concepts/surfaces.md): `Options.reclaim_hidden_ns`
//! gives back the spare buffers' memory once the surface has been hidden some seconds, and `Options.pace_resize`, off
//! until a real KWin has shown that it pays, lets the sizes of an interactive resize wait for the callback too. Both
//! run on `deadline` and `check`, which an app calls anyway.
//!
//! **Painted elsewhere.** A frame can also be painted by somebody else, into a picture of their own (`lend`, and `show` when it
//! is done): the graphics card does that. Until then the surface asks for no other frame, so nothing overtakes it.
//!
//! **Damage.** Logical pixels in, device pixels out: damage is in buffer (device) pixels, as
//! `damage_buffer` takes it. A resize or a scale change damages everything. With several buffers,
//! `begin` hands back what the chosen buffer must redraw: everything that changed since it was
//! last shown (buffer age, PLAN.md §4.5).
//!
//! Merged from lull's window (scale choice, frame pacing, unseen, damage), lull's glass
//! (fractional scale with a viewport, input and blur regions), ryos (whole-scale clamps) and tape
//! (a failed present must not leave a frame callback that never comes).

const std = @import("std");
const os = @import("os");
const wl = @import("wl");
const draw = @import("draw");
const shm = @import("shm.zig");
const display_mod = @import("display.zig");
const pace_mod = @import("pace.zig");

const p = wl.protocol;
const Display = display_mod.Display;

/// How long an asked-for frame callback may take before the surface counts as unseen (lull: 30
/// frames at 30 fps).
pub const unseen_ns: u64 = std.time.ns_per_s;

/// What a surface can fail with.
pub const Error = shm.Error;

/// The largest whole scale kept from the compositor (fractional ones likewise, in 120ths). No
/// display comes near it; it only keeps a wrong value from reaching the size arithmetic.
pub const most_said: u32 = 16;

/// The largest side, in logical pixels, a configure may give; a bigger one is ignored, as one
/// of 0 is when the app has no size of its own. No real output comes near it (X11 coordinates
/// stop at 32767, and wlroots, KWin and Mutter don't make outputs past that); a bigger size is a
/// compositor's mistake, and taking it would mean buffers of gigabytes at once, or sizes that
/// overflow 32 bits on the way to the device pixels. lull's glass only refused sizes past `i32`,
/// which kept its `@intCast` safe but not the buffer arithmetic.
pub const max_side: u32 = 32768;

/// Whether a configure's logical size can be taken: not 0, and at most `max_side` a side.
pub fn usable(size: [2]u32) bool {
    return size[0] > 0 and size[1] > 0 and size[0] <= max_side and size[1] <= max_side;
}

/// What a surface's `handle` (and its role's) tells the app.
pub const Event = union(enum) {
    /// The compositor configured the surface: the first time, or a new size or state. Read the
    /// role's size and states. The surface is ready to draw; a changed size is damaged whole.
    configure,
    /// The preferred scale changed; the next frame is drawn whole at it.
    scale: draw.Scale,
    /// The frame callback came: the compositor is ready for the next frame.
    frame,
    /// The surface became seen (frames flow again; a frame can be drawn now) or unseen (frame
    /// callbacks stopped). Stop animating while unseen. A toplevel's suspended state comes with
    /// its `configure` instead: see `Toplevel.visible`.
    visible: bool,
    /// Hidden for `Options.reclaim_hidden_ns`, and its spare buffers' memory was just given back. Let go of what is quickly
    /// made again. Said once each time it is hidden; `visible` or a `configure` says it is back.
    resting,
    /// The person asked to close the window (`xdg_toplevel.close`).
    close,
    /// The compositor took the surface away for good (`zwlr_layer_surface_v1.closed`). Destroy
    /// it; make a new one if you want it back.
    closed,
    /// An activation token asked for with `Toplevel.requestToken`. Valid until the next message.
    token: []const u8,
};

/// How a surface draws.
pub const Options = struct {
    /// XRGB8888 for an opaque window, premultiplied ARGB8888 for see-through glass.
    format: draw.Format = .xrgb8888,
    /// How many buffers to draw into, 2 to `shm.max_buffers`. One is drawn while the compositor
    /// holds the other: KWin keeps a committed `wl_shm` buffer until a later commit replaces it,
    /// so a window with only one would freeze after its first frame (measured on headless KWin
    /// 6.8.4; Mutter copies and releases at once). A third or fourth helps only a compositor that
    /// is slow to release.
    buffers: u8 = 2,
    /// The finest scale drawn at, in 120ths; past it the compositor stretches (lull draws at 3×
    /// at most). Also the largest whole scale. Change it later with `Surface.setMaxScale`.
    max_scale: u32 = 3 * 120,
    /// The coarsest scale drawn at, in 120ths.
    min_scale: u32 = 60,
    /// Ask for a frame callback with each `present`: frames at most once per refresh and none
    /// while the compositor isn't showing the surface, and the unseen rule. Off for a surface that
    /// only changes on its own slow clock (a clock's seconds, lull's glass): each callback is one
    /// more wake-up for the app, a third of lull's while its glass counted down in the tray. Then
    /// nothing paces the frames (each `begin` waits only for a free buffer), the surface is never
    /// unseen, and `animate` keeps nothing coming.
    frame_callbacks: bool = true,
    /// Experimental, off by default. While the compositor says the window is being resized
    /// (`xdg_toplevel`'s `resizing` state), a new size waits for the frame callback too: sizes
    /// that arrive between two refreshes give one frame, at the last of them, instead of one
    /// frame and one new pool each. Every other configure (the end of the resize included) is
    /// still answered at once, and so are sizes once callbacks stop (`unseen_ns`). Off costs
    /// nothing; on, a size can show up to one refresh later. Whether it saves anything depends on
    /// how many sizes the compositor sends per refresh, which isn't measured on a real KWin.
    pace_resize: bool = false,
    /// Once the surface has been hidden this long (suspended, or its frame callbacks stopped; a frame
    /// drawn meanwhile starts the time again), `check` gives back the memory of the buffers nobody
    /// needs (`shm.Pool.reclaim`), half of a hidden window's pixels with two buffers, and says
    /// `Event.resting`. Coming back, the picture on the screen is copied into it, which takes 9 ms at 4K
    /// (`shm.Pool.prepare`). Some seconds, so switching workspaces back and forth costs nothing. Null never does.
    reclaim_hidden_ns: ?u64 = 5 * std.time.ns_per_s,

    /// Whether `buffers` is a number a surface can have.
    pub fn valid(o: Options) bool {
        return o.buffers >= 2 and o.buffers <= shm.max_buffers;
    }
};

/// A buffer ready to draw into, from `Surface.begin`.
pub const Frame = struct {
    /// The buffer's pixels, `width * height`, row after row (stride = width).
    pixels: []u32,
    /// Width in device pixels.
    width: u32,
    /// Height in device pixels.
    height: u32,
    /// The buffer's format.
    format: draw.Format,
    /// The scale it is drawn at: logical pixels in, device pixels out.
    scale: draw.Scale,
    /// What must be redrawn in this buffer before it is shown (device pixels): the surface's
    /// damage plus whatever this buffer missed. Redraw exactly this.
    ///
    /// A frame you give up on (drawing failed halfway) needs no undoing: until `present`, the next
    /// `begin` asks for the same again. The pixels are yours until
    /// `present`, the next `begin` (which may make new buffers) or `deinit`.
    redraw: draw.Region,
    /// Which buffer of the pool.
    index: u8,

    /// A canvas over the buffer at the frame's scale.
    pub fn canvas(f: *const Frame) draw.Canvas {
        return .init(f.pixels, f.width, f.height, f.format, f.scale);
    }
};

/// A frame somebody else paints, from `Surface.lend`.
pub const Loan = struct {
    /// Its size in device pixels, and the scale it is drawn at.
    width: u32,
    height: u32,
    scale: draw.Scale,
    /// What changed since the picture on the screen.
    changed: draw.Region,
    all: bool,
};

/// One `wl_surface` with its buffers, scale, damage and frame pacing. A role (`Toplevel`,
/// `LayerSurface`, `LockSurface`) owns one and sets its size from its configure.
pub const Surface = struct {
    /// The display it lives on.
    display: *Display,
    /// The `wl_surface`.
    id: u32 = 0,
    /// Its `wp_viewport`, or 0 (no viewporter).
    viewport: u32 = 0,
    /// Its `wp_fractional_scale_v1`, or 0 (no fractional scaling).
    fractional: u32 = 0,
    /// Its `ext_background_effect_surface_v1`, once `setBlur` made one.
    effect: u32 = 0,
    /// Which request the blur region now set came with (`Display.stamp`), or 0 when none is set. No
    /// two are the same, so whoever keeps a region up to date sees when someone else changed it.
    blur_stamp: u64 = 0,
    /// The same for the opaque region.
    opaque_stamp: u64 = 0,
    /// How it draws.
    options: Options,
    /// Its buffers.
    pool: shm.Pool = .{},
    /// The logical size, from the role's configure; 0 until then.
    size: [2]u32 = .{ 0, 0 },
    /// The scale the current buffers are drawn at.
    scale: draw.Scale = .one,
    /// The whole scale the compositor prefers (`preferred_buffer_scale`), as it said it (up to
    /// `most_said`); `wanted` applies the options' limits.
    whole: u32 = 1,
    /// The fractional scale it prefers, in 120ths, once said (up to `most_said` whole); `wanted`
    /// applies the options' limits.
    fractional_scale: ?u32 = null,
    /// The outputs it is on (`wl_surface.enter` minus `leave`), for the whole scale when the
    /// compositor is older than `wl_compositor` v6.
    entered: [display_mod.max_outputs]u32 = @splat(0),
    /// How many of `entered` are in use.
    entered_len: u8 = 0,
    /// The role has had its first configure: drawing may start.
    configured: bool = false,
    /// A configure waits for its commit: the next frame needn't wait for a frame callback.
    must_commit: bool = false,
    /// That configure came during an interactive resize, under `Options.pace_resize`: its frame
    /// waits for the callback after all (`waiting`). The role sets it.
    paced: bool = false,
    /// Device rectangles changed since the last present, for the compositor.
    damage: draw.Region = .{},
    /// What the buffers must do for them, until the next `begin` hands it to the pool.
    todo: draw.Todo = .{},
    /// Everything changed (a resize, a scale change, the first frame).
    damage_all: bool = true,
    /// The frame callback asked for with the last present, until it comes; 0 for none.
    frame_callback: u32 = 0,
    /// When it was asked for (monotonic ns).
    frame_asked: u64 = 0,
    /// Frames keep coming even when nothing is damaged (an animation).
    animating: bool = false,
    /// For which times its pictures are made (`pictureTime`).
    pace: pace_mod.Pace = .{},
    /// Frame callbacks arrive (see `unseen_ns`).
    seen: bool = true,
    /// The role says nobody can see it (`setSuspended`).
    suspended: bool = false,
    /// Since when it has been hidden, or last drawn while hidden (monotonic ns); null when it isn't
    /// hidden. See `Options.reclaim_hidden_ns`.
    hidden_since: ?u64 = null,
    /// When to ready the spare buffer (`shm.Pool.prepare`).
    copy_at: ?u64 = null,
    /// `Event.resting` was said for this time hidden.
    rested: bool = false,
    /// The viewport destination last sent, or the buffer scale last sent without a viewport.
    sent_destination: [2]u32 = .{ 0, 0 },
    sent_buffer_scale: u32 = 1,
    /// The part of the buffer that is shown, from its corner, as last sent; 0 for all of it.
    sent_source: [2]u32 = .{ 0, 0 },
    /// A buffer is attached and committed (by `present`): a later commit keeps showing it.
    shown: bool = false,
    /// The size in device pixels of the picture on the screen.
    shown_size: [2]u32 = .{ 0, 0 },
    /// The next frame is being painted elsewhere (`lend`).
    lent: bool = false,
    /// What the surface's own buffers hadn't been told when it was lent.
    lent_todo: draw.Todo = .{},

    /// Makes the `wl_surface`, and its fractional-scale and viewport objects when both managers
    /// exist. The role is given afterwards.
    pub fn init(s: *Surface, d: *Display, options: Options) Error!void {
        s.* = .{ .display = d, .options = options };
        if (!options.valid()) return error.BadSize;
        const c = &d.conn;
        s.id = try p.wl_compositor.create_surface(c, d.compositor);
        // A failure below must not leave the `wl_surface` behind (`deinit` skips what is 0).
        errdefer s.deinit();
        if (d.fractional != 0 and d.viewporter != 0) {
            s.fractional = try p.wp_fractional_scale_manager_v1.get_fractional_scale(c, d.fractional, s.id);
            s.viewport = try p.wp_viewporter.get_viewport(c, d.viewporter, s.id);
        }
    }

    /// Destroys its buffers and objects. The role's objects go first (the role's `deinit`).
    pub fn deinit(s: *Surface) void {
        const c = &s.display.conn;
        s.pool.deinit(c);
        if (s.effect != 0) p.ext_background_effect_surface_v1.destroy(c, s.effect) catch {};
        if (s.fractional != 0) p.wp_fractional_scale_v1.destroy(c, s.fractional) catch {};
        if (s.viewport != 0) p.wp_viewport.destroy(c, s.viewport) catch {};
        if (s.id != 0) p.wl_surface.destroy(c, s.id) catch {};
        // A callback still out is destroyed with the surface: the compositor sends its delete_id
        // and no done, and the wire frees only an id it was told is gone. Without this the id is
        // lost for good (zui review 2026-12-09).
        if (s.frame_callback != 0) c.forget(s.frame_callback);
        s.effect = 0;
        s.fractional = 0;
        s.viewport = 0;
        s.id = 0;
        s.frame_callback = 0;
        s.shown = false;
    }

    /// Takes this surface's own messages: scale changes, its frame callback, its buffers'
    /// releases. Null for anything else.
    pub fn handle(s: *Surface, m: wl.Message) Error!?Event {
        if (m.id == s.id and m.is(p.wl_surface)) {
            switch (try m.decode(p.wl_surface)) {
                .preferred_buffer_scale => |e| {
                    const whole: u32 = @intCast(std.math.clamp(e.factor, 1, @as(i32, most_said)));
                    return s.setWhole(whole);
                },
                .enter => |e| {
                    for (s.entered[0..s.entered_len]) |id| if (id == e.output) return null;
                    if (s.entered_len == s.entered.len) return null;
                    s.entered[s.entered_len] = e.output;
                    s.entered_len += 1;
                    return s.outputsChanged();
                },
                .leave => |e| {
                    for (s.entered[0..s.entered_len], 0..) |id, i| if (id == e.output) {
                        s.entered_len -= 1;
                        s.entered[i] = s.entered[s.entered_len];
                        return s.outputsChanged();
                    };
                    return null;
                },
                else => return null,
            }
        }
        // An output it is on was described again: its scale may have changed. The display has
        // taken the `scale` event already (every message goes to it, and `done` comes after).
        if (m.is(p.wl_output) and s.entered_len > 0) {
            for (s.entered[0..s.entered_len]) |id| if (id == m.id) {
                switch (try m.decode(p.wl_output)) {
                    .done => return s.outputsChanged(),
                    else => return null,
                }
            };
        }
        // An output went. The compositor may send no `leave` for it, and its id is used again.
        if (m.id == s.display.globals.registry and s.entered_len > 0) {
            switch (try m.decode(p.wl_registry)) {
                .global_remove => {
                    var kept: u8 = 0;
                    for (s.entered[0..s.entered_len]) |id| if (s.display.output(id) != null) {
                        s.entered[kept] = id;
                        kept += 1;
                    };
                    if (kept == s.entered_len) return null;
                    s.entered_len = kept;
                    return s.outputsChanged();
                },
                else => return null,
            }
        }
        if (m.id == s.fractional and s.fractional != 0) {
            switch (try m.decode(p.wp_fractional_scale_v1)) {
                .preferred_scale => |e| {
                    const before = s.wanted();
                    s.fractional_scale = std.math.clamp(e.scale, 1, most_said * 120);
                    return s.scaleChanged(before);
                },
            }
        }
        if (m.id == s.frame_callback and s.frame_callback != 0 and m.is(p.wl_callback)) {
            s.frame_callback = 0;
            if (!s.suspended and !s.wantsFrame()) if (s.pool.empty()) |i| {
                // While it is being resized every picture has a size of its own, and a copy would be for nothing.
                if (s.pool.drawn[i] == 0) s.pool.prepare() else s.copy_at = os.sys.monoNs() + quiet_ns;
            };
            if (!s.seen) {
                s.seen = true;
                if (!s.suspended) s.hiddenSince(null);
                return .{ .visible = true };
            }
            return .frame;
        }
        _ = s.pool.handle(m);
        return null;
    }

    /// How long the fastest screen it is on shows one picture, in ns. Null when no screen says.
    pub fn beat(s: *const Surface) ?u64 {
        var most: i32 = 0;
        for (s.entered[0..s.entered_len]) |id| if (s.display.output(id)) |o| {
            most = @max(most, o.refresh);
        };
        return if (most > 0) 1000 * std.time.ns_per_s / @as(u64, @intCast(most)) else null;
    }

    /// The time a picture begun at `now` (monotonic ns) is made for: what moves in it is where it is then. While the surface is animated
    /// the times are as even as the screen's, which the app's own waking isn't (pace.zig). Ask once for each picture that is built.
    pub fn pictureTime(s: *Surface, now: u64) u64 {
        return s.pace.time(now, s.beat(), s.animating);
    }

    /// Whether the compositor says a preferred whole scale per surface (`wl_compositor` v6).
    /// Without it, the outputs the surface is on decide.
    pub fn saysScale(s: *const Surface) bool {
        return s.display.conn.version(s.display.compositor) >= 6;
    }

    fn setWhole(s: *Surface, whole: u32) ?Event {
        if (whole == s.whole) return null;
        const before = s.wanted();
        s.whole = whole;
        return s.scaleChanged(before);
    }

    /// The largest scale of the outputs it is on, when the compositor says no preferred scale.
    fn outputsChanged(s: *Surface) ?Event {
        if (s.saysScale()) return null;
        var most: i32 = 1;
        for (s.entered[0..s.entered_len]) |id| if (s.display.output(id)) |o| {
            most = @max(most, o.scale);
        };
        return s.setWhole(@intCast(std.math.clamp(most, 1, @as(i32, most_said))));
    }

    fn scaleChanged(s: *Surface, before: draw.Scale) ?Event {
        const now = s.wanted();
        if (now.per120 == before.per120) return null;
        s.damage_all = true;
        return .{ .scale = now };
    }

    /// Draws through a viewport at a fractional scale (true), or at a whole buffer scale.
    pub fn fractionalMode(s: *const Surface) bool {
        return s.viewport != 0;
    }

    /// The scale the next frame is drawn at: the compositor's, within `min_scale` and
    /// `max_scale`. Without a viewport it is whole, at most `max_scale` rounded down (and at
    /// least 1).
    pub fn wanted(s: *const Surface) draw.Scale {
        if (s.fractionalMode()) {
            const per120 = s.fractional_scale orelse s.whole * 120;
            return .{ .per120 = std.math.clamp(per120, s.options.min_scale, @max(s.options.max_scale, s.options.min_scale)) };
        }
        return .whole(@min(s.whole, @max(s.options.max_scale / 120, 1)));
    }

    /// Changes the finest scale drawn at (`Options.max_scale`, in 120ths), keeping what the
    /// compositor prefers: lull lowers it to keep its pixels within the memory the sound process
    /// grants, and raises it again when the grant grows, so the window turns sharp without
    /// waiting for the compositor to say anything. If the wanted scale changes, the next frame is
    /// drawn whole at it.
    pub fn setMaxScale(s: *Surface, per120: u32) void {
        const before = s.wanted();
        s.options.max_scale = per120;
        if (s.wanted().per120 != before.per120) s.damage_all = true;
    }

    /// The buffer size, in device pixels, for the logical size at the wanted scale.
    /// `error.BadSize` when a side doesn't fit the protocol's 31 bits (never for a size a
    /// configure gave, which `max_side` bounds; an app's own starting size can be anything).
    pub fn bufferSize(s: *const Surface) Error![2]u32 {
        var out: [2]u32 = undefined;
        for (s.size, &out) |logical, *device| {
            // In 64 bits, nothing here can overflow: both factors are below 2^32.
            const v: u64 = if (s.fractionalMode())
                (@as(u64, logical) * s.wanted().per120 + 60) / 120
            else
                @as(u64, logical) * (s.wanted().per120 / 120);
            if (v > std.math.maxInt(i32)) return error.BadSize;
            device.* = @intCast(v);
        }
        return out;
    }

    /// The role's configure gave a logical size (0 keeps the current one). A new size damages
    /// everything. The next frame may be committed without waiting for a frame callback. The
    /// role then calls `answer`, after its `ack_configure`.
    pub fn configure(s: *Surface, width: u32, height: u32) void {
        const w = if (width > 0) width else s.size[0];
        const h = if (height > 0) height else s.size[1];
        if (w != s.size[0] or h != s.size[1]) s.damage_all = true;
        s.size = .{ w, h };
        s.configured = true;
        s.must_commit = true;
    }

    /// Changes the logical size outside a configure (a role's margin changed): the next frame is
    /// drawn whole at it. A configure goes through `configure` instead.
    pub fn resize(s: *Surface, width: u32, height: u32) void {
        if (width == s.size[0] and height == s.size[1]) return;
        s.size = .{ width, height };
        s.damage_all = true;
    }

    /// Whether the buffer on screen already shows the surface as it is now: one was presented,
    /// at the current size and the wanted scale, and nothing waits to be drawn whole.
    pub fn upToDate(s: *const Surface) bool {
        if (!s.shown or s.damage_all) return false;
        const size = s.bufferSize() catch return false;
        return std.meta.eql(size, s.shown_size) and s.wanted().per120 == s.scale.per120;
    }

    /// Answers a configure the role has just acked. When it changes nothing the buffer shows
    /// (`upToDate`), with a bare commit at once, so no new frame (and no second buffer) is
    /// needed: xdg-shell asks only for an ack before the commit that answers (`xdg-shell.xml`
    /// 562-565, 576-578), and a proposed size is a hint the window may keep (1150-1158).
    /// Otherwise the next frame answers it (`wantsFrame` is true until then).
    pub fn answer(s: *Surface) Error!void {
        if (!s.upToDate()) return;
        try s.commit(false);
        s.must_commit = false;
    }

    /// Marks a device rectangle as changed since the last present.
    pub fn damageRect(s: *Surface, r: draw.DeviceRect) void {
        s.damage.add(r);
        s.todo.redraw.add(r);
    }

    /// Marks every rectangle of `region` as changed.
    pub fn damageRegion(s: *Surface, region: *const draw.Region) void {
        s.damage.addRegion(region);
        s.todo.redraw.addRegion(region);
    }

    /// `damageRegion` for what `ui.Output.change` (or `draw.Damage.changes`) says: where a list
    /// scrolled, `begin` moves the pixels that only went up or down, and `Frame.redraw` is what is
    /// left to draw. `edges` is what is painted onto the frame after the replay, such as
    /// `Chrome.edges`; anything else painted there would move along, so then use `damageRegion`.
    pub fn damageChange(s: *Surface, change: *const draw.Change, edges: draw.Edges) void {
        s.damage.addRegion(&change.region);
        var todo = change.todo;
        if (todo.move != null) {
            const size = s.wanted().bufferSize(s.size[0], s.size[1]);
            todo.stands(edges, size[0], size[1]);
        }
        s.todo.then(&todo);
    }

    /// Marks the whole surface as changed (a theme change).
    pub fn damageAll(s: *Surface) void {
        s.damage_all = true;
    }

    /// Keeps frames coming (an animation), or lets them stop. Even with nothing damaged, an
    /// animating surface wants a frame after each frame callback. Without callbacks
    /// (`Options.frame_callbacks`) nothing paces it, so nothing keeps coming: mark damage on a clock.
    pub fn animate(s: *Surface, on: bool) void {
        s.animating = on;
    }

    /// Whether the next frame must wait for the frame callback still out, or for one painted elsewhere. A configure's
    /// needn't wait for the callback, except a `paced` one, and that only while callbacks come and a frame is up.
    pub fn waiting(s: *const Surface) bool {
        if (s.lent) return true;
        if (s.frame_callback == 0) return false;
        return !s.must_commit or (s.paced and s.shown and s.seen);
    }

    /// The role says whether the compositor has suspended the surface. Coming back always cancels a
    /// pending reclaim, even with an old callback still out.
    pub fn setSuspended(s: *Surface, on: bool) void {
        if (on == s.suspended) return;
        s.suspended = on;
        if (on) {
            if (s.hidden_since == null) s.hiddenSince(os.sys.monoNs());
            s.copy_at = null;
            return;
        }
        s.hiddenSince(null);
        // The first picture back is then as small as what changed, also when the spare buffer was given back.
        s.pool.prepare();
    }

    /// Whether drawing a frame now would be shown: configured, the compositor ready for one, and
    /// something to draw (damage, an animation, or a configure to answer).
    pub fn wantsFrame(s: *const Surface) bool {
        if (!s.configured or s.size[0] == 0 or s.size[1] == 0) return false;
        if (s.waiting()) return false;
        return s.must_commit or s.damage_all or !s.damage.isEmpty() or (s.animating and s.options.frame_callbacks);
    }

    /// A buffer to draw the next frame into, sized for the current size and scale (new buffers
    /// when either changed), with what it must redraw. Null when the surface isn't configured,
    /// a frame callback is still out, or every buffer is busy (a release brings one back).
    pub fn begin(s: *Surface) Error!?Frame {
        if (!s.configured or s.size[0] == 0 or s.size[1] == 0) return null;
        if (s.waiting()) return null;
        const scale = s.wanted();
        const size = try s.bufferSize();
        if (!s.pool.fits(size[0], size[1], s.options.format)) {
            try s.pool.resize(&s.display.conn, s.display.shm, size[0], size[1], s.options.format, s.options.buffers);
            s.damage_all = true;
        }
        if (scale.per120 != s.scale.per120) s.damage_all = true;
        s.scale = scale;
        s.copy_at = null;
        // A copy and a small change are quicker than the whole window.
        if (!s.damage_all) s.pool.prepare();
        const index = s.pool.acquire() orelse return null;
        try s.pool.make(&s.display.conn, index);
        // The pool keeps it until the buffer is shown, so a frame given up on loses nothing (zui
        // review 2026-12-11, ZUI-06).
        s.pool.record(&s.changed(size[0], size[1]));
        s.todo.clear();
        const redraw = s.pool.ready(index);
        s.pool.drawing = index;
        return .{
            .pixels = s.pool.pixels(index),
            .width = size[0],
            .height = size[1],
            .format = s.options.format,
            .scale = scale,
            .redraw = redraw,
            .index = index,
        };
    }

    /// What the pool hasn't been told yet, for buffers of this size.
    fn changed(s: *const Surface, width: usize, height: usize) draw.Todo {
        return if (s.damage_all) .{ .redraw = .of(.whole(width, height)) } else s.todo;
    }

    /// Shows a frame from `begin`: asks for a frame callback, attaches the buffer, damages what
    /// changed and commits. The role's double-buffered state (geometry, regions) is sent before.
    /// A callback still out (a configure answered before it came) is kept, not replaced: KWin,
    /// Mutter and wlroots answer every callback asked for since their last repaint together at the
    /// next one, so it comes when a new one would. A new one each time took one of the connection's
    /// 512 ids per frame until the compositor answered; virtual KWin answers none and sends a
    /// configure per pointer event during a resize, and zui ran out of ids within a second
    /// (2026-12-13). If the present fails, a callback it asked for is forgotten.
    ///
    /// A frame whose size or scale is no longer the wanted one (a configure handled since `begin`) isn't shown: it
    /// would answer the new size with the old, which ends the connection for a lock surface. The surface still wants a
    /// frame then, all of it.
    pub fn present(s: *Surface, f: *const Frame) Error!void {
        if (try s.outdated(f)) {
            s.damage_all = true;
            return;
        }
        const size: [2]u32 = .{ f.width, f.height };
        try s.put(s.pool.buffers[f.index].id, size, .{ 0, 0 }, if (s.damage_all) null else &s.damage);
        s.pool.shown(f.index, &s.changed(f.width, f.height));
        s.pool.markBusy(f.index);
        s.damage.clear();
        s.todo.clear();
        s.damage_all = false;
    }

    /// Puts `buffer` on the screen, or the part `source` of it, if that isn't 0. `damage` null: everything changed.
    fn put(s: *Surface, buffer: u32, size: [2]u32, source: [2]u32, damage: ?*const draw.Region) Error!void {
        const c = &s.display.conn;
        const callback = if (s.options.frame_callbacks and s.frame_callback == 0) try p.wl_surface.frame(c, s.id) else 0;
        // tape: if this frame never commits, its callback never comes, and nothing would ever be
        // drawn again. Forgotten, not just dropped, so its id comes back if it went out after all
        // (zui review 2026-12-09).
        errdefer if (callback != 0) c.forget(callback);
        try s.sendScale();
        if (!std.meta.eql(source, s.sent_source)) {
            const whole = source[0] == 0;
            // All four at -1 take it back.
            const from: wl.Fixed = .fromInt(if (whole) -1 else 0);
            try p.wp_viewport.set_source(c, s.viewport, from, from, .fromInt(if (whole) -1 else @intCast(source[0])), .fromInt(if (whole) -1 else @intCast(source[1])));
            s.sent_source = source;
        }
        try p.wl_surface.attach(c, s.id, buffer, 0, 0);
        const region = damage orelse &draw.Region.of(.whole(size[0], size[1]));
        for (region.items()) |r| {
            const area = r.meet(.whole(size[0], size[1]));
            if (area.isEmpty()) continue;
            try p.wl_surface.damage_buffer(c, s.id, area.x0, area.y0, @intCast(area.width()), @intCast(area.height()));
        }
        try p.wl_surface.commit(c, s.id);
        if (callback != 0) {
            s.frame_callback = callback;
            s.frame_asked = os.sys.monoNs();
        }
        if (s.hidden_since != null) s.hiddenSince(os.sys.monoNs());
        s.must_commit = false;
        // What starting up needed isn't needed again: some 100 KB.
        if (!s.shown) os.crew.releaseStack();
        s.shown = true;
        s.shown_size = size;
    }

    /// Gives the next frame to somebody else to paint, who knows what each of their pictures looks like already. No other
    /// frame is begun until `show` or `takeBack`. Null when `begin` would be.
    pub fn lend(s: *Surface) Error!?Loan {
        if (!s.configured or s.size[0] == 0 or s.size[1] == 0 or s.waiting()) return null;
        const scale = s.wanted();
        const size = try s.bufferSize();
        if (scale.per120 != s.scale.per120 or !std.meta.eql(size, s.shown_size)) s.damage_all = true;
        s.scale = scale;
        s.copy_at = null;
        const loan: Loan = .{ .width = size[0], .height = size[1], .scale = scale, .changed = s.damage, .all = s.damage_all };
        // What changes from now on is for the next one.
        s.damage.clear();
        s.lent_todo = s.todo;
        s.todo.clear();
        s.damage_all = false;
        s.lent = true;
        return loan;
    }

    /// The lent frame won't come: what it had to show is for the next one again.
    pub fn takeBack(s: *Surface, loan: *const Loan) void {
        s.lent = false;
        if (loan.all) s.damage_all = true;
        s.damage.addRegion(&loan.changed);
        s.lent_todo.then(&s.todo);
        s.todo = s.lent_todo;
    }

    /// Shows the lent frame: `buffer`, a `wl_buffer` that is theirs, `room` device pixels large, of which the corner is the
    /// window (only with a viewport, see `fractionalMode`, may it be larger). The surface's own buffers go, and with them their memory. False, and nothing shown:
    /// the window has another size by now.
    pub fn show(s: *Surface, loan: *const Loan, buffer: u32, room: [2]u32) Error!bool {
        std.debug.assert(s.lent);
        s.lent = false;
        errdefer s.damage_all = true;
        if (try s.outdated(loan)) {
            s.damage_all = true;
            return false;
        }
        const size: [2]u32 = .{ loan.width, loan.height };
        const roomy = !std.meta.eql(size, room);
        std.debug.assert(!roomy or s.viewport != 0);
        try s.put(buffer, size, if (roomy) size else .{ 0, 0 }, if (loan.all) null else &loan.changed);
        s.pool.deinit(&s.display.conn);
        return true;
    }

    /// Whether `present` or `show` would leave `f` out, a `Frame` or a `Loan`: its size or scale is no longer the wanted one.
    pub fn outdated(s: *const Surface, f: anytype) Error!bool {
        const size = try s.bufferSize();
        return f.width != size[0] or f.height != size[1] or f.scale.per120 != s.wanted().per120;
    }

    /// Commits pending state (regions, a role's settings) without a new buffer. With `frame`,
    /// asks for a frame callback too (an animation with nothing to draw this time).
    pub fn commit(s: *Surface, frame: bool) Error!void {
        const c = &s.display.conn;
        const callback = if (frame and s.frame_callback == 0) try p.wl_surface.frame(c, s.id) else 0;
        // Only a callback asked for here is let go on failure; one already out still comes
        // (zui review 2026-12-09).
        errdefer if (callback != 0) c.forget(callback);
        try p.wl_surface.commit(c, s.id);
        if (callback != 0) {
            s.frame_callback = callback;
            s.frame_asked = os.sys.monoNs();
        }
    }

    /// Sends the scale the buffers are drawn at: the viewport's destination, or the buffer
    /// scale. `present` does this; a role attaching a buffer of its own (the catcher) calls it.
    pub fn sendScale(s: *Surface) Error!void {
        const c = &s.display.conn;
        if (s.fractionalMode()) {
            if (s.sent_destination[0] != s.size[0] or s.sent_destination[1] != s.size[1]) {
                try p.wp_viewport.set_destination(c, s.viewport, @intCast(s.size[0]), @intCast(s.size[1]));
                s.sent_destination = s.size;
            }
        } else if (s.sent_buffer_scale != s.scale.per120 / 120) {
            const whole = s.scale.per120 / 120;
            try p.wl_surface.set_buffer_scale(c, s.id, @intCast(whole));
            s.sent_buffer_scale = whole;
        }
    }

    /// When `check` next needs to run (monotonic ns), or null: the time an asked-for frame
    /// callback turns the surface unseen, or a spare buffer is filled or goes. It stays in the past
    /// until `check` has run, so a loop that only wakes for it and never checks would spin.
    pub fn deadline(s: *const Surface) ?u64 {
        var soonest: ?u64 = null;
        for ([_]?u64{ s.copy_at, s.unseenAt(), s.reclaimAt() }) |at| {
            if (at) |t| soonest = @min(t, soonest orelse t);
        }
        return soonest;
    }

    /// The unseen rule: once an asked-for frame callback is `unseen_ns` late, says `.visible =
    /// false`, once. Then `Options.reclaim_hidden_ns`. Call it when `deadline` passes (or every
    /// pass of the loop, before drawing; it is cheap).
    pub fn check(s: *Surface, now: u64) ?Event {
        if (s.copy_at) |at| if (now >= at) {
            s.copy_at = null;
            s.pool.prepare();
        };
        var event: ?Event = null;
        if (s.unseenAt()) |at| if (now >= at) {
            s.seen = false;
            if (s.hidden_since == null) s.hiddenSince(now);
            event = .{ .visible = false };
        };
        if (s.reclaimAt()) |at| if (now >= at) {
            _ = s.pool.reclaim();
            // One thing at a time: after `visible` it is said at the next check, which `deadline` asks for at once.
            if (event == null and !s.rested) {
                s.rested = true;
                event = .resting;
            }
        };
        return event;
    }

    /// After a resize, how long nothing is drawn before the spare buffer is readied.
    const quiet_ns = 100 * std.time.ns_per_ms;

    fn hiddenSince(s: *Surface, at: ?u64) void {
        s.hidden_since = at;
        s.rested = false;
    }

    fn unseenAt(s: *const Surface) ?u64 {
        if (s.frame_callback == 0 or !s.seen) return null;
        return s.frame_asked + unseen_ns;
    }

    /// Null also once that was said and there is nothing to give back: a hidden surface then sleeps with no
    /// timeout until the compositor releases a buffer.
    fn reclaimAt(s: *const Surface) ?u64 {
        const after = s.options.reclaim_hidden_ns orelse return null;
        const since = s.hidden_since orelse return null;
        return if (!s.rested or s.pool.reclaimable()) since +| after else null;
    }

    /// Sets the input region: only `rects` (logical surface pixels: x, y, w, h) take pointer and
    /// touch input. An empty slice takes none, so every click goes to what is below (lull's
    /// glass); null takes the whole surface again. Applies at the next commit.
    pub fn setInputRegion(s: *Surface, rects: ?[]const [4]i32) Error!void {
        const c = &s.display.conn;
        const list = rects orelse return p.wl_surface.set_input_region(c, s.id, 0);
        const region = try s.display.region(list);
        defer p.wl_region.destroy(c, region) catch {};
        try p.wl_surface.set_input_region(c, s.id, region);
    }

    /// Sets the opaque region (logical surface pixels), so the compositor can skip what is behind
    /// it; null for none. Applies at the next commit.
    pub fn setOpaqueRegion(s: *Surface, rects: ?[]const [4]i32) Error!void {
        const c = &s.display.conn;
        const list = rects orelse {
            try p.wl_surface.set_opaque_region(c, s.id, 0);
            s.opaque_stamp = 0;
            return;
        };
        const region = try s.display.region(list);
        defer p.wl_region.destroy(c, region) catch {};
        try p.wl_surface.set_opaque_region(c, s.id, region);
        s.opaque_stamp = s.display.stamp();
    }

    /// Asks the compositor to blur what is behind `rects` (logical surface pixels; from the draw
    /// list's glass shapes, `zui.draw.replay_mod.blurRegion`), or to stop with null. Nothing
    /// happens without `ext_background_effect`. Applies at the next commit. The compositor cuts the
    /// region to the surface. A toplevel with a shadow margin uses `Toplevel.setBlur`, which
    /// handles KWin's reading of the region.
    pub fn setBlur(s: *Surface, rects: ?[]const [4]i32) Error!void {
        return s.setBlurAt(rects, 0, 0);
    }

    /// `setBlur` with every rectangle moved by (`dx`, `dy`).
    pub fn setBlurAt(s: *Surface, rects: ?[]const [4]i32, dx: i32, dy: i32) Error!void {
        const d = s.display;
        if (d.effects == 0) return;
        const c = &d.conn;
        if (s.effect == 0) {
            if (rects == null) return;
            s.effect = try p.ext_background_effect_manager_v1.get_background_effect(c, d.effects, s.id);
        }
        const list = rects orelse {
            try p.ext_background_effect_surface_v1.set_blur_region(c, s.effect, 0);
            s.blur_stamp = 0;
            return;
        };
        const region = try d.regionAt(list, dx, dy);
        defer p.wl_region.destroy(c, region) catch {};
        try p.ext_background_effect_surface_v1.set_blur_region(c, s.effect, region);
        s.blur_stamp = d.stamp();
    }
};

/// Logical rectangles (x, y, w, h) from `zui.draw` rectangles of whole logical pixels (what
/// `draw.replay_mod.blurRegion` gives), moved by `dx`, `dy`. Returns the part of `out` used, or an
/// error when it holds too few.
pub fn rectsOf(from: []const draw.DeviceRect, dx: i32, dy: i32, out: [][4]i32) error{NoSpaceLeft}![][4]i32 {
    var n: usize = 0;
    for (from) |r| {
        if (r.isEmpty()) continue;
        if (n == out.len) return error.NoSpaceLeft;
        out[n] = .{ r.x0 + dx, r.y0 + dy, @intCast(r.width()), @intCast(r.height()) };
        n += 1;
    }
    return out[0..n];
}

test "rectangles convert and move, and empty ones are left out" {
    var out: [2][4]i32 = undefined;
    const from = [_]draw.DeviceRect{ .{ .x0 = 1, .y0 = 2, .x1 = 4, .y1 = 6 }, .{}, .{ .x0 = 0, .y0 = 0, .x1 = 1, .y1 = 1 } };
    const got = try rectsOf(&from, -1, 10, &out);
    try std.testing.expectEqual(@as(usize, 2), got.len);
    try std.testing.expectEqual([4]i32{ 0, 12, 3, 4 }, got[0]);
    try std.testing.expectEqual([4]i32{ -1, 10, 1, 1 }, got[1]);
    try std.testing.expectError(error.NoSpaceLeft, rectsOf(&from, 0, 0, out[0..1]));
}

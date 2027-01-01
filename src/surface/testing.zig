//! A scripted compositor for the surface layer's tests, on top of `wl.testing.Fake`.
//!
//! It plays the parts of a compositor that surfaces meet: xdg-shell configures (and decoration
//! modes), layer-shell configures, session lock, shm pools and buffers (it maps the client's pool,
//! so a test can read the pixels that were committed), frame callbacks and buffer releases under a
//! chosen policy (a destroyed surface's callbacks get a `delete_id` and no `done`), preferred
//! scales, outputs coming and going (a bind that crosses the removal is never described),
//! activation tokens and blur. It also
//! checks the client: a busy buffer attached again, a buffer committed before the first configure
//! was acked, a lock surface of the wrong size, an ack of a serial never sent, a layer surface
//! with a size of 0 on an axis it isn't anchored across (at every commit), requests the bound
//! version doesn't have (`set_layer` before version 2, `on_demand` focus before 4). Each is
//! recorded in `problems`; a test asserts there are none.
//!
//! **Subsurfaces** (`offer_subsurfaces`): with `screens`, it puts a window and the surfaces under it together at each of
//! the window's commits, from only the pixels the client said it damaged, so a test can compare `screen` with the
//! picture that is meant.
//!
//! **Double-buffered state is applied at the commit**, as a real compositor does: buffer scale,
//! viewport destination, input and blur regions, window geometry, minimum and maximum size, and
//! every layer-surface setting are kept as pending until the next `wl_surface.commit`. A test
//! reading them after `sync` sees what the last commit applied, so a change the client set but
//! never committed shows as not made.
//!
//! The fake runs on its own thread. A test changes what it does or sends events through `send`
//! (on the fake's thread, after every request sent so far), and reads its records after `sync`.
//!
//! A test can't hang on it: after `watchdog_ns` the fake stops and shuts its socket down, so the
//! client's next read (and a `Loop` sleeping in `poll`) fails with `error.Closed`, and `join`
//! returns `error.Timeout`.

const std = @import("std");
const os = @import("os");
const wl = @import("wl");
const display_mod = @import("display.zig");

const p = wl.protocol;
const Fake = wl.testing.Fake;

/// The most of each kind of object it tracks.
pub const max = 32;

/// When frame callbacks are answered.
pub const Frames = enum {
    /// Right after the commit that carried them (an idle compositor at full speed).
    on_commit,
    /// Only when the test calls `sendFrames` (late, or never: a hidden window).
    held,
};

/// When committed buffers are released.
pub const Releases = enum {
    /// When a later commit replaces it (KWin with shm: it keeps the shown one).
    on_replace,
    /// Right after its commit (Mutter, which copies shm buffers).
    at_once,
    /// Only when the test calls `release`.
    held,
};

/// One output the compositor offers.
pub const OutputSpec = struct {
    /// Its registry name.
    global: u32 = 0,
    /// Its name ("OUT-1").
    name: []const u8 = "OUT-1",
    /// Its logical size.
    size: [2]i32 = .{ 1920, 1080 },
    /// Its whole scale.
    scale: i32 = 1,
    /// Gone (global_remove sent).
    removed: bool = false,
    /// The `wl_output` version offered. Version 1 sends no `done`, `scale` or `name`.
    version: u32 = 4,
};

/// Double-buffered state that a request sets and the next `wl_surface.commit` applies. Null: not
/// set since the last commit.
pub const Pending = struct {
    /// `wl_surface.set_buffer_scale`.
    buffer_scale: ?i32 = null,
    /// `wp_viewport.set_destination`.
    destination: ?[2]i32 = null,
    /// `wp_viewport.set_source`, in 256ths of a pixel.
    source: ?[4]i32 = null,
    /// `wl_surface.set_input_region`: rectangles (-1: whole surface) and bounds.
    input: ?struct { rects: i32, bounds: [4]i32 } = null,
    /// `wl_surface.set_opaque_region`: rectangles (-1: none) and the pixels in them.
    solid: ?struct { rects: i32, area: i64 } = null,
    /// `ext_background_effect_surface_v1.set_blur_region`: rectangles (-1: none), the first, and
    /// the pixels in them all.
    blur: ?struct { rects: i32, first: [4]i32, area: i64 } = null,
    /// `xdg_surface.set_window_geometry`.
    geometry: ?[4]i32 = null,
    /// `xdg_toplevel.set_min_size`.
    min_size: ?[2]i32 = null,
    /// `xdg_toplevel.set_max_size`.
    max_size: ?[2]i32 = null,
    /// `zwlr_layer_surface_v1.set_size`.
    layer_size: ?[2]u32 = null,
    /// `zwlr_layer_surface_v1.set_anchor`.
    anchor: ?u32 = null,
    /// `zwlr_layer_surface_v1.set_margin`.
    margin: ?[4]i32 = null,
    /// `zwlr_layer_surface_v1.set_exclusive_zone`.
    exclusive: ?i32 = null,
    /// `zwlr_layer_surface_v1.set_keyboard_interactivity`.
    keyboard: ?u32 = null,
    /// `zwlr_layer_surface_v1.set_layer`.
    layer: ?u32 = null,
};

/// An `xdg_positioner`: where a popup goes.
pub const Rules = struct {
    /// The client's id (0: none).
    id: u32 = 0,
    /// The popup's size.
    size: [2]i32 = .{ 0, 0 },
    /// What it is next to.
    by: [4]i32 = .{ 0, 0, 0, 0 },
    /// `xdg_positioner.Anchor`.
    anchor: u32 = 0,
    /// `xdg_positioner.Gravity`.
    gravity: u32 = 0,
    /// `xdg_positioner.ConstraintAdjustment`.
    fit: u32 = 0,
    /// See `set_offset`.
    offset: [2]i32 = .{ 0, 0 },
    /// `set_reactive`.
    reactive: bool = false,

    /// Where the popup goes when there is room for it, from the corner of the window it belongs to.
    pub fn place(r: *const Rules) [2]i32 {
        // Left, middle, right; and top, middle, bottom.
        const sides = [9][2]i32{ .{ 1, 1 }, .{ 1, 0 }, .{ 1, 2 }, .{ 0, 1 }, .{ 2, 1 }, .{ 0, 0 }, .{ 0, 2 }, .{ 2, 0 }, .{ 2, 2 } };
        var out: [2]i32 = undefined;
        for (&out, 0..) |*v, i| v.* = r.by[i] + @divTrunc(r.by[i + 2] * sides[r.anchor][i], 2) - @divTrunc(r.size[i] * (2 - sides[r.gravity][i]), 2) + r.offset[i];
        return out;
    }
};

/// What a toplevel asked for.
pub const ToplevelAsk = union(enum) {
    /// The press's serial.
    move: u32,
    /// The press's serial, and the edges (`xdg_toplevel.ResizeEdge`).
    resize: [2]u32,
    /// Where.
    menu: [2]i32,
    maximize,
    restore,
    minimize,
};

/// What the compositor knows of one `wl_surface`.
pub const SurfaceState = struct {
    /// The client's id.
    id: u32 = 0,
    /// Its role.
    role: enum { none, toplevel, layer, lock, popup } = .none,
    /// The role object (`xdg_toplevel`, `xdg_popup`, layer surface, lock surface).
    role_id: u32 = 0,
    /// Its `xdg_surface`, for a toplevel or a popup.
    xdg_surface: u32 = 0,
    /// Its viewport and fractional-scale objects.
    viewport: u32 = 0,
    /// See `viewport`.
    fractional: u32 = 0,
    /// Commits seen, and how many carried a new buffer.
    commits: u32 = 0,
    /// See `commits`.
    buffer_commits: u32 = 0,
    /// The serial of the last configure sent and the last one acked.
    sent_serial: u32 = 0,
    /// See `sent_serial`.
    acked_serial: u32 = 0,
    /// Configures sent.
    configures: u32 = 0,
    /// Attached since the last commit (0: null), and whether anything was attached.
    pending_buffer: u32 = 0,
    /// See `pending_buffer`.
    attached: bool = false,
    /// The buffer on screen (0: none).
    buffer: u32 = 0,
    /// Frame callbacks asked for since the last commit, and those committed and not yet answered.
    requested: [8]u32 = @splat(0),
    /// See `requested`.
    waiting: [8]u32 = @splat(0),
    /// Damage rectangles in the last commit, and their bounds (x0, y0, x1, y1).
    damage_count: u32 = 0,
    /// See `damage_count`.
    damage_bounds: [4]i32 = .{ 0, 0, 0, 0 },
    /// Where in `Compositor.buffers` what it shows lies, also once its `wl_buffer` is destroyed.
    slot: ?usize = null,
    pending_damage_count: u32 = 0,
    pending_damage: [4]i32 = .{ 0, 0, 0, 0 },
    /// The buffer scale and viewport destination the last commit applied.
    buffer_scale: i32 = 1,
    /// See `buffer_scale`.
    destination: [2]i32 = .{ -1, -1 },
    /// The viewport source the last commit applied, in 256ths of a pixel (0 wide: the whole buffer).
    source: [4]i32 = .{ 0, 0, 0, 0 },
    /// A subsurface: its object, the surface it belongs to, its place there and its depth among the others.
    sub: u32 = 0,
    /// See `sub`.
    parent: u32 = 0,
    /// See `sub`.
    place: [2]i32 = .{ 0, 0 },
    /// See `sub`; below 0 is under the parent.
    depth: i32 = 0,
    /// A popup's rules, as it was made with or last moved by. `parent` is the surface it belongs to.
    rules: Rules = .{},
    /// The serial a popup grabbed with, or 0.
    grabbed: u32 = 0,
    /// The moves (`xdg_popup.reposition`) a popup asked for.
    moves: u32 = 0,
    /// What the client showed the compositor of its buffers so far (`screens`).
    copy: Picture = .{},
    /// The window geometry, min and max size the last commit applied.
    geometry: [4]i32 = .{ 0, 0, 0, 0 },
    /// See `geometry`.
    min_size: [2]i32 = .{ 0, 0 },
    /// See `geometry`.
    max_size: [2]i32 = .{ 0, 0 },
    /// Input region as the last commit applied it: rectangles in it (-1: whole surface), and
    /// their bounds.
    input_rects: i32 = -1,
    /// See `input_rects`.
    input_bounds: [4]i32 = .{ 0, 0, 0, 0 },
    /// Blur region as the last commit applied it: rectangles (-1: none set), and the first one.
    blur_rects: i32 = -1,
    /// See `blur_rects`.
    blur_first: [4]i32 = .{ 0, 0, 0, 0 },
    /// The logical pixels in the blur region (its rectangles don't overlap).
    blur_area: i64 = 0,
    /// Opaque region as the last commit applied it: rectangles (-1: none set), and the pixels in
    /// them.
    opaque_rects: i32 = -1,
    /// See `opaque_rects`.
    opaque_area: i64 = 0,
    /// Layer surface settings, as the last commit applied them.
    anchor: u32 = 0,
    /// See `anchor`.
    layer_size: [2]u32 = .{ 0, 0 },
    /// See `anchor`.
    margin: [4]i32 = .{ 0, 0, 0, 0 },
    /// See `anchor`.
    exclusive: i32 = 0,
    /// See `anchor`.
    keyboard: u32 = 0,
    /// See `anchor`.
    layer: u32 = 0,
    /// The layer surface's namespace (cut to 32 bytes); see `namespace`.
    namespace_buf: [32]u8 = undefined,
    namespace_len: usize = 0,
    /// The output a layer or lock surface was put on.
    output: u32 = 0,
    /// The size the last configure of a layer or lock surface gave.
    configured_size: [2]u32 = .{ 0, 0 },
    /// The size a layer surface had asked for when it was last configured.
    asked_at_configure: [2]u32 = .{ 0, 0 },
    /// Destroyed by the client.
    destroyed: bool = false,
    /// Set since the last commit, applied by the next.
    pending: Pending = .{},

    /// The namespace a layer surface was made with.
    pub fn namespace(s: *const SurfaceState) []const u8 {
        return s.namespace_buf[0..s.namespace_len];
    }
};

/// Pixels with a size (`Compositor.screens`).
pub const Picture = struct {
    /// Row after row.
    pixels: []u32 = &.{},
    /// In pixels.
    width: usize = 0,

    /// Makes room for another size, filled with a colour no test draws; the same size keeps what is there.
    fn fit(pic: *Picture, gpa: std.mem.Allocator, width: usize, height: usize) !void {
        if (pic.width == width and pic.pixels.len == width * height) return;
        gpa.free(pic.pixels);
        pic.* = .{};
        pic.* = .{ .pixels = try gpa.alloc(u32, width * height), .width = width };
        @memset(pic.pixels, 0xffff00ff);
    }
};

/// The graphics card a compositor draws with.
pub const Cards = struct {
    /// Its number.
    device: u64 = 0xe280,
    /// The layouts it can show, and one that only another card could.
    layouts: [2]u64 = .{ 22, 33 },
    other: u64 = 11,
    /// The version of `linux-dmabuf`. Before 4 it can't say any of this.
    version: u32 = 5,
    /// Refuses every picture.
    refuses: bool = false,
    /// How many it took.
    taken: u32 = 0,
};

const Pool = struct {
    id: u32 = 0,
    memory: []align(std.heap.page_size_min) u8 = &.{},
    buffers: u32 = 0,
    destroyed: bool = false,

    // The protocol id can be reused while buffers still refer to this mapping by slot.
    fn freeIfUnused(pool: *Pool) void {
        if (pool.destroyed and pool.buffers == 0) {
            os.sys.unmap(pool.memory);
            pool.* = .{};
        }
    }
};
const Buffer = struct { id: u32 = 0, pool: usize = 0, offset: usize = 0, width: i32 = 0, height: i32 = 0, stride: i32 = 0, format: u32 = 0, busy: bool = false, destroyed: bool = false };
const Region = struct { id: u32 = 0, count: i32 = 0, bounds: [4]i32 = .{ 0, 0, 0, 0 }, first: [4]i32 = .{ 0, 0, 0, 0 }, area: i64 = 0 };

/// The scripted compositor. Set its fields, `start` it, and give the returned connection to a
/// `Display` (`initConn`). After the test: deinit the display, then `join`.
pub const Compositor = struct {
    /// The fake underneath.
    fake: Fake = .{},
    /// The size proposed in a toplevel's first configure (0 leaves it to the client).
    toplevel_size: [2]i32 = .{ 0, 0 },
    /// Where every popup goes first (x, y, w, h), or null: where it asks to be.
    popup_place: ?[4]i32 = null,
    rules: [8]Rules = @splat(.{}),
    /// States sent in every toplevel configure (`xdg_toplevel.State` values).
    states: [4]u32 = @splat(0),
    /// How many of `states` are sent.
    state_count: usize = 0,
    /// The decoration mode the compositor picks.
    decoration_mode: u32 = p.zxdg_toplevel_decoration_v1.Mode.server_side,
    /// Frame callback policy.
    frames: Frames = .on_commit,
    /// Buffer release policy.
    releases: Releases = .on_replace,
    /// The whole scale sent to each new surface (`preferred_buffer_scale`), or 0 for none.
    whole_scale: i32 = 0,
    /// The fractional scale sent to each new fractional-scale object, in 120ths, or 0 for none.
    fractional_scale: u32 = 0,
    /// Offer viewporter and fractional scaling.
    offer_fractional: bool = true,
    /// Take pictures in the card's memory (`linux-dmabuf`), as a compositor that draws with a graphics card does. Here each
    /// is a file of plain pixels, so `pixel` reads it as any other.
    card: ?Cards = null,
    /// Offer subsurfaces.
    offer_subsurfaces: bool = false,
    /// Puts each window together with the surfaces under it when it commits, with memory from here (`screen`).
    screens: ?std.mem.Allocator = null,
    /// The last window that committed, as it looks at `fractional_scale`.
    screen: Picture = .{},
    /// What toplevels asked for, in order: the first ones.
    asks: [16]ToplevelAsk = undefined,
    /// How many.
    ask_count: usize = 0,
    /// Offer xdg-decoration (Mutter doesn't).
    offer_decorations: bool = true,
    /// Offer xdg-foreign, which names a window for other programs.
    offer_exporter: bool = true,
    /// How many windows asked for such a name.
    exports: u32 = 0,
    /// Offer the background effect, and whether it says blur works.
    blur: bool = true,
    /// The client's `ext_background_effect_manager_v1`, once bound.
    effects: u32 = 0,
    /// Pretend to be KWin (offer `org_kde_plasma_shell`).
    kwin: bool = false,
    /// Answer `lock` with `locked` (true) or `finished`.
    lock_succeeds: bool = true,
    /// Answer `lock` only when the test calls `answerLock` (a compositor waiting for the lock
    /// surfaces' first frames), not at once.
    lock_held: bool = false,
    /// Ask a toplevel to close (`xdg_toplevel.close`) once it has shown this many frames (buffer
    /// commits); 0 never does. A test can then run a plain `loop.run(&app)` to its end.
    close_after_frames: u32 = 0,
    /// How long the fake may run in all before it stops (see the file's header); null for no
    /// limit. A lost message then fails the test instead of hanging it.
    watchdog_ns: ?u64 = 30 * std.time.ns_per_s,
    /// Count `watchdog_ns` from the client's first frame (its first commit with a buffer)
    /// instead of from `start`, so a slow setup under load doesn't eat a short limit.
    watchdog_from_first_frame: bool = false,
    /// The `zwlr_layer_shell_v1` version offered (1 to 4).
    layer_shell_version: u32 = 4,

    /// The outputs; the first `output_count` are offered at start.
    outputs: [display_mod.max_outputs + 4]OutputSpec = @splat(.{}),
    /// See `outputs`.
    output_count: usize = 1,

    /// What it saw.
    surfaces: [max]SurfaceState = @splat(.{}),
    /// See `surfaces`.
    surface_count: usize = 0,
    /// Lock state: the lock object, and what happened to it.
    lock: u32 = 0,
    /// `unlock_and_destroy` came.
    unlocked: bool = false,
    /// `locked` was sent.
    locked_sent: bool = false,
    /// `destroy` came (a lock withdrawn or refused).
    lock_destroyed: bool = false,
    /// Activation: tokens handed out, and the last token a surface was activated with.
    tokens: u32 = 0,
    /// See `tokens`.
    activated_with: [32]u8 = undefined,
    activated_len: usize = 0,
    /// Problems seen with what the client did, as text (`problem(i)`); only the first 8 are kept.
    problems: [8][96]u8 = undefined,
    /// How many problems were seen (only the first 8 are kept).
    problem_count: usize = 0,

    offers: [24 + display_mod.max_outputs]wl.testing.Offer = undefined,
    offer_count: usize = 0,
    pools: [max]Pool = @splat(.{}),
    buffers: [max]Buffer = @splat(.{}),
    regions: [max]Region = @splat(.{}),
    /// Pictures on their way: the `zwp_linux_buffer_params_v1`, and the file it was given.
    params: [8]struct { id: u32 = 0, file: os.sys.fd_t = -1, offset: u32 = 0, stride: u32 = 0, layout: u64 = 0 } = @splat(.{}),
    hotplugged: u32 = 0,
    frames_seen: u32 = 0,
    /// Send each first toplevel configure only after the next `wl_display.sync` is answered, in
    /// the same batch: it reaches the client buffered behind the roundtrip's `done` (2026-12-08).
    configure_after_sync: bool = false,
    held_configure: u32 = 0,

    /// Starts the fake on its thread and returns the client's end.
    pub fn start(comp: *Compositor) !wl.Conn {
        const P = p;
        var n: usize = 0;
        const add = struct {
            fn one(cp: *Compositor, at: *usize, i: *const wl.Interface, v: u32) void {
                cp.offers[at.*] = .{ .interface = i, .version = v };
                at.* += 1;
            }
        }.one;
        add(comp, &n, &P.wl_compositor.interface, 6);
        add(comp, &n, &P.wl_shm.interface, 1);
        add(comp, &n, &P.xdg_wm_base.interface, 6);
        if (comp.offer_decorations) add(comp, &n, &P.zxdg_decoration_manager_v1.interface, 1);
        add(comp, &n, &P.xdg_activation_v1.interface, 1);
        if (comp.offer_exporter) add(comp, &n, &P.zxdg_exporter_v2.interface, 1);
        if (comp.offer_fractional) {
            add(comp, &n, &P.wp_viewporter.interface, 1);
            add(comp, &n, &P.wp_fractional_scale_manager_v1.interface, 1);
        }
        if (comp.offer_subsurfaces) add(comp, &n, &P.wl_subcompositor.interface, 1);
        add(comp, &n, &P.zwlr_layer_shell_v1.interface, comp.layer_shell_version);
        add(comp, &n, &P.ext_session_lock_manager_v1.interface, 1);
        add(comp, &n, &P.zxdg_output_manager_v1.interface, 3);
        add(comp, &n, &P.ext_background_effect_manager_v1.interface, 1);
        // Any interface the client doesn't bind does as a stand-in for KWin's own globals; only
        // its name is compared.
        if (comp.kwin) add(comp, &n, &kwin_marker, 1);
        if (comp.card) |card| add(comp, &n, &P.zwp_linux_dmabuf_v1.interface, card.version);
        for (comp.outputs[0..comp.output_count]) |*o| {
            o.global = @intCast(n + 1);
            add(comp, &n, &P.wl_output.interface, o.version);
        }
        comp.offer_count = n;
        comp.fake = .{ .globals = comp.offers[0..n], .on_request = onRequest, .on_bind = onBind, .after_sync = afterSync, .context = comp, .watchdog_ns = comp.watchdog_ns };
        return comp.fake.start();
    }

    /// Waits for the fake to stop (close the client's connection first), unmaps the pools, and
    /// returns what stopped the fake, if that was an error.
    pub fn join(comp: *Compositor) !void {
        defer if (comp.screens) |gpa| {
            for (&comp.surfaces) |*s| gpa.free(s.copy.pixels);
            gpa.free(comp.screen.pixels);
        };
        defer for (&comp.pools) |*pool| {
            os.sys.unmap(pool.memory);
            pool.* = .{};
        };
        try comp.fake.join();
    }

    /// Flushes the client's connection, then runs `what(comp, args...)` on the fake's thread once it
    /// has handled every request sent so far, and sends what it posted: `comp.send(&display.conn,
    /// Compositor.configureToplevel, .{ id, 800, 600 })`. Returns `what`'s error.
    pub fn send(comp: *Compositor, client: *wl.Conn, comptime what: anytype, args: anytype) !void {
        try client.flushBlocking();
        const Args = @TypeOf(args);
        const Wrap = struct {
            comp: *Compositor,
            args: Args,
            fn go(f: *Fake, raw: ?*anyopaque) anyerror!void {
                _ = f;
                const self: *@This() = @ptrCast(@alignCast(raw.?));
                try @call(.auto, what, .{self.comp} ++ self.args);
            }
        };
        var wrap: Wrap = .{ .comp = comp, .args = args };
        try comp.fake.call(Wrap.go, &wrap);
    }

    /// Flushes the client's connection and waits until the fake has handled all of it and sent
    /// its answers. Its records are then safe to read.
    pub fn sync(comp: *Compositor, client: *wl.Conn) !void {
        try comp.send(client, nothing, .{});
    }

    /// The surface with client id `id`: the newest, as a destroyed one's id is used again.
    pub fn surface(comp: *Compositor, id: u32) ?*SurfaceState {
        var i = comp.surface_count;
        while (i > 0) {
            i -= 1;
            if (comp.surfaces[i].id == id) return &comp.surfaces[i];
        }
        return null;
    }

    /// The pixel (0xAARRGGBB) at (x, y) of the buffer on surface `id`'s screen, or null.
    pub fn pixel(comp: *Compositor, id: u32, x: usize, y: usize) ?u32 {
        const b = comp.shows(id) orelse return null;
        if (x >= b.width or y >= b.height) return null;
        const pool = &comp.pools[b.pool];
        const at = b.offset + y * @as(usize, @intCast(b.stride)) + x * 4;
        if (at + 4 > pool.memory.len) return null;
        return std.mem.readInt(u32, pool.memory[at..][0..4], .little);
    }

    /// The size of the buffer on surface `id`'s screen.
    pub fn bufferSize(comp: *Compositor, id: u32) ?[2]i32 {
        const b = comp.shows(id) orelse return null;
        return .{ b.width, b.height };
    }

    /// What is on the surface. A buffer destroyed since stays there, as in a real compositor, which has hold of its memory.
    pub fn shows(comp: *Compositor, id: u32) ?*const Buffer {
        const s = comp.surface(id) orelse return null;
        return &comp.buffers[s.slot orelse return null];
    }

    /// Frees what is destroyed and on no surface any more.
    fn letGo(comp: *Compositor, slot: usize) void {
        const b = &comp.buffers[slot];
        if (!b.destroyed) return;
        for (comp.surfaces[0..comp.surface_count]) |*s| if (s.slot == slot) return;
        const pool = &comp.pools[b.pool];
        pool.buffers -= 1;
        pool.freeIfUnused();
        b.* = .{};
    }

    /// The problems seen, as text.
    pub fn problem(comp: *const Compositor, i: usize) []const u8 {
        return std.mem.sliceTo(&comp.problems[i], 0);
    }

    // ---- scripted events: call these through `send` ----

    /// Answers every frame callback waiting on surface `id` (or on every surface, with 0).
    pub fn sendFrames(comp: *Compositor, id: u32) anyerror!void {
        for (comp.surfaces[0..comp.surface_count]) |*s| {
            if (id != 0 and s.id != id) continue;
            for (&s.waiting) |*cb| if (cb.* != 0) {
                try comp.done(cb.*);
                cb.* = 0;
            };
        }
    }

    /// Releases buffer `id` if the client's surface had it.
    pub fn release(comp: *Compositor, id: u32) anyerror!void {
        const b = comp.bufferOf(id) orelse return;
        if (!b.busy or b.destroyed) return;
        b.busy = false;
        try comp.fake.post(p.wl_buffer, id, .{ .release = .{} });
    }

    /// Sends a toplevel configure (size, the compositor's `states`) and its `xdg_surface` one, to
    /// surface `id`.
    pub fn configureToplevel(comp: *Compositor, id: u32, width: i32, height: i32) anyerror!void {
        try comp.configureToplevelState(comp.surface(id) orelse return error.NoSurface, width, height);
    }

    fn configureToplevelState(comp: *Compositor, s: *SurfaceState, width: i32, height: i32) !void {
        var bytes: [16]u8 = undefined;
        for (comp.states[0..comp.state_count], 0..) |v, i| std.mem.writeInt(u32, bytes[i * 4 ..][0..4], v, .little);
        try comp.fake.post(p.xdg_toplevel, s.role_id, .{ .configure = .{ .width = width, .height = height, .states = .{ .bytes = bytes[0 .. comp.state_count * 4] } } });
        s.sent_serial = comp.fake.nextSerial();
        s.configures += 1;
        try comp.fake.post(p.xdg_surface, s.xdg_surface, .{ .configure = .{ .serial = s.sent_serial } });
    }

    /// Configures popup `id`: at `at` and `size` (a compositor's own choice), or with null as its rules say.
    pub fn configurePopup(comp: *Compositor, id: u32, where: ?[4]i32) anyerror!void {
        try comp.configurePopupState(comp.surface(id) orelse return error.NoSurface, where);
    }

    fn configurePopupState(comp: *Compositor, s: *SurfaceState, where: ?[4]i32) !void {
        const at = s.rules.place();
        const w = where orelse [4]i32{ at[0], at[1], s.rules.size[0], s.rules.size[1] };
        try comp.fake.post(p.xdg_popup, s.role_id, .{ .configure = .{ .x = w[0], .y = w[1], .width = w[2], .height = w[3] } });
        s.sent_serial = comp.fake.nextSerial();
        s.configures += 1;
        try comp.fake.post(p.xdg_surface, s.xdg_surface, .{ .configure = .{ .serial = s.sent_serial } });
    }

    /// Closes popup `id`, as a click elsewhere does.
    pub fn closePopup(comp: *Compositor, id: u32) anyerror!void {
        const s = comp.surface(id) orelse return error.NoSurface;
        try comp.fake.post(p.xdg_popup, s.role_id, .{ .popup_done = .{} });
    }

    fn rulesOf(comp: *Compositor, id: u32) ?*Rules {
        for (&comp.rules) |*r| if (r.id == id and id != 0) return r;
        return null;
    }

    /// A popup's rules, checked as a compositor does.
    fn takeRules(comp: *Compositor, s: *SurfaceState, id: u32) !void {
        const r = comp.rulesOf(id) orelse return comp.note("popup {d} without rules", .{s.id});
        if (r.size[0] <= 0 or r.by[2] <= 0 or r.by[3] <= 0) comp.note("popup {d}: its rules lack a size or a place", .{s.id});
        s.rules = r.*;
        const above = comp.surface(s.parent) orelse return;
        const g = above.geometry;
        if (g[2] > 0 and (r.by[0] < 0 or r.by[1] < 0 or r.by[0] + r.by[2] > g[2] or r.by[1] + r.by[3] > g[3]))
            comp.note("popup {d} is next to something outside its window", .{s.id});
    }

    /// Sends a layer or lock surface configure of `width` × `height` to surface `id`.
    pub fn configureSized(comp: *Compositor, id: u32, width: u32, height: u32) anyerror!void {
        try comp.configureSizedState(comp.surface(id) orelse return error.NoSurface, width, height);
    }

    fn configureSizedState(comp: *Compositor, s: *SurfaceState, width: u32, height: u32) !void {
        s.sent_serial = comp.fake.nextSerial();
        s.configures += 1;
        s.configured_size = .{ width, height };
        s.asked_at_configure = s.layer_size;
        switch (s.role) {
            .layer => try comp.fake.post(p.zwlr_layer_surface_v1, s.role_id, .{ .configure = .{ .serial = s.sent_serial, .width = width, .height = height } }),
            .lock => try comp.fake.post(p.ext_session_lock_surface_v1, s.role_id, .{ .configure = .{ .serial = s.sent_serial, .width = width, .height = height } }),
            else => return error.NotSized,
        }
    }

    /// Sends surface `id` a new preferred scale: fractional (120ths) when it has a
    /// fractional-scale object, and the whole one (`preferred_buffer_scale`, rounded) too.
    pub fn sendScale(comp: *Compositor, id: u32, per120: u32) anyerror!void {
        const s = comp.surface(id) orelse return error.NoSurface;
        if (s.fractional != 0) try comp.fake.post(p.wp_fractional_scale_v1, s.fractional, .{ .preferred_scale = .{ .scale = per120 } });
        try comp.fake.post(p.wl_surface, s.id, .{ .preferred_buffer_scale = .{ .factor = @intCast(@divTrunc(per120 + 60, 120)) } });
    }

    /// Switches the blur effect on or off, as someone does in the compositor's settings.
    pub fn switchBlur(comp: *Compositor, on: bool) anyerror!void {
        comp.blur = on;
        try comp.sayBlur();
    }

    fn sayBlur(comp: *Compositor) !void {
        const flags: u32 = if (comp.blur) p.ext_background_effect_manager_v1.Capability.blur else 0;
        try comp.fake.post(p.ext_background_effect_manager_v1, comp.effects, .{ .capabilities = .{ .flags = flags } });
    }

    /// Adds an output (hot-plug): a new global, after every other.
    pub fn addOutput(comp: *Compositor, spec: OutputSpec) anyerror!void {
        if (comp.output_count == comp.outputs.len) return error.TooMany;
        var o = spec;
        comp.hotplugged += 1;
        o.global = @intCast(comp.offer_count + comp.hotplugged);
        comp.outputs[comp.output_count] = o;
        comp.output_count += 1;
        try comp.fake.post(p.wl_registry, comp.fake.registry, .{ .global = .{ .name = o.global, .interface = p.wl_output.name, .version = o.version } });
    }

    /// Removes output `index` (unplugged): its global goes, and layer surfaces on it are closed.
    pub fn removeOutput(comp: *Compositor, index: usize) anyerror!void {
        const o = &comp.outputs[index];
        o.removed = true;
        try comp.fake.post(p.wl_registry, comp.fake.registry, .{ .global_remove = .{ .name = o.global } });
        const bound = bound_names.keyOf(o.global);
        for (comp.surfaces[0..comp.surface_count]) |*s| {
            if (s.destroyed or s.role != .layer or bound == 0 or s.output != bound) continue;
            try comp.fake.post(p.zwlr_layer_surface_v1, s.role_id, .{ .closed = .{} });
        }
    }

    /// Closes the layer surface on surface `id` (`zwlr_layer_surface_v1.closed`), as when the
    /// person removed it.
    pub fn closeLayer(comp: *Compositor, id: u32) anyerror!void {
        const s = comp.surface(id) orelse return error.NoSurface;
        if (s.role != .layer) return error.NotLayer;
        try comp.fake.post(p.zwlr_layer_surface_v1, s.role_id, .{ .closed = .{} });
    }

    /// Tells surface `id` it is shown on output `index` (`wl_surface.enter`).
    pub fn sendEnter(comp: *Compositor, id: u32, index: usize) anyerror!void {
        const s = comp.surface(id) orelse return error.NoSurface;
        const object = bound_names.keyOf(comp.outputs[index].global);
        if (object == 0) return error.NotBound;
        try comp.fake.post(p.wl_surface, s.id, .{ .enter = .{ .output = object } });
    }

    /// Sends surface `id` a `wl_surface.leave` for output `index`.
    pub fn sendLeave(comp: *Compositor, id: u32, index: usize) anyerror!void {
        const s = comp.surface(id) orelse return error.NoSurface;
        const object = bound_names.keyOf(comp.outputs[index].global);
        if (object == 0) return error.NotBound;
        try comp.fake.post(p.wl_surface, s.id, .{ .leave = .{ .output = object } });
    }

    /// Gives output `index` a new whole scale and describes it again (`scale`, then `done`).
    pub fn rescaleOutput(comp: *Compositor, index: usize, scale: i32) anyerror!void {
        const o = &comp.outputs[index];
        o.scale = scale;
        const object = bound_names.keyOf(o.global);
        if (object == 0) return error.NotBound;
        try comp.fake.post(p.wl_output, object, .{ .scale = .{ .factor = scale } });
        try comp.fake.post(p.wl_output, object, .{ .done = .{} });
    }

    /// Answers a held `lock` (see `lock_held`) with `locked`, or `finished` without
    /// `lock_succeeds`.
    pub fn answerLock(comp: *Compositor) anyerror!void {
        if (comp.lock == 0) return error.NoLock;
        if (comp.lock_succeeds) {
            comp.locked_sent = true;
            try comp.fake.post(p.ext_session_lock_v1, comp.lock, .{ .locked = .{} });
        } else try comp.fake.post(p.ext_session_lock_v1, comp.lock, .{ .finished = .{} });
    }

    /// Ends the lock from the compositor's side (`finished`), locked or not.
    pub fn finishLock(comp: *Compositor) anyerror!void {
        if (comp.lock == 0) return error.NoLock;
        try comp.fake.post(p.ext_session_lock_v1, comp.lock, .{ .finished = .{} });
    }

    /// Asks every toplevel to close.
    pub fn askClose(comp: *Compositor) anyerror!void {
        for (comp.surfaces[0..comp.surface_count]) |*s| {
            if (s.role == .toplevel and !s.destroyed) try comp.fake.post(p.xdg_toplevel, s.role_id, .{ .close = .{} });
        }
    }

    // ---- the fake's side ----

    fn outputSpec(comp: *Compositor, object: u32) ?*OutputSpec {
        const global = bound_names.get(object);
        for (comp.outputs[0..comp.output_count]) |*o| if (o.global == global) return o;
        return null;
    }

    fn note(comp: *Compositor, comptime fmt: []const u8, args: anytype) void {
        if (comp.problem_count < comp.problems.len) {
            const buf = &comp.problems[comp.problem_count];
            @memset(buf, 0);
            _ = std.fmt.bufPrint(buf[0 .. buf.len - 1], fmt, args) catch {};
        }
        comp.problem_count += 1;
    }

    fn done(comp: *Compositor, callback: u32) !void {
        const f = &comp.fake;
        try f.post(p.wl_callback, callback, .{ .done = .{ .callback_data = f.nextSerial() } });
        f.conn.release(callback);
        try f.post(p.wl_display, 1, .{ .delete_id = .{ .id = callback } });
    }

    /// What the card takes: two groups, the first for another card, as on a laptop with two.
    fn sayCard(comp: *Compositor, feedback: u32) !void {
        const P = p.zwp_linux_dmabuf_feedback_v1;
        const f = &comp.fake;
        const card = &comp.card.?;
        const Entry = extern struct { format: u32, pad: u32 = 0, layout: u64 };
        // One in a format zui has no use for, then both formats of each layout.
        var table: [7]Entry = undefined;
        table[0] = .{ .format = 0x30335258, .layout = card.layouts[0] };
        for ([_]u64{ card.other, card.layouts[0], card.layouts[1] }, 0..) |layout, i| {
            table[1 + 2 * i] = .{ .format = 0x34325241, .layout = layout };
            table[2 + 2 * i] = .{ .format = 0x34325258, .layout = layout };
        }
        const bytes = std.mem.sliceAsBytes(&table);
        const file = try os.sys.sharedMemory("formats", bytes.len);
        try os.sys.writeAll(file, bytes);
        try f.post(P, feedback, .{ .format_table = .{ .fd = @fromBackingInt(file), .size = @intCast(bytes.len) } });
        try f.post(P, feedback, .{ .main_device = .{ .device = .{ .bytes = std.mem.asBytes(&card.device) } } });
        for ([_]u64{ card.device + 1, card.device }, [_][]const u16{ &.{ 1, 2 }, &.{ 0, 3, 4, 5, 6 } }) |device, which| {
            try f.post(P, feedback, .{ .tranche_target_device = .{ .device = .{ .bytes = std.mem.asBytes(&device) } } });
            try f.post(P, feedback, .{ .tranche_formats = .{ .indices = .{ .bytes = std.mem.sliceAsBytes(which) } } });
            try f.post(P, feedback, .{ .tranche_flags = .{ .flags = 0 } });
            try f.post(P, feedback, .{ .tranche_done = .{} });
        }
        try f.post(P, feedback, .{ .done = .{} });
    }

    fn takePicture(comp: *Compositor, one: anytype, args: []const wl.Arg) !void {
        const P = p.zwp_linux_buffer_params_v1;
        const f = &comp.fake;
        const card = &comp.card.?;
        defer os.sys.close(one.file);
        if (card.refuses) return f.post(P, one.id, .{ .failed = .{} });
        if (std.mem.findScalar(u64, &card.layouts, one.layout) == null) comp.note("a picture in layout {d}, which the card hasn't got", .{one.layout});
        const height: usize = @intCast(args[1].int);
        const memory = try os.sys.mapShared(one.file, one.offset + height * one.stride);
        const pool = for (&comp.pools, 0..) |*pool, i| {
            if (pool.id == 0) break i;
        } else return error.TooManyPools;
        // It goes with its one buffer.
        comp.pools[pool] = .{ .id = one.id, .memory = memory, .buffers = 1, .destroyed = true };
        const id = try f.conn.create(&p.wl_buffer.interface, 1);
        for (&comp.buffers) |*b| if (b.id == 0) {
            b.* = .{ .id = id, .pool = pool, .offset = one.offset, .width = args[0].int, .height = args[1].int, .stride = @intCast(one.stride), .format = args[2].uint };
            break;
        };
        card.taken += 1;
        try f.post(P, one.id, .{ .created = .{ .buffer = id } });
    }

    fn bufferOf(comp: *Compositor, id: u32) ?*Buffer {
        if (id == 0) return null;
        for (&comp.buffers) |*b| if (b.id == id and !b.destroyed) return b;
        return null;
    }

    fn regionOf(comp: *Compositor, id: u32) ?*Region {
        if (id == 0) return null;
        for (&comp.regions) |*r| if (r.id == id) return r;
        return null;
    }

    fn surfaceBy(comp: *Compositor, comptime field: []const u8, id: u32) ?*SurfaceState {
        if (id == 0) return null;
        // The newest, as in `surface`.
        var i = comp.surface_count;
        while (i > 0) {
            i -= 1;
            if (@field(comp.surfaces[i], field) == id) return &comp.surfaces[i];
        }
        return null;
    }

    fn afterSync(f: *Fake) anyerror!void {
        const comp: *Compositor = @ptrCast(@alignCast(f.context.?));
        if (comp.held_configure == 0) return;
        const id = comp.held_configure;
        comp.held_configure = 0;
        try comp.configureToplevel(id, comp.toplevel_size[0], comp.toplevel_size[1]);
    }

    fn onBind(f: *Fake, b: wl.testing.Bound) anyerror!void {
        const comp: *Compositor = @ptrCast(@alignCast(f.context.?));
        if (b.interface == &p.wl_output.interface) {
            // The fake binds names in order; find which global this was by the client's request.
            try comp.describeOutput(b.id, bound_names.get(b.id), b.version);
        } else if (b.interface == &p.ext_background_effect_manager_v1.interface) {
            comp.effects = b.id;
            try comp.sayBlur();
        }
    }

    /// Describes output `id` as `wl_output` version `version` would: `scale` and `done` from
    /// version 2, `name` from 4.
    fn describeOutput(comp: *Compositor, id: u32, global: u32, version: u32) !void {
        const f = &comp.fake;
        const o = for (comp.outputs[0..comp.output_count]) |*o| {
            if (o.global == global) break o;
        } else return;
        // A bind that crossed the global_remove gets an inert object: no description ever comes.
        if (o.removed) return;
        try f.post(p.wl_output, id, .{ .geometry = .{ .x = 0, .y = 0, .physical_width = 600, .physical_height = 340, .subpixel = 0, .make = "zui", .model = "fake", .transform = 0 } });
        try f.post(p.wl_output, id, .{ .mode = .{ .flags = p.wl_output.Mode.current, .width = o.size[0] * o.scale, .height = o.size[1] * o.scale, .refresh = 60000 } });
        if (version >= 2) try f.post(p.wl_output, id, .{ .scale = .{ .factor = o.scale } });
        if (version >= 4) try f.post(p.wl_output, id, .{ .name = .{ .name = o.name } });
        if (version >= 2) try f.post(p.wl_output, id, .{ .done = .{} });
    }

    fn onRequest(f: *Fake, m: wl.Message) anyerror!bool {
        const comp: *Compositor = @ptrCast(@alignCast(f.context.?));
        const info = m.info() orelse return false;
        const name = info.name;
        // The only request here that carries a descriptor: take it and map the pool.
        if (m.is(p.wl_shm) and eq(name, "create_pool")) {
            var buf: [3]wl.Arg = undefined;
            const args = try m.args(&buf);
            const fd: os.sys.fd_t = @backingInt(args[1].fd);
            defer os.sys.close(fd);
            const size: usize = @intCast(args[2].int);
            const memory = try os.sys.mapShared(fd, size);
            for (&comp.pools) |*pool| if (pool.id == 0) {
                pool.* = .{ .id = args[0].new_id, .memory = memory };
                return true;
            };
            os.sys.unmap(memory);
            return error.TooManyPools;
        }
        var buf: [8]wl.Arg = undefined;
        const args = try m.args(&buf);
        if (m.is(p.wl_registry)) {
            // bind: name, interface, version, id. Names past the fake's list are hot-plugged outputs.
            const global = args[0].uint;
            if (global > f.globals.len) {
                try f.conn.adopt(args[3].new_id, &p.wl_output.interface, args[2].uint);
                bound_names.put(args[3].new_id, global);
                try comp.describeOutput(args[3].new_id, global, args[2].uint);
                return true;
            }
            bound_names.put(args[3].new_id, global);
            return false;
        }
        if (m.is(p.wl_compositor)) {
            if (eq(name, "create_surface")) {
                // Where there is no more room, the oldest that is gone makes it.
                if (comp.surface_count == max) {
                    const gone = for (&comp.surfaces, 0..) |*s, i| {
                        if (s.destroyed) break i;
                    } else return error.TooManySurfaces;
                    std.mem.copyForwards(SurfaceState, comp.surfaces[gone .. max - 1], comp.surfaces[gone + 1 ..]);
                    comp.surface_count -= 1;
                }
                comp.surfaces[comp.surface_count] = .{ .id = args[0].new_id };
                comp.surface_count += 1;
                if (comp.whole_scale > 0) try f.post(p.wl_surface, args[0].new_id, .{ .preferred_buffer_scale = .{ .factor = comp.whole_scale } });
            } else if (eq(name, "create_region")) {
                for (&comp.regions) |*r| if (r.id == 0) {
                    r.* = .{ .id = args[0].new_id };
                    break;
                };
            }
            return false;
        }
        if (m.is(p.wl_region)) {
            const r = comp.regionOf(m.id) orelse return false;
            if (eq(name, "add")) {
                const rect = [4]i32{ args[0].int, args[1].int, args[2].int, args[3].int };
                if (r.count == 0) {
                    r.first = rect;
                    r.bounds = .{ rect[0], rect[1], rect[0] + rect[2], rect[1] + rect[3] };
                } else r.bounds = .{ @min(r.bounds[0], rect[0]), @min(r.bounds[1], rect[1]), @max(r.bounds[2], rect[0] + rect[2]), @max(r.bounds[3], rect[1] + rect[3]) };
                r.count += 1;
                r.area += @as(i64, rect[2]) * rect[3];
            } else if (eq(name, "destroy")) r.* = .{};
            return false;
        }
        if (m.is(p.wl_shm_pool)) {
            const pool = for (&comp.pools, 0..) |*pool, i| {
                if (pool.id == m.id and !pool.destroyed) break .{ pool, i };
            } else return false;
            if (eq(name, "create_buffer")) {
                for (&comp.buffers) |*b| if (b.id == 0) {
                    b.* = .{ .id = args[0].new_id, .pool = pool[1], .offset = @intCast(args[1].int), .width = args[2].int, .height = args[3].int, .stride = args[4].int, .format = args[5].uint };
                    pool[0].buffers += 1;
                    break;
                };
            } else if (eq(name, "destroy")) {
                pool[0].destroyed = true;
                pool[0].freeIfUnused();
            }
            return false;
        }
        if (m.is(p.wl_buffer) and eq(name, "destroy")) {
            if (comp.bufferOf(m.id)) |b| {
                b.destroyed = true;
                comp.letGo(b - &comp.buffers[0]);
            }
            return false;
        }
        if (m.is(p.wl_surface)) return comp.surfaceRequest(m, name, args);
        if (m.is(p.zwp_linux_dmabuf_v1)) {
            if (eq(name, "get_default_feedback")) try comp.sayCard(args[0].new_id);
            if (eq(name, "create_params")) for (&comp.params) |*one| if (one.id == 0) {
                one.* = .{ .id = args[0].new_id };
                break;
            };
            return false;
        }
        if (m.is(p.zwp_linux_buffer_params_v1)) {
            for (&comp.params) |*one| if (one.id == m.id) {
                if (eq(name, "add")) {
                    one.file = @backingInt(args[0].fd);
                    one.offset = args[2].uint;
                    one.stride = args[3].uint;
                    one.layout = @as(u64, args[4].uint) << 32 | args[5].uint;
                    // Its file is taken: nobody reads the request again.
                    return true;
                } else if (eq(name, "create")) {
                    try comp.takePicture(one.*, args);
                    one.file = -1;
                } else if (eq(name, "destroy")) {
                    if (one.file >= 0) os.sys.close(one.file);
                    one.* = .{};
                }
            };
            return false;
        }
        if (m.is(p.xdg_wm_base) and eq(name, "get_xdg_surface")) {
            if (comp.surface(args[1].object)) |s| s.xdg_surface = args[0].new_id;
            return false;
        }
        if (m.is(p.xdg_wm_base) and eq(name, "create_positioner")) {
            for (&comp.rules) |*r| if (r.id == 0) {
                r.* = .{ .id = args[0].new_id };
                return false;
            };
            comp.note("more than {d} positioners", .{comp.rules.len});
            return false;
        }
        if (m.is(p.xdg_positioner)) {
            const r = comp.rulesOf(m.id) orelse return false;
            if (eq(name, "destroy")) r.id = 0;
            if (eq(name, "set_size")) {
                r.size = .{ args[0].int, args[1].int };
                if (r.size[0] <= 0 or r.size[1] <= 0) comp.note("a popup of {d}x{d}", .{ r.size[0], r.size[1] });
            }
            if (eq(name, "set_anchor_rect")) r.by = .{ args[0].int, args[1].int, args[2].int, args[3].int };
            if (eq(name, "set_anchor")) r.anchor = args[0].uint;
            if (eq(name, "set_gravity")) r.gravity = args[0].uint;
            if (eq(name, "set_constraint_adjustment")) r.fit = args[0].uint;
            if (eq(name, "set_offset")) r.offset = .{ args[0].int, args[1].int };
            if (eq(name, "set_reactive")) r.reactive = true;
            return false;
        }
        if (m.is(p.xdg_popup)) {
            const s = comp.surfaceBy("role_id", m.id) orelse return false;
            if (eq(name, "grab")) {
                if (s.buffer != 0) comp.note("popup {d} grabs after it is up", .{s.id});
                if (comp.surface(s.parent)) |above| if (above.role == .popup and above.grabbed == 0) comp.note("popup {d} grabs, and the one it belongs to doesn't", .{s.id});
                s.grabbed = args[1].uint;
            }
            if (eq(name, "reposition")) {
                try comp.takeRules(s, args[0].object);
                s.moves += 1;
                try f.post(p.xdg_popup, m.id, .{ .repositioned = .{ .token = args[1].uint } });
                try comp.configurePopupState(s, null);
            }
            if (eq(name, "destroy")) {
                for (&comp.surfaces) |*o| if (o.role == .popup and !o.destroyed and o.id != 0 and o.parent == s.id) comp.note("popup {d} destroyed before {d}, which belongs to it", .{ s.id, o.id });
                s.destroyed = true;
            }
            return false;
        }
        if (m.is(p.xdg_surface)) {
            const s = comp.surfaceBy("xdg_surface", m.id) orelse return false;
            if (eq(name, "get_toplevel")) {
                s.role = .toplevel;
                s.role_id = args[0].new_id;
            } else if (eq(name, "get_popup")) {
                s.role = .popup;
                s.role_id = args[0].new_id;
                if (args[1].object != 0) {
                    const above = comp.surfaceBy("xdg_surface", args[1].object) orelse return false;
                    if (above.buffer == 0) comp.note("popup {d} belongs to a window that isn't up", .{s.id});
                    s.parent = above.id;
                }
                try comp.takeRules(s, args[2].object);
            } else if (eq(name, "ack_configure")) {
                // An older serial is fine (several configures, each acked in turn); one never sent isn't.
                if (args[0].uint > s.sent_serial or args[0].uint <= s.acked_serial) comp.note("ack of serial {d}, last sent {d}, last acked {d}", .{ args[0].uint, s.sent_serial, s.acked_serial });
                s.acked_serial = args[0].uint;
            } else if (eq(name, "set_window_geometry")) {
                s.pending.geometry = .{ args[0].int, args[1].int, args[2].int, args[3].int };
            }
            return false;
        }
        if (m.is(p.xdg_toplevel)) {
            const s = comp.surfaceBy("role_id", m.id) orelse return false;
            if (eq(name, "set_min_size")) s.pending.min_size = .{ args[0].int, args[1].int };
            if (eq(name, "set_max_size")) s.pending.max_size = .{ args[0].int, args[1].int };
            if (eq(name, "destroy")) s.destroyed = true;
            if (comp.ask_count < comp.asks.len) if (@as(?ToplevelAsk, if (eq(name, "move"))
                .{ .move = args[1].uint }
            else if (eq(name, "resize"))
                .{ .resize = .{ args[1].uint, args[2].uint } }
            else if (eq(name, "show_window_menu"))
                .{ .menu = .{ args[2].int, args[3].int } }
            else if (eq(name, "set_maximized"))
                .maximize
            else if (eq(name, "unset_maximized"))
                .restore
            else if (eq(name, "set_minimized"))
                .minimize
            else
                null)) |ask|
            {
                comp.asks[comp.ask_count] = ask;
                comp.ask_count += 1;
            };
            return false;
        }
        if (m.is(p.zxdg_decoration_manager_v1)) return false;
        if (m.is(p.zxdg_toplevel_decoration_v1) and eq(name, "set_mode")) {
            try f.post(p.zxdg_toplevel_decoration_v1, m.id, .{ .configure = .{ .mode = comp.decoration_mode } });
            return false;
        }
        if (m.is(p.xdg_activation_v1) and eq(name, "activate")) {
            const token = args[0].string orelse "";
            const n = @min(token.len, comp.activated_with.len);
            @memcpy(comp.activated_with[0..n], token[0..n]);
            comp.activated_len = n;
            return false;
        }
        if (m.is(p.xdg_activation_token_v1) and eq(name, "commit")) {
            comp.tokens += 1;
            var text: [32]u8 = undefined;
            const token = try std.fmt.bufPrint(&text, "token-{d}", .{comp.tokens});
            try f.post(p.xdg_activation_token_v1, m.id, .{ .done = .{ .token = token } });
            return false;
        }
        if (m.is(p.zxdg_exporter_v2) and eq(name, "export_toplevel")) {
            comp.exports += 1;
            var text: [32]u8 = undefined;
            try f.post(p.zxdg_exported_v2, args[0].new_id, .{ .handle = .{ .handle = try std.fmt.bufPrint(&text, "window-{d}", .{args[1].object}) } });
            return false;
        }
        if (m.is(p.wp_viewporter) and eq(name, "get_viewport")) {
            if (comp.surface(args[1].object)) |s| s.viewport = args[0].new_id;
            return false;
        }
        if (m.is(p.wl_subcompositor) and eq(name, "get_subsurface")) {
            const s = comp.surface(args[1].object) orelse return false;
            s.sub = args[0].new_id;
            s.parent = args[2].object;
            s.depth = 1 + comp.depths(s.parent)[1];
            return false;
        }
        if (m.is(p.wl_subsurface)) {
            const s = comp.surfaceBy("sub", m.id) orelse return false;
            if (eq(name, "set_position")) s.place = .{ args[0].int, args[1].int };
            if (eq(name, "place_below")) comp.placeBelow(s, args[0].object);
            return false;
        }
        if (m.is(p.wp_viewport) and eq(name, "set_source")) {
            if (comp.surfaceBy("viewport", m.id)) |s| s.pending.source = .{ @backingInt(args[0].fixed), @backingInt(args[1].fixed), @backingInt(args[2].fixed), @backingInt(args[3].fixed) };
            return false;
        }
        if (m.is(p.wp_viewport) and eq(name, "set_destination")) {
            if (comp.surfaceBy("viewport", m.id)) |s| s.pending.destination = .{ args[0].int, args[1].int };
            return false;
        }
        if (m.is(p.wp_fractional_scale_manager_v1) and eq(name, "get_fractional_scale")) {
            if (comp.surface(args[1].object)) |s| s.fractional = args[0].new_id;
            if (comp.fractional_scale > 0) try f.post(p.wp_fractional_scale_v1, args[0].new_id, .{ .preferred_scale = .{ .scale = comp.fractional_scale } });
            return false;
        }
        if (m.is(p.ext_background_effect_manager_v1) and eq(name, "get_background_effect")) {
            if (comp.surface(args[1].object)) |s| effect_surfaces.put(args[0].new_id, s.id);
            return false;
        }
        if (m.is(p.ext_background_effect_surface_v1) and eq(name, "set_blur_region")) {
            const s = comp.surface(effect_surfaces.get(m.id)) orelse return false;
            s.pending.blur = if (comp.regionOf(args[0].object)) |r| .{ .rects = r.count, .first = r.first, .area = r.area } else .{ .rects = -1, .first = .{ 0, 0, 0, 0 }, .area = 0 };
            return false;
        }
        if (m.is(p.zwlr_layer_shell_v1) and eq(name, "get_layer_surface")) {
            if (comp.surface(args[1].object)) |s| {
                s.role = .layer;
                s.role_id = args[0].new_id;
                s.output = args[2].object;
                s.layer = args[3].uint;
                const text = args[4].string orelse "";
                s.namespace_len = @min(text.len, s.namespace_buf.len);
                @memcpy(s.namespace_buf[0..s.namespace_len], text[0..s.namespace_len]);
                if (s.layer > 3) comp.note("surface {d}: layer {d} doesn't exist", .{ s.id, s.layer });
            }
            return false;
        }
        if (m.is(p.zwlr_layer_surface_v1)) {
            const s = comp.surfaceBy("role_id", m.id) orelse return false;
            // The version the client's object has: requests newer than it are protocol errors.
            const version = f.conn.version(m.id);
            if (eq(name, "get_popup")) {
                const o = comp.surfaceBy("role_id", args[0].object) orelse return false;
                if (s.buffer == 0) comp.note("popup {d} belongs to a panel that isn't up", .{o.id});
                o.parent = s.id;
                return false;
            }
            if (eq(name, "set_size")) s.pending.layer_size = .{ args[0].uint, args[1].uint };
            if (eq(name, "set_anchor")) s.pending.anchor = args[0].uint;
            if (eq(name, "set_margin")) s.pending.margin = .{ args[0].int, args[1].int, args[2].int, args[3].int };
            if (eq(name, "set_exclusive_zone")) s.pending.exclusive = args[0].int;
            if (eq(name, "set_keyboard_interactivity")) {
                if (args[0].uint > 2) comp.note("layer surface {d}: keyboard mode {d} doesn't exist", .{ s.id, args[0].uint });
                if (args[0].uint == 2 and version < 4) comp.note("layer surface {d}: on_demand focus on version {d}", .{ s.id, version });
                s.pending.keyboard = args[0].uint;
            }
            if (eq(name, "set_layer")) {
                if (version < 2) comp.note("layer surface {d}: set_layer on version {d}", .{ s.id, version });
                if (args[0].uint > 3) comp.note("surface {d}: layer {d} doesn't exist", .{ s.id, args[0].uint });
                s.pending.layer = args[0].uint;
            }
            if (eq(name, "ack_configure")) {
                if (args[0].uint > s.sent_serial or args[0].uint <= s.acked_serial) comp.note("layer ack of serial {d}, last sent {d}, last acked {d}", .{ args[0].uint, s.sent_serial, s.acked_serial });
                s.acked_serial = args[0].uint;
            }
            if (eq(name, "destroy")) s.destroyed = true;
            return false;
        }
        if (m.is(p.ext_session_lock_manager_v1) and eq(name, "lock")) {
            comp.lock = args[0].new_id;
            comp.locked_sent = false;
            comp.unlocked = false;
            comp.lock_destroyed = false;
            if (!comp.lock_held) try comp.answerLock();
            return false;
        }
        if (m.is(p.ext_session_lock_v1)) {
            if (eq(name, "get_lock_surface")) {
                if (m.id != comp.lock or comp.unlocked or comp.lock_destroyed) comp.note("a lock surface on a lock that is gone", .{});
                for (comp.surfaces[0..comp.surface_count]) |*other| {
                    if (other.role == .lock and !other.destroyed and other.output == args[2].object) comp.note("output {d} has a lock surface already", .{other.output});
                }
                const s = comp.surface(args[1].object) orelse return false;
                if (s.commits > 0 or s.attached) comp.note("surface {d}: made a lock surface after a commit", .{s.id});
                s.role = .lock;
                s.role_id = args[0].new_id;
                s.output = args[2].object;
                const spec = comp.outputSpec(s.output) orelse return false;
                try comp.configureSizedState(s, @intCast(spec.size[0]), @intCast(spec.size[1]));
            } else if (eq(name, "unlock_and_destroy")) {
                if (!comp.locked_sent) comp.note("unlock_and_destroy before locked", .{});
                comp.unlocked = true;
            } else if (eq(name, "destroy")) {
                if (comp.locked_sent) comp.note("destroy of a lock that was locked", .{});
                comp.lock_destroyed = true;
            }
            return false;
        }
        if (m.is(p.ext_session_lock_surface_v1)) {
            const s = comp.surfaceBy("role_id", m.id) orelse return false;
            if (eq(name, "ack_configure")) {
                if (args[0].uint > s.sent_serial or args[0].uint <= s.acked_serial) comp.note("lock ack of serial {d}, last sent {d}, last acked {d}", .{ args[0].uint, s.sent_serial, s.acked_serial });
                s.acked_serial = args[0].uint;
            }
            if (eq(name, "destroy")) s.destroyed = true;
            return false;
        }
        return false;
    }

    fn surfaceRequest(comp: *Compositor, m: wl.Message, name: []const u8, args: []const wl.Arg) !bool {
        const f = &comp.fake;
        const s = comp.surface(m.id) orelse return false;
        if (eq(name, "attach")) {
            s.pending_buffer = args[0].object;
            s.attached = true;
        } else if (eq(name, "frame")) {
            for (&s.requested) |*cb| if (cb.* == 0) {
                cb.* = args[0].new_id;
                break;
            };
        } else if (eq(name, "damage_buffer")) {
            const r = [4]i32{ args[0].int, args[1].int, args[0].int + args[2].int, args[1].int + args[3].int };
            s.pending_damage = if (s.pending_damage_count == 0) r else .{ @min(s.pending_damage[0], r[0]), @min(s.pending_damage[1], r[1]), @max(s.pending_damage[2], r[2]), @max(s.pending_damage[3], r[3]) };
            s.pending_damage_count += 1;
            if (comp.screens) |gpa| try comp.take(gpa, s, r);
        } else if (eq(name, "set_buffer_scale")) {
            s.pending.buffer_scale = args[0].int;
        } else if (eq(name, "set_input_region")) {
            s.pending.input = if (comp.regionOf(args[0].object)) |r| .{ .rects = r.count, .bounds = r.bounds } else .{ .rects = -1, .bounds = .{ 0, 0, 0, 0 } };
        } else if (eq(name, "set_opaque_region")) {
            s.pending.solid = if (comp.regionOf(args[0].object)) |r| .{ .rects = r.count, .area = r.area } else .{ .rects = -1, .area = 0 };
        } else if (eq(name, "destroy")) {
            s.destroyed = true;
            if (s.slot) |slot| {
                s.slot = null;
                comp.letGo(slot);
            }
            // Its frame callbacks go with it, as in a real compositor: a delete_id, no done.
            for ([_]*[8]u32{ &s.requested, &s.waiting }) |list| for (list) |*cb| if (cb.* != 0) {
                f.conn.release(cb.*);
                try f.post(p.wl_display, 1, .{ .delete_id = .{ .id = cb.* } });
                cb.* = 0;
            };
        } else if (eq(name, "commit")) {
            try comp.commit(s);
        }
        return false;
    }

    /// The least and greatest depth among the subsurfaces of `parent`, and its own 0.
    fn depths(comp: *const Compositor, parent: u32) [2]i32 {
        var out = [2]i32{ 0, 0 };
        for (comp.surfaces[0..comp.surface_count]) |*s| if (s.parent == parent and s.sub != 0 and !s.destroyed) {
            out = .{ @min(out[0], s.depth), @max(out[1], s.depth) };
        };
        return out;
    }

    /// Puts `s` right under `other`, its parent or one of the parent's subsurfaces.
    fn placeBelow(comp: *Compositor, s: *SurfaceState, other: u32) void {
        const at = if (other == s.parent) 0 else if (comp.surface(other)) |o| o.depth else return;
        // Over the parent the others make room upwards, under it downwards.
        for (comp.surfaces[0..comp.surface_count]) |*o| if (o != s and o.parent == s.parent and o.sub != 0) {
            if (at > 0 and o.depth >= at) o.depth += 1;
            if (at <= 0 and o.depth < at) o.depth -= 1;
        };
        s.depth = if (at > 0) at else at - 1;
    }

    /// Copies what the client says it damaged, as a compositor that keeps its own copy does.
    fn take(comp: *Compositor, gpa: std.mem.Allocator, s: *SurfaceState, r: [4]i32) !void {
        const b = comp.bufferOf(s.pending_buffer) orelse return;
        const w: usize = @intCast(b.width);
        try s.copy.fit(gpa, w, @intCast(b.height));
        const from: [*]const u32 = @ptrCast(@alignCast(comp.pools[b.pool].memory[b.offset..].ptr));
        const x0: usize = @intCast(std.math.clamp(r[0], 0, b.width));
        const x1: usize = @intCast(std.math.clamp(r[2], 0, b.width));
        var y: usize = @intCast(std.math.clamp(r[1], 0, b.height));
        while (y < @min(r[3], b.height)) : (y += 1) @memcpy(s.copy.pixels[y * w ..][x0..x1], from[y * w ..][x0..x1]);
    }

    /// Whether `b` has what the compositor's copy has: a compositor may take all of a buffer, not only what is damaged.
    fn honest(comp: *const Compositor, s: *const SurfaceState, b: *const Buffer) bool {
        const n = @as(usize, @intCast(b.width)) * @as(usize, @intCast(b.height)) * 4;
        return std.mem.eql(u8, std.mem.sliceAsBytes(s.copy.pixels), comp.pools[b.pool].memory[b.offset..][0..n]);
    }

    /// The window's own surface and those under and over it, deepest first, each where it is said to be, by the nearest pixel.
    fn compose(comp: *Compositor, gpa: std.mem.Allocator, window: *SurfaceState) !void {
        const per120: usize = if (comp.fractional_scale > 0) comp.fractional_scale else 120;
        const logical = if (window.destination[0] > 0) window.destination else [2]i32{ @intCast(window.copy.width), @intCast(window.copy.pixels.len / @max(window.copy.width, 1)) };
        const w = (@as(usize, @intCast(logical[0])) * per120 + 60) / 120;
        const h = (@as(usize, @intCast(logical[1])) * per120 + 60) / 120;
        try comp.screen.fit(gpa, w, h);
        @memset(comp.screen.pixels, 0xffff00ff);
        var depth, const highest = comp.depths(window.id);
        while (depth <= highest) : (depth += 1) {
            const s = if (depth == 0) window else for (comp.surfaces[0..comp.surface_count]) |*s| {
                if (s.parent == window.id and s.depth == depth and s.sub != 0 and !s.destroyed) break s;
            } else continue;
            if (s.buffer == 0 or s.copy.width == 0) continue;
            const size: [2]usize = if (s.destination[0] > 0) .{ @intCast(s.destination[0]), @intCast(s.destination[1]) } else .{ w * 120 / per120, h * 120 / per120 };
            const x0 = @as(usize, @intCast(s.place[0])) * per120;
            const y0 = @as(usize, @intCast(s.place[1])) * per120;
            if (s != window and (x0 % 120 != 0 or y0 % 120 != 0)) comp.note("surface {d}: at {d},{d}, between pixels", .{ s.id, s.place[0], s.place[1] });
            const high = s.copy.pixels.len / s.copy.width;
            const src: [4]f64 = if (s.source[2] > 0) .{ @as(f64, @floatFromInt(s.source[0])) / 256, @as(f64, @floatFromInt(s.source[1])) / 256, @as(f64, @floatFromInt(s.source[2])) / 256, @as(f64, @floatFromInt(s.source[3])) / 256 } else .{ 0, 0, @floatFromInt(s.copy.width), @floatFromInt(high) };
            if (src[0] + src[2] > @as(f64, @floatFromInt(s.copy.width)) or src[1] + src[3] > @as(f64, @floatFromInt(high))) comp.note("surface {d}: shows more than its buffer has", .{s.id});
            // An edge within a pixel goes to a whole one, as on a real desktop.
            const wide: f64 = @round(@as(f64, @floatFromInt(size[0] * per120)) / 120);
            const tall: f64 = @round(@as(f64, @floatFromInt(size[1] * per120)) / 120);
            if (s != window and (src[2] != wide or src[3] != tall)) comp.note("surface {d}: {d}x{d} stretched to {d}x{d}", .{ s.id, src[2], src[3], wide, tall });
            for (0..@min(h -| y0 / 120, @as(usize, @trunc(tall)))) |y| for (0..@min(w -| x0 / 120, @as(usize, @trunc(wide)))) |x| {
                const sx: usize = @trunc(src[0] + (@as(f64, @floatFromInt(x)) + 0.5) * src[2] / wide);
                const sy: usize = @trunc(src[1] + (@as(f64, @floatFromInt(y)) + 0.5) * src[3] / tall);
                const px = s.copy.pixels[@min(sy, high - 1) * s.copy.width + @min(sx, s.copy.width - 1)];
                if (px >> 24 != 0) comp.screen.pixels[(y0 / 120 + y) * w + x0 / 120 + x] = px;
            };
        }
    }

    /// Applies the double-buffered state set since the last commit.
    fn apply(s: *SurfaceState) void {
        const n = s.pending;
        s.pending = .{};
        if (n.buffer_scale) |v| s.buffer_scale = v;
        if (n.destination) |v| s.destination = v;
        if (n.source) |v| s.source = v;
        if (n.input) |v| {
            s.input_rects = v.rects;
            s.input_bounds = v.bounds;
        }
        if (n.blur) |v| {
            s.blur_rects = v.rects;
            s.blur_first = v.first;
            s.blur_area = v.area;
        }
        if (n.solid) |v| {
            s.opaque_rects = v.rects;
            s.opaque_area = v.area;
        }
        if (n.geometry) |v| s.geometry = v;
        if (n.min_size) |v| s.min_size = v;
        if (n.max_size) |v| s.max_size = v;
        if (n.layer_size) |v| s.layer_size = v;
        if (n.anchor) |v| s.anchor = v;
        if (n.margin) |v| s.margin = v;
        if (n.exclusive) |v| s.exclusive = v;
        if (n.keyboard) |v| s.keyboard = v;
        if (n.layer) |v| s.layer = v;
    }

    fn commit(comp: *Compositor, s: *SurfaceState) !void {
        const f = &comp.fake;
        apply(s);
        s.commits += 1;
        // wlr-layer-shell: a size of 0 needs anchors on both edges of that axis, checked whenever
        // the state is applied (the protocol's `invalid_size`), not only on the first commit.
        if (s.role == .layer) {
            const A = p.zwlr_layer_surface_v1.Anchor;
            if (s.layer_size[0] == 0 and s.anchor & (A.left | A.right) != A.left | A.right) comp.note("layer surface {d}: width 0 without left and right anchors", .{s.id});
            if (s.layer_size[1] == 0 and s.anchor & (A.top | A.bottom) != A.top | A.bottom) comp.note("layer surface {d}: height 0 without top and bottom anchors", .{s.id});
        }
        s.damage_count = s.pending_damage_count;
        s.damage_bounds = s.pending_damage;
        s.pending_damage_count = 0;
        if (s.attached) {
            const before = s.buffer;
            const next = s.pending_buffer;
            s.attached = false;
            if (next != 0) {
                const b = comp.bufferOf(next) orelse {
                    comp.note("surface {d}: attached an unknown buffer {d}", .{ s.id, next });
                    return;
                };
                if (b.busy and next != before) comp.note("surface {d}: buffer {d} attached while busy", .{ s.id, next });
                if (b.busy and next == before) comp.note("surface {d}: the shown buffer {d} attached again", .{ s.id, next });
                if (s.sub == 0 and s.acked_serial == 0) comp.note("surface {d}: a buffer before the first configure was acked", .{s.id});
                if (@rem(b.width, s.buffer_scale) != 0 or @rem(b.height, s.buffer_scale) != 0) comp.note("surface {d}: buffer {d}x{d} not divisible by scale {d}", .{ s.id, b.width, b.height, s.buffer_scale });
                if (s.role == .lock) {
                    const logical = if (s.destination[0] > 0) s.destination else [2]i32{ @divTrunc(b.width, s.buffer_scale), @divTrunc(b.height, s.buffer_scale) };
                    if (logical[0] != s.configured_size[0] or logical[1] != s.configured_size[1]) comp.note("lock surface {d}: {d}x{d}, configured {d}x{d}", .{ s.id, logical[0], logical[1], s.configured_size[0], s.configured_size[1] });
                }
                if (comp.screens != null and !comp.honest(s, b)) comp.note("surface {d}: pixels changed that it didn't say", .{s.id});
                b.busy = true;
                s.buffer_commits += 1;
                comp.frames_seen += 1;
                if (comp.frames_seen == 1 and comp.watchdog_from_first_frame) f.restartWatchdog();
                if (s.role == .toplevel and comp.close_after_frames > 0 and s.buffer_commits == comp.close_after_frames) {
                    try f.post(p.xdg_toplevel, s.role_id, .{ .close = .{} });
                }
            } else if (s.role == .lock) comp.note("lock surface {d}: a null buffer", .{s.id});
            s.buffer = next;
            const had = s.slot;
            s.slot = if (comp.bufferOf(next)) |b| b - &comp.buffers[0] else null;
            if (had) |slot| comp.letGo(slot);
            if (before != 0 and before != next) switch (comp.releases) {
                .on_replace, .at_once => try comp.release(before),
                .held => {},
            };
            if (next != 0 and comp.releases == .at_once) try comp.release(next);
        } else if (s.role == .lock and s.buffer == 0) {
            comp.note("lock surface {d}: committed without a buffer", .{s.id});
        }
        // xdg-shell clamps the window geometry to the surface (`xdg-shell.xml` 541-543): a
        // geometry past the surface's edge makes a smaller window than the client meant (zui
        // review 2026-12-11, ZUI-01).
        if ((s.role == .toplevel or s.role == .popup) and s.geometry[2] > 0) if (comp.shows(s.id)) |b| {
            const logical = if (s.destination[0] > 0) s.destination else [2]i32{ @divTrunc(b.width, s.buffer_scale), @divTrunc(b.height, s.buffer_scale) };
            const g = s.geometry;
            if (g[0] < 0 or g[1] < 0 or g[0] + g[2] > logical[0] or g[1] + g[3] > logical[1])
                comp.note("surface {d}: window geometry {d},{d} {d}x{d} past the {d}x{d} surface", .{ s.id, g[0], g[1], g[2], g[3], logical[0], logical[1] });
        };
        if (comp.screens) |gpa| if (s.role == .toplevel and s.buffer != 0) try comp.compose(gpa, s);
        // The callbacks of this commit now wait for a frame.
        for (&s.requested) |*cb| if (cb.* != 0) {
            for (&s.waiting) |*w| if (w.* == 0) {
                w.* = cb.*;
                break;
            };
            cb.* = 0;
        };
        if (comp.frames == .on_commit) try comp.sendFrames(s.id);
        // The first commit of a role without a buffer: the compositor answers with a configure.
        if (s.configures == 0 and s.buffer == 0 and comp.held_configure != s.id) switch (s.role) {
            .toplevel => if (comp.configure_after_sync) {
                comp.held_configure = s.id;
            } else try comp.configureToplevelState(s, comp.toplevel_size[0], comp.toplevel_size[1]),
            .popup => try comp.configurePopupState(s, comp.popup_place),
            .layer => {
                const out = comp.outputSpec(s.output) orelse &comp.outputs[0];
                const w = if (s.layer_size[0] > 0) s.layer_size[0] else @as(u32, @intCast(out.size[0]));
                const h = if (s.layer_size[1] > 0) s.layer_size[1] else @as(u32, @intCast(out.size[1]));
                try comp.configureSizedState(s, w, h);
            },
            else => {},
        };
        // A layer surface that asked for a new size gets a configure with it.
        if (s.role == .layer and s.configures > 0 and (s.layer_size[0] != s.asked_at_configure[0] or s.layer_size[1] != s.asked_at_configure[1])) {
            const want = [2]u32{
                if (s.layer_size[0] > 0) s.layer_size[0] else s.configured_size[0],
                if (s.layer_size[1] > 0) s.layer_size[1] else s.configured_size[1],
            };
            if (want[0] != s.configured_size[0] or want[1] != s.configured_size[1]) try comp.configureSizedState(s, want[0], want[1]);
        }
    }
};

/// Stands in for one of KWin's own globals: only the name matters.
const kwin_marker: wl.Interface = .{ .name = "org_kde_plasma_shell", .version = 1, .requests = &.{}, .events = &.{} };

fn nothing(_: *Compositor) anyerror!void {}

fn eq(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

/// A small id-to-id table on the fake's side (which registry name each output came from, which
/// surface each blur object belongs to). Only the fake's thread touches it.
fn Table(comptime n: usize) type {
    return struct {
        keys: [n]u32 = @splat(0),
        values: [n]u32 = @splat(0),

        fn put(t: *@This(), key: u32, value: u32) void {
            for (&t.keys, &t.values) |*k, *v| if (k.* == key or k.* == 0) {
                k.* = key;
                v.* = value;
                return;
            };
        }

        fn keyOf(t: *const @This(), value: u32) u32 {
            for (t.keys, t.values) |k, v| if (k != 0 and v == value) return k;
            return 0;
        }

        fn get(t: *const @This(), key: u32) u32 {
            for (t.keys, t.values) |k, v| if (k == key) return v;
            return 0;
        }
    };
}

threadlocal var bound_names: Table(64) = .{};
threadlocal var effect_surfaces: Table(16) = .{};

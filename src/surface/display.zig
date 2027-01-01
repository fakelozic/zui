//! The connection plus what every surface needs from it: the globals (compositor, shm, the shells,
//! scale and blur managers), the outputs (monitors) with their names and sizes as they come and
//! go, and the answer to `xdg_wm_base.ping`.
//!
//! From lull's window `open` and glass `greet` (bind by version range, then a second roundtrip for
//! the outputs' names and the blur capability, then dispatch what the roundtrip left buffered),
//! ryos's lock (outputs that come after start), and tape's KWin check (only KWin offers
//! `org_kde_kwin_blur_manager` or `org_kde_plasma_shell`; it reads blur regions differently, see
//! `Toplevel.setBlur`).

const std = @import("std");
const os = @import("os");
const wl = @import("wl");

const p = wl.protocol;

/// The most outputs (monitors) kept track of. One past it is bound once a tracked one goes.
pub const max_outputs = 16;

/// What setting up the display can fail with.
pub const Error = wl.Error || os.sys.Error || error{
    /// The compositor lacks a global every surface needs (`wl_compositor` v4, `wl_shm`).
    Missing,
};

/// One output (monitor), as `wl_output` and `xdg_output` describe it.
pub const Output = struct {
    /// The registry's name for its global.
    global: u32 = 0,
    /// Its `wl_output` object: what layer and lock surfaces are put on.
    id: u32 = 0,
    /// Its `zxdg_output_v1`, or 0 without the manager.
    info: u32 = 0,
    name_buf: [64]u8 = undefined,
    name_len: u8 = 0,
    /// Top-left corner in the global logical space (from `xdg_output`, or `wl_output.geometry`).
    x: i32 = 0,
    /// See `x`.
    y: i32 = 0,
    /// Size in logical pixels (from `xdg_output`; without it, the mode divided by the scale).
    width: i32 = 0,
    /// See `width`.
    height: i32 = 0,
    /// The current mode, in device pixels.
    mode: [2]i32 = .{ 0, 0 },
    /// How many pictures it shows in 1000 seconds: 60000 for 60 Hz. 0 when nobody says.
    refresh: i32 = 0,
    /// The whole-number scale the output announces.
    scale: i32 = 1,
    /// All of its first description has arrived (`wl_output.done`).
    ready: bool = false,
    /// `Display.handle` has reported it (`output_added`), or it was there at start.
    announced: bool = false,
    has_logical_size: bool = false,

    /// Its name, such as "DP-1" (`wl_output` v4 or `xdg_output` v2). Empty until known.
    pub fn name(o: *const Output) []const u8 {
        return o.name_buf[0..o.name_len];
    }

    fn setName(o: *Output, text: []const u8) void {
        const n = @min(text.len, o.name_buf.len);
        @memcpy(o.name_buf[0..n], text[0..n]);
        o.name_len = @intCast(n);
    }

    fn settle(o: *Output) void {
        if (!o.has_logical_size and o.mode[0] > 0) {
            const s = @max(o.scale, 1);
            o.width = @divTrunc(o.mode[0], s);
            o.height = @divTrunc(o.mode[1], s);
        }
    }
};

/// What `Display.handle` tells the app.
pub const Event = union(enum) {
    /// An output came (hot-plug) and its `wl_output` is bound, but its description (name, size,
    /// scale) is still on its way: `output_added` follows. Its `wl_output` id. A lock covers it
    /// now (ryos), so it never shows a frame unlocked; most apps wait for `output_added`.
    output_bound: u32,
    /// An output came (hot-plug), fully described. Its `wl_output` id: look it up with `output`.
    /// A `wl_output` version 1 has no `done` and says no more: it comes as this at once, without
    /// `output_bound`.
    output_added: u32,
    /// An output's description changed (mode, scale, name, position). Its `wl_output` id.
    output_changed: u32,
    /// An output went. Its last description; its objects are already released. Surfaces on it
    /// should go too (a layer surface gets `closed`; a lock surface must be destroyed). A
    /// `wl_output` older than version 3 has no `release`, so its id stays taken for the rest of
    /// the connection: one id per unplug of such an output (of 512). It also
    /// comes for an output that went before it was described (only `output_bound` came): its
    /// `ready` is false and its name may be empty. An app that waits for `output_added` checks
    /// `announced` and ignores the removal of an output it was never told about.
    output_removed: Output,
    /// The compositor switched blur on or off (`ext_background_effect_manager_v1.capabilities`).
    blur: bool,
};

/// One Wayland connection and the globals surfaces need. Set it up in place with `init` (or
/// `initConn` in tests) and don't move it afterwards: surfaces keep a pointer to it.
pub const Display = struct {
    /// The connection. Its `fd` goes in the app's `poll` (or `Loop` does that).
    conn: wl.Conn,
    /// Every global the compositor announced.
    globals: wl.Globals = .{},
    /// `wl_compositor`, at least v4 (`damage_buffer`); v6 also says each surface's preferred scale.
    compositor: u32 = 0,
    /// `wl_shm`.
    shm: u32 = 0,
    /// `xdg_wm_base`, or 0 (a compositor with no windows, such as a pure lock-screen setup).
    wm_base: u32 = 0,
    /// `zxdg_decoration_manager_v1`, or 0 (Mutter: windows draw their own frame).
    decorations: u32 = 0,
    /// `xdg_activation_v1`, or 0.
    activation: u32 = 0,
    /// `zxdg_exporter_v2`, or 0: gives a window a name that other programs can put theirs in front of.
    exporter: u32 = 0,
    /// `wp_viewporter`, or 0. Fractional scaling needs it.
    viewporter: u32 = 0,
    /// `wp_fractional_scale_manager_v1`, or 0.
    fractional: u32 = 0,
    /// `zwlr_layer_shell_v1`, or 0 (Mutter has none).
    layer_shell: u32 = 0,
    /// `ext_session_lock_manager_v1`, or 0.
    lock_manager: u32 = 0,
    /// `zxdg_output_manager_v1`, or 0.
    output_manager: u32 = 0,
    /// `ext_background_effect_manager_v1`, or 0.
    effects: u32 = 0,
    /// The compositor blurs behind surfaces that ask (its last `capabilities` said so).
    blur: bool = false,
    /// The compositor is KWin: it reads a blur region from the window geometry's corner.
    kwin: bool = false,
    /// The desktop gives every window its corners and its edge itself: it says so with `ZUI_EDGES=desktop` in the environment of
    /// its apps. A window that did so too would show two curves that never quite meet, so `Chrome` leaves both to the desktop.
    frames: bool = false,
    stamps: u64 = 0,
    outputs_buf: [max_outputs]Output = undefined,
    output_count: usize = 0,
    /// The token that lets the first window come to the front (`XDG_ACTIVATION_TOKEN`), borrowed
    /// from the environment; `Toplevel` uses it once.
    activation_token: ?[]const u8 = null,

    /// Connects as libwayland does (see `wl.Conn.open`), binds the globals and learns the outputs.
    /// Waits for the compositor's answers, a few ms. Takes the environment as every zui call does
    /// (`os.Environ.of(init.environ)` in `main`); it must outlive the display, which borrows the
    /// activation token from it.
    pub fn init(d: *Display, environ: os.Environ) Error!void {
        var conn = try wl.Conn.open(environ);
        errdefer conn.deinit();
        d.* = .{ .conn = conn, .activation_token = environ.get("XDG_ACTIVATION_TOKEN"), .frames = drawsEdges(environ) };
        try d.setup();
    }

    /// Like `init`, over a connection you already have (the fake compositor's, in tests). Takes it.
    pub fn initConn(d: *Display, conn: wl.Conn) Error!void {
        d.* = .{ .conn = conn };
        errdefer d.conn.deinit();
        try d.setup();
    }

    fn setup(d: *Display) Error!void {
        const c = &d.conn;
        try d.globals.listen(c);
        var first: Collect = .{ .display = d };
        try c.roundtrip(&first);
        for (d.globals.list[0..d.globals.count]) |*g| {
            const n = g.interface();
            if (std.mem.eql(u8, n, "org_kde_kwin_blur_manager") or std.mem.eql(u8, n, "org_kde_plasma_shell")) d.kwin = true;
        }
        // v4 at least: `damage_buffer`. v6 says the preferred whole scale per surface.
        d.compositor = try d.bindRange(p.wl_compositor, 4, 6) orelse return error.Missing;
        d.shm = try d.bindRange(p.wl_shm, 1, 1) orelse return error.Missing;
        // v6 for the "suspended" state (lull). Later versions only add states we read as unknown.
        d.wm_base = try d.bindRange(p.xdg_wm_base, 1, 6) orelse 0;
        d.decorations = try d.bindRange(p.zxdg_decoration_manager_v1, 1, 1) orelse 0;
        d.activation = try d.bindRange(p.xdg_activation_v1, 1, 1) orelse 0;
        d.exporter = try d.bindRange(p.zxdg_exporter_v2, 1, 1) orelse 0;
        d.viewporter = try d.bindRange(p.wp_viewporter, 1, 1) orelse 0;
        d.fractional = try d.bindRange(p.wp_fractional_scale_manager_v1, 1, 1) orelse 0;
        // v2 for `set_layer`, which ryos and lull's glass don't need; any version will do.
        d.layer_shell = try d.bindRange(p.zwlr_layer_shell_v1, 1, 4) orelse 0;
        d.lock_manager = try d.bindRange(p.ext_session_lock_manager_v1, 1, 1) orelse 0;
        // v2 sends names, v3 leaves `done` to wl_output.
        d.output_manager = try d.bindRange(p.zxdg_output_manager_v1, 1, 3) orelse 0;
        d.effects = try d.bindRange(p.ext_background_effect_manager_v1, 1, 1) orelse 0;
        for (d.globals.list[0..d.globals.count]) |g| {
            if (std.mem.eql(u8, g.interface(), p.wl_output.name)) _ = try d.addOutput(g.name, g.version);
        }
        // The outputs' descriptions, the blur capability and the first ping. Outputs described
        // here were there at start: no `output_added` for them.
        var second: Collect = .{ .display = d, .announce = true };
        try c.roundtrip(&second);
        for (d.outputs()) |*o| {
            o.settle();
            o.announced = true;
        }
    }

    /// Closes the connection, which destroys every object on it.
    pub fn deinit(d: *Display) void {
        d.conn.deinit();
    }

    /// Binds the first global of `I` at the newest version up to `most`, or null when there is
    /// none or it is older than `least`.
    pub fn bindRange(d: *Display, comptime I: type, least: u32, most: u32) wl.Error!?u32 {
        const g = d.globals.find(I) orelse return null;
        if (g.version < least) return null;
        return try d.globals.bind(&d.conn, I, most);
    }

    /// The next message, buffered ones first (`wl.Conn.next`).
    pub fn next(d: *Display) wl.Error!?wl.Message {
        return d.conn.next();
    }

    /// Sends what is queued without waiting; `error.WouldBlock` means poll for POLLOUT.
    pub fn flush(d: *Display) wl.Error!void {
        return d.conn.flush();
    }

    /// The outputs known now.
    pub fn outputs(d: *Display) []Output {
        return d.outputs_buf[0..d.output_count];
    }

    /// The output whose `wl_output` is `id`.
    pub fn output(d: *Display, id: u32) ?*Output {
        for (d.outputs()) |*o| if (o.id == id) return o;
        return null;
    }

    /// A number no other call gave: what tells one region sent from another (`Surface.blur_stamp`).
    pub fn stamp(d: *Display) u64 {
        d.stamps += 1;
        return d.stamps;
    }

    /// The output named `name` ("DP-1"), once its name is known.
    pub fn outputNamed(d: *Display, name: []const u8) ?*Output {
        for (d.outputs()) |*o| if (o.name_len > 0 and std.mem.eql(u8, o.name(), name)) return o;
        return null;
    }

    /// A `wl_region` made of `rects` (x, y, w, h in logical surface pixels). The caller hands it to
    /// a request and destroys it; requests copy a region.
    pub fn region(d: *Display, rects: []const [4]i32) wl.Error!u32 {
        return d.regionAt(rects, 0, 0);
    }

    /// `region` with every rectangle moved by (`dx`, `dy`).
    pub fn regionAt(d: *Display, rects: []const [4]i32, dx: i32, dy: i32) wl.Error!u32 {
        const c = &d.conn;
        const id = try p.wl_compositor.create_region(c, d.compositor);
        errdefer p.wl_region.destroy(c, id) catch {};
        for (rects) |r| if (r[2] > 0 and r[3] > 0) try p.wl_region.add(c, id, r[0] +| dx, r[1] +| dy, r[2], r[3]);
        return id;
    }

    /// Takes the display's own messages: registry changes (outputs coming and going), output
    /// descriptions, the blur capability and pings. Null for anything else, and for messages that
    /// need nothing from the app. Pass every message here first, then to each surface: a surface asks
    /// the display about outputs and blur.
    pub fn handle(d: *Display, m: wl.Message) Error!?Event {
        const c = &d.conn;
        if (m.id == d.globals.registry) {
            const event = try m.decode(p.wl_registry);
            _ = try d.globals.handle(m);
            switch (event) {
                .global => |g| if (std.mem.eql(u8, g.interface, p.wl_output.name)) {
                    const o = try d.addOutput(g.name, g.version) orelse return null;
                    // Version 1 never says `done`: it is as described as it will get.
                    if (o.ready) {
                        o.settle();
                        o.announced = true;
                        return .{ .output_added = o.id };
                    }
                    return .{ .output_bound = o.id };
                },
                .global_remove => |g| for (d.outputs(), 0..) |o, i| {
                    if (o.global != g.name) continue;
                    if (o.info != 0) p.zxdg_output_v1.destroy(c, o.info) catch {};
                    if (c.version(o.id) >= 3) p.wl_output.release(c, o.id) catch {};
                    d.outputs_buf[i] = d.outputs_buf[d.output_count - 1];
                    d.output_count -= 1;
                    // An output left out while every slot was taken gets the one just freed. It
                    // comes as `output_added` once described (zui review 2026-12-11, ZUI-08).
                    // A bind that fails (out of ids) must not lose this removal: the waiting
                    // output is tried again at the next one.
                    d.bindWaiting() catch {};
                    // Every output in the list was bound, so it was reported (`output_bound` or
                    // `output_added`), and a lock may already cover it: its removal is reported
                    // too, described or not (zui review 2026-12-09).
                    return .{ .output_removed = o };
                },
            }
            return null;
        }
        if (try m.as(p.xdg_wm_base)) |e| switch (e) {
            .ping => |ping| {
                try p.xdg_wm_base.pong(c, m.id, ping.serial);
                return null;
            },
        };
        if (try m.as(p.ext_background_effect_manager_v1)) |e| switch (e) {
            .capabilities => |cap| {
                const on = cap.flags & p.ext_background_effect_manager_v1.Capability.blur != 0;
                if (on == d.blur) return null;
                d.blur = on;
                return .{ .blur = on };
            },
        };
        if (m.is(p.wl_output)) {
            const o = d.output(m.id) orelse return null;
            switch (try m.decode(p.wl_output)) {
                .geometry => |e| if (!o.has_logical_size) {
                    o.x = e.x;
                    o.y = e.y;
                },
                .mode => |e| if (e.flags & p.wl_output.Mode.current != 0) {
                    o.mode = .{ e.width, e.height };
                    o.refresh = e.refresh;
                },
                .scale => |e| o.scale = e.factor,
                .name => |e| o.setName(e.name),
                .description => {},
                .done => return d.outputDone(o),
            }
            return null;
        }
        if (m.is(p.zxdg_output_v1)) {
            const o = for (d.outputs()) |*o| {
                if (o.info == m.id) break o;
            } else return null;
            switch (try m.decode(p.zxdg_output_v1)) {
                .logical_position => |e| {
                    o.x = e.x;
                    o.y = e.y;
                },
                .logical_size => |e| {
                    o.width = e.width;
                    o.height = e.height;
                    o.has_logical_size = true;
                },
                .name => |e| if (o.name_len == 0) o.setName(e.name),
                .description => {},
                // From v3 the description ends with wl_output.done instead.
                .done => if (c.version(m.id) < 3) return d.outputDone(o),
            }
            return null;
        }
        return null;
    }

    fn outputDone(d: *Display, o: *Output) ?Event {
        _ = d;
        o.settle();
        o.ready = true;
        if (o.announced) return .{ .output_changed = o.id };
        o.announced = true;
        return .{ .output_added = o.id };
    }

    /// Binds the first `wl_output` global not tracked, if any (a slot was freed). Version 1
    /// outputs are skipped: they never say `done`, so they could never be reported.
    fn bindWaiting(d: *Display) Error!void {
        for (d.globals.list[0..d.globals.count]) |g| {
            if (!std.mem.eql(u8, g.interface(), p.wl_output.name) or g.version < 2) continue;
            if (try d.addOutput(g.name, g.version) != null) return;
        }
    }

    /// Binds a `wl_output` global and starts keeping its description. Null when it is known
    /// already or there is no room.
    fn addOutput(d: *Display, global: u32, version: u32) Error!?*Output {
        for (d.outputs()) |o| if (o.global == global) return null;
        if (d.output_count == max_outputs) return null;
        const c = &d.conn;
        const id = try p.wl_registry.bind(c, d.globals.registry, p.wl_output, @min(version, 4), global);
        errdefer if (version >= 3) p.wl_output.release(c, id) catch {};
        const info = if (d.output_manager != 0) try p.zxdg_output_manager_v1.get_xdg_output(c, d.output_manager, id) else 0;
        // Version 1 never says `done`: take it as described at once.
        const ready = version < 2;
        d.outputs_buf[d.output_count] = .{ .global = global, .id = id, .info = info, .ready = ready };
        d.output_count += 1;
        return &d.outputs_buf[d.output_count - 1];
    }
};

/// The setup's roundtrip handler: the registry first; then, with `announce`, the display's own
/// messages. Outputs described during setup count as there at start (no `output_added`).
const Collect = struct {
    display: *Display,
    announce: bool = false,

    pub const HandleError = Error;

    pub fn handle(self: *Collect, m: wl.Message) Error!void {
        if (self.announce) {
            _ = try self.display.handle(m);
        } else if (m.id == self.display.globals.registry) {
            _ = try self.display.globals.handle(m);
        }
    }
};

/// Whether the desktop says that it draws every window's corners and edge.
fn drawsEdges(environ: os.Environ) bool {
    return std.mem.eql(u8, environ.get("ZUI_EDGES") orelse return false, "desktop");
}

test "only a desktop that says so draws the edges" {
    for ([_][*:0]const u8{ "ZUI_EDGES=desktop", "ZUI_EDGES=app", "ZUI_EDGES=", "HOME=/nowhere" }, [_]bool{ true, false, false, false }) |line, yes| {
        const block = [_:null]?[*:0]const u8{line};
        try std.testing.expectEqual(yes, drawsEdges(.{ .block = &block }));
    }
}

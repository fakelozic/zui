//! A toplevel window: `xdg_surface` + `xdg_toplevel`, with server-side decorations where the
//! compositor offers them, a minimum and maximum size, activation tokens, and the configure
//! handshake done fully: `xdg_toplevel.configure` only proposes (size, states, bounds); the
//! `xdg_surface.configure` after it applies the proposal and is acked, and the next commit answers
//! it (tape's `onToplevel`/`onXdgSurface`; lull acked at once and applied nothing).
//!
//! From lull's window (`open`: min and max size, server-side decorations, the activation token,
//! the suspended state for the unseen rule), tape's window (pending size and states applied on the
//! `xdg_surface` configure, clamping to the minimum size, window geometry around a shadow margin,
//! the KWin blur offset) and ryos Settings (a configured size of 0 keeps the current one).
//!
//! **Window and surface.** xdg-shell's sizes (the configure's, `set_min_size`, `set_max_size`)
//! are the *window's*: its window geometry, without any shadow around it (`xdg-shell.xml` 957,
//! 997, 1150). A window with a shadow margin draws a surface bigger by that margin and sends the
//! window's place in it as its geometry. So the configured size is the window's, and the surface
//! is that plus `margin` while the window floats; maximized, full screen or tiled, the window
//! fills the surface. This is what GTK4 does (`gdktoplevel-wayland.c`: the configured size plus
//! the shadow widths). v0.0.1 took the configured size for the surface's, so a window with a
//! margin came out smaller by the margin (zui review 2026-12-11, ZUI-01).
//!
//! **Client-side frame (Mutter).** Without `zxdg_decoration_manager_v1`, or when the compositor
//! picks client-side, `decorations` is `.client` and the app must draw its own title bar and
//! edges. This layer gives the pieces: `margin` for the shadow, `move`, `resize` and `showMenu`. A
//! window with no title bar has its frame already, rounded corners and resize grips included:
//! `Chrome` (chrome.zig).

const std = @import("std");
const os = @import("os");
const wl = @import("wl");
const surface_mod = @import("surface.zig");
const display_mod = @import("display.zig");

const p = wl.protocol;
const Display = display_mod.Display;
const Surface = surface_mod.Surface;
const Event = surface_mod.Event;
const Frame = surface_mod.Frame;

/// What making a toplevel can fail with.
pub const Error = surface_mod.Error || error{
    /// The compositor has no `xdg_wm_base`.
    NoShell,
};

/// Who draws the title bar and edges.
pub const Decorations = enum {
    /// The compositor (KWin, Hyprland with a plugin...).
    server,
    /// The app (Mutter, or a compositor that picked client-side).
    client,
};

/// The window's states, from the last applied configure.
pub const States = struct {
    /// Maximized.
    maximized: bool = false,
    /// Full screen.
    fullscreen: bool = false,
    /// Being resized interactively.
    resizing: bool = false,
    /// Has keyboard focus (drawn as the active window).
    activated: bool = false,
    /// Snapped to an edge or tiled on at least one side: draw no shadow or round corners there.
    tiled: bool = false,
    /// Hidden (minimised, on another workspace): don't draw (xdg-shell v6).
    suspended: bool = false,

    /// Whether the window floats freely (not maximized, full screen or tiled).
    pub fn floating(s: States) bool {
        return !(s.maximized or s.fullscreen or s.tiled);
    }

    /// The states in a configure's `states` array (unknown ones are skipped). The array's
    /// bytes aren't aligned, so each word is read whole.
    pub fn parse(bytes: []const u8) States {
        const S = p.xdg_toplevel.State;
        var states: States = .{};
        var at: usize = 0;
        while (at + 4 <= bytes.len) : (at += 4) {
            switch (std.mem.readInt(u32, bytes[at..][0..4], .little)) {
                S.maximized => states.maximized = true,
                S.fullscreen => states.fullscreen = true,
                S.resizing => states.resizing = true,
                S.activated => states.activated = true,
                S.tiled_left, S.tiled_right, S.tiled_top, S.tiled_bottom => states.tiled = true,
                S.suspended => states.suspended = true,
                else => {},
            }
        }
        return states;
    }
};

/// Room around the window for its shadow, in logical pixels per edge. Used while the window
/// floats; maximized, full screen or tiled it is 0 on every edge.
pub const Margin = struct {
    /// Left of the window.
    left: u32 = 0,
    /// Above the window.
    top: u32 = 0,
    /// Right of the window.
    right: u32 = 0,
    /// Below the window.
    bottom: u32 = 0,

    /// The same on every edge.
    pub fn all(v: u32) Margin {
        return .{ .left = v, .top = v, .right = v, .bottom = v };
    }

    /// Whether every edge is 0.
    pub fn isZero(m: Margin) bool {
        return m.left == 0 and m.top == 0 and m.right == 0 and m.bottom == 0;
    }
};

/// How a toplevel starts.
pub const Options = struct {
    /// The title the task bar shows.
    title: []const u8 = "",
    /// The app id (the `.desktop` file's name without `.desktop`).
    app_id: []const u8 = "",
    /// The window's logical size (without `margin`) until the compositor proposes one, and
    /// whenever it leaves it to us.
    size: [2]u32 = .{ 640, 480 },
    /// The window's smallest logical size (without `margin`), or null.
    min_size: ?[2]u32 = null,
    /// The window's largest logical size (without `margin`), or null. Equal to `min_size`, the
    /// window can't be resized.
    max_size: ?[2]u32 = null,
    /// Room around the window for a shadow, drawn by the app, while the window floats. The
    /// surface is the window plus this. Change it later with `setMargin`.
    margin: Margin = .{},
    /// Who should draw the title bar and edges. The compositor has the last word: read
    /// `decorations` after the first configure.
    decorations: Decorations = .server,
    /// Pixels, buffers and scale.
    surface: surface_mod.Options = .{},
    /// A token that lets this window come to the front; null takes the display's
    /// (`XDG_ACTIVATION_TOKEN`), which only the first window uses.
    activation_token: ?[]const u8 = null,
};

/// A toplevel window. Make it in place with `init` and don't move it.
pub const Toplevel = struct {
    /// The `wl_surface` part: buffers, scale, frames.
    surface: Surface,
    /// The `xdg_surface`.
    xdg_surface: u32 = 0,
    /// The `xdg_toplevel`.
    toplevel: u32 = 0,
    /// The `zxdg_toplevel_decoration_v1`, or 0.
    decoration: u32 = 0,
    /// An activation token being made, or 0.
    token: u32 = 0,
    /// The `zxdg_exported_v2`, or 0 (`exportHandle`).
    exported: u32 = 0,
    handle_buf: [max_handle]u8 = undefined,
    /// Null: not asked for, or on its way.
    handle_len: ?u8 = null,
    /// The states from the last applied configure.
    states: States = .{},
    /// Who draws the frame (what the compositor chose).
    decorations: Decorations = .client,
    /// The largest size the compositor suggests (`configure_bounds`), or null.
    bounds: ?[2]u32 = null,
    /// The window manager's capabilities (`wm_capabilities`): bit `v` is set for each
    /// `xdg_toplevel.WmCapabilities` value `v` it offers; 0 when it didn't say.
    wm_capabilities: u32 = 0,
    /// Room for a shadow around the window while it floats (see `marginNow`).
    margin: Margin = .{},
    /// The window's logical size: the configured one, within the minimum and maximum. The
    /// surface is this plus `marginNow()`.
    window: [2]u32 = .{ 0, 0 },
    /// The window's size when it last floated, for a configure that leaves the size to us
    /// after a maximize or full screen (GTK4 keeps the same).
    floating_size: ?[2]u32 = null,
    /// The size the app picked with `resizeTo`, while a configure on its way could still undo it.
    picked: ?Picked = null,
    /// The window geometry last sent, or null while none ever was (the compositor then uses the
    /// surface's bounds).
    geometry_last: ?[4]i32 = null,
    min_size: ?[2]u32,
    max_size: ?[2]u32,
    default_size: [2]u32,
    pending_size: [2]u32 = .{ 0, 0 },
    pending_states: States = .{},
    /// The compositor asked to close it (it stays open until the app destroys it).
    close_asked: bool = false,

    /// A size the app picked (`resizeTo`), and the sizes a configure already on its way may still
    /// propose instead. Mutter and KWin send one when the window becomes active (2026-12-14), with
    /// the size they last saw: taking it would undo the app's choice before it is ever drawn.
    ///
    /// While the window floats, a proposal of `size`, of a size in `earlier`, or of none (0, ours
    /// to pick) keeps `size`, until `grace_ns` after a frame at `size` was first shown. Any other
    /// proposal, an interactive resize, or another state ends the pick. A pick made while the
    /// window doesn't float (`waiting`) wins over the first floating proposal after it, whatever
    /// that is: the compositor proposes the size the window floated at before.
    pub const Picked = struct {
        /// The size the app picked, within the minimum and maximum.
        size: [2]u32,
        /// Every size the window had since the pick started, oldest first (Basic, then Science,
        /// then Basic again leaves both earlier sizes here). Past `max_earlier` the oldest goes.
        earlier: [max_earlier][2]u32 = @splat(.{ 0, 0 }),
        /// How many of `earlier` are in use.
        earlier_count: usize = 0,
        /// Picked while the window didn't float: the first floating configure takes `size`.
        waiting: bool = false,
        /// When a frame at `size` was first presented (monotonic ns).
        shown: ?u64 = null,

        /// How long after it is first shown the picked size outlasts proposals of an earlier one.
        pub const grace_ns: u64 = std.time.ns_per_s;
        /// How many earlier sizes are kept: each step of a quick run of resizes is one.
        pub const max_earlier = 8;

        /// Adds `s` to `earlier`, once.
        fn remember(pk: *Picked, s: [2]u32) void {
            for (pk.earlier[0..pk.earlier_count]) |e| if (std.meta.eql(e, s)) return;
            if (pk.earlier_count == max_earlier) {
                std.mem.copyForwards([2]u32, pk.earlier[0 .. max_earlier - 1], pk.earlier[1..]);
                pk.earlier_count -= 1;
            }
            pk.earlier[pk.earlier_count] = s;
            pk.earlier_count += 1;
        }

        /// Whether a floating configure's proposal `asked` may have been sent before the
        /// compositor saw `size`: it is `size` or an earlier size, a side of 0 matching any.
        pub fn stale(pk: *const Picked, asked: [2]u32) bool {
            if (fits(asked, pk.size)) return true;
            for (pk.earlier[0..pk.earlier_count]) |e| if (fits(asked, e)) return true;
            return false;
        }

        fn fits(asked: [2]u32, s: [2]u32) bool {
            return (asked[0] == 0 or asked[0] == s[0]) and (asked[1] == 0 or asked[1] == s[1]);
        }

        /// Whether the grace has not run out at `now` (monotonic ns): `size` not yet shown, or
        /// shown less than `grace_ns` ago.
        pub fn fresh(pk: *const Picked, now: u64) bool {
            const at = pk.shown orelse return true;
            return now -| at < grace_ns;
        }
    };

    /// Makes the window and commits it without a buffer; the compositor answers with the first
    /// configure. Nothing shows until the first `present`.
    pub fn init(t: *Toplevel, d: *Display, options: Options) Error!void {
        if (d.wm_base == 0) return error.NoShell;
        t.* = .{
            .surface = undefined,
            .min_size = options.min_size,
            .max_size = options.max_size,
            .default_size = options.size,
            .margin = options.margin,
        };
        try t.surface.init(d, options.surface);
        // The role's objects go before the wl_surface (destroying it first is a protocol error).
        errdefer t.deinit();
        const c = &d.conn;
        const s = t.surface.id;
        t.xdg_surface = try p.xdg_wm_base.get_xdg_surface(c, d.wm_base, s);
        t.toplevel = try p.xdg_surface.get_toplevel(c, t.xdg_surface);
        if (options.title.len > 0) try p.xdg_toplevel.set_title(c, t.toplevel, options.title);
        if (options.app_id.len > 0) try p.xdg_toplevel.set_app_id(c, t.toplevel, options.app_id);
        try t.sendLimits(@splat(.{ 0, 0 }));
        if (d.decorations != 0) {
            t.decoration = try p.zxdg_decoration_manager_v1.get_toplevel_decoration(c, d.decorations, t.toplevel);
            const mode = switch (options.decorations) {
                .server => p.zxdg_toplevel_decoration_v1.Mode.server_side,
                .client => p.zxdg_toplevel_decoration_v1.Mode.client_side,
            };
            try p.zxdg_toplevel_decoration_v1.set_mode(c, t.decoration, mode);
            // Until the compositor says, assume it does what was asked.
            t.decorations = options.decorations;
        }
        // The first commit has no buffer: the compositor answers with the first configure.
        try p.wl_surface.commit(c, s);
        // The token that lets this window come to the front, once.
        const token = options.activation_token orelse d.activation_token;
        if (d.activation != 0) if (token) |text| {
            if (text.len > 0) try p.xdg_activation_v1.activate(c, d.activation, text, s);
            if (options.activation_token == null) d.activation_token = null;
        };
    }

    /// Destroys the window. Its last frame leaves the screen at once.
    pub fn deinit(t: *Toplevel) void {
        const c = &t.surface.display.conn;
        if (t.token != 0) p.xdg_activation_token_v1.destroy(c, t.token) catch {};
        if (t.exported != 0) p.zxdg_exported_v2.destroy(c, t.exported) catch {};
        if (t.decoration != 0) p.zxdg_toplevel_decoration_v1.destroy(c, t.decoration) catch {};
        if (t.toplevel != 0) p.xdg_toplevel.destroy(c, t.toplevel) catch {};
        if (t.xdg_surface != 0) p.xdg_surface.destroy(c, t.xdg_surface) catch {};
        t.token = 0;
        t.exported = 0;
        t.decoration = 0;
        t.toplevel = 0;
        t.xdg_surface = 0;
        t.surface.deinit();
    }

    /// Takes this window's messages. Null for anything else, and for messages that need nothing
    /// from the app.
    pub fn handle(t: *Toplevel, m: wl.Message) Error!?Event {
        const c = &t.surface.display.conn;
        if (m.id == t.toplevel and m.is(p.xdg_toplevel)) {
            switch (try m.decode(p.xdg_toplevel)) {
                .configure => |e| {
                    // A side past `surface.max_side` is a compositor's mistake: taken as 0, which
                    // leaves that side to us (the current size).
                    t.pending_size = .{ proposed(e.width), proposed(e.height) };
                    t.pending_states = States.parse(e.states.bytes);
                },
                .close => {
                    t.close_asked = true;
                    return .close;
                },
                .configure_bounds => |e| t.bounds = if (e.width > 0 and e.height > 0) .{ @intCast(e.width), @intCast(e.height) } else null,
                .wm_capabilities => |e| {
                    t.wm_capabilities = 0;
                    var at: usize = 0;
                    while (at + 4 <= e.capabilities.bytes.len) : (at += 4) {
                        const v = std.mem.readInt(u32, e.capabilities.bytes[at..][0..4], .little);
                        if (v < 32) t.wm_capabilities |= @as(u32, 1) << @intCast(v);
                    }
                },
            }
            return null;
        }
        if (m.id == t.xdg_surface and m.is(p.xdg_surface)) {
            switch (try m.decode(p.xdg_surface)) {
                .configure => |e| {
                    try p.xdg_surface.ack_configure(c, t.xdg_surface, e.serial);
                    const before = t.windowRect();
                    const asked = t.askedSize(t.pending_size, t.pending_states);
                    t.window = t.pick(asked, t.pending_states);
                    t.states = t.pending_states;
                    if (t.states.floating()) t.floating_size = t.window;
                    const s = &t.surface;
                    s.setSuspended(t.states.suspended);
                    // `must_commit` without `paced`: another configure still waits for its frame,
                    // and that one is answered at once.
                    s.paced = s.options.pace_resize and t.states.resizing and !t.states.suspended and (s.paced or !s.must_commit);
                    const outer = t.surfaceSize();
                    t.surface.configure(outer[0], outer[1]);
                    // The window moved within the same surface (maximized at exactly the floating
                    // size with its margin): the shadow goes, so the frame is drawn again and the
                    // new geometry sent with it, never a bare commit.
                    if (!std.meta.eql(before, t.windowRect())) t.surface.damage_all = true;
                    // Nothing visible changed (KWin's configure when the window gains focus): a
                    // bare commit answers it, and no frame is drawn into a second buffer.
                    try t.surface.answer();
                    // The resize is over: what a larger window drew on isn't needed any more.
                    if (!t.states.resizing) t.surface.pool.trim();
                    return .configure;
                },
            }
        }
        if (t.decoration != 0 and m.id == t.decoration and m.is(p.zxdg_toplevel_decoration_v1)) {
            switch (try m.decode(p.zxdg_toplevel_decoration_v1)) {
                .configure => |e| t.decorations = if (e.mode == p.zxdg_toplevel_decoration_v1.Mode.server_side) .server else .client,
            }
            return null;
        }
        if (t.token != 0 and m.id == t.token and m.is(p.xdg_activation_token_v1)) {
            switch (try m.decode(p.xdg_activation_token_v1)) {
                .done => |e| {
                    p.xdg_activation_token_v1.destroy(c, t.token) catch {};
                    t.token = 0;
                    return .{ .token = e.token };
                },
            }
        }
        if (t.exported != 0 and m.id == t.exported and m.is(p.zxdg_exported_v2)) {
            switch (try m.decode(p.zxdg_exported_v2)) {
                .handle => |e| {
                    const n = if (e.handle.len <= t.handle_buf.len) e.handle.len else 0;
                    @memcpy(t.handle_buf[0..n], e.handle[0..n]);
                    t.handle_len = @intCast(n);
                },
            }
            return null;
        }
        return t.surface.handle(m);
    }

    /// Asks for a name of this window that other programs can use, such as the desktop's file window, which then
    /// stays in front of it. It comes with the next messages: see `exportedHandle`. Asked again it does nothing.
    pub fn exportHandle(t: *Toplevel) wl.Error!void {
        const d = t.surface.display;
        if (t.exported != 0 or t.handle_len != null) return;
        if (d.exporter == 0) {
            t.handle_len = 0;
            return;
        }
        t.exported = try p.zxdg_exporter_v2.export_toplevel(&d.conn, d.exporter, t.surface.id);
    }

    /// The name `exportHandle` asked for: null while it is on its way, empty where the compositor gives none.
    /// It is good as long as the window is. Before a portal it is written as `wayland:NAME`.
    pub fn exportedHandle(t: *const Toplevel) ?[]const u8 {
        return t.handle_buf[0 .. t.handle_len orelse return null];
    }

    /// The longest name taken: they are some 40 characters long everywhere.
    pub const max_handle = 128;

    /// A proposed side as the configure gives it: 0 (ours to choose) when it is 0, negative, or
    /// past `surface.max_side`.
    fn proposed(v: i32) u32 {
        if (v <= 0 or v > surface_mod.max_side) return 0;
        return @intCast(v);
    }

    /// The size a configure proposes, `asked`, after the app's own pick (`Picked`) has its say;
    /// ends the pick when its time is over.
    fn askedSize(t: *Toplevel, asked: [2]u32, states: States) [2]u32 {
        const pk = if (t.picked) |*pk| pk else return asked;
        if (!states.floating()) {
            // The compositor's size stands. A pick made while floating is over; one made while
            // not floating waits for the window to float.
            if (!pk.waiting) t.picked = null;
            return asked;
        }
        if (states.resizing) {
            t.picked = null;
            return asked;
        }
        if (pk.waiting) {
            pk.waiting = false;
            if (asked[0] > 0 and asked[1] > 0) pk.remember(asked);
            return pk.size;
        }
        if (pk.fresh(os.sys.monoNs()) and pk.stale(asked)) return pk.size;
        t.picked = null;
        return asked;
    }

    /// The window size to use for a proposal: 0 on an axis leaves it to us (the size it had when
    /// it last floated if it floats again, else the current size, or the starting one). The result
    /// stays within the minimum and maximum, but for a side a maximized or full-screen window is given.
    fn pick(t: *const Toplevel, asked: [2]u32, states: States) [2]u32 {
        // A window that has never floated (it started maximized) floats at its starting size,
        // as GTK4 does, not at the maximized one.
        const ours = if (states.floating()) t.floating_size orelse t.default_size else t.window;
        var out: [2]u32 = undefined;
        for (0..2) |i| {
            var v = if (asked[i] > 0) asked[i] else if (ours[i] > 0) ours[i] else t.default_size[i];
            // A maximized or full-screen window must have the size it is given, whatever it wants.
            if (asked[i] == 0 or !(states.maximized or states.fullscreen)) {
                if (t.max_size) |most| if (most[i] > 0) {
                    v = @min(v, most[i]);
                };
                if (t.min_size) |least| v = @max(v, least[i]);
            }
            out[i] = @max(v, 1);
        }
        return out;
    }

    /// The logical size of the surface: what is drawn, the window and its margin.
    pub fn size(t: *const Toplevel) [2]u32 {
        return t.surface.size;
    }

    /// The window's logical size, without the margin: what the compositor configured.
    pub fn windowSize(t: *const Toplevel) [2]u32 {
        return t.window;
    }

    /// The margin in use now: `margin` while the window floats, else none.
    pub fn marginNow(t: *const Toplevel) Margin {
        return if (t.states.floating()) t.margin else .{};
    }

    /// Where the window is in the surface (x, y, w, h, logical): draw the window there and its
    /// shadow around it. This is the window geometry zui sends.
    pub fn windowRect(t: *const Toplevel) [4]i32 {
        const m = t.marginNow();
        return .{ @intCast(m.left), @intCast(m.top), @intCast(t.window[0]), @intCast(t.window[1]) };
    }

    /// Changes the margin (see `Options.margin`). The surface grows or shrinks around the window
    /// from the next frame, which is drawn whole; the window keeps its size and place.
    pub fn setMargin(t: *Toplevel, m: Margin) void {
        const before = t.windowRect();
        t.margin = m;
        if (t.window[0] == 0) return; // not configured yet: the first configure applies it
        const outer = t.surfaceSize();
        t.surface.resize(outer[0], outer[1]);
        // Same size, other edges (20 left and 0 right for 10 and 10): the window still moved.
        if (!std.meta.eql(before, t.windowRect())) t.surface.damage_all = true;
    }

    fn surfaceSize(t: *const Toplevel) [2]u32 {
        const m = t.marginNow();
        return .{ t.window[0] + m.left + m.right, t.window[1] + m.top + m.bottom };
    }

    /// Whether the window can be seen: not suspended, and frame callbacks arrive.
    pub fn visible(t: *const Toplevel) bool {
        return !t.states.suspended and t.surface.seen;
    }

    /// Whether drawing a frame now would be shown (see `Surface.wantsFrame`). Never while
    /// suspended, unless a configure waits for its answer.
    pub fn wantsFrame(t: *const Toplevel) bool {
        if (t.states.suspended and !t.surface.must_commit) return false;
        return t.surface.wantsFrame();
    }

    /// A buffer to draw the next frame into (see `Surface.begin`).
    pub fn begin(t: *Toplevel) Error!?Frame {
        return t.surface.begin();
    }

    /// Shows a frame from `begin`, with the window geometry if it changed.
    pub fn present(t: *Toplevel, f: *const Frame) Error!void {
        // Not shown, so nothing of it counts as shown.
        if (try t.surface.outdated(f)) return t.surface.present(f);
        try t.sendGeometry();
        try t.surface.present(f);
        t.noteShown();
    }

    /// The same for a frame painted elsewhere (`Surface.show`).
    pub fn show(t: *Toplevel, loan: *const surface_mod.Loan, buffer: u32, room: [2]u32) Error!bool {
        if (!try t.surface.outdated(loan)) try t.sendGeometry();
        if (!try t.surface.show(loan, buffer, room)) return false;
        t.noteShown();
        return true;
    }

    fn noteShown(t: *Toplevel) void {
        if (t.picked) |*pk| if (pk.shown == null and std.meta.eql(pk.size, t.window)) {
            pk.shown = os.sys.monoNs();
        };
    }

    fn sendGeometry(t: *Toplevel) Error!void {
        // No margin ever: nothing to send, and the compositor follows the surface.
        if (t.marginNow().isZero() and t.geometry_last == null) return;
        // Once sent, a geometry stays until it is sent again (xdg-shell `set_window_geometry`), so
        // it is sent again whenever it changes, the whole surface when there is no margin now
        // (zui review 2026-12-09).
        const g = t.windowRect();
        if (t.geometry_last) |last| if (std.meta.eql(last, g)) return;
        try p.xdg_surface.set_window_geometry(&t.surface.display.conn, t.xdg_surface, g[0], g[1], g[2], g[3]);
        t.geometry_last = g;
    }

    /// Asks the compositor to blur behind `rects` (logical surface pixels, null to stop). KWin
    /// (6.8) reads the region from the window geometry's corner, not the surface's as the
    /// protocol says, and cuts it to the window: so on KWin the shadow margin is taken off
    /// (tape's `sendRegions`; lesson 2026-12-06). Applies at the next commit.
    pub fn setBlur(t: *Toplevel, rects: ?[]const [4]i32) Error!void {
        const g = t.windowRect();
        if (!t.surface.display.kwin) return t.surface.setBlur(rects);
        return t.surface.setBlurAt(rects, -g[0], -g[1]);
    }

    /// Sets the title.
    pub fn setTitle(t: *Toplevel, title: []const u8) Error!void {
        try p.xdg_toplevel.set_title(&t.surface.display.conn, t.toplevel, title);
    }

    /// Sets the window's smallest logical size, without the margin (null: none). Applies at the
    /// next commit.
    pub fn setMinSize(t: *Toplevel, min: ?[2]u32) Error!void {
        const before = t.limits();
        t.min_size = min;
        try t.sendLimits(before);
    }

    /// Sets the window's largest logical size, without the margin (null: none). Where it is below the
    /// smallest, the smallest counts. Applies at the next commit.
    pub fn setMaxSize(t: *Toplevel, max: ?[2]u32) Error!void {
        const before = t.limits();
        t.max_size = max;
        try t.sendLimits(before);
    }

    /// The smallest and the largest size as the compositor may hear them: it ends an app whose largest size is
    /// below its smallest.
    fn limits(t: *const Toplevel) [2][2]i32 {
        var out: [2][2]i32 = undefined;
        for (0..2) |i| {
            const least = @min(if (t.min_size) |m| m[i] else 0, surface_mod.max_side);
            const most = @min(if (t.max_size) |m| m[i] else 0, surface_mod.max_side);
            out[0][i] = @intCast(least);
            out[1][i] = @intCast(if (most == 0) 0 else @max(most, least));
        }
        return out;
    }

    fn sendLimits(t: *Toplevel, before: [2][2]i32) Error!void {
        const c = &t.surface.display.conn;
        const now = t.limits();
        if (!std.meta.eql(now[0], before[0])) try p.xdg_toplevel.set_min_size(c, t.toplevel, now[0][0], now[0][1]);
        if (!std.meta.eql(now[1], before[1])) try p.xdg_toplevel.set_max_size(c, t.toplevel, now[1][0], now[1][1]);
    }

    /// Changes the window's logical size on the app's own account, without the margin (a
    /// calculator showing more keys): while it floats, the next frame is drawn whole at `wanted`,
    /// within the minimum and maximum, and the compositor takes the size from that commit, as it
    /// takes GTK4's from `gtk_window_set_default_size` on a window already shown (xdg-shell lets
    /// a floating window pick its size: a configure's is a hint). A configure still on its way
    /// with an earlier size doesn't undo it (`Picked`). Maximized, full screen or tiled, the
    /// compositor's size stands, and `wanted` is the size the window floats at next, whatever
    /// the compositor proposes then. Before the first configure it is the starting size. True
    /// when the window changes size now.
    pub fn resizeTo(t: *Toplevel, wanted: [2]u32) bool {
        var want = wanted;
        for (0..2) |i| {
            if (t.max_size) |most| if (most[i] > 0) {
                want[i] = @min(want[i], most[i]);
            };
            if (t.min_size) |least| want[i] = @max(want[i], least[i]);
            want[i] = std.math.clamp(want[i], 1, surface_mod.max_side);
        }
        const floats = t.states.floating();
        // The size the window floats at now, or would float at next.
        const was = if (floats) t.window else t.floating_size orelse t.default_size;
        t.floating_size = want;
        if (t.window[0] == 0) {
            t.default_size = want;
            return false;
        }
        if (floats and std.meta.eql(want, t.window)) return false;
        if (t.picked == null) t.picked = .{ .size = want };
        const pk = &t.picked.?;
        pk.remember(was);
        pk.size = want;
        pk.waiting = !floats;
        pk.shown = null;
        if (!floats) return false;
        t.window = want;
        const outer = t.surfaceSize();
        t.surface.resize(outer[0], outer[1]);
        t.surface.damage_all = true;
        return true;
    }

    /// Asks to maximize (true) or restore (false). The answer is a configure.
    pub fn setMaximized(t: *Toplevel, on: bool) Error!void {
        const c = &t.surface.display.conn;
        if (on) try p.xdg_toplevel.set_maximized(c, t.toplevel) else try p.xdg_toplevel.unset_maximized(c, t.toplevel);
    }

    /// Asks for full screen (on the compositor's choice of output) or back.
    pub fn setFullscreen(t: *Toplevel, on: bool) Error!void {
        const c = &t.surface.display.conn;
        if (on) try p.xdg_toplevel.set_fullscreen(c, t.toplevel, 0) else try p.xdg_toplevel.unset_fullscreen(c, t.toplevel);
    }

    /// Asks to be minimised.
    pub fn minimize(t: *Toplevel) Error!void {
        try p.xdg_toplevel.set_minimized(&t.surface.display.conn, t.toplevel);
    }

    /// Starts an interactive move, after a press with this `serial` on `seat` (a client-side
    /// title bar).
    pub fn move(t: *Toplevel, seat: u32, serial: u32) Error!void {
        try p.xdg_toplevel.move(&t.surface.display.conn, t.toplevel, seat, serial);
    }

    /// Starts an interactive resize from `edges` (`xdg_toplevel.ResizeEdge`), after a press.
    pub fn resize(t: *Toplevel, seat: u32, serial: u32, edges: u32) Error!void {
        try p.xdg_toplevel.resize(&t.surface.display.conn, t.toplevel, seat, serial, edges);
    }

    /// Shows the window menu at (x, y) in the window geometry, after a press.
    pub fn showMenu(t: *Toplevel, seat: u32, serial: u32, x: i32, y: i32) Error!void {
        try p.xdg_toplevel.show_window_menu(&t.surface.display.conn, t.toplevel, seat, serial, x, y);
    }

    /// Asks for an activation token for another window or app (to start one and let it come to
    /// the front). Pass the serial and seat of the input that asked for it, when there was one.
    /// The token arrives as `Event.token`. One at a time: a new request replaces an unfinished one.
    pub fn requestToken(t: *Toplevel, input: ?struct { serial: u32, seat: u32 }, app_id: ?[]const u8) Error!void {
        const d = t.surface.display;
        if (d.activation == 0) return;
        const c = &d.conn;
        // Cleared at once, so a failure below can't leave a destroyed id to destroy again (zui
        // review 2026-12-09).
        if (t.token != 0) p.xdg_activation_token_v1.destroy(c, t.token) catch {};
        t.token = 0;
        t.token = try p.xdg_activation_v1.get_activation_token(c, d.activation);
        if (input) |i| try p.xdg_activation_token_v1.set_serial(c, t.token, i.serial, i.seat);
        if (app_id) |id| try p.xdg_activation_token_v1.set_app_id(c, t.token, id);
        try p.xdg_activation_token_v1.set_surface(c, t.token, t.surface.id);
        try p.xdg_activation_token_v1.commit(c, t.token);
    }

    /// Asks the compositor to bring this window to the front with a token from elsewhere.
    pub fn activate(t: *Toplevel, token: []const u8) Error!void {
        const d = t.surface.display;
        if (d.activation == 0) return;
        try p.xdg_activation_v1.activate(&d.conn, d.activation, token, t.surface.id);
    }
};

test "states come from an unaligned array, unknown values skipped" {
    const S = p.xdg_toplevel.State;
    var bytes: [1 + 4 * 4]u8 = undefined;
    const words = [_]u32{ S.activated, 99, S.tiled_left, S.suspended };
    for (words, 0..) |w, i| std.mem.writeInt(u32, bytes[1 + i * 4 ..][0..4], w, .little);
    const states = States.parse(bytes[1..]);
    try std.testing.expect(states.activated and states.tiled and states.suspended);
    try std.testing.expect(!states.maximized and !states.fullscreen and !states.resizing);
    try std.testing.expect(!states.floating());
    // A trailing part-word is ignored.
    try std.testing.expect(!States.parse(&.{ 1, 0 }).maximized);
    try std.testing.expect((States{}).floating());
}

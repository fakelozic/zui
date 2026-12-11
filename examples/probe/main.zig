//! probe: a smoke test of zui's surfaces on a real compositor. It prints what the compositor
//! offers, then opens a window, a bar on every output (layer shell) and a catcher, and waits up to
//! five seconds for each one to be configured, drawn, and shown (its frame callback came back).
//! It exits 1 if a surface the compositor offers was not configured and drawn, 0 otherwise.
//! "Shown" is reported but not required: virtual KWin (`kwin_wayland --virtual`) doesn't
//! composite, so it sends no frame callbacks at all (lull's testing notes; es2gears gets no
//! frames there either).
//!
//! Run it inside a session, or next to a private headless compositor:
//! `examples/sandbox.sh kwin .zig-cache/sandbox-kwin /zui/zig-out/bin/probe`.
//! The session lock is not tried: it would lock the session it runs in.

const std = @import("std");
const zui = @import("zui");

const surface = zui.surface;
const wl = zui.wl;
const draw = zui.draw;

/// How long everything may take.
const timeout_ns = 5 * std.time.ns_per_s;

/// What has happened to one surface so far.
const Seen = struct {
    configured: bool = false,
    drawn: bool = false,
    shown: bool = false,
};

/// The surfaces under test and what each has done.
const Probe = struct {
    display: *surface.Display,
    window: surface.Toplevel = undefined,
    window_seen: Seen = .{},
    bars: surface.layer.Set = undefined,
    bars_on: bool = false,
    bars_seen: [surface.display.max_outputs]Seen = @splat(.{}),
    catcher: surface.Catcher = undefined,
    catcher_on: bool = false,
    catcher_seen: Seen = .{},
    closed: bool = false,

    /// For `roundtrip`, which passes on the messages it reads.
    pub const HandleError = anyerror;

    /// Every message: the display's, then each surface's.
    pub fn handle(app: *Probe, m: wl.Message) HandleError!void {
        if (try app.display.handle(m)) |event| {
            if (app.bars_on) _ = try app.bars.displayEvent(event);
        }
        if (try app.window.handle(m)) |event| note(&app.window_seen, event);
        if (app.bars_on) if (try app.bars.handle(m)) |e| note(&app.bars_seen[e.slot], e.event);
        if (app.catcher_on) if (try app.catcher.handle(m)) |event| note(&app.catcher_seen, event);
    }

    fn note(seen: *Seen, event: surface.surface.Event) void {
        switch (event) {
            .configure => seen.configured = true,
            .frame => if (seen.drawn) {
                seen.shown = true;
            },
            .close, .closed => std.debug.print("  a surface was closed by the compositor\n", .{}),
            else => {},
        }
    }

    /// Draws what wants a frame, and stops once everything was shown.
    pub fn update(app: *Probe, loop: *surface.Loop) !void {
        if (app.window.wantsFrame()) if (try app.window.begin()) |frame| {
            fill(&frame, .hex(0x2a6fdb));
            try app.window.present(&frame);
            app.window_seen.drawn = true;
        };
        if (app.bars_on) for (0..app.bars.slots.len) |i| {
            const bar = app.bars.get(i) orelse continue;
            if (!bar.wantsFrame()) continue;
            const frame = try bar.begin() orelse continue;
            fill(&frame, .hex(0x15171c));
            try bar.present(&frame);
            app.bars_seen[i].drawn = true;
        };
        if (app.catcher_on and app.catcher.wantsCommit()) {
            try app.catcher.present();
            // A catcher asks for no frame callback: committed is as far as it goes.
            app.catcher_seen.drawn = true;
            app.catcher_seen.shown = true;
        }
        if (app.done()) loop.stop();
    }

    fn done(app: *const Probe) bool {
        if (!app.window_seen.shown) return false;
        if (app.bars_on) for (0..app.bars.slots.len) |i| {
            if (app.bars.used[i] and !app.bars_seen[i].shown) return false;
        };
        return !app.catcher_on or app.catcher_seen.shown;
    }
};

fn fill(frame: *const surface.Frame, color: draw.Color) void {
    var canvas = frame.canvas();
    for (frame.redraw.items()) |dirty| {
        canvas.clip = dirty;
        canvas.clear(dirty, color);
    }
}

/// The version zui bound a global at (the lower of the compositor's and zui's), or 0 when the
/// compositor doesn't offer it.
fn ver(d: *const surface.Display, id: u32) u32 {
    return if (id != 0) d.conn.version(id) else 0;
}

/// Prints what the compositor offers, runs the surfaces, and says how each one did.
pub fn main(init: std.process.Init.Minimal) !u8 {
    var display: surface.Display = undefined;
    try display.init(.of(init.environ));
    defer display.deinit();
    const d = &display;
    std.debug.print("globals, the version bound (0: not offered): layer-shell {d}, session-lock {d}, xdg-decoration {d}, viewporter {d}, fractional-scale {d}, background-effect {d} (blurs: {}), xdg-output {d}, kwin {}\n", .{
        ver(d, d.layer_shell), ver(d, d.lock_manager), ver(d, d.decorations),    ver(d, d.viewporter), ver(d, d.fractional),
        ver(d, d.effects),     d.blur,                 ver(d, d.output_manager), d.kwin,
    });
    for (d.outputs()) |*o| std.debug.print("output {s}: {}x{} logical at {},{}; mode {}x{}; scale {}\n", .{ o.name(), o.width, o.height, o.x, o.y, o.mode[0], o.mode[1], o.scale });

    var app: Probe = .{ .display = d };
    try app.window.init(d, .{ .title = "zui probe", .app_id = "org.zui.probe", .size = .{ 240, 120 } });
    defer app.window.deinit();
    if (d.layer_shell != 0) {
        try app.bars.init(d, .{ .namespace = "zui-probe", .size = .{ 0, 32 }, .anchor = .{ .top = true, .left = true, .right = true }, .exclusive_zone = 32 }, null);
        app.bars_on = true;
        try app.catcher.init(d, .{ .namespace = "zui-probe-catcher", .output = if (d.outputs().len > 0) d.outputs()[0].id else 0, .region = &.{.{ 0, 0, 100, 40 }} });
        app.catcher_on = true;
    }
    defer if (app.bars_on) app.bars.deinit();
    defer if (app.catcher_on) app.catcher.deinit();

    var loop = surface.Loop.init(&d.conn);
    const deadline = zui.os.sys.monoNs() + timeout_ns;
    while (!app.done()) {
        try loop.dispatch(&app);
        try app.update(&loop);
        if (app.done()) break;
        if (zui.os.sys.monoNs() >= deadline) break;
        loop.wakeAt(deadline);
        try loop.wait();
    }

    // A protocol error comes after the request that caused it: wait for the compositor to have
    // read everything, so a refused request ends the probe here with an error.
    try d.conn.roundtrip(&app);
    std.debug.print("no protocol error: the compositor answered a roundtrip after the last commit\n", .{});

    var ok = true;
    const w = app.window.size();
    std.debug.print("toplevel: configured {}, drawn {}, shown {}; size {}x{}; decorations {s}\n", .{ app.window_seen.configured, app.window_seen.drawn, app.window_seen.shown, w[0], w[1], @tagName(app.window.decorations) });
    ok = ok and app.window_seen.configured and app.window_seen.drawn;
    if (app.bars_on) {
        for (0..app.bars.slots.len) |i| {
            const bar = app.bars.get(i) orelse continue;
            const s = app.bars_seen[i];
            const size = bar.size();
            std.debug.print("layer bar on output {}: configured {}, drawn {}, shown {}; size {}x{}\n", .{ bar.output, s.configured, s.drawn, s.shown, size[0], size[1] });
            ok = ok and s.configured and s.drawn;
        }
        const c = app.catcher_seen;
        const size = app.catcher.layer.size();
        std.debug.print("catcher: configured {}, committed {}; size {}x{}; own viewport {}\n", .{ c.configured, c.drawn, size[0], size[1], app.catcher.viewport != 0 });
        ok = ok and c.configured and c.drawn;
    } else std.debug.print("layer shell: not offered, not tried\n", .{});
    std.debug.print("session lock: not tried (it would lock the session the probe runs in)\n", .{});
    std.debug.print("{s}\n", .{if (ok) "probe passed" else "probe FAILED"});
    return if (ok) 0 else 1;
}

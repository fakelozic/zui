//! The surface layer's tests against the scripted compositor (testing.zig): the configure
//! handshake (also with the first configure buffered behind a roundtrip), scale changes, frame
//! callbacks late or missing, buffer release order and buffer age, outputs coming and going,
//! decorations, sizes, activation, blur, and `Loop`.

const std = @import("std");
const os = @import("os");
const wl = @import("wl");
const draw = @import("draw");
const root = @import("root.zig");

const p = wl.protocol;
const testing = std.testing;
const Compositor = root.testing.Compositor;
const Display = root.Display;
const Toplevel = root.Toplevel;
const Event = root.Event;
const Loop = root.Loop;

/// A scripted compositor and a display connected to it. Set `comp`'s fields, then `start`.
const Harness = struct {
    comp: Compositor = .{},
    display: Display = undefined,
    started: bool = false,

    fn start(h: *Harness) !void {
        const conn = try h.comp.start();
        h.display.initConn(conn) catch |err| {
            h.comp.join() catch {};
            return err;
        };
        h.started = true;
    }

    /// Closes the client end, waits for the fake, and fails on anything the fake saw wrong.
    fn finish(h: *Harness) !void {
        if (!h.started) return;
        h.started = false;
        h.display.deinit();
        try h.comp.join();
        try h.expectNoProblems();
    }

    fn expectNoProblems(h: *Harness) !void {
        for (0..@min(h.comp.problem_count, h.comp.problems.len)) |i| std.debug.print("compositor: {s}\n", .{h.comp.problem(i)});
        try testing.expectEqual(@as(usize, 0), h.comp.problem_count);
    }

    fn sync(h: *Harness) !void {
        try h.comp.sync(&h.display.conn);
    }

    fn send(h: *Harness, comptime what: anytype, args: anytype) !void {
        try h.comp.send(&h.display.conn, what, args);
    }

    /// Waits until the fake has answered everything, then hands every message to the display and
    /// to `target.handle` (a surface or role), collecting what they return.
    fn pump(h: *Harness, target: anytype) !Events {
        try h.sync();
        var out: Events = .{};
        while (try h.display.next()) |m| {
            if (try h.display.handle(m)) |e| out.addDisplay(e);
            if (@TypeOf(target) != void) if (try target.handle(m)) |e| out.add(e);
        }
        return out;
    }
};

const Events = struct {
    list: [16]Event = undefined,
    len: usize = 0,
    display: [8]root.display.Event = undefined,
    display_len: usize = 0,

    fn add(e: *Events, ev: Event) void {
        if (e.len < e.list.len) e.list[e.len] = ev;
        e.len += 1;
    }

    fn addDisplay(e: *Events, ev: root.display.Event) void {
        if (e.display_len < e.display.len) e.display[e.display_len] = ev;
        e.display_len += 1;
    }

    fn count(e: *const Events, tag: std.meta.Tag(Event)) usize {
        var n: usize = 0;
        for (e.list[0..@min(e.len, e.list.len)]) |ev| if (ev == tag) {
            n += 1;
        };
        return n;
    }

    fn find(e: *const Events, tag: std.meta.Tag(Event)) ?Event {
        for (e.list[0..@min(e.len, e.list.len)]) |ev| if (ev == tag) return ev;
        return null;
    }
};

/// Draws a frame filled with `color` and shows it. Returns the frame it drew.
fn drawFrame(t: *Toplevel, color: u32) !root.Frame {
    const f = (try t.begin()) orelse return error.NoFrame;
    @memset(f.pixels, color);
    try t.present(&f);
    return f;
}

/// Makes requests fail once `room` more bytes are queued: the connection's socket is swapped for
/// one whose peer is gone, and its send buffer is filled to leave `room` bytes, so the request that
/// doesn't fit flushes into the dead socket (`error.Closed`). `heal` puts the socket back and drops
/// what was queued meanwhile; the compositor never sees any of it. Use it after a `sync`.
const Broken = struct {
    conn: *wl.Conn,
    fd: os.sys.fd_t,

    fn init(c: *wl.Conn, room: usize) !Broken {
        if (c.out_len != 0) return error.NotFlushed;
        const pair = try os.sys.socketPair();
        os.sys.close(pair[1]);
        const b: Broken = .{ .conn = c, .fd = c.fd };
        c.fd = pair[0];
        c.out_len = c.out.len - room;
        return b;
    }

    fn heal(b: Broken) void {
        os.sys.close(b.conn.fd);
        b.conn.fd = b.fd;
        b.conn.out_len = 0;
    }
};

// ---- Display ----

test "the display binds what the compositor offers and learns the outputs" {
    var h: Harness = .{};
    h.comp.outputs[0] = .{ .name = "DP-1", .size = .{ 1280, 720 }, .scale = 2 };
    try h.start();
    defer h.finish() catch {};
    const d = &h.display;
    try testing.expect(d.compositor != 0 and d.shm != 0 and d.wm_base != 0);
    try testing.expect(d.decorations != 0 and d.activation != 0 and d.viewporter != 0 and d.fractional != 0);
    try testing.expect(d.layer_shell != 0 and d.lock_manager != 0 and d.output_manager != 0 and d.effects != 0);
    try testing.expect(d.blur);
    try testing.expect(!d.kwin);
    try testing.expectEqual(@as(usize, 1), d.outputs().len);
    const o = d.outputNamed("DP-1") orelse return error.NoOutput;
    try testing.expectEqualStrings("DP-1", o.name());
    try testing.expectEqual(@as(i32, 2), o.scale);
    try testing.expectEqual([2]i32{ 2560, 1440 }, o.mode);
    try testing.expectEqual(@as(i32, 1280), o.width);
    try testing.expectEqual(@as(i32, 720), o.height);
    try testing.expect(o.ready and o.announced);
    try testing.expectEqual(o, d.output(o.id).?);
    try testing.expect(d.outputNamed("HDMI-9") == null);
    try testing.expect(d.output(9999) == null);
    // The first ping was answered during setup.
    _ = try h.pump({});
    try testing.expectEqual(@as(u32, 1), h.comp.fake.pongs);
    try testing.expectEqual(@as(u32, 0), h.comp.fake.bad_pongs);
    try d.flush();
    try h.finish();
}

test "a compositor without wl_shm is refused, and one without the extras still works" {
    {
        var h: Harness = .{};
        // Offer only an output: no compositor, no shm.
        var fake: wl.testing.Fake = .{ .globals = &.{.{ .interface = &p.wl_output.interface, .version = 4 }} };
        const conn = try fake.start();
        try testing.expectError(error.Missing, h.display.initConn(conn));
        try fake.join();
    }
    var h: Harness = .{};
    h.comp.offer_fractional = false;
    h.comp.offer_decorations = false;
    h.comp.blur = false;
    h.comp.kwin = true;
    try h.start();
    defer h.finish() catch {};
    try testing.expect(h.display.viewporter == 0 and h.display.fractional == 0 and h.display.decorations == 0);
    try testing.expect(!h.display.blur);
    try testing.expect(h.display.kwin);
    try h.finish();
}

test "outputs plugged in and pulled out are reported once each" {
    var h: Harness = .{};
    try h.start();
    defer h.finish() catch {};
    var ev = try h.pump({});
    try testing.expectEqual(@as(usize, 0), ev.display_len);

    try h.send(Compositor.addOutput, .{root.testing.OutputSpec{ .name = "HDMI-A-1", .size = .{ 1024, 768 } }});
    // The global comes first and the display binds it (`output_bound`, for a lock to cover it at
    // once); the description answers the bind (`output_added`).
    ev = try h.pump({});
    try testing.expectEqual(@as(usize, 1), ev.display_len);
    const bound = ev.display[0].output_bound;
    ev = try h.pump({});
    try testing.expectEqual(@as(usize, 1), ev.display_len);
    const added = ev.display[0].output_added;
    try testing.expectEqual(bound, added);
    const o = h.display.output(added) orelse return error.NoOutput;
    try testing.expectEqualStrings("HDMI-A-1", o.name());
    try testing.expectEqual(@as(i32, 1024), o.width);
    try testing.expectEqual(@as(usize, 2), h.display.outputs().len);

    try h.send(Compositor.removeOutput, .{@as(usize, 1)});
    ev = try h.pump({});
    try testing.expectEqual(@as(usize, 1), ev.display_len);
    try testing.expectEqualStrings("HDMI-A-1", ev.display[0].output_removed.name());
    try testing.expectEqual(@as(usize, 1), h.display.outputs().len);
    try testing.expect(h.display.outputNamed("HDMI-A-1") == null);
    // Nothing more follows either change.
    ev = try h.pump({});
    try testing.expectEqual(@as(usize, 0), ev.display_len);
    try h.finish();
}

test "an output past the most kept is taken on once a tracked one goes" {
    var h: Harness = .{};
    const n = root.display.max_outputs + 1;
    for (h.comp.outputs[0..n], 0..) |*o, i| o.* = .{ .name = if (i == n - 1) "LAST" else "OUT", .scale = 1 };
    h.comp.output_count = n;
    try h.start();
    defer h.finish() catch {};
    try testing.expectEqual(@as(usize, root.display.max_outputs), h.display.outputs().len);
    try testing.expect(h.display.outputNamed("LAST") == null);
    // One goes: the one left out is bound in its place and described (zui review 2026-12-11,
    // ZUI-08).
    try h.send(Compositor.removeOutput, .{@as(usize, 0)});
    var ev = try h.pump({});
    try testing.expectEqual(@as(usize, 1), ev.display_len);
    _ = ev.display[0].output_removed;
    ev = try h.pump({});
    try testing.expectEqual(@as(usize, 1), ev.display_len);
    const added = ev.display[0].output_added;
    try testing.expectEqualStrings("LAST", (h.display.output(added) orelse return error.NoOutput).name());
    try testing.expectEqual(@as(usize, root.display.max_outputs), h.display.outputs().len);
    try h.finish();
}

test "an output going is reported even when the waiting one can't be bound" {
    var h: Harness = .{};
    const n = root.display.max_outputs + 1;
    for (h.comp.outputs[0..n], 0..) |*o, i| o.* = .{ .name = if (i == n - 1) "LAST" else "OUT", .scale = 1 };
    h.comp.output_count = n;
    try h.start();
    defer h.finish() catch {};
    // Every object id taken: binding the waiting output fails.
    while (h.display.conn.create(&wl.protocol.wl_callback.interface, 1)) |_| {} else |_| {}
    try h.send(Compositor.removeOutput, .{@as(usize, 0)});
    const ev = try h.pump({});
    try testing.expectEqual(@as(usize, 1), ev.display_len);
    _ = ev.display[0].output_removed;
    try testing.expectEqual(@as(usize, root.display.max_outputs - 1), h.display.outputs().len);
}

test "a region skips empty rectangles" {
    var h: Harness = .{};
    try h.start();
    defer h.finish() catch {};
    var t: Toplevel = undefined;
    try t.init(&h.display, .{});
    defer t.deinit();
    try t.surface.setInputRegion(&.{ .{ 0, 0, 10, 10 }, .{ 5, 5, 0, 3 }, .{ 20, 20, 5, 5 } });
    try t.surface.commit(false);
    try h.sync();
    const s = h.comp.surface(t.surface.id).?;
    try testing.expectEqual(@as(i32, 2), s.input_rects);
    try testing.expectEqual([4]i32{ 0, 0, 25, 25 }, s.input_bounds);
    // An empty list: nothing takes input (lull's glass). Null: the whole surface again.
    try t.surface.setInputRegion(&.{});
    try t.surface.commit(false);
    try h.sync();
    try testing.expectEqual(@as(i32, 0), h.comp.surface(t.surface.id).?.input_rects);
    try t.surface.setInputRegion(null);
    try t.surface.setOpaqueRegion(&.{.{ 0, 0, 4, 4 }});
    try t.surface.setOpaqueRegion(null);
    try t.surface.commit(false);
    try h.sync();
    try testing.expectEqual(@as(i32, -1), h.comp.surface(t.surface.id).?.input_rects);
    t.deinit();
    t = undefined;
    try t.init(&h.display, .{});
    try h.finish();
}

// ---- Toplevel: the configure handshake ----

test "a toplevel is configured, acked, drawn and shown" {
    var h: Harness = .{};
    try h.start();
    defer h.finish() catch {};
    var t: Toplevel = undefined;
    try t.init(&h.display, .{ .title = "hello", .app_id = "zui.hello", .size = .{ 320, 200 } });
    defer t.deinit();
    try testing.expect(!t.wantsFrame());
    try testing.expect(try t.begin() == null);

    var ev = try h.pump(&t);
    try testing.expectEqual(@as(usize, 1), ev.count(.configure));
    // The compositor left the size to us: the starting one.
    try testing.expectEqual([2]u32{ 320, 200 }, t.size());
    try testing.expectEqual(root.toplevel.Decorations.server, t.decorations);
    try h.sync(); // the ack was only queued: let the compositor read it
    const s = h.comp.surface(t.surface.id).?;
    try testing.expect(s.sent_serial != 0);
    try testing.expectEqual(s.sent_serial, s.acked_serial);
    try testing.expect(t.wantsFrame());

    const f = try drawFrame(&t, 0xff336699);
    try testing.expectEqual(@as(u32, 320), f.width);
    try testing.expectEqual(@as(usize, 1), f.redraw.len);
    try testing.expectEqual(@as(u64, 320 * 200), f.redraw.area());
    try testing.expect(!t.wantsFrame());
    try h.sync();
    try testing.expectEqual([2]i32{ 320, 200 }, h.comp.bufferSize(t.surface.id).?);
    try testing.expectEqual(@as(?u32, 0x336699), if (h.comp.pixel(t.surface.id, 10, 10)) |px| px & 0xffffff else null);
    try testing.expectEqual(@as(u32, 1), h.comp.surface(t.surface.id).?.damage_count);
    try testing.expectEqual([4]i32{ 0, 0, 320, 200 }, h.comp.surface(t.surface.id).?.damage_bounds);

    // The frame callback comes; nothing changed, so no frame is wanted.
    ev = try h.pump(&t);
    try testing.expectEqual(@as(usize, 1), ev.count(.frame));
    try testing.expect(!t.wantsFrame());

    // A small change damages only itself.
    t.surface.damageRect(.{ .x0 = 10, .y0 = 20, .x1 = 30, .y1 = 25 });
    try testing.expect(t.wantsFrame());
    _ = try drawFrame(&t, 0xff000000);
    try h.sync();
    const after = h.comp.surface(t.surface.id).?;
    try testing.expectEqual(@as(u32, 1), after.damage_count);
    try testing.expectEqual([4]i32{ 10, 20, 30, 25 }, after.damage_bounds);
    try testing.expectEqual(@as(u32, 2), after.buffer_commits);
    try h.finish();
}

test "the first configure buffered behind a roundtrip is handed out, and the loop doesn't sleep on it" {
    var h: Harness = .{};
    h.comp.configure_after_sync = true;
    try h.start();
    defer h.finish() catch {};
    var t: Toplevel = undefined;
    try t.init(&h.display, .{});
    defer t.deinit();
    // The app does a roundtrip of its own (as lull's glass does after making its surfaces): the
    // configure arrives in the same read as the `done`, and stays in the buffer.
    const Ignore = struct {
        pub const HandleError = error{};
        pub fn handle(_: *@This(), _: wl.Message) error{}!void {}
    };
    var ignore: Ignore = .{};
    try h.display.conn.roundtrip(&ignore);
    try testing.expect(h.display.conn.pending());

    var loop = Loop.init(&h.display.conn);
    // `wait` must not sleep with a whole message buffered: the socket is quiet.
    try loop.wait();
    try testing.expectEqual(@as(u64, 0), loop.sleeps);
    const App = struct {
        t: *Toplevel,
        configured: bool = false,
        pub fn handle(a: *@This(), m: wl.Message) !void {
            if (try a.t.handle(m)) |e| if (e == .configure) {
                a.configured = true;
            };
        }
    };
    var app: App = .{ .t = &t };
    try loop.dispatch(&app);
    try testing.expect(app.configured);
    try testing.expect(t.wantsFrame());
    _ = try drawFrame(&t, 0xffffffff);
    try h.sync();
    try testing.expectEqual(@as(u32, 1), h.comp.surface(t.surface.id).?.buffer_commits);
    try h.finish();
}

test "a resize proposal is clamped to the minimum and maximum, and damages everything" {
    var h: Harness = .{};
    try h.start();
    defer h.finish() catch {};
    var t: Toplevel = undefined;
    try t.init(&h.display, .{ .size = .{ 400, 300 }, .min_size = .{ 200, 150 }, .max_size = .{ 800, 600 } });
    defer t.deinit();
    _ = try h.pump(&t);
    const id = t.surface.id;
    try testing.expectEqual([2]i32{ 200, 150 }, h.comp.surface(id).?.min_size);
    try testing.expectEqual([2]i32{ 800, 600 }, h.comp.surface(id).?.max_size);
    _ = try drawFrame(&t, 0xff111111);

    try h.send(Compositor.configureToplevel, .{ id, 100, 1000 });
    var ev = try h.pump(&t);
    try testing.expectEqual(@as(usize, 1), ev.count(.configure));
    try testing.expectEqual([2]u32{ 200, 600 }, t.size());
    // A configure is answered at once, frame callback or not.
    try testing.expect(t.wantsFrame());
    const f = try drawFrame(&t, 0xff222222);
    try testing.expectEqual(@as(u64, 200 * 600), f.redraw.area());
    try h.sync();
    try testing.expectEqual([2]i32{ 200, 600 }, h.comp.bufferSize(id).?);
    try testing.expectEqual([4]i32{ 0, 0, 200, 600 }, h.comp.surface(id).?.damage_bounds);

    // 0 keeps the current size; the limits can change.
    try t.setMinSize(null);
    try t.setMaxSize(null);
    try h.send(Compositor.configureToplevel, .{ id, 0, 0 });
    ev = try h.pump(&t);
    try testing.expectEqual([2]u32{ 200, 600 }, t.size());
    try h.send(Compositor.configureToplevel, .{ id, 50, 40 });
    ev = try h.pump(&t);
    try testing.expectEqual([2]u32{ 50, 40 }, t.size());
    try testing.expectEqual([2]i32{ 0, 0 }, h.comp.surface(id).?.min_size);
    try h.finish();
}

test "states, bounds, close and decorations come through" {
    var h: Harness = .{};
    h.comp.decoration_mode = p.zxdg_toplevel_decoration_v1.Mode.client_side;
    h.comp.states = .{ p.xdg_toplevel.State.activated, p.xdg_toplevel.State.maximized, 0, 0 };
    h.comp.state_count = 2;
    try h.start();
    defer h.finish() catch {};
    var t: Toplevel = undefined;
    try t.init(&h.display, .{ .decorations = .server });
    defer t.deinit();
    _ = try h.pump(&t);
    try testing.expectEqual(root.toplevel.Decorations.client, t.decorations);
    try testing.expect(t.states.activated and t.states.maximized and !t.states.floating());
    try testing.expect(t.visible());

    // Suspended (on another workspace): no frames, unless a configure waits for its answer.
    h.comp.states = .{ p.xdg_toplevel.State.suspended, 0, 0, 0 };
    h.comp.state_count = 1;
    try h.send(Compositor.configureToplevel, .{ t.surface.id, 0, 0 });
    _ = try h.pump(&t);
    try testing.expect(t.states.suspended and !t.visible());
    try testing.expect(t.wantsFrame());
    _ = try drawFrame(&t, 0xff000000);
    t.surface.damageAll();
    _ = try h.pump(&t);
    try testing.expect(!t.wantsFrame());

    try h.send(Compositor.askClose, .{});
    const ev = try h.pump(&t);
    try testing.expectEqual(@as(usize, 1), ev.count(.close));
    try testing.expect(t.close_asked);
    try h.finish();
}

test "without the decoration manager the window draws its own frame" {
    var h: Harness = .{};
    h.comp.offer_decorations = false;
    try h.start();
    defer h.finish() catch {};
    var t: Toplevel = undefined;
    try t.init(&h.display, .{ .decorations = .server });
    defer t.deinit();
    _ = try h.pump(&t);
    try testing.expectEqual(root.toplevel.Decorations.client, t.decorations);
    try testing.expectEqual(@as(u32, 0), t.decoration);
    // The calls a client-side frame makes reach the compositor (a bad serial is its problem).
    try t.setTitle("other");
    try t.setMaximized(true);
    try t.setMaximized(false);
    try t.setFullscreen(true);
    try t.setFullscreen(false);
    try t.minimize();
    try t.move(0, 1);
    try t.resize(0, 1, p.xdg_toplevel.ResizeEdge.bottom_right);
    try t.showMenu(0, 1, 5, 5);
    t.setMargin(.all(10));
    t.setMargin(.all(10));
    _ = try drawFrame(&t, 0xff000000);
    try h.sync();
    try testing.expectEqual([4]i32{ 10, 10, 640, 480 }, h.comp.surface(t.surface.id).?.geometry);
    try h.finish();
}

test "the configured size is the window's; a margin makes the surface bigger while it floats" {
    var h: Harness = .{};
    try h.start();
    defer h.finish() catch {};
    var t: Toplevel = undefined;
    try t.init(&h.display, .{ .size = .{ 320, 200 } });
    defer t.deinit();
    _ = try h.pump(&t);
    const id = t.surface.id;
    // No margin: nothing is sent, and the compositor uses the surface's bounds.
    _ = try drawFrame(&t, 0xff000000);
    _ = try h.pump(&t);
    try testing.expectEqual([4]i32{ 0, 0, 0, 0 }, h.comp.surface(id).?.geometry);

    // A 10 px shadow (more below): the window keeps its size, the surface grows around it.
    t.setMargin(.{ .left = 10, .top = 10, .right = 10, .bottom = 14 });
    try testing.expectEqual([2]u32{ 340, 224 }, t.size());
    _ = try drawFrame(&t, 0xff000000);
    _ = try h.pump(&t);
    try testing.expectEqual([4]i32{ 10, 10, 320, 200 }, h.comp.surface(id).?.geometry);
    try testing.expectEqual([2]i32{ 340, 224 }, h.comp.bufferSize(id).?);

    // A floating resize: the configured size is the window's (zui review 2026-12-11, ZUI-01). A
    // configure that leaves the size to us keeps it, however often it comes.
    for ([_][2]i32{ .{ 500, 400 }, .{ 0, 0 }, .{ 0, 0 } }) |asked| {
        try h.send(Compositor.configureToplevel, .{ id, asked[0], asked[1] });
        _ = try h.pump(&t);
        _ = try drawFrame(&t, 0xff000000);
        _ = try h.pump(&t);
        try testing.expectEqual([2]u32{ 500, 400 }, t.windowSize());
        try testing.expectEqual([4]i32{ 10, 10, 500, 400 }, h.comp.surface(id).?.geometry);
        try testing.expectEqual([2]i32{ 520, 424 }, h.comp.bufferSize(id).?);
    }

    // Maximized: the window fills the surface, no margin.
    h.comp.states = .{ p.xdg_toplevel.State.maximized, 0, 0, 0 };
    h.comp.state_count = 1;
    try h.send(Compositor.configureToplevel, .{ id, 1000, 700 });
    _ = try h.pump(&t);
    _ = try drawFrame(&t, 0xff000000);
    _ = try h.pump(&t);
    try testing.expectEqual([4]i32{ 0, 0, 1000, 700 }, t.windowRect());
    try testing.expectEqual([4]i32{ 0, 0, 1000, 700 }, h.comp.surface(id).?.geometry);
    try testing.expectEqual([2]i32{ 1000, 700 }, h.comp.bufferSize(id).?);

    // Restored with the size left to us: the size it floated at before, and the margin again.
    h.comp.state_count = 0;
    try h.send(Compositor.configureToplevel, .{ id, 0, 0 });
    _ = try h.pump(&t);
    _ = try drawFrame(&t, 0xff000000);
    _ = try h.pump(&t);
    try testing.expectEqual([4]i32{ 10, 10, 500, 400 }, h.comp.surface(id).?.geometry);
    try testing.expectEqual([2]i32{ 520, 424 }, h.comp.bufferSize(id).?);

    // The limits are the window's too.
    try t.setMinSize(.{ 400, 300 });
    try h.send(Compositor.configureToplevel, .{ id, 100, 100 });
    _ = try h.pump(&t);
    try testing.expectEqual([2]u32{ 400, 300 }, t.windowSize());
    try testing.expectEqual([2]u32{ 420, 324 }, t.size());

    // No margin again: the whole surface is sent, since a geometry stays until it is sent again
    // (zui review 2026-12-09).
    t.setMargin(.{});
    _ = try drawFrame(&t, 0xff000000);
    _ = try h.pump(&t);
    try testing.expectEqual([4]i32{ 0, 0, 400, 300 }, h.comp.surface(id).?.geometry);
    try testing.expectEqual([2]i32{ 400, 300 }, h.comp.bufferSize(id).?);
    try h.finish();
}

test "a window that moves within the same surface is drawn again, with its new geometry" {
    // From the review of the ZUI-01 fix: maximized at exactly the floating size with its margin,
    // or a margin with the same totals on other edges, left the surface size alone, so the
    // configure got a bare commit and the old geometry stayed.
    var h: Harness = .{};
    try h.start();
    defer h.finish() catch {};
    var t: Toplevel = undefined;
    try t.init(&h.display, .{ .size = .{ 300, 200 }, .margin = .all(10) });
    defer t.deinit();
    _ = try h.pump(&t);
    const id = t.surface.id;
    _ = try drawFrame(&t, 0xff000000);
    _ = try h.pump(&t);
    try testing.expectEqual([4]i32{ 10, 10, 300, 200 }, h.comp.surface(id).?.geometry);

    h.comp.states = .{ p.xdg_toplevel.State.maximized, 0, 0, 0 };
    h.comp.state_count = 1;
    try h.send(Compositor.configureToplevel, .{ id, 320, 220 });
    _ = try h.pump(&t);
    try testing.expectEqual([2]u32{ 320, 220 }, t.size());
    try testing.expect(t.wantsFrame());
    _ = try drawFrame(&t, 0xff000000);
    _ = try h.pump(&t);
    try testing.expectEqual([4]i32{ 0, 0, 320, 220 }, h.comp.surface(id).?.geometry);

    h.comp.state_count = 0;
    try h.send(Compositor.configureToplevel, .{ id, 0, 0 });
    _ = try h.pump(&t);
    try testing.expect(t.wantsFrame());
    _ = try drawFrame(&t, 0xff000000);
    _ = try h.pump(&t);
    try testing.expectEqual([4]i32{ 10, 10, 300, 200 }, h.comp.surface(id).?.geometry);

    t.setMargin(.{ .left = 20, .top = 10, .right = 0, .bottom = 10 });
    try testing.expectEqual([2]u32{ 320, 220 }, t.size());
    try testing.expect(t.wantsFrame());
    _ = try drawFrame(&t, 0xff000000);
    _ = try h.pump(&t);
    try testing.expectEqual([4]i32{ 20, 10, 300, 200 }, h.comp.surface(id).?.geometry);
    try h.finish();
}

test "a window that starts maximized floats at its starting size when restored" {
    var h: Harness = .{};
    h.comp.states = .{ p.xdg_toplevel.State.maximized, 0, 0, 0 };
    h.comp.state_count = 1;
    try h.start();
    defer h.finish() catch {};
    var t: Toplevel = undefined;
    try t.init(&h.display, .{ .size = .{ 300, 200 }, .margin = .all(10) });
    defer t.deinit();
    _ = try h.pump(&t);
    const id = t.surface.id;
    try h.send(Compositor.configureToplevel, .{ id, 1000, 700 });
    _ = try h.pump(&t);
    try testing.expectEqual([2]u32{ 1000, 700 }, t.size());
    h.comp.state_count = 0;
    try h.send(Compositor.configureToplevel, .{ id, 0, 0 });
    _ = try h.pump(&t);
    try testing.expectEqual([2]u32{ 300, 200 }, t.windowSize());
    try testing.expectEqual([2]u32{ 320, 220 }, t.size());
    try h.finish();
}

test "a window with no shell is refused" {
    var h: Harness = .{};
    try h.start();
    defer h.finish() catch {};
    const wm_base = h.display.wm_base;
    h.display.wm_base = 0;
    var t: Toplevel = undefined;
    try testing.expectError(error.NoShell, t.init(&h.display, .{}));
    h.display.wm_base = wm_base;
    try testing.expectError(error.BadSize, t.init(&h.display, .{ .surface = .{ .buffers = 0 } }));
    // One buffer would freeze after the first frame on a compositor that holds it (KWin).
    try testing.expectError(error.BadSize, t.init(&h.display, .{ .surface = .{ .buffers = 1 } }));
    try h.finish();
}

// ---- Activation ----

test "the start-up token is used once, and tokens can be asked for" {
    var h: Harness = .{};
    try h.start();
    defer h.finish() catch {};
    h.display.activation_token = "from-launcher";
    var a: Toplevel = undefined;
    try a.init(&h.display, .{});
    defer a.deinit();
    try h.sync();
    try testing.expectEqualStrings("from-launcher", h.comp.activated_with[0..h.comp.activated_len]);
    try testing.expect(h.display.activation_token == null);

    try a.requestToken(.{ .serial = 7, .seat = 0 }, "zui.other");
    var ev = try h.pump(&a);
    const token = (ev.find(.token) orelse return error.NoToken).token;
    try testing.expectEqualStrings("token-1", token);
    try testing.expectEqual(@as(u32, 0), a.token);
    // A second request replaces an unfinished first one.
    try a.requestToken(null, null);
    try a.requestToken(null, null);
    ev = try h.pump(&a);
    try testing.expectEqual(@as(usize, 1), ev.count(.token));

    try a.activate("token-x");
    try h.sync();
    try testing.expectEqualStrings("token-x", h.comp.activated_with[0..h.comp.activated_len]);
    var b: Toplevel = undefined;
    try b.init(&h.display, .{ .activation_token = "given" });
    defer b.deinit();
    try h.sync();
    try testing.expectEqualStrings("given", h.comp.activated_with[0..h.comp.activated_len]);
    try h.finish();
}

test "a token request that fails after the old one was destroyed leaves no id to destroy again" {
    var h: Harness = .{};
    try h.start();
    defer h.finish() catch {};
    var t: Toplevel = undefined;
    try t.init(&h.display, .{});
    defer t.deinit();
    _ = try h.pump(&t);
    try t.requestToken(null, null);
    try h.sync();
    try testing.expect(t.token != 0);
    // Room for the old token's `destroy`, not for the new `get_activation_token`.
    const broken = try Broken.init(&h.display.conn, 8);
    try testing.expectError(error.Closed, t.requestToken(null, null));
    broken.heal();
    try testing.expectEqual(@as(u32, 0), t.token);
    try h.finish();
}

// ---- Scale ----

test "fractional scale draws through a viewport and a change redraws whole" {
    var h: Harness = .{};
    h.comp.fractional_scale = 150;
    try h.start();
    defer h.finish() catch {};
    var t: Toplevel = undefined;
    try t.init(&h.display, .{ .size = .{ 400, 200 } });
    defer t.deinit();
    var ev = try h.pump(&t);
    try testing.expectEqual(@as(u32, 150), (ev.find(.scale) orelse return error.NoScale).scale.per120);
    try testing.expect(t.surface.fractionalMode());
    var f = try drawFrame(&t, 0xff000000);
    try testing.expectEqual(@as(u32, 500), f.width);
    try testing.expectEqual(@as(u32, 250), f.height);
    try h.sync();
    var s = h.comp.surface(t.surface.id).?;
    try testing.expectEqual([2]i32{ 400, 200 }, s.destination);
    try testing.expectEqual(@as(i32, 1), s.buffer_scale);
    try testing.expectEqual([2]i32{ 500, 250 }, h.comp.bufferSize(t.surface.id).?);

    _ = try h.pump(&t); // the frame callback
    try h.send(Compositor.sendScale, .{ t.surface.id, 240 });
    ev = try h.pump(&t);
    try testing.expectEqual(@as(u32, 240), (ev.find(.scale) orelse return error.NoScale).scale.per120);
    try testing.expect(t.wantsFrame());
    f = try drawFrame(&t, 0xff000000);
    try testing.expectEqual(@as(u32, 800), f.width);
    try testing.expectEqual(@as(u64, 800 * 400), f.redraw.area());
    try h.sync();
    s = h.comp.surface(t.surface.id).?;
    try testing.expectEqual([4]i32{ 0, 0, 800, 400 }, s.damage_bounds);

    // Past the finest scale, the compositor stretches.
    _ = try h.pump(&t);
    try h.send(Compositor.sendScale, .{ t.surface.id, 600 });
    ev = try h.pump(&t);
    try testing.expectEqual(@as(u32, 360), (ev.find(.scale) orelse return error.NoScale).scale.per120);
    // The same scale again says nothing.
    try h.send(Compositor.sendScale, .{ t.surface.id, 600 });
    ev = try h.pump(&t);
    try testing.expectEqual(@as(usize, 0), ev.count(.scale));
    try h.finish();
}

test "without fractional scaling the whole preferred scale sets the buffer scale" {
    var h: Harness = .{};
    h.comp.offer_fractional = false;
    h.comp.whole_scale = 2;
    try h.start();
    defer h.finish() catch {};
    var t: Toplevel = undefined;
    try t.init(&h.display, .{ .size = .{ 300, 100 } });
    defer t.deinit();
    var ev = try h.pump(&t);
    try testing.expectEqual(@as(u32, 240), (ev.find(.scale) orelse return error.NoScale).scale.per120);
    try testing.expect(!t.surface.fractionalMode());
    var f = try drawFrame(&t, 0xff000000);
    try testing.expectEqual(@as(u32, 600), f.width);
    try h.sync();
    try testing.expectEqual(@as(i32, 2), h.comp.surface(t.surface.id).?.buffer_scale);
    try testing.expectEqual([2]i32{ 600, 200 }, h.comp.bufferSize(t.surface.id).?);

    _ = try h.pump(&t);
    try h.send(Compositor.sendScale, .{ t.surface.id, 120 });
    ev = try h.pump(&t);
    try testing.expectEqual(@as(u32, 120), (ev.find(.scale) orelse return error.NoScale).scale.per120);
    f = try drawFrame(&t, 0xff000000);
    try testing.expectEqual(@as(u32, 300), f.width);
    try h.sync();
    try testing.expectEqual(@as(i32, 1), h.comp.surface(t.surface.id).?.buffer_scale);
    // A silly scale is clamped to the largest drawn (3).
    _ = try h.pump(&t);
    try h.send(Compositor.sendScale, .{ t.surface.id, 120 * 9 });
    ev = try h.pump(&t);
    try testing.expectEqual(@as(u32, 360), (ev.find(.scale) orelse return error.NoScale).scale.per120);
    try h.finish();
}

test "without wl_compositor v6 the whole scale follows the outputs the surface is on" {
    var h: Harness = .{};
    h.comp.offer_fractional = false;
    h.comp.outputs[0] = .{ .scale = 2 };
    h.comp.outputs[1] = .{ .name = "OUT-2", .scale = 1 };
    h.comp.output_count = 2;
    const conn = try h.comp.start();
    // The fake offers its globals once get_registry arrives: wl_compositor v5 has no
    // preferred_buffer_scale (zui review 2026-12-11, ZUI-07).
    h.comp.offers[0].version = 5;
    h.display.initConn(conn) catch |err| {
        h.comp.join() catch {};
        return err;
    };
    h.started = true;
    defer h.finish() catch {};
    try testing.expectEqual(@as(u32, 5), h.display.conn.version(h.display.compositor));
    var t: Toplevel = undefined;
    try t.init(&h.display, .{ .size = .{ 100, 80 } });
    defer t.deinit();
    _ = try h.pump(&t);
    try testing.expect(!t.surface.saysScale());
    var f = try drawFrame(&t, 0xff000000);
    try testing.expectEqual(@as(u32, 100), f.width); // no output yet: 1×
    _ = try h.pump(&t);

    // On the 2× output: drawn at 2×, whole.
    try h.send(Compositor.sendEnter, .{ t.surface.id, 0 });
    var ev = try h.pump(&t);
    try testing.expectEqual(@as(u32, 240), (ev.find(.scale) orelse return error.NoScale).scale.per120);
    f = try drawFrame(&t, 0xff000000);
    try testing.expectEqual(@as(u32, 200), f.width);
    try testing.expectEqual(@as(u64, 200 * 160), f.redraw.area());
    try h.sync();
    try testing.expectEqual(@as(i32, 2), h.comp.surface(t.surface.id).?.buffer_scale);
    _ = try h.pump(&t);

    // Across the edge onto the 1× one too: the larger scale stays; off the 2× one: 1×.
    try h.send(Compositor.sendEnter, .{ t.surface.id, 1 });
    ev = try h.pump(&t);
    try testing.expect(ev.find(.scale) == null);
    try h.send(Compositor.sendLeave, .{ t.surface.id, 0 });
    ev = try h.pump(&t);
    try testing.expectEqual(@as(u32, 120), (ev.find(.scale) orelse return error.NoScale).scale.per120);

    // The output it is on changes its scale.
    try h.send(Compositor.rescaleOutput, .{ 1, 3 });
    ev = try h.pump(&t);
    try testing.expectEqual(@as(u32, 360), (ev.find(.scale) orelse return error.NoScale).scale.per120);
    f = try drawFrame(&t, 0xff000000);
    try testing.expectEqual(@as(u32, 300), f.width);
    try h.finish();
}

test "with wl_compositor v6 the outputs don't decide the scale" {
    var h: Harness = .{};
    h.comp.offer_fractional = false;
    h.comp.outputs[0] = .{ .scale = 2 };
    try h.start();
    defer h.finish() catch {};
    var t: Toplevel = undefined;
    try t.init(&h.display, .{ .size = .{ 100, 80 } });
    defer t.deinit();
    _ = try h.pump(&t);
    try testing.expect(t.surface.saysScale());
    try h.send(Compositor.sendEnter, .{ t.surface.id, 0 });
    const ev = try h.pump(&t);
    // "Before receiving this event the preferred buffer scale for this surface is 1."
    try testing.expect(ev.find(.scale) == null);
    try h.finish();
}

test "a lowered finest scale applies at once, and raising it again goes back to the compositor's" {
    // lull's grant: the sound process says how many bytes the window may keep, and the window
    // draws lower until its buffers fit, then sharp again when the grant grows.
    for ([_]bool{ true, false }) |fractional| {
        var h: Harness = .{};
        h.comp.offer_fractional = fractional;
        if (fractional) h.comp.fractional_scale = 270 else h.comp.whole_scale = 3;
        try h.start();
        defer h.finish() catch {};
        var t: Toplevel = undefined;
        try t.init(&h.display, .{ .size = .{ 100, 50 } });
        defer t.deinit();
        _ = try h.pump(&t);
        const said: u32 = if (fractional) 270 else 360;
        var f = try drawFrame(&t, 0xff000000);
        try testing.expectEqual(said * 100 / 120, f.width);
        _ = try h.pump(&t);

        // Lowered: a whole surface rounds down to a whole scale; the frame is drawn whole.
        t.surface.setMaxScale(200);
        try testing.expect(t.wantsFrame());
        f = try drawFrame(&t, 0xff000000);
        const low: u32 = if (fractional) 200 else 120;
        try testing.expectEqual((low * 100 + 60) / 120, f.width);
        try testing.expectEqual(@as(u64, f.width) * f.height, f.redraw.area());
        try h.sync();
        if (!fractional) try testing.expectEqual(@as(i32, 1), h.comp.surface(t.surface.id).?.buffer_scale);
        _ = try h.pump(&t);

        // A cap above what is drawn changes nothing; raised past the compositor's, its scale again.
        t.surface.setMaxScale(low);
        try testing.expect(!t.wantsFrame());
        t.surface.setMaxScale(480);
        try testing.expectEqual(said, t.surface.wanted().per120);
        f = try drawFrame(&t, 0xff000000);
        try testing.expectEqual(said * 100 / 120, f.width);
        try h.finish();
    }
}

// ---- Frame callbacks ----

test "without frame callbacks, frames wait only for a free buffer and nothing turns unseen" {
    // lull's glass changes once a second: a callback per second was a third of its wake-ups.
    var h: Harness = .{};
    h.comp.frames = .held;
    try h.start();
    defer h.finish() catch {};
    var t: Toplevel = undefined;
    try t.init(&h.display, .{ .surface = .{ .frame_callbacks = false } });
    defer t.deinit();
    _ = try h.pump(&t);
    for (0..2) |_| {
        t.surface.damageAll();
        try testing.expect(t.wantsFrame());
        _ = try drawFrame(&t, 0xff000000);
        try testing.expect(t.surface.deadline() == null);
        try testing.expect(t.surface.check(std.math.maxInt(u64)) == null);
    }
    try h.sync();
    const s = h.comp.surface(t.surface.id).?;
    for (s.requested ++ s.waiting) |cb| try testing.expectEqual(@as(u32, 0), cb);
    // Both buffers are on their way to the compositor until it lets one go.
    t.surface.damageAll();
    try testing.expect(try t.begin() == null);
    try h.finish();
}

test "a late frame callback makes the window unseen once, and its arrival seen again" {
    var h: Harness = .{};
    h.comp.frames = .held;
    try h.start();
    defer h.finish() catch {};
    var t: Toplevel = undefined;
    try t.init(&h.display, .{});
    defer t.deinit();
    _ = try h.pump(&t);
    try testing.expect(t.surface.deadline() == null);
    _ = try drawFrame(&t, 0xff000000);
    const asked = t.surface.frame_asked;
    try testing.expectEqual(@as(?u64, asked + root.surface.unseen_ns), t.surface.deadline());

    // Waiting for the callback: no new frame, damage or not.
    t.surface.damageAll();
    try testing.expect(!t.wantsFrame());
    try testing.expect(try t.begin() == null);
    try testing.expect(t.surface.check(asked + root.surface.unseen_ns - 1) == null);
    const unseen = t.surface.check(asked + root.surface.unseen_ns) orelse return error.NoEvent;
    try testing.expect(!unseen.visible);
    try testing.expect(!t.visible());
    try testing.expect(t.surface.check(asked + 10 * root.surface.unseen_ns) == null);
    try testing.expect(t.surface.deadline() == null);

    try h.send(Compositor.sendFrames, .{@as(u32, 0)});
    const ev = try h.pump(&t);
    try testing.expect((ev.find(.visible) orelse return error.NoEvent).visible);
    try testing.expect(t.visible());
    try testing.expect(t.wantsFrame());
    _ = try drawFrame(&t, 0xff000000);

    // A configure is answered even while a callback is out.
    try h.send(Compositor.configureToplevel, .{ t.surface.id, 500, 400 });
    _ = try h.pump(&t);
    try testing.expect(t.wantsFrame());
    _ = try drawFrame(&t, 0xff000000);
    try testing.expect(!t.wantsFrame());
    try h.finish();
}

test "an animation keeps frames coming, and a bare commit can ask for one" {
    var h: Harness = .{};
    try h.start();
    defer h.finish() catch {};
    var t: Toplevel = undefined;
    try t.init(&h.display, .{});
    defer t.deinit();
    _ = try h.pump(&t);
    _ = try drawFrame(&t, 0xff000000);
    _ = try h.pump(&t);
    try testing.expect(!t.wantsFrame());
    t.surface.animate(true);
    try testing.expect(t.wantsFrame());
    t.surface.animate(false);
    try t.surface.commit(true);
    try testing.expect(t.surface.frame_callback != 0);
    const ev = try h.pump(&t);
    try testing.expectEqual(@as(usize, 1), ev.count(.frame));
    try testing.expectEqual(@as(u32, 0), t.surface.frame_callback);
    try h.finish();
}

/// The id the connection hands out next.
fn nextId(c: *const wl.Conn) u32 {
    for (2..c.objects.len) |id| if (c.interfaceOf(@intCast(id)) == null) return @intCast(id);
    return 0;
}

test "frame callbacks still out when the surface goes, or replaced by a configure's frame, give their ids back" {
    var h: Harness = .{};
    h.comp.frames = .held;
    try h.start();
    defer h.finish() catch {};
    var t: Toplevel = undefined;
    try t.init(&h.display, .{});
    var alive = true;
    defer if (alive) t.deinit();
    _ = try h.pump(&t);
    _ = try drawFrame(&t, 0xff000000);
    const first = t.surface.frame_callback;
    // A configure is answered at once, so its frame asks for a callback while the first is out.
    try h.send(Compositor.configureToplevel, .{ t.surface.id, 500, 400 });
    _ = try h.pump(&t);
    _ = try drawFrame(&t, 0xff000000);
    const second = t.surface.frame_callback;
    try testing.expect(first != 0 and second != 0 and first != second);
    // The compositor destroys a surface's callbacks with it: a delete_id and no done. Each id comes
    // back only if the surface forgot it (zui review 2026-12-09).
    alive = false;
    t.deinit();
    _ = try h.pump({});
    try testing.expect(h.display.conn.interfaceOf(first) == null);
    try testing.expect(h.display.conn.interfaceOf(second) == null);
    try h.finish();
}

test "a commit or present that fails forgets the callback it asked for, and keeps one already out" {
    var h: Harness = .{};
    h.comp.frames = .held;
    try h.start();
    defer h.finish() catch {};
    var t: Toplevel = undefined;
    try t.init(&h.display, .{});
    defer t.deinit();
    _ = try h.pump(&t);
    _ = try drawFrame(&t, 0xff000000);
    const out = t.surface.frame_callback;
    const c = &h.display.conn;
    try h.sync();

    // A bare commit that fails leaves the callback already out alone: it still comes.
    var broken = try Broken.init(c, 0);
    try testing.expectError(error.Closed, t.surface.commit(true));
    broken.heal();
    try testing.expectEqual(out, t.surface.frame_callback);
    try h.send(Compositor.sendFrames, .{@as(u32, 0)});
    const ev = try h.pump(&t);
    try testing.expectEqual(@as(usize, 1), ev.count(.frame));

    // One that asked for a new callback and then failed forgets it: no done will come for it.
    var asked = nextId(c);
    broken = try Broken.init(c, 12); // room for `frame`, not for the `commit` after it
    try testing.expectError(error.Closed, t.surface.commit(true));
    broken.heal();
    try testing.expectEqual(@as(u32, 0), t.surface.frame_callback);
    try testing.expect(c.objects[asked].gone);

    // So does a present that fails, and the next frame isn't held up by it.
    t.surface.damageAll();
    const f = (try t.begin()) orelse return error.NoFrame;
    asked = nextId(c);
    broken = try Broken.init(c, 12);
    try testing.expectError(error.Closed, t.present(&f));
    broken.heal();
    try testing.expectEqual(@as(u32, 0), t.surface.frame_callback);
    try testing.expect(c.objects[asked].gone);
    _ = try drawFrame(&t, 0xff000000);

    // A configure's frame that fails keeps the callback already out.
    const still = t.surface.frame_callback;
    try h.send(Compositor.configureToplevel, .{ t.surface.id, 300, 300 });
    _ = try h.pump(&t);
    const g = (try t.begin()) orelse return error.NoFrame;
    try h.sync(); // the new buffers' requests go out
    asked = nextId(c);
    broken = try Broken.init(c, 12);
    try testing.expectError(error.Closed, t.present(&g));
    broken.heal();
    try testing.expectEqual(still, t.surface.frame_callback);
    try testing.expect(c.objects[asked].gone);
    try testing.expect(t.wantsFrame());
    _ = try drawFrame(&t, 0xff000000);
    try h.finish();
}

// ---- Buffers ----

test "buffers come back in any order, and each catches up on what it missed" {
    var h: Harness = .{};
    h.comp.releases = .held;
    try h.start();
    defer h.finish() catch {};
    var t: Toplevel = undefined;
    try t.init(&h.display, .{ .size = .{ 100, 100 }, .surface = .{ .buffers = 3 } });
    defer t.deinit();
    _ = try h.pump(&t);
    const a = try drawFrame(&t, 0xff000001);
    _ = try h.pump(&t);
    t.surface.damageRect(.{ .x0 = 0, .y0 = 0, .x1 = 10, .y1 = 10 });
    const b = try drawFrame(&t, 0xff000002);
    try testing.expect(a.index != b.index);
    // A fresh buffer is drawn whole.
    try testing.expectEqual(@as(u64, 100 * 100), b.redraw.area());
    _ = try h.pump(&t);
    t.surface.damageRect(.{ .x0 = 50, .y0 = 50, .x1 = 60, .y1 = 60 });
    const c = try drawFrame(&t, 0xff000003);
    try testing.expect(c.index != a.index and c.index != b.index);
    _ = try h.pump(&t);

    // All three busy: nothing to draw into.
    t.surface.damageRect(.{ .x0 = 0, .y0 = 90, .x1 = 5, .y1 = 95 });
    try testing.expect(try t.begin() == null);
    // The middle one comes back first.
    try h.send(Compositor.release, .{t.surface.pool.buffers[b.index].id});
    _ = try h.pump(&t);
    try testing.expect(!t.surface.pool.buffers[b.index].busy);
    const d = (try t.begin()) orelse return error.NoFrame;
    try testing.expectEqual(b.index, d.index);
    // It missed frame c's change and has this frame's: 10×10 + 5×5.
    try testing.expectEqual(@as(u64, 100 + 25), d.redraw.area());
    try t.present(&d);
    // Then the oldest.
    try h.send(Compositor.release, .{t.surface.pool.buffers[a.index].id});
    _ = try h.pump(&t);
    try h.send(Compositor.sendFrames, .{@as(u32, 0)});
    _ = try h.pump(&t);
    t.surface.damageRect(.{ .x0 = 80, .y0 = 80, .x1 = 81, .y1 = 81 });
    const e = (try t.begin()) orelse return error.NoFrame;
    try testing.expectEqual(a.index, e.index);
    // Frames b, c and d's changes, and this one's (none of them overlap).
    try testing.expectEqual(@as(u64, 100 + 100 + 25 + 1), e.redraw.area());
    try t.present(&e);
    try h.finish();
}

test "a frame given up on before present loses nothing: the next begin asks for the same" {
    var h: Harness = .{};
    h.comp.releases = .held;
    try h.start();
    defer h.finish() catch {};
    var t: Toplevel = undefined;
    try t.init(&h.display, .{ .size = .{ 40, 40 } });
    defer t.deinit();
    _ = try h.pump(&t);
    const a = try drawFrame(&t, 0xff000001);
    _ = try h.pump(&t);
    t.surface.damageRect(.{ .x0 = 0, .y0 = 0, .x1 = 1, .y1 = 1 });
    const b = try drawFrame(&t, 0xff000002); // fresh: whole
    try h.send(Compositor.release, .{t.surface.pool.buffers[a.index].id});
    _ = try h.pump(&t);
    try h.send(Compositor.sendFrames, .{@as(u32, 0)});
    _ = try h.pump(&t);
    // Buffer a missed b's pixel; this frame changes another.
    t.surface.damageRect(.{ .x0 = 5, .y0 = 5, .x1 = 6, .y1 = 6 });
    const given_up = (try t.begin()) orelse return error.NoFrame;
    try testing.expectEqual(a.index, given_up.index);
    try testing.expectEqual(@as(u64, 2), given_up.redraw.area());
    // Drawing failed halfway (zui review 2026-12-11, ZUI-06): begin again.
    const again = (try t.begin()) orelse return error.NoFrame;
    try testing.expectEqual(a.index, again.index);
    try testing.expectEqual(@as(u64, 2), again.redraw.area());
    try t.present(&again);
    _ = b;
    try h.finish();
}

test "with releases on replace two buffers take turns" {
    var h: Harness = .{};
    try h.start();
    defer h.finish() catch {};
    var t: Toplevel = undefined;
    try t.init(&h.display, .{ .size = .{ 64, 64 } });
    defer t.deinit();
    _ = try h.pump(&t);
    var last: ?u8 = null;
    for (0..6) |i| {
        t.surface.damageRect(.{ .x0 = @intCast(i), .y0 = 0, .x1 = @intCast(i + 1), .y1 = 1 });
        const f = try drawFrame(&t, 0xff000000 + @as(u32, @intCast(i)));
        if (last) |l| try testing.expect(l != f.index);
        last = f.index;
        _ = try h.pump(&t);
    }
    try testing.expectEqual(@as(?u32, 5), if (h.comp.pixel(t.surface.id, 0, 0)) |px| px & 0xff else null);
    try h.finish();
}

// ---- Blur ----

test "blur regions, with KWin's offset taken off a toplevel's shadow margin" {
    inline for (.{ false, true }) |kwin| {
        var h: Harness = .{};
        h.comp.kwin = kwin;
        try h.start();
        defer h.finish() catch {};
        var t: Toplevel = undefined;
        try t.init(&h.display, .{});
        defer t.deinit();
        _ = try h.pump(&t);
        try t.setBlur(&.{.{ 30, 30, 100, 50 }});
        try t.surface.commit(false);
        try h.sync();
        try testing.expectEqual([4]i32{ 30, 30, 100, 50 }, h.comp.surface(t.surface.id).?.blur_first);
        t.setMargin(.all(20));
        try t.setBlur(&.{ .{ 30, 30, 100, 50 }, .{ 40, 100, 10, 10 } });
        try t.surface.commit(false);
        try h.sync();
        const s = h.comp.surface(t.surface.id).?;
        try testing.expectEqual(@as(i32, 2), s.blur_rects);
        const want: [4]i32 = if (kwin) .{ 10, 10, 100, 50 } else .{ 30, 30, 100, 50 };
        try testing.expectEqual(want, s.blur_first);
        try t.setBlur(null);
        try t.surface.commit(false);
        try h.sync();
        try testing.expectEqual(@as(i32, -1), h.comp.surface(t.surface.id).?.blur_rects);
        try h.finish();
    }
}

test "blur is skipped without the effect, and null before any blur makes nothing" {
    var h: Harness = .{};
    try h.start();
    defer h.finish() catch {};
    var t: Toplevel = undefined;
    try t.init(&h.display, .{});
    defer t.deinit();
    try t.surface.setBlur(null);
    try testing.expectEqual(@as(u32, 0), t.surface.effect);
    const effects = h.display.effects;
    h.display.effects = 0;
    try t.setBlur(&.{.{ 0, 0, 1, 1 }});
    try testing.expectEqual(@as(u32, 0), t.surface.effect);
    h.display.effects = effects;
    try h.finish();
}

// ---- Loop ----

test "an idle loop sleeps with no timeout until a source wakes it" {
    var h: Harness = .{};
    try h.start();
    defer h.finish() catch {};
    _ = try h.pump({}); // the setup's last messages, so nothing is buffered
    var loop = Loop.init(&h.display.conn);
    const fd = try os.sys.eventFd();
    defer os.sys.close(fd);
    const slot = try loop.add(fd, std.os.linux.POLL.IN);
    os.sys.wake(fd);
    try loop.wait();
    try testing.expectEqual(@as(u64, 1), loop.sleeps);
    try testing.expectEqual(@as(u64, 1), loop.endless_sleeps);
    try testing.expect(loop.ready(slot) & std.os.linux.POLL.IN != 0);
    try testing.expect(!loop.socket_ready);
    loop.remove(slot);
    try testing.expectEqual(@as(i16, 0), loop.ready(slot));
    // Every slot in use.
    for (0..root.loop.max_sources) |_| _ = try loop.add(fd, std.os.linux.POLL.IN);
    try testing.expectError(error.TooManySources, loop.add(fd, std.os.linux.POLL.IN));
    try h.finish();
}

test "wakeAt wakes the loop at the earliest deadline, once" {
    var h: Harness = .{};
    try h.start();
    defer h.finish() catch {};
    _ = try h.pump({});
    var loop = Loop.init(&h.display.conn);
    const start = os.sys.monoNs();
    loop.wakeAt(start + 200 * std.time.ns_per_ms);
    loop.wakeAt(start + 20 * std.time.ns_per_ms);
    loop.wakeAt(null);
    try testing.expectEqual(@as(?u64, start + 20 * std.time.ns_per_ms), loop.deadline);
    try loop.wait();
    const took = os.sys.monoNs() - start;
    try testing.expect(took >= 20 * std.time.ns_per_ms);
    try testing.expect(took < 150 * std.time.ns_per_ms);
    try testing.expectEqual(@as(u64, 1), loop.sleeps);
    try testing.expectEqual(@as(u64, 0), loop.endless_sleeps);
    try testing.expect(loop.deadline == null);
    // A deadline already past doesn't sleep.
    loop.wakeAt(start);
    try loop.wait();
    try testing.expectEqual(@as(u64, 1), loop.sleeps);
    try h.finish();
}

test "a queue push wakes the loop and the wake is drained" {
    var h: Harness = .{};
    try h.start();
    defer h.finish() catch {};
    _ = try h.pump({});
    var loop = Loop.init(&h.display.conn);
    var queue: os.Queue(u32, 4) = .{};
    defer queue.closeWake();
    const slot = try loop.addQueue(&queue);
    try testing.expect(queue.wake_fd >= 0);
    const Pusher = struct {
        fn run(q: *os.Queue(u32, 4)) void {
            _ = q.push(42);
        }
    };
    const thread = try std.Thread.spawn(.{}, Pusher.run, .{&queue});
    try loop.wait();
    thread.join();
    try testing.expect(loop.ready(slot) != 0);
    try testing.expectEqual(@as(?u32, 42), queue.pop());
    // Drained: a short wait now times out.
    loop.wakeAt(os.sys.monoNs() + 5 * std.time.ns_per_ms);
    try loop.wait();
    try testing.expectEqual(@as(i16, 0), loop.ready(slot));
    try h.finish();
}

test "dispatch reads the socket a bounded number of times per pass" {
    const flood = 6000;
    var h: Harness = .{};
    try h.start();
    defer h.finish() catch {};
    const wm_base = h.comp.fake.boundOf(p.xdg_wm_base).?.id;
    // More pings than 8 reads of the 8 KiB buffer can take (12 bytes each: at most 5461).
    const Flood = struct {
        fn run(comp: *Compositor, id: u32) anyerror!void {
            for (0..flood) |_| try comp.fake.ping(id);
        }
    };
    try h.send(Flood.run, .{wm_base});
    var loop = Loop.init(&h.display.conn);
    const Count = struct {
        display: *Display,
        n: usize = 0,
        pub fn handle(c: *@This(), m: wl.Message) !void {
            _ = try c.display.handle(m);
            c.n += 1;
        }
    };
    var count: Count = .{ .display = &h.display };
    try loop.dispatch(&count);
    try testing.expect(count.n > 0 and count.n <= 8 * 8192 / 12);
    var passes: usize = 1;
    while (count.n < flood) : (passes += 1) {
        try h.display.flush();
        try loop.dispatch(&count);
        if (passes > 1000) return error.Stuck;
    }
    try testing.expect(passes > 1);
    try h.sync();
    try testing.expectEqual(@as(u32, flood + 1), h.comp.fake.pongs);
    try h.finish();
}

test "run draws frames paced by frame callbacks until stopped" {
    var h: Harness = .{};
    try h.start();
    defer h.finish() catch {};
    var t: Toplevel = undefined;
    try t.init(&h.display, .{ .size = .{ 32, 32 } });
    defer t.deinit();
    const App = struct {
        display: *Display,
        t: *Toplevel,
        frames: u32 = 0,
        updates: u32 = 0,
        pub fn handle(a: *@This(), m: wl.Message) !void {
            _ = try a.display.handle(m);
            _ = try a.t.handle(m);
        }
        pub fn update(a: *@This(), loop: *Loop) !void {
            a.updates += 1;
            a.t.surface.animate(true);
            if (a.t.wantsFrame()) {
                _ = try drawFrame(a.t, 0xff000000 + a.frames);
                a.frames += 1;
            }
            if (a.frames == 5) loop.stop();
            loop.wakeAt(a.t.surface.deadline());
            // A test must end even if frames stop.
            if (a.updates > 1000) return error.Stuck;
        }
    };
    var app: App = .{ .display = &h.display, .t = &t };
    var loop = Loop.init(&h.display.conn);
    try loop.run(&app);
    try testing.expectEqual(@as(u32, 5), app.frames);
    try testing.expect(loop.stopped);
    try h.sync();
    try testing.expectEqual(@as(u32, 5), h.comp.surface(t.surface.id).?.buffer_commits);
    try h.finish();
}

// ---- The scripted compositor's own settings ----

test "a lost message fails the run: the watchdog shuts the socket and the loop sees it" {
    var h: Harness = .{};
    h.comp.frames = .held; // the frame callback never comes
    h.comp.watchdog_ns = 100 * std.time.ns_per_ms;
    try h.start();
    var t: Toplevel = undefined;
    try t.init(&h.display, .{ .size = .{ 16, 16 } });
    const App = struct {
        display: *Display,
        t: *Toplevel,
        frames: u32 = 0,
        pub fn handle(a: *@This(), m: wl.Message) !void {
            _ = try a.display.handle(m);
            _ = try a.t.handle(m);
        }
        pub fn update(a: *@This(), loop: *Loop) !void {
            // Waits for a second frame that the compositor never allows; no deadline, so the
            // loop sleeps with no timeout.
            if (a.t.wantsFrame()) {
                _ = try drawFrame(a.t, 0xff000000);
                a.frames += 1;
            }
            a.t.surface.animate(true);
            if (a.frames == 2) loop.stop();
        }
    };
    var app: App = .{ .display = &h.display, .t = &t };
    var loop = Loop.init(&h.display.conn);
    const started = os.sys.monoNs();
    try testing.expectError(error.Closed, loop.run(&app));
    try testing.expect(os.sys.monoNs() - started < 3 * std.time.ns_per_s);
    try testing.expectEqual(@as(u32, 1), app.frames);
    // Talking to a stopped compositor fails too, at once.
    try testing.expectError(error.Closed, h.sync());
    t.deinit();
    h.started = false;
    h.display.deinit();
    try testing.expectError(error.Timeout, h.comp.join());
}

test "close_after_frames asks a toplevel to close after that many frames" {
    var h: Harness = .{};
    h.comp.close_after_frames = 2;
    try h.start();
    defer h.finish() catch {};
    var t: Toplevel = undefined;
    try t.init(&h.display, .{ .size = .{ 16, 16 } });
    defer t.deinit();
    _ = try h.pump(&t);
    _ = try drawFrame(&t, 0xff000000);
    var ev = try h.pump(&t);
    try testing.expectEqual(@as(usize, 0), ev.count(.close));
    t.surface.damageAll();
    _ = try drawFrame(&t, 0xff000000);
    ev = try h.pump(&t);
    try testing.expectEqual(@as(usize, 1), ev.count(.close));
    try h.finish();
}

// ---- Layer surfaces ----

const layer = root.layer;
const LayerSurface = root.LayerSurface;
const Catcher = root.Catcher;
const A = p.zwlr_layer_surface_v1.Anchor;

/// Draws a layer surface's frame filled with `color`.
fn drawLayer(l: *LayerSurface, color: u32) !root.Frame {
    const f = (try l.begin()) orelse return error.NoFrame;
    @memset(f.pixels, color);
    try l.present(&f);
    return f;
}

test "a layer surface is set up, takes the compositor's size from its configure, and draws" {
    var h: Harness = .{};
    h.comp.outputs[0] = .{ .name = "DP-1", .size = .{ 1600, 900 } };
    try h.start();
    defer h.finish() catch {};
    var l: LayerSurface = undefined;
    try l.init(&h.display, .{
        .layer = .top,
        .namespace = "panel",
        .output = h.display.outputs()[0].id,
        .size = .{ 0, 44 },
        .anchor = .{ .top = true, .left = true, .right = true },
        .margin = .{ .top = 8, .right = 8, .left = 8 },
        .exclusive_zone = 52,
        .keyboard = .none,
    });
    defer l.deinit();
    try testing.expect(!l.wantsFrame());
    try testing.expect(try l.begin() == null);
    var ev = try h.pump(&l);
    try testing.expectEqual(@as(usize, 1), ev.count(.configure));
    // Width 0: the compositor's (the output's); height asked for.
    try testing.expectEqual([2]u32{ 1600, 44 }, l.size());
    try h.sync();
    const s = h.comp.surface(l.surface.id).?;
    try testing.expectEqual(A.top | A.left | A.right, s.anchor);
    try testing.expectEqual([2]u32{ 0, 44 }, s.layer_size);
    try testing.expectEqual([4]i32{ 8, 8, 0, 8 }, s.margin);
    try testing.expectEqual(@as(i32, 52), s.exclusive);
    try testing.expectEqual(@as(u32, 0), s.keyboard);
    try testing.expectEqual(@as(u32, 2), s.layer);
    try testing.expectEqualStrings("panel", s.namespace());
    try testing.expectEqual(h.display.outputs()[0].id, s.output);
    try testing.expectEqual(s.sent_serial, s.acked_serial);
    try testing.expect(l.isOn(h.display.outputs()[0].id));
    try testing.expect(!l.isOn(0));

    try testing.expect(l.wantsFrame());
    const f = try drawLayer(&l, 0xff102030);
    try testing.expectEqual(@as(u64, 1600 * 44), f.redraw.area());
    try h.sync();
    try testing.expectEqual([2]i32{ 1600, 44 }, h.comp.bufferSize(l.surface.id).?);
    try testing.expectEqual(@as(?u32, 0xff102030), h.comp.pixel(l.surface.id, 5, 5));
    ev = try h.pump(&l);
    try testing.expectEqual(@as(usize, 1), ev.count(.frame));
    try h.finish();
}

test "a layer surface re-configured, moved and resized answers each change with a commit" {
    var h: Harness = .{};
    h.comp.frames = .held;
    try h.start();
    defer h.finish() catch {};
    var l: LayerSurface = undefined;
    try l.init(&h.display, .{ .layer = .overlay, .size = .{ 200, 60 }, .anchor = .{ .top = true }, .margin = .{ .top = 10 }, .exclusive_zone = -1, .input = &.{} });
    defer l.deinit();
    _ = try h.pump(&l);
    try testing.expectEqual([2]u32{ 200, 60 }, l.size());
    _ = try drawLayer(&l, 0xff000000);
    try h.sync();
    const id = l.surface.id;
    // Clicks pass through: an empty input region.
    try testing.expectEqual(@as(i32, 0), h.comp.surface(id).?.input_rects);

    // The compositor's own configure, while a frame callback is out: answered at once, redrawn whole.
    try h.send(Compositor.configureSized, .{ id, @as(u32, 240), @as(u32, 60) });
    var ev = try h.pump(&l);
    try testing.expectEqual(@as(usize, 1), ev.count(.configure));
    try testing.expectEqual([2]u32{ 240, 60 }, l.size());
    try testing.expect(l.wantsFrame());
    const f = try drawLayer(&l, 0xff000001);
    try testing.expectEqual(@as(u64, 240 * 60), f.redraw.area());

    // A configure with the same size (ryos: a pop-up moved) still needs its commit: a bare one,
    // sent at once, with no frame drawn into a second buffer.
    try h.sync();
    const before = h.comp.surface(id).?.commits;
    const buffers_before = h.comp.surface(id).?.buffer_commits;
    try h.send(Compositor.configureSized, .{ id, @as(u32, 240), @as(u32, 60) });
    _ = try h.pump(&l);
    try testing.expect(!l.wantsFrame());
    try h.sync();
    try testing.expectEqual(before + 1, h.comp.surface(id).?.commits);
    try testing.expectEqual(buffers_before, h.comp.surface(id).?.buffer_commits);

    // Moved by its margin (lull's glass): applied with a bare commit.
    const commits = blk: {
        try h.sync();
        break :blk h.comp.surface(id).?.commits;
    };
    try l.setMargin(.{ .top = 40, .left = 30 });
    try l.setAnchor(.{ .top = true, .left = true });
    try l.setExclusiveZone(0);
    try l.setKeyboard(.exclusive);
    try l.setLayer(.top);
    try l.apply();
    try h.sync();
    var s = h.comp.surface(id).?;
    try testing.expectEqual(commits + 1, s.commits);
    try testing.expectEqual([4]i32{ 40, 0, 0, 30 }, s.margin);
    try testing.expectEqual(A.top | A.left, s.anchor);
    try testing.expectEqual(@as(i32, 0), s.exclusive);
    try testing.expectEqual(@as(u32, 1), s.keyboard);
    try testing.expectEqual(@as(u32, 2), s.layer);
    try testing.expectEqual(layer.Layer.top, l.layer);

    // A new size: the compositor answers with a configure of it.
    try l.setSize(.{ 300, 80 });
    try l.apply();
    ev = try h.pump(&l);
    try testing.expectEqual(@as(usize, 1), ev.count(.configure));
    try testing.expectEqual([2]u32{ 300, 80 }, l.size());
    _ = try drawLayer(&l, 0xff000003);
    try h.sync();
    s = h.comp.surface(id).?;
    try testing.expectEqual([2]i32{ 300, 80 }, h.comp.bufferSize(id).?);
    // A size of 0 with only one edge anchored is refused at `apply`, before it reaches the
    // compositor: nothing is sent, and the last good size and anchors stay.
    try h.sync();
    const sent = h.comp.surface(id).?.commits;
    try l.setSize(.{ 0, 80 });
    try testing.expectError(error.BadSize, l.apply());
    try testing.expectEqual([2]u32{ 300, 80 }, l.requested);
    try testing.expect(l.next_size == null and l.next_anchor == null);
    try h.sync();
    try testing.expectEqual(sent, h.comp.surface(id).?.commits);
    // A size past i32 is refused when staged.
    try testing.expectError(error.BadSize, l.setSize(.{ 1 << 31, 80 }));

    // A top bar turned into a left bar: size and anchors change together, in either order.
    try l.setAnchor(.{ .top = true, .left = true, .right = true });
    try l.setSize(.{ 0, 32 });
    try l.apply();
    ev = try h.pump(&l);
    try testing.expectEqual(@as(usize, 1), ev.count(.configure));
    try testing.expectEqual(@as(u32, 32), l.size()[1]);
    try l.setSize(.{ 32, 0 });
    try l.setAnchor(.{ .left = true, .top = true, .bottom = true });
    try l.apply();
    ev = try h.pump(&l);
    try testing.expectEqual(@as(usize, 1), ev.count(.configure));
    try testing.expectEqual(@as(u32, 32), l.size()[0]);
    try testing.expect(l.anchor.top and l.anchor.bottom and !l.anchor.right);
    try h.sync();
    s = h.comp.surface(id).?;
    try testing.expectEqual(A.top | A.bottom | A.left, s.anchor);
    try h.finish();
}

test "a closed layer surface draws no more, ignores later configures, and says so once" {
    var h: Harness = .{};
    try h.start();
    defer h.finish() catch {};
    var l: LayerSurface = undefined;
    try l.init(&h.display, .{ .size = .{ 100, 30 } });
    defer l.deinit();
    _ = try h.pump(&l);
    _ = try drawLayer(&l, 0xff000000);
    _ = try h.pump(&l);
    try h.send(Compositor.closeLayer, .{l.surface.id});
    var ev = try h.pump(&l);
    try testing.expectEqual(@as(usize, 1), ev.count(.closed));
    try testing.expect(l.closed);
    l.surface.damageAll();
    try testing.expect(!l.wantsFrame());
    try testing.expect(try l.begin() == null);
    try l.apply(); // nothing is sent
    // A late configure and a second closed: acked (a configure must be), but nothing for the app.
    try h.send(Compositor.configureSized, .{ l.surface.id, @as(u32, 50), @as(u32, 50) });
    try h.send(Compositor.closeLayer, .{l.surface.id});
    ev = try h.pump(&l);
    try testing.expectEqual(@as(usize, 0), ev.len);
    try testing.expectEqual([2]u32{ 100, 30 }, l.size());
    try h.finish();
}

test "a layer surface is refused without layer shell, with a bad size, or with focus the shell is too old for" {
    var h: Harness = .{};
    try h.start();
    defer h.finish() catch {};
    var l: LayerSurface = undefined;
    const surfaces = h.comp.surface_count;
    try testing.expectError(error.BadSize, l.init(&h.display, .{ .size = .{ 0, 10 }, .anchor = .{ .top = true } }));
    try testing.expectError(error.BadSize, l.init(&h.display, .{ .size = .{ 10, 0 }, .anchor = .{ .left = true, .right = true } }));
    const shell = h.display.layer_shell;
    h.display.layer_shell = 0;
    try testing.expectError(error.NoLayerShell, l.init(&h.display, .{ .size = .{ 10, 10 } }));
    h.display.layer_shell = shell;
    // `on_demand` came in layer shell version 4.
    h.display.conn.objects[shell].version = 3;
    try testing.expectError(error.Unsupported, l.init(&h.display, .{ .size = .{ 10, 10 }, .keyboard = .on_demand }));
    h.display.conn.objects[shell].version = 4;
    try h.sync();
    // Nothing reached the compositor.
    try testing.expectEqual(surfaces, h.comp.surface_count);

    try l.init(&h.display, .{ .size = .{ 10, 10 }, .keyboard = .on_demand });
    defer l.deinit();
    try h.sync();
    try testing.expectEqual(@as(u32, 2), h.comp.surface(l.surface.id).?.keyboard);
    h.display.conn.objects[shell].version = 3;
    try testing.expectError(error.Unsupported, l.setKeyboard(.on_demand));
    h.display.conn.objects[shell].version = 4;
    // `set_layer` came in version 2.
    const version = h.display.conn.objects[l.role].version;
    h.display.conn.objects[l.role].version = 1;
    try testing.expectError(error.Unsupported, l.setLayer(.overlay));
    h.display.conn.objects[l.role].version = version;
    try testing.expectEqual(layer.Layer.top, l.layer);
    try h.finish();
}

test "a layer surface placed by the compositor learns its output from enter and leave" {
    var h: Harness = .{};
    h.comp.output_count = 2;
    h.comp.outputs[1] = .{ .name = "OUT-2" };
    try h.start();
    defer h.finish() catch {};
    var l: LayerSurface = undefined;
    try l.init(&h.display, .{ .size = .{ 50, 50 } });
    defer l.deinit();
    _ = try h.pump(&l);
    try testing.expectEqual(@as(u32, 0), l.entered);
    try h.send(Compositor.sendEnter, .{ l.surface.id, @as(usize, 1) });
    _ = try h.pump(&l);
    const second = h.display.outputNamed("OUT-2").?.id;
    try testing.expectEqual(second, l.entered);
    try testing.expect(l.isOn(second));
    try testing.expect(!l.isOn(h.display.outputNamed("OUT-1").?.id));
    try h.finish();
}

/// Hands every message to the display, then the set; collects what the set reports.
fn pumpSet(h: *Harness, set: *layer.Set) !struct { changes: [4]layer.Change = undefined, change_count: usize = 0, events: [8]layer.SetEvent = undefined, event_count: usize = 0 } {
    try h.sync();
    var out: @typeInfo(@typeInfo(@TypeOf(pumpSet)).@"fn".return_type.?).error_union.payload = .{};
    while (try h.display.next()) |m| {
        if (try h.display.handle(m)) |e| if (try set.displayEvent(e)) |change| {
            out.changes[out.change_count] = change;
            out.change_count += 1;
        };
        if (try set.handle(m)) |e| {
            out.events[out.event_count] = e;
            out.event_count += 1;
        }
    }
    return out;
}

test "a set puts one surface on every output and follows outputs coming and going" {
    var h: Harness = .{};
    h.comp.output_count = 2;
    h.comp.outputs[0] = .{ .name = "DP-1", .size = .{ 1920, 1080 } };
    h.comp.outputs[1] = .{ .name = "DP-2", .size = .{ 1280, 1024 } };
    try h.start();
    defer h.finish() catch {};
    var set: layer.Set = undefined;
    try set.init(&h.display, .{ .layer = .background, .namespace = "wallpaper", .anchor = .all, .exclusive_zone = -1 }, null);
    defer set.deinit();
    try testing.expectEqual(@as(usize, 2), set.count());
    var got = try pumpSet(&h, &set);
    try testing.expectEqual(@as(usize, 2), got.event_count);
    for (got.events[0..2]) |e| try testing.expect(e.event == .configure);
    const one = set.on(h.display.outputNamed("DP-1").?.id).?;
    const two = set.on(h.display.outputNamed("DP-2").?.id).?;
    try testing.expectEqual([2]u32{ 1920, 1080 }, one.size());
    try testing.expectEqual([2]u32{ 1280, 1024 }, two.size());

    // Plugged in: the global, then its description, then the new surface's configure.
    try h.send(Compositor.addOutput, .{root.testing.OutputSpec{ .name = "HDMI-A-1", .size = .{ 800, 600 } }});
    got = try pumpSet(&h, &set);
    got = try pumpSet(&h, &set);
    try testing.expectEqual(@as(usize, 1), got.change_count);
    const slot = got.changes[0].added;
    try testing.expectEqual(@as(usize, 3), set.count());
    got = try pumpSet(&h, &set);
    try testing.expectEqual(@as(usize, 1), got.event_count);
    try testing.expectEqual(slot, got.events[0].slot);
    try testing.expectEqual([2]u32{ 800, 600 }, set.get(slot).?.size());

    // Pulled out: its surface goes with it; the compositor's `closed` for it finds nobody.
    const surface_id = set.get(slot).?.surface.id;
    try h.send(Compositor.removeOutput, .{@as(usize, 2)});
    got = try pumpSet(&h, &set);
    try testing.expectEqual(@as(usize, 1), got.change_count);
    try testing.expectEqual(slot, got.changes[0].removed);
    try testing.expectEqual(@as(usize, 0), got.event_count);
    try testing.expectEqual(@as(usize, 2), set.count());
    try testing.expect(set.get(slot) == null);
    try h.sync();
    try testing.expect(h.comp.surface(surface_id).?.destroyed);

    // Closed by the compositor: dropped, then brought back by `fill`.
    const closed_on = one.output;
    try h.send(Compositor.closeLayer, .{one.surface.id});
    got = try pumpSet(&h, &set);
    try testing.expectEqual(@as(usize, 1), got.event_count);
    try testing.expect(got.events[0].event == .closed);
    try testing.expectEqual(closed_on, got.events[0].output);
    try testing.expectEqual(@as(usize, 1), set.count());
    try testing.expect(set.on(closed_on) == null);
    // Not at once (lull's `come_back`): a compositor that closes on purpose isn't fought.
    const at = set.deadline() orelse return error.NoDeadline;
    try testing.expectEqual(@as(usize, 0), try set.fillAt(at - 1));
    try testing.expectEqual(@as(usize, 1), try set.fillAt(at));
    try testing.expectEqual(@as(?u64, null), set.deadline());
    try testing.expectEqual(@as(usize, 0), try set.fill());
    got = try pumpSet(&h, &set);
    try testing.expectEqual([2]u32{ 1920, 1080 }, set.on(closed_on).?.size());
    try h.finish();
}

test "a set's deadline still says when once the time has passed, until fill" {
    var h: Harness = .{};
    try h.start();
    defer h.finish() catch {};
    var set: layer.Set = undefined;
    try set.init(&h.display, .{ .layer = .background, .namespace = "wallpaper", .anchor = .all, .exclusive_zone = -1 }, null);
    defer set.deinit();
    _ = try pumpSet(&h, &set);
    const l = set.get(0) orelse return error.NoSurface;
    const closed_on = l.output;
    try h.send(Compositor.closeLayer, .{l.surface.id});
    _ = try pumpSet(&h, &set);
    try testing.expect(set.on(closed_on) == null);
    // The clock crossed the time between the update's `fill` and the loop asking `deadline`: the
    // loop must wake at once, not sleep with no timeout (zui review 2026-12-09).
    for (&set.back) |*b| if (b.output == closed_on) {
        b.at = 1;
    };
    try testing.expectEqual(@as(?u64, 1), set.deadline());
    // An entry whose output is gone is cleared once its time has come too, so it can't keep the
    // loop awake.
    for (&set.back) |*b| if (b.output == 0) {
        b.* = .{ .output = 9999, .at = 2 };
        break;
    };
    try testing.expectEqual(@as(usize, 1), try set.fill());
    try testing.expectEqual(@as(?u64, null), set.deadline());
    _ = try pumpSet(&h, &set);
    try h.finish();
}

test "a set named for one output stays on it, and ignores others plugged in" {
    var h: Harness = .{};
    h.comp.output_count = 2;
    h.comp.outputs[0] = .{ .name = "DP-1" };
    h.comp.outputs[1] = .{ .name = "HDMI-A-1", .size = .{ 1024, 768 } };
    try h.start();
    defer h.finish() catch {};
    var set: layer.Set = undefined;
    try set.init(&h.display, .{ .layer = .overlay, .size = .{ 120, 40 }, .anchor = .{ .top = true } }, "HDMI-A-1");
    defer set.deinit();
    try testing.expectEqual(@as(usize, 1), set.count());
    const id = h.display.outputNamed("HDMI-A-1").?.id;
    try testing.expect(set.on(id) != null);
    try h.sync();
    try testing.expectEqual(id, h.comp.surface(set.on(id).?.surface.id).?.output);
    try h.send(Compositor.addOutput, .{root.testing.OutputSpec{ .name = "DP-2" }});
    var got = try pumpSet(&h, &set);
    got = try pumpSet(&h, &set);
    try testing.expectEqual(@as(usize, 0), got.change_count);
    try testing.expectEqual(@as(usize, 1), set.count());
    // An output that goes and isn't this one changes nothing.
    try h.send(Compositor.removeOutput, .{@as(usize, 0)});
    got = try pumpSet(&h, &set);
    try testing.expectEqual(@as(usize, 0), got.change_count);
    try testing.expectEqual(@as(usize, 1), set.count());
    try testing.expect(set.get(99) == null);
    // Its own output goes, and comes back (a monitor turned off and on): the surface follows.
    try h.send(Compositor.removeOutput, .{@as(usize, 1)});
    got = try pumpSet(&h, &set);
    try testing.expectEqual(@as(usize, 1), got.change_count);
    try testing.expect(got.changes[0] == .removed);
    try testing.expectEqual(@as(usize, 0), set.count());
    try h.send(Compositor.addOutput, .{root.testing.OutputSpec{ .name = "HDMI-A-1", .size = .{ 1024, 768 } }});
    got = try pumpSet(&h, &set);
    got = try pumpSet(&h, &set);
    try testing.expectEqual(@as(usize, 1), set.count());
    const back = h.display.outputNamed("HDMI-A-1").?.id;
    try testing.expect(back != id);
    try testing.expect(set.on(back) != null);
    try h.finish();
}

test "a catcher stretches one clear pixel over the output and catches only where told" {
    var h: Harness = .{};
    h.comp.outputs[0] = .{ .size = .{ 1920, 1080 } };
    try h.start();
    defer h.finish() catch {};
    var k: Catcher = undefined;
    try k.init(&h.display, .{ .namespace = "dock", .output = h.display.outputs()[0].id });
    defer k.deinit();
    try testing.expect(!k.wantsCommit());
    try k.present(); // not configured yet: nothing
    const ev = try h.pump(&k);
    try testing.expectEqual(@as(usize, 1), ev.count(.configure));
    try testing.expect(k.wantsCommit());
    try k.present();
    try testing.expect(!k.wantsCommit());
    try h.sync();
    const id = k.layer.surface.id;
    var s = h.comp.surface(id).?;
    try testing.expectEqual(@as(u32, 15), s.anchor);
    try testing.expectEqual(@as(i32, -1), s.exclusive);
    try testing.expectEqual(@as(u32, 3), s.layer);
    try testing.expectEqualStrings("dock", s.namespace());
    try testing.expectEqual([2]i32{ 1, 1 }, h.comp.bufferSize(id).?);
    try testing.expectEqual([2]i32{ 1920, 1080 }, s.destination);
    try testing.expectEqual(@as(?u32, 0), h.comp.pixel(id, 0, 0));
    // It catches nothing until told where (lull: where the pill is).
    try testing.expectEqual(@as(i32, 0), s.input_rects);
    const commits = s.commits;

    try k.setRegion(&.{.{ 860, 16, 200, 48 }});
    try k.present();
    try k.present(); // nothing changed: no second commit
    try h.sync();
    s = h.comp.surface(id).?;
    try testing.expectEqual(commits + 1, s.commits);
    try testing.expectEqual(@as(i32, 1), s.input_rects);
    try testing.expectEqual([4]i32{ 860, 16, 1060, 64 }, s.input_bounds);
    // The pixel is attached once; later commits keep it.
    try testing.expectEqual(@as(u32, 1), s.buffer_commits);

    // Everywhere (ryos: any click outside a pop-up), and a new output size.
    try k.setRegion(null);
    try h.send(Compositor.configureSized, .{ id, @as(u32, 2560), @as(u32, 1440) });
    _ = try h.pump(&k);
    try k.present();
    try h.sync();
    s = h.comp.surface(id).?;
    try testing.expectEqual(@as(i32, -1), s.input_rects);
    try testing.expectEqual([2]i32{ 2560, 1440 }, s.destination);
    try testing.expectEqual(@as(u32, 1), s.buffer_commits);
    try h.finish();
}

test "a catcher without a viewporter shows a full-size buffer it never writes" {
    var h: Harness = .{};
    h.comp.offer_fractional = false; // no viewporter, no fractional scale
    h.comp.outputs[0] = .{ .size = .{ 640, 480 } };
    try h.start();
    defer h.finish() catch {};
    var k: Catcher = undefined;
    try k.init(&h.display, .{ .region = null });
    defer k.deinit();
    try testing.expectEqual(@as(u32, 0), k.viewport);
    _ = try h.pump(&k);
    try k.present();
    try h.sync();
    const id = k.layer.surface.id;
    try testing.expectEqual([2]i32{ 640, 480 }, h.comp.bufferSize(id).?);
    try testing.expectEqual(@as(?u32, 0), h.comp.pixel(id, 320, 240));
    try testing.expectEqual(@as(i32, -1), h.comp.surface(id).?.input_rects);
    try h.finish();
}

test "a catcher without a viewporter sends a new scale even when its pixels stay the same" {
    // From the review of the ZUI-07 fix: 640×480 at 1×, then 320×240 at 2×, is the same buffer.
    var h: Harness = .{};
    h.comp.offer_fractional = false;
    h.comp.outputs[0] = .{ .size = .{ 640, 480 } };
    try h.start();
    defer h.finish() catch {};
    var k: Catcher = undefined;
    try k.init(&h.display, .{ .region = null });
    defer k.deinit();
    _ = try h.pump(&k);
    try k.present();
    try h.sync();
    const id = k.layer.surface.id;
    try testing.expectEqual(@as(i32, 1), h.comp.surface(id).?.buffer_scale);
    try h.send(Compositor.sendScale, .{ id, @as(u32, 240) });
    try h.send(Compositor.configureSized, .{ id, @as(u32, 320), @as(u32, 240) });
    _ = try h.pump(&k);
    try k.present();
    try h.sync();
    try testing.expectEqual([2]i32{ 640, 480 }, h.comp.bufferSize(id).?);
    try testing.expectEqual(@as(i32, 2), h.comp.surface(id).?.buffer_scale);
    try h.finish();
}

test "a catcher with a viewporter but no fractional scaling makes its own viewport" {
    var h: Harness = .{};
    try h.start();
    defer h.finish() catch {};
    // Take fractional scaling away after binding: the surface gets no viewport of its own.
    h.display.fractional = 0;
    var k: Catcher = undefined;
    try k.init(&h.display, .{});
    defer k.deinit();
    try testing.expect(k.viewport != 0 and k.layer.surface.viewport == 0);
    _ = try h.pump(&k);
    try k.present();
    try h.sync();
    try testing.expectEqual([2]i32{ 1920, 1080 }, h.comp.surface(k.layer.surface.id).?.destination);
    try h.finish();
}

// ---- Lock surfaces ----

const Lock = root.Lock;
const LockEvent = root.lock.LockEvent;

/// What a pump of the lock saw.
const LockSeen = struct {
    locked: usize = 0,
    finished: ?bool = null,
    configures: usize = 0,
    changes: usize = 0,
};

/// Hands every message to the display, then the lock (and display events to it).
fn pumpLock(h: *Harness, k: *Lock) !LockSeen {
    try h.sync();
    var seen: LockSeen = .{};
    while (try h.display.next()) |m| {
        if (try h.display.handle(m)) |e| if (try k.displayEvent(e)) |_| {
            seen.changes += 1;
        };
        if (try k.handle(m)) |e| switch (e) {
            .locked => seen.locked += 1,
            .finished => |was| seen.finished = was,
            .surface => |s| if (s.event == .configure) {
                seen.configures += 1;
            },
        };
    }
    return seen;
}

/// Draws every lock surface that wants a frame; returns how many it drew.
fn drawLocks(k: *Lock, color: u32) !usize {
    var n: usize = 0;
    for (0..k.slots.len) |i| if (k.get(i)) |l| if (l.wantsFrame()) {
        const f = (try l.begin()) orelse continue;
        @memset(f.pixels, color);
        try l.present(&f);
        n += 1;
    };
    return n;
}

test "a lock covers every output at the size the compositor dictates, then unlocks" {
    var h: Harness = .{};
    h.comp.lock_held = true; // the compositor waits for the first frames before `locked`
    h.comp.output_count = 2;
    h.comp.outputs[0] = .{ .name = "DP-1", .size = .{ 1920, 1080 } };
    h.comp.outputs[1] = .{ .name = "DP-2", .size = .{ 1280, 1024 }, .scale = 2 };
    try h.start();
    defer h.finish() catch {};
    var k: Lock = undefined;
    try k.init(&h.display, .{});
    defer k.deinit();
    try testing.expectEqual(@as(usize, 2), k.count());
    try testing.expectEqual(root.lock.State.asking, k.state);
    try testing.expect(k.active());
    var seen = try pumpLock(&h, &k);
    try testing.expectEqual(@as(usize, 2), seen.configures);
    try testing.expectEqual(@as(usize, 0), seen.locked);
    const one = k.on(h.display.outputNamed("DP-1").?.id).?;
    const two = k.on(h.display.outputNamed("DP-2").?.id).?;
    try testing.expectEqual([2]u32{ 1920, 1080 }, one.size());
    try testing.expectEqual([2]u32{ 1280, 1024 }, two.size());
    // Drawn before `locked`: the compositor may wait for these frames.
    try testing.expectEqual(@as(usize, 2), try drawLocks(&k, 0xff101010));
    try testing.expectError(error.NotLocked, k.unlock());

    try h.send(Compositor.answerLock, .{});
    seen = try pumpLock(&h, &k);
    try testing.expectEqual(@as(usize, 1), seen.locked);
    try testing.expectEqual(root.lock.State.locked, k.state);
    try h.sync();
    try testing.expectEqual(@as(?u32, 0xff101010), h.comp.pixel(one.surface.id, 100, 100));
    const one_id = one.surface.id;

    try k.unlock();
    try testing.expectEqual(root.lock.State.unlocked, k.state);
    try testing.expectEqual(@as(usize, 0), k.count());
    try testing.expect(!k.active());
    try testing.expectError(error.NotLocked, k.unlock());
    // As the protocol asks of a locker about to exit: make sure the compositor got it.
    const Ignore = struct {
        pub const HandleError = error{};
        pub fn handle(_: *@This(), _: wl.Message) error{}!void {}
    };
    var ignore: Ignore = .{};
    try h.display.conn.roundtrip(&ignore);
    try h.sync();
    try testing.expect(h.comp.unlocked);
    try testing.expect(h.comp.surface(one_id).?.destroyed);
    try h.finish();
}

test "a refused lock is finished, destroyed the right way, and leaves no surfaces" {
    var h: Harness = .{};
    h.comp.lock_succeeds = false; // another locker holds the session
    try h.start();
    defer h.finish() catch {};
    var k: Lock = undefined;
    try k.init(&h.display, .{});
    defer k.deinit();
    const seen = try pumpLock(&h, &k);
    try testing.expectEqual(@as(?bool, false), seen.finished);
    try testing.expectEqual(root.lock.State.finished, k.state);
    try testing.expectEqual(@as(usize, 0), k.count());
    try testing.expectError(error.NotLocked, k.unlock());
    try h.sync();
    try testing.expect(h.comp.lock_destroyed);
    try testing.expect(!h.comp.unlocked);
    // A new output now gets no lock surface.
    try h.send(Compositor.addOutput, .{root.testing.OutputSpec{ .name = "HDMI-A-1" }});
    _ = try pumpLock(&h, &k);
    _ = try pumpLock(&h, &k);
    try testing.expectEqual(@as(usize, 0), k.count());
    try h.finish();
}

test "a lock the compositor ends after locked is unlocked and destroyed" {
    var h: Harness = .{};
    try h.start();
    defer h.finish() catch {};
    var k: Lock = undefined;
    try k.init(&h.display, .{});
    defer k.deinit();
    var seen = try pumpLock(&h, &k);
    try testing.expectEqual(@as(usize, 1), seen.locked);
    _ = try drawLocks(&k, 0xff000000);
    try h.send(Compositor.finishLock, .{});
    seen = try pumpLock(&h, &k);
    try testing.expectEqual(@as(?bool, true), seen.finished);
    try testing.expectEqual(@as(usize, 0), k.count());
    try h.sync();
    try testing.expect(h.comp.unlocked);
    try testing.expect(!h.comp.lock_destroyed);
    try h.finish();
}

test "outputs plugged in while locked are covered at once, and pulled out ones let go" {
    var h: Harness = .{};
    try h.start();
    defer h.finish() catch {};
    var k: Lock = undefined;
    try k.init(&h.display, .{});
    defer k.deinit();
    _ = try pumpLock(&h, &k);
    _ = try drawLocks(&k, 0xff000000);
    try h.send(Compositor.addOutput, .{root.testing.OutputSpec{ .name = "HDMI-A-1", .size = .{ 1024, 768 } }});
    // The global: the display binds it, and the lock covers it then, before its description.
    var seen = try pumpLock(&h, &k);
    try testing.expectEqual(@as(usize, 1), seen.changes);
    try testing.expectEqual(@as(usize, 2), k.count());
    // Its description changes nothing; the lock surface's configure comes with it.
    seen = try pumpLock(&h, &k);
    try testing.expectEqual(@as(usize, 0), seen.changes);
    try testing.expectEqual(@as(usize, 2), k.count());
    if (seen.configures == 0) seen = try pumpLock(&h, &k);
    try testing.expectEqual(@as(usize, 1), seen.configures);
    const added = k.on(h.display.outputNamed("HDMI-A-1").?.id).?;
    try testing.expectEqual([2]u32{ 1024, 768 }, added.size());
    try testing.expectEqual(@as(usize, 1), try drawLocks(&k, 0xff222222));
    try h.sync();
    try testing.expectEqual([2]i32{ 1024, 768 }, h.comp.bufferSize(added.surface.id).?);
    const added_id = added.surface.id;

    try h.send(Compositor.removeOutput, .{@as(usize, 1)});
    seen = try pumpLock(&h, &k);
    try testing.expectEqual(@as(usize, 1), seen.changes);
    try testing.expectEqual(@as(usize, 1), k.count());
    try h.sync();
    try testing.expect(h.comp.surface(added_id).?.destroyed);
    try k.unlock();
    try h.finish();
}

test "an output pulled out before it was described takes its lock surface with it" {
    var h: Harness = .{};
    try h.start();
    defer h.finish() catch {};
    var k: Lock = undefined;
    try k.init(&h.display, .{});
    defer k.deinit();
    _ = try pumpLock(&h, &k);
    try testing.expectEqual(@as(usize, 1), k.count());
    // Plugged in and pulled out before the client reads anything: the global and its removal
    // arrive together, and the bind that crossed the removal is never described.
    try h.send(Compositor.addOutput, .{root.testing.OutputSpec{ .name = "HDMI-A-1" }});
    try h.send(Compositor.removeOutput, .{@as(usize, 1)});
    var removed: usize = 0;
    try h.sync();
    while (try h.display.next()) |m| {
        if (try h.display.handle(m)) |e| {
            if (e == .output_removed) removed += 1;
            _ = try k.displayEvent(e);
        }
        _ = try k.handle(m);
    }
    // `output_bound` gave it a lock surface at once; its removal must take it away again, though
    // no `output_added` ever came (zui review 2026-12-09).
    try testing.expectEqual(@as(usize, 1), removed);
    try testing.expectEqual(@as(usize, 1), k.count());
    try testing.expectEqual(@as(usize, 1), h.display.outputs().len);
    _ = try pumpLock(&h, &k);
    try testing.expectEqual(@as(usize, 1), k.count());
    try k.unlock();
    try h.finish();
}

test "lock surfaces draw at the preferred scale and still match the dictated size" {
    inline for (.{ true, false }) |fractional| {
        var h: Harness = .{};
        h.comp.offer_fractional = fractional;
        h.comp.fractional_scale = 150;
        h.comp.whole_scale = 2;
        h.comp.outputs[0] = .{ .size = .{ 800, 600 } };
        try h.start();
        defer h.finish() catch {};
        var k: Lock = undefined;
        try k.init(&h.display, .{});
        defer k.deinit();
        _ = try pumpLock(&h, &k);
        try testing.expectEqual(@as(usize, 1), try drawLocks(&k, 0xff000000));
        try h.sync();
        const id = k.get(0).?.surface.id;
        // 1.25× (150/120) through the viewport, or 2× as the buffer scale; the fake checks the size.
        const want: [2]i32 = if (fractional) .{ 1000, 750 } else .{ 1600, 1200 };
        try testing.expectEqual(want, h.comp.bufferSize(id).?);
        try k.unlock();
        try h.finish();
    }
}

test "a lock is refused without the manager, and deinit while locked keeps the session locked" {
    var h: Harness = .{};
    try h.start();
    defer h.finish() catch {};
    var k: Lock = undefined;
    const manager = h.display.lock_manager;
    h.display.lock_manager = 0;
    try testing.expectError(error.NoSessionLock, k.init(&h.display, .{}));
    h.display.lock_manager = manager;

    try k.init(&h.display, .{});
    _ = try pumpLock(&h, &k);
    try testing.expectEqual(root.lock.State.locked, k.state);
    k.deinit();
    try h.sync();
    // No `destroy` (a protocol error once locked) and no unlock: the session stays locked.
    try testing.expect(!h.comp.lock_destroyed and !h.comp.unlocked);
    try testing.expect(h.comp.surface(h.comp.surfaces[0].id).?.destroyed);

    // Dropped while still asked for, with no answer yet: left alone, since the compositor may
    // already have sent `locked` (and `destroy` after it is a protocol error).
    h.comp.lock_held = true;
    var again: Lock = undefined;
    try again.init(&h.display, .{});
    try h.sync();
    again.deinit();
    try h.sync();
    try testing.expect(!h.comp.lock_destroyed);

    // Dropped while asked for, with the compositor's `finished` already read but not handled:
    // `destroy`, as the protocol wants after a refusal.
    var third: Lock = undefined;
    try third.init(&h.display, .{});
    try h.sync();
    try h.send(Compositor.finishLock, .{});
    while (!try h.display.conn.fill()) {}
    third.deinit();
    try h.sync();
    try testing.expect(h.comp.lock_destroyed);
    try h.finish();
}

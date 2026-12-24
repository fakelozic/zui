//! The examples in docs/concepts/surfaces.md and docs/concepts/loop.md, compiled and run against
//! the scripted compositor (testing.zig). Each region between `// snippet:` and `// end-snippet`
//! is copied into the pages by `zig build docsnip`.
//!
//! Every test here runs to its end on its own: the compositor closes the window after a set
//! number of frames (`close_after_frames`), and its watchdog shuts the socket down if a message
//! is lost, so a broken example fails instead of hanging.

const std = @import("std");
const os = @import("os");
const wl = @import("wl");
const draw = @import("draw");
const surface = @import("root.zig");
const testing = std.testing;
const linux = std.os.linux;

/// How long any one of these examples may take before the compositor gives up on it.
const watchdog_ns = 5 * std.time.ns_per_s;

/// The real start, against the compositor named by the environment. Compiled, never run here.
fn connect(environ: os.Environ) !void {
    // snippet: connect
    var display: surface.Display = undefined;
    try display.init(environ); // connects, binds the globals, learns the outputs
    defer display.deinit();
    // end-snippet
}

comptime {
    _ = &connect;
}

// snippet: app
/// A window with one rounded box on it. It draws only when a frame is wanted, and only what the
/// buffer it was given must redraw.
const App = struct {
    display: *surface.Display,
    window: surface.Toplevel = undefined,
    background: draw.Color = .hex(0x20242c),
    accent: draw.Color = .hex(0x6aa0ff),
    /// Shows what is behind the window, blurred, while the compositor does that.
    glass: bool = false,
    closing: bool = false,

    /// Every Wayland message: the display's own (outputs, pings), then the window's.
    pub fn handle(app: *App, m: wl.Message) !void {
        if (try app.display.handle(m)) |event| switch (event) {
            // Blur came or went while the window is open: its background is another now (`update`).
            .blur => if (app.glass) app.window.surface.damageAll(),
            else => {},
        };
        if (try app.window.handle(m)) |event| switch (event) {
            .close => app.closing = true,
            // configure, scale, frame, visible: `wantsFrame` already knows what they mean.
            else => {},
        };
    }

    /// After every message is handled: draw if a frame is wanted, then say when to wake.
    pub fn update(app: *App, loop: *surface.Loop) !void {
        if (app.closing) return loop.stop();
        _ = app.window.surface.check(os.sys.monoNs()); // `.visible = false` once frames stop
        if (app.window.wantsFrame()) {
            if (try app.window.begin()) |frame| {
                var canvas = frame.canvas(); // logical pixels in, device pixels out
                // Without blur, what is behind would show sharp through the text: solid then.
                const background = if (app.glass and app.display.blur) app.background.withAlpha(0.88) else app.background;
                for (frame.redraw.items()) |dirty| {
                    canvas.clip = dirty;
                    canvas.clear(dirty, background);
                    canvas.box(.{ .x = 16, .y = 16, .w = 120, .h = 40 }, .{ .radius = 10, .fill = app.accent });
                }
                try app.window.present(&frame); // asks for the next frame callback too
            }
        }
        loop.wakeAt(app.window.surface.deadline()); // when to check again; never without `check` above
    }
};
// end-snippet

// snippet: chrome
/// A window without a title bar: round corners, blur behind them, resized from its edges.
const Frameless = struct {
    window: surface.Toplevel = undefined,
    chrome: surface.Chrome = .{},

    /// A press at (`x`, `y`) of the window. True when it began a resize: the edges come before
    /// anything inside the window. `input.Shape.forEdge(edge)` is the cursor over an edge.
    fn pressed(app: *Frameless, seat: u32, serial: u32, x: f32, y: f32) !bool {
        const edge = app.chrome.edgeAt(&app.window, x, y);
        if (edge == 0) return false;
        try app.window.resize(seat, serial, edge);
        return true;
    }

    fn paint(app: *Frameless) !void {
        // Sends nothing until the size, scale, state or blur changes; then all of it is drawn again.
        if (try app.chrome.blur(&app.window)) app.window.surface.damageAll();
        if (!app.window.wantsFrame()) return;
        const frame = (try app.window.begin()) orelse return;
        const redraw = frame.redraw.items();
        var canvas = frame.canvas();
        for (redraw) |dirty| {
            canvas.clip = dirty;
            canvas.clear(dirty, if (app.chrome.glassy(&app.window)) .hexAlpha(0x20242c, 0.88) else .hex(0x20242c));
        }
        // Last: cuts the corners and draws the outline, inside what was painted.
        app.chrome.finish(&app.window, frame.pixels, frame.width, frame.height, frame.scale, redraw);
        try app.window.present(&frame);
    }
};
// end-snippet

/// A scripted compositor and a display on it, for one example.
fn startDisplay(comp: *surface.testing.Compositor, display: *surface.Display) !void {
    comp.watchdog_ns = watchdog_ns;
    const conn = try comp.start();
    display.initConn(conn) catch |err| {
        comp.join() catch {};
        return err;
    };
}

/// Closes the display, waits for the compositor, and fails on anything it saw wrong.
fn finish(comp: *surface.testing.Compositor, display: *surface.Display) !void {
    display.deinit();
    try comp.join();
    for (0..@min(comp.problem_count, comp.problems.len)) |i| std.debug.print("compositor: {s}\n", .{comp.problem(i)});
    try testing.expectEqual(@as(usize, 0), comp.problem_count);
}

test "the docs' example: a window drawn by Loop until the compositor closes it" {
    var comp: surface.testing.Compositor = .{ .close_after_frames = 1 };
    var display: surface.Display = undefined;
    try startDisplay(&comp, &display);
    var app: App = .{ .display = &display };
    {
        errdefer {
            display.deinit();
            comp.join() catch {};
        }
        // snippet: start
        try app.window.init(&display, .{ .title = "Hello", .app_id = "org.example.hello", .size = .{ 320, 200 } });
        defer app.window.deinit();
        var loop = surface.Loop.init(&display.conn);
        // end-snippet
        // snippet: run
        try loop.run(&app); // dispatch, update, wait; until `stop`
        // end-snippet
        try testing.expect(app.closing);
        try comp.sync(&display.conn);
        const shown = comp.surface(app.window.surface.id).?;
        try testing.expectEqual(@as(u32, 1), shown.buffer_commits);
        // The box's middle has the accent colour; the corner the background.
        try testing.expectEqual(@as(?u32, 0xff6aa0ff), comp.pixel(app.window.surface.id, 70, 36));
        try testing.expectEqual(@as(?u32, 0xff20242c), comp.pixel(app.window.surface.id, 2, 2));
        // It slept in `poll` between frames, and never spun.
        try testing.expect(loop.sleeps >= 1);
    }
    try finish(&comp, &display);
}

test "the docs' example: the same window in the app's own poll loop" {
    var comp: surface.testing.Compositor = .{ .close_after_frames = 1 };
    var display: surface.Display = undefined;
    try startDisplay(&comp, &display);
    var app: App = .{ .display = &display };
    {
        errdefer {
            display.deinit();
            comp.join() catch {};
        }
        try app.window.init(&display, .{ .title = "Hello", .size = .{ 160, 100 } });
        defer app.window.deinit();
        // The app's own descriptor: here an eventfd a timer thread could poke.
        const own = try os.sys.eventFd();
        defer os.sys.close(own);
        var loop = surface.Loop.init(&display.conn);
        var turns: u32 = 0;
        while (true) : (turns += 1) {
            if (turns > 1000) return error.Stuck;
            // snippet: own-loop
            // 1. Every message already read, then what the socket has (a bounded number of reads).
            try loop.dispatch(&app);
            if (app.closing) break;
            // 2. Draw, if a frame is wanted (`update` without a `Loop` would do the same).
            if (app.window.wantsFrame()) if (try app.window.begin()) |frame| {
                var canvas = frame.canvas();
                for (frame.redraw.items()) |dirty| canvas.clear(dirty, app.accent);
                try app.window.present(&frame);
            };
            // 3. Send, then sleep until the socket, the app's own fd or the next deadline.
            display.flush() catch |err| if (err != error.WouldBlock) return err;
            var fds = [_]linux.pollfd{
                .{ .fd = display.conn.fd, .events = display.conn.pollEvents(), .revents = 0 },
                .{ .fd = own, .events = linux.POLL.IN, .revents = 0 },
            };
            // Never sleep while a whole message waits in the buffer: the socket may stay quiet.
            const deadline = app.window.surface.deadline(); // null: nothing to check later
            const timeout: ?u64 = if (display.conn.pending()) 0 else if (deadline) |d| d -| os.sys.monoNs() else null;
            try os.sys.poll(&fds, timeout);
            _ = app.window.surface.check(os.sys.monoNs()); // `.visible = false` once frames stop
            // end-snippet
        }
        try comp.sync(&display.conn);
        try testing.expectEqual(@as(u32, 1), comp.surface(app.window.surface.id).?.buffer_commits);
        try testing.expectEqual(@as(?u32, 0xff6aa0ff), comp.pixel(app.window.surface.id, 80, 50));
    }
    try finish(&comp, &display);
}

test "the docs' example: outputs coming and going" {
    var comp: surface.testing.Compositor = .{};
    comp.outputs[0] = .{ .name = "DP-1", .size = .{ 2560, 1440 }, .scale = 2 };
    var display: surface.Display = undefined;
    try startDisplay(&comp, &display);
    {
        errdefer {
            display.deinit();
            comp.join() catch {};
        }
        var names: [4][16]u8 = undefined;
        var count: usize = 0;
        var removed: usize = 0;
        // snippet: outputs
        const screen = display.outputNamed("DP-1") orelse &display.outputs()[0];
        // screen.width × screen.height: its logical size; screen.scale: its whole scale;
        // screen.id: the `wl_output` a layer or lock surface is put on.
        // end-snippet
        try testing.expectEqualStrings("DP-1", screen.name());
        try testing.expectEqual(@as(i32, 2560), screen.width);
        try comp.send(&display.conn, surface.testing.Compositor.addOutput, .{surface.testing.OutputSpec{ .name = "HDMI-A-1" }});
        // The global, then (one exchange later) its description.
        for (0..2) |_| {
            try comp.sync(&display.conn);
            while (try display.next()) |m| {
                // snippet: output-events
                if (try display.handle(m)) |event| switch (event) {
                    .output_added => |id| {
                        const o = display.output(id).?; // fully described: name, size, scale
                        @memcpy(names[count][0..o.name().len], o.name());
                        count += 1;
                    },
                    .output_bound => {}, // bound, description still coming (a lock covers it now)
                    .output_changed => {}, // a new mode, scale or position
                    .output_removed => |gone| {
                        _ = gone.name(); // its last description; put surfaces on it away
                        removed += 1;
                    },
                    .blur => {}, // the compositor switched blur on or off
                };
                // end-snippet
            }
        }
        try testing.expectEqual(@as(usize, 1), count);
        try testing.expectEqualStrings("HDMI-A-1", names[0][0..8]);
        try comp.send(&display.conn, surface.testing.Compositor.removeOutput, .{@as(usize, 1)});
        try comp.sync(&display.conn);
        while (try display.next()) |m| if (try display.handle(m)) |event| {
            if (event == .output_removed) removed += 1;
        };
        try testing.expectEqual(@as(usize, 1), removed);
    }
    try finish(&comp, &display);
}

test "the docs' example: see-through glass with blur behind it" {
    var comp: surface.testing.Compositor = .{ .close_after_frames = 1 };
    var display: surface.Display = undefined;
    try startDisplay(&comp, &display);
    var app: App = .{ .display = &display };
    {
        errdefer {
            display.deinit();
            comp.join() catch {};
        }
        // snippet: glass
        try app.window.init(&display, .{ .size = .{ 320, 200 }, .surface = .{ .format = .argb8888 } });
        defer app.window.deinit();
        // Blur what is behind the window, whatever its size: the compositor cuts the region to it
        // (logical pixels; nothing happens without the protocol).
        try app.window.setBlur(&.{.{ 0, 0, 1 << 15, 1 << 15 }});
        // `update` paints see-through only while there is blur.
        app.glass = true;
        // end-snippet
        var loop = surface.Loop.init(&display.conn);
        try loop.run(&app);
        try comp.sync(&display.conn);
        const s = comp.surface(app.window.surface.id).?;
        try testing.expectEqual(@as(i32, 1), s.blur_rects);
        // Premultiplied: 88% of the background colour, alpha 0.88.
        const px = comp.pixel(app.window.surface.id, 2, 2).?;
        try testing.expectEqual(@as(u32, 224), px >> 24);
    }
    try finish(&comp, &display);
}

test "the docs' example: glass turns solid while the compositor doesn't blur, and nothing is drawn in between" {
    var comp: surface.testing.Compositor = .{};
    var display: surface.Display = undefined;
    try startDisplay(&comp, &display);
    var app: App = .{ .display = &display, .glass = true };
    {
        errdefer {
            display.deinit();
            comp.join() catch {};
        }
        try app.window.init(&display, .{ .size = .{ 320, 200 }, .surface = .{ .format = .argb8888 } });
        defer app.window.deinit();
        try app.window.setBlur(&.{.{ 0, 0, 1 << 15, 1 << 15 }});
        var loop = surface.Loop.init(&display.conn);
        for ([_]bool{ true, false, true, false }, 0..) |blurs, n| {
            if (n > 0) try comp.send(&display.conn, surface.testing.Compositor.switchBlur, .{blurs});
            for (0..6) |_| {
                try comp.sync(&display.conn);
                try loop.dispatch(&app);
                try app.update(&loop);
            }
            try comp.sync(&display.conn);
            const s = comp.surface(app.window.surface.id).?;
            try testing.expectEqual(@as(i32, 1), s.blur_rects);
            for ([_]usize{ 2, 317 }) |x| try testing.expectEqual(@as(u32, if (blurs) 224 else 255), comp.pixel(app.window.surface.id, x, 190).? >> 24);
            try testing.expect(!app.window.wantsFrame());
        }
    }
    try finish(&comp, &display);
}

test "the docs' example: a window without a title bar" {
    var comp: surface.testing.Compositor = .{};
    var display: surface.Display = undefined;
    try startDisplay(&comp, &display);
    var app: Frameless = .{};
    {
        errdefer {
            display.deinit();
            comp.join() catch {};
        }
        // snippet: chrome-start
        try app.window.init(&display, .{
            .size = .{ 320, 200 },
            .decorations = .client, // no title bar from the compositor
            .surface = .{ .format = .argb8888 }, // the corners are see-through
        });
        defer app.window.deinit();
        // end-snippet
        try comp.sync(&display.conn);
        while (try display.next()) |m| {
            _ = try display.handle(m);
            _ = try app.window.handle(m);
        }
        try app.paint();
        try comp.sync(&display.conn);
        const id = app.window.surface.id;
        try testing.expect(comp.surface(id).?.blur_rects > 1);
        try testing.expectEqual(@as(?u32, 0), comp.pixel(id, 0, 0));
        try testing.expect(comp.pixel(id, 160, 100).? >> 24 == 224);
        try testing.expect(!try app.pressed(1, 1, 160, 100));
    }
    try finish(&comp, &display);
}

test "the docs' example: a floating window with room for its shadow" {
    var comp: surface.testing.Compositor = .{ .close_after_frames = 1 };
    var display: surface.Display = undefined;
    try startDisplay(&comp, &display);
    var app: App = .{ .display = &display, .background = .transparent };
    {
        errdefer {
            display.deinit();
            comp.join() catch {};
        }
        // snippet: margin
        // The window is 320×200; while it floats, the surface has room around it for a shadow
        // (more below, where the shadow falls). Sizes from the compositor are the window's.
        try app.window.init(&display, .{
            .size = .{ 320, 200 },
            .margin = .{ .left = 24, .top = 20, .right = 24, .bottom = 28 },
            .surface = .{ .format = .argb8888 },
        });
        defer app.window.deinit();
        // end-snippet
        var loop = surface.Loop.init(&display.conn);
        try loop.run(&app);
        try comp.sync(&display.conn);
        // snippet: margin-draw
        const window = app.window.windowRect(); // x, y, w, h in the surface: draw the window here
        // end-snippet
        try testing.expectEqual([4]i32{ 24, 20, 320, 200 }, window);
        try testing.expectEqual([2]u32{ 368, 248 }, app.window.size());
        try testing.expectEqual([4]i32{ 24, 20, 320, 200 }, comp.surface(app.window.surface.id).?.geometry);
    }
    try finish(&comp, &display);
}

test "the docs' example: a worker's queue wakes the loop" {
    var comp: surface.testing.Compositor = .{};
    var display: surface.Display = undefined;
    try startDisplay(&comp, &display);
    {
        errdefer {
            display.deinit();
            comp.join() catch {};
        }
        const Worker = struct {
            fn run(q: *os.Queue(u32, 8)) void {
                for (1..4) |i| _ = q.push(@intCast(i));
            }
        };
        // snippet: queue
        const Results = struct {
            display: *surface.Display,
            queue: os.Queue(u32, 8) = .{},
            slot: usize = 0,
            sum: u32 = 0,

            pub fn handle(r: *@This(), m: wl.Message) !void {
                _ = try r.display.handle(m);
            }

            pub fn update(r: *@This(), loop: *surface.Loop) !void {
                // The loop already drained the wake: just pop until null.
                while (r.queue.pop()) |n| r.sum += n;
                if (r.sum == 6) loop.stop();
            }
        };
        var results: Results = .{ .display = &display };
        var loop = surface.Loop.init(&display.conn);
        results.slot = try loop.addQueue(&results.queue); // its eventfd joins the poll
        defer results.queue.closeWake();
        const worker = try std.Thread.spawn(.{}, Worker.run, .{&results.queue});
        try loop.run(&results); // sleeps until a push wakes it
        worker.join();
        // end-snippet
        try testing.expectEqual(@as(u32, 6), results.sum);
    }
    try finish(&comp, &display);
}

// snippet: panel
/// A bar along the top of every monitor, following monitors as they come and go.
const Panel = struct {
    display: *surface.Display,
    bars: surface.layer.Set = undefined,
    color: draw.Color = .hex(0x15171c),
    frames: u32 = 0,

    pub fn handle(app: *Panel, m: wl.Message) !void {
        // A monitor plugged in gets a bar; one pulled out takes its bar with it.
        if (try app.display.handle(m)) |event| _ = try app.bars.displayEvent(event);
        // `closed`: the compositor took that bar away; `bars.fill()` would bring it back.
        _ = try app.bars.handle(m);
    }

    pub fn update(app: *Panel, _: *surface.Loop) !void {
        for (0..app.bars.slots.len) |i| {
            const bar = app.bars.get(i) orelse continue;
            if (!bar.wantsFrame()) continue;
            const frame = try bar.begin() orelse continue;
            var canvas = frame.canvas();
            for (frame.redraw.items()) |dirty| {
                canvas.clip = dirty;
                canvas.clear(dirty, app.color);
            }
            try bar.present(&frame);
            app.frames += 1;
        }
    }
};
// end-snippet

test "the docs' example: a panel on every output, following hot-plug" {
    var comp: surface.testing.Compositor = .{ .output_count = 2 };
    comp.outputs[0] = .{ .name = "DP-1", .size = .{ 1920, 1080 } };
    comp.outputs[1] = .{ .name = "DP-2", .size = .{ 1280, 1024 } };
    var display: surface.Display = undefined;
    try startDisplay(&comp, &display);
    var app: Panel = .{ .display = &display };
    {
        errdefer {
            display.deinit();
            comp.join() catch {};
        }
        // snippet: panel-start
        try app.bars.init(&display, .{
            .layer = .top,
            .namespace = "panel",
            .size = .{ 0, 32 }, // 0: as wide as the output (anchored left and right)
            .anchor = .{ .top = true, .left = true, .right = true },
            .exclusive_zone = 32, // windows keep clear of it
        }, null); // null: every output; "DP-1": only that one
        defer app.bars.deinit();
        // end-snippet
        var loop = surface.Loop.init(&display.conn);
        while (app.frames < 2) {
            try loop.dispatch(&app);
            try app.update(&loop);
            if (app.frames < 2) try loop.wait();
        }
        const one = app.bars.on(display.outputNamed("DP-1").?.id).?;
        const two = app.bars.on(display.outputNamed("DP-2").?.id).?;
        try testing.expectEqual([2]u32{ 1920, 32 }, one.size());
        try testing.expectEqual([2]u32{ 1280, 32 }, two.size());

        // A third monitor: its bar is made, configured and drawn.
        try comp.send(&display.conn, surface.testing.Compositor.addOutput, .{surface.testing.OutputSpec{ .name = "HDMI-A-1", .size = .{ 800, 600 } }});
        while (app.frames < 3) {
            try loop.dispatch(&app);
            try app.update(&loop);
            if (app.frames < 3) try loop.wait();
        }
        try testing.expectEqual(@as(usize, 3), app.bars.count());
        const three = app.bars.on(display.outputNamed("HDMI-A-1").?.id).?;
        try testing.expectEqual([2]u32{ 800, 32 }, three.size());
        try comp.sync(&display.conn);
        const shown = comp.surface(three.surface.id).?;
        try testing.expectEqual(@as(i32, 32), shown.exclusive);
        try testing.expectEqualStrings("panel", shown.namespace());
        try testing.expectEqual(@as(?u32, 0xff15171c), comp.pixel(three.surface.id, 400, 16));
    }
    try finish(&comp, &display);
}

test "the docs' example: a catcher that takes clicks only where the app says" {
    var comp: surface.testing.Compositor = .{};
    var display: surface.Display = undefined;
    try startDisplay(&comp, &display);
    {
        errdefer {
            display.deinit();
            comp.join() catch {};
        }
        // snippet: catcher
        var catcher: surface.Catcher = undefined;
        try catcher.init(&display, .{ .namespace = "my-app" }); // the overlay layer, all edges
        defer catcher.deinit();
        try catcher.setRegion(&.{.{ 860, 16, 200, 48 }}); // only this rectangle takes clicks
        // In the app's update, after each message has gone to `catcher.handle`:
        // end-snippet
        try comp.sync(&display.conn);
        while (try display.next()) |m| {
            _ = try display.handle(m);
            _ = try catcher.handle(m);
        }
        // snippet: catcher-update
        if (catcher.wantsCommit()) try catcher.present(); // one clear pixel, stretched over the output
        // end-snippet
        try comp.sync(&display.conn);
        const shown = comp.surface(catcher.layer.surface.id).?;
        try testing.expectEqual([2]i32{ 1920, 1080 }, shown.destination);
        try testing.expectEqual(@as(i32, 1), shown.input_rects);
        try testing.expectEqual(@as(?u32, 0), comp.pixel(catcher.layer.surface.id, 0, 0));
    }
    try finish(&comp, &display);
}

// snippet: locker
/// A lock screen. The password check runs on a worker thread and pushes its answer to `answers`.
const Locker = struct {
    display: *surface.Display,
    lock: surface.Lock = undefined,
    answers: os.Queue(bool, 4) = .{},
    color: draw.Color = .hex(0x101418),
    done: bool = false,

    /// For `roundtrip`, which passes the messages it reads on to `handle`.
    pub const HandleError = surface.lock.Error || surface.display.Error;

    pub fn handle(app: *Locker, m: wl.Message) HandleError!void {
        // A monitor plugged in while locked is covered at once.
        if (try app.display.handle(m)) |event| _ = try app.lock.displayEvent(event);
        if (try app.lock.handle(m)) |event| switch (event) {
            .locked => {}, // only now is the screen really locked: safe to suspend
            .finished => app.done = true, // refused (another locker), or ended by the compositor
            .surface => {}, // configures and frames: `wantsFrame` knows
        };
    }

    pub fn update(app: *Locker, loop: *surface.Loop) !void {
        if (app.done) return loop.stop();
        // Draw every lock surface, before `locked` too: the compositor may wait for them.
        for (0..app.lock.slots.len) |i| {
            const s = app.lock.get(i) orelse continue;
            if (!s.wantsFrame()) continue;
            const frame = try s.begin() orelse continue;
            var canvas = frame.canvas();
            for (frame.redraw.items()) |dirty| {
                canvas.clip = dirty;
                canvas.clear(dirty, app.color);
            }
            try s.present(&frame);
        }
        if (app.lock.state != .locked) return; // an answer waits in the queue until then
        while (app.answers.pop()) |right| if (right) {
            try app.lock.unlock();
            // The compositor must have it before this process exits, or the session stays locked.
            try app.display.conn.roundtrip(app);
            return loop.stop();
        };
    }
};
// end-snippet

test "the docs' example: a lock screen that unlocks when the password is right" {
    var comp: surface.testing.Compositor = .{};
    var display: surface.Display = undefined;
    try startDisplay(&comp, &display);
    var app: Locker = .{ .display = &display };
    {
        errdefer {
            display.deinit();
            comp.join() catch {};
        }
        // snippet: locker-start
        try app.lock.init(&display, .{}); // asks to lock, and covers every output
        defer app.lock.deinit(); // leaves a locked session locked: only `unlock` unlocks
        var loop = surface.Loop.init(&display.conn);
        _ = try loop.addQueue(&app.answers);
        defer app.answers.closeWake();
        // end-snippet
        try testing.expect(app.answers.push(true)); // the "worker": the password was right
        try loop.run(&app);
        try testing.expect(!app.done);
        try testing.expectEqual(surface.lock.State.unlocked, app.lock.state);
        try comp.sync(&display.conn);
        try testing.expect(comp.unlocked);
    }
    try finish(&comp, &display);
}

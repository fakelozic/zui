//! hello: the smallest themed zui window. A heading and a rounded card with a line of text,
//! drawn with `draw` and `text`, run by `surface.Loop` until the window is closed.
//!
//! `zig build examples` (or plain `zig build`) builds it into zig-out/bin/hello; run it inside a
//! Wayland session. `HELLO_THEME=light` picks the light theme (a real app reads the portal's `color-scheme`,
//! `dbus.portal.Appearance`). Its test draws one frame on the scripted compositor.
//!
//! The scene is a `draw.List`, rebuilt only when the window's size changes; each frame replays
//! just the rectangles its buffer must redraw.
//!
//! Memory, measured in ReleaseSafe on headless Mutter 51 and KWin 6.8 (examples/sandbox.sh,
//! 2026-12-09, three runs each): 3.17–3.22 MB resident. From /proc smaps: libc 1.15 MB, the
//! loader and its cache 0.37 MB, hello's code 0.41 MB and read-only data with the font 0.57 MB,
//! one shown buffer 0.26 MB, heap and thread-local storage 0.25 MB, stack 0.2 MB. PLAN.md's
//! budget for a hello window is 3 MB: libc and the loader alone take half of it.

const std = @import("std");
const zui = @import("zui");

/// std's per-thread signal stack (it lets a stack overflow still print a stack trace) is 256 KiB
/// by default, in thread-local storage that glibc zero-fills, so all of it is resident from the
/// start. 128 KiB still prints the whole trace in Debug and the same as 256 KiB in ReleaseSafe;
/// 64 KiB loses the trace in Debug (knowledge-bank probe `zui-2026-12/sigstack-trace`).
pub const std_options: std.Options = .{ .signal_stack_size = 1 << 17 };

const draw = zui.draw;
const text = zui.text;
const surface = zui.surface;
const wl = zui.wl;

/// The colours the window is drawn with.
const Theme = struct {
    background: draw.Color,
    card: draw.Color,
    border: draw.Color,
    heading: draw.Color,
    body: draw.Color,
    accent: draw.Color,

    const dark: Theme = .{
        .background = .hex(0x1b1e24),
        .card = .hex(0x262a33),
        .border = .hex(0x343a46),
        .heading = .hex(0xf2f3f5),
        .body = .hex(0xb8bcc6),
        .accent = .hex(0x6aa0ff),
    };

    const light: Theme = .{
        .background = .hex(0xf4f5f7),
        .card = .hex(0xffffff),
        .border = .hex(0xdde0e6),
        .heading = .hex(0x1b1e24),
        .body = .hex(0x4c5260),
        .accent = .hex(0x2f6fe0),
    };

    /// `HELLO_THEME=light` picks the light theme; anything else the dark one.
    fn pick(environ: std.process.Environ) Theme {
        const name = environ.getPosix("HELLO_THEME") orelse return dark;
        return if (std.mem.eql(u8, name, "light")) light else dark;
    }
};

/// The font zui ships (Inter Medium, OFL). One face only: each embedded face is about 0.4 MB,
/// and the parts glyphs are read from become resident as text is drawn.
const inter_medium = @embedFile("inter_medium");

/// The window, its scene, and what draws text into it.
const App = struct {
    display: *surface.Display,
    theme: Theme,
    fonts: *const text.Fonts,
    renderer: *text.Renderer,
    scene: *draw.List,
    window: surface.Toplevel = undefined,
    /// The logical size the scene was built for.
    built: [2]u32 = .{ 0, 0 },
    closing: bool = false,

    /// Every Wayland message: the display's own first, then the window's.
    pub fn handle(app: *App, m: wl.Message) !void {
        _ = try app.display.handle(m);
        if (try app.window.handle(m)) |event| switch (event) {
            .close => app.closing = true,
            else => {},
        };
    }

    /// After the messages: rebuild the scene if the size changed, draw if a frame is wanted.
    pub fn update(app: *App, loop: *surface.Loop) !void {
        if (app.closing) return loop.stop();
        // The unseen rule. `deadline` stays in the past until `check` has run: without it, a
        // window whose frame callbacks stopped (hidden) spun a core waking for it.
        _ = app.window.surface.check(zui.os.sys.monoNs());
        const size = app.window.size();
        if (size[0] != app.built[0] or size[1] != app.built[1]) {
            try app.build(size);
            app.window.surface.damageAll();
        }
        if (app.window.wantsFrame()) {
            if (try app.window.begin()) |frame| {
                var canvas = frame.canvas();
                draw.replay(&canvas, app.scene, frame.redraw.items(), .{
                    .background = app.theme.background,
                    .text = app.renderer.textRenderer(),
                });
                try app.window.present(&frame);
            }
        }
        loop.wakeAt(app.window.surface.deadline()); // when to check again; never without `check` above
    }

    /// The scene for a logical size: a heading, and a card with a line of text under it.
    fn build(app: *App, size: [2]u32) !void {
        const w: f32 = @floatFromInt(size[0]);
        const h: f32 = @floatFromInt(size[1]);
        const t = app.theme;
        app.scene.reset();
        _ = try text.render.addText(app.scene, app.fonts, .{ .size = 22 }, 24, 20, t.heading, "Hello, zui", w - 48);
        const card: draw.Rect = .{ .x = 24, .y = 64, .w = @max(w - 48, 0), .h = @max(h - 88, 0) };
        try app.scene.box(card, .{ .radius = 12, .fill = t.card, .border = .{ .width = 1, .color = t.border } }, null);
        try app.scene.box(.{ .x = card.x + 16, .y = card.y + 18, .w = 6, .h = 20 }, .{ .radius = 3, .fill = t.accent }, null);
        _ = try text.render.addText(app.scene, app.fonts, .{ .size = 14 }, card.x + 32, card.y + 18, t.body, "A heading and a rounded box.", card.w - 48);
        app.built = size;
    }
};

/// The glyph cache's defaults: it grows to what is drawn (a few kB here), up to 1 MB of glyphs.
const cache_options: text.GlyphCache.Options = .{};

/// The fonts: Inter Medium, face 0.
fn loadFonts() !text.Fonts {
    var fonts: text.Fonts = .{};
    _ = try fonts.add(inter_medium);
    return fonts;
}

/// Opens the window and runs it until the compositor closes it.
pub fn main(init: std.process.Init.Minimal) !void {
    var gpa_state: std.heap.DebugAllocator(.{}) = .init;
    defer _ = gpa_state.deinit();
    const gpa = gpa_state.allocator();

    const fonts = try loadFonts();
    var cache: text.GlyphCache = try .init(gpa, cache_options);
    defer cache.deinit();
    var renderer: text.Renderer = .{ .fonts = &fonts, .cache = &cache };
    var scene: draw.List = .init(gpa);
    defer scene.deinit();

    // snippet: hello-main
    var display: surface.Display = undefined;
    try display.init(.of(init.environ));
    defer display.deinit();
    var app: App = .{ .display = &display, .theme = .pick(init.environ), .fonts = &fonts, .renderer = &renderer, .scene = &scene };
    try app.window.init(&display, .{ .title = "Hello", .app_id = "org.zui.hello", .size = .{ 360, 180 } });
    defer app.window.deinit();
    var loop = surface.Loop.init(&display.conn);
    try loop.run(&app);
    // end-snippet
}

test "hello draws its heading and card on the scripted compositor, then closes" {
    const gpa = std.testing.allocator;
    var comp: surface.testing.Compositor = .{ .close_after_frames = 1, .watchdog_ns = 5 * std.time.ns_per_s };
    var display: surface.Display = undefined;
    const conn = try comp.start();
    display.initConn(conn) catch |err| {
        comp.join() catch {};
        return err;
    };
    const fonts = try loadFonts();
    var cache: text.GlyphCache = try .init(gpa, cache_options);
    defer cache.deinit();
    var renderer: text.Renderer = .{ .fonts = &fonts, .cache = &cache };
    var scene: draw.List = .init(gpa);
    defer scene.deinit();
    var app: App = .{ .display = &display, .theme = .dark, .fonts = &fonts, .renderer = &renderer, .scene = &scene };
    {
        errdefer {
            display.deinit();
            comp.join() catch {};
        }
        try app.window.init(&display, .{ .title = "Hello", .size = .{ 360, 180 } });
        defer app.window.deinit();
        var loop = surface.Loop.init(&display.conn);
        try loop.run(&app);
        try std.testing.expect(app.closing);
        try comp.sync(&display.conn);
        const id = app.window.surface.id;
        // The window's corner is the background; the card's middle is the card colour; the
        // accent bar is the accent. Pixels are XRGB with the alpha byte set.
        try std.testing.expectEqual(@as(?u32, 0xff1b1e24), comp.pixel(id, 4, 4));
        try std.testing.expectEqual(@as(?u32, 0xff262a33), comp.pixel(id, 180, 140));
        try std.testing.expectEqual(@as(?u32, 0xff6aa0ff), comp.pixel(id, 43, 92));
        // The heading drew something other than the background in its line.
        var inked: usize = 0;
        for (24..140) |x| {
            for (20..48) |y| {
                if (comp.pixel(id, x, y) != @as(?u32, 0xff1b1e24)) inked += 1;
            }
        }
        try std.testing.expect(inked > 100);
    }
    display.deinit();
    try comp.join();
    for (0..@min(comp.problem_count, comp.problems.len)) |i| std.debug.print("compositor: {s}\n", .{comp.problem(i)});
    try std.testing.expectEqual(@as(usize, 0), comp.problem_count);
}

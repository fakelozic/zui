//! zui.run: the easy path. One call opens a window, runs the loop, and calls the app's view
//! whenever the screen must change (PLAN.md §4.2):
//!
//! ```zig
//! try zui.run(init, State, &state, .{ .title = "Counter", .view = view });
//! ```
//!
//! It is a small adapter around the same frame the test harness builds: the Wayland window
//! (`surface.Toplevel`), the seat (`input.Seat`, keys by position: no libxkbcommon is loaded
//! unless `Options.text` asks for typing), `surface.Loop`, and a `ui.Ui`. Each pass of the loop:
//!
//! 1. Every Wayland message is handled first (buffered ones too). Pointer frames, keys and
//!    keyboard focus for the window become `ui.Event`s, taken at once (`translate`), each with the
//!    time it happened (`stamp`). With `Options.text`, what the seat commits as typed goes to
//!    `Ui.inputText` right after the key that typed it, text fields have the clipboard, and the pointer
//!    is a caret over them.
//! 2. A frame is built only when something needs one: input that changed what is shown, a new
//!    size or scale, something moving or fading, or a time the view waits for (`Ui.deadline`), and
//!    only when the compositor is ready for a frame (no frame callback out). The clock is read once
//!    for all of it. A click usually changes the app's state, and anything built before the
//!    button shows it only in the next build. `Ui.buildLimit` allows follow-up builds and
//!    enough to process queued input. Each build's damage goes to the surface.
//! 3. If the surface wants a frame, the draw list is replayed into just the rectangles the
//!    buffer must redraw, and presented.
//! 4. The loop sleeps. While the compositor isn't ready nothing is built, however much moves: the
//!    motion is worked out for the time of the next frame there is. With no input, nothing moving,
//!    no time waited for and no held key, it sleeps in `poll` with no timeout: an idle window costs
//!    nothing.
//!
//! An app with its own loop does the same with the pieces: `ui.Ui.input`, `beginFrame`,
//! `endFrame`, `Surface.damageChange`, `draw.replay`.

const meter = @import("metrics");
const std = @import("std");
const os = @import("os");
const wl = @import("wl");
const draw = @import("draw");
const text = @import("text");
const surface = @import("surface");
const input = @import("input");
const ui = @import("ui");
const Follow = @import("dbus").look.Follow;

/// How `run` opens its window.
pub fn Options(comptime State: type) type {
    return struct {
        /// The app id (the `.desktop` file's name without `.desktop`).
        app_id: []const u8 = "",
        /// The window title.
        title: []const u8 = "",
        /// The view's logical size until the compositor picks one.
        size: [2]u32 = .{ 360, 240 },
        /// The smallest logical size, or null.
        min_size: ?[2]u32 = null,
        /// The bar on top of the window, drawn by the app: `zui.parts.windowBar`, or one of your own. It is called before the view,
        /// which begins below it; `size` and `min_size` are without it, if it is as high as `ui.WindowButtons.bar`.
        /// Null: the desktop draws one, or nobody does, as on GNOME.
        bar: ?*const fn (*ui.Ui) void = null,
        /// Who draws the bar and the edges. Null: the app if it has a `bar`, else the desktop.
        frame: ?Frame = null,
        /// Draws the screen from the app's state. Called once per build; it must not block.
        view: *const fn (*ui.Ui, *State) void,
        /// Asked each time the window is to close, whoever wants it: the desktop, its bar, or the view (`Ui.askWindow(.close)`). False keeps
        /// it open, and the view is called to say why, such as that something isn't saved. Null: it closes.
        may_close: ?*const fn (*State) bool = null,
        /// The look. Null follows the desktop, also while the app runs: dark or light, and more contrast. `ZUI_THEME`
        /// (`light` or `dark`) and `ZUI_CONTRAST` (`more` or `normal`) in the environment say otherwise.
        theme: ?*const ui.Theme = null,
        /// The fonts; null uses the faces zui ships (Inter Medium and Bold). Borrowed, not copied:
        /// they must outlive the window, and the view may move a variable face to another weight
        /// before it draws any text (`text.Fonts.vary`).
        fonts: ?*const text.Fonts = null,
        /// How letters are fitted to the pixel grid. `.off`: as the font has them, softer on a 1× screen.
        grid: text.Grid = .{},
        /// How the edges of letters, symbols and round corners are mixed with what is under them.
        /// `.plain`: as most toolkits do, a little thin for light words on dark.
        tone: draw.Tone = .{},
        /// Motion and fades (false: reduced motion). Null follows the desktop. The view can change it with `Ui.setMotion`.
        motion: ?bool = null,
        /// Typing for text targets (`Ui.textTarget`): libxkbcommon is loaded for the person's layout,
        /// dead keys and Compose (`input.Options.compose`), and what they type goes to `Ui.inputText`. Text
        /// fields (`Ui.textField`) need it: it brings them the clipboard too. False (buttons only): keys by position, and the library is never loaded.
        text: bool = false,
        /// With `text`: the middle button pastes the words picked last in any app, and what is picked here is handed on. Null
        /// follows the desktop.
        middle_paste: ?bool = null,
        /// With `text`: whose Compose sequences. Null takes the locale from the environment in
        /// `run`, and "C" in `runOn`.
        compose: ?input.compose.Source = null,
        /// One frame per refresh while the window is being resized, and not one for each size the desktop sends
        /// (`surface.Options.pace_resize`).
        pace_resize: bool = true,
        /// How long the window is hidden before its spare buffer's memory is given back, and that of the pictures kept
        /// small; null never does (`surface.Options.reclaim_hidden_ns`).
        reclaim_hidden_ns: ?u64 = 5 * std.time.ns_per_s,
        /// `&zui.runner.card.way`: the graphics card paints the window where zui's painter runs (card.zig), and the processor
        /// everywhere else. For large windows that scroll or move much. Null: the processor, always.
        card: ?*const card_mod.Way = null,
    };
}

/// Who draws the bar and the edges of a window (`Options.frame`).
pub const Frame = enum {
    /// The app everywhere: it has a `bar`, or its view begins with one. Its corners are round, and its edges resize it. On a desktop
    /// that draws them whatever one asks, `Ui.window` says so (`framed`).
    own,
    /// The desktop. Given in so many words, the app does it where the desktop doesn't, as on GNOME: `bar` is asked only there.
    desktop,
};

/// What `run` can fail with: the window, the loop, or a frame. (Two widgets with one id fail it in debug builds only; the log says which.)
pub const Error = surface.loop.Error || surface.toplevel.Error || input.seat.Error || ui.Error;

/// Opens a window on the Wayland display from the environment, and runs until it is closed.
/// `state` is the app's own; `options.view` draws it.
pub fn run(init: std.process.Init, comptime State: type, state: *State, options: Options(State)) !void {
    const environ: os.Environ = .of(init.minimal.environ);
    var wish: Wish = .of(environ, options.theme != null, options.motion);
    wish.middle_paste = if (options.text) options.middle_paste else false;
    // Asked first: the desktop answers while the window is made.
    const own = options.bar != null or options.frame != null;
    var desk: Follow = if (wish.whole() and !own) .{} else .init(init.gpa, environ, .{ .buttons = own });
    defer desk.deinit();
    var display: surface.Display = undefined;
    display.init(environ) catch |err| return why(&display, err);
    defer display.deinit();
    var with_locale = options;
    if (options.text and options.compose == null) with_locale.compose = .of(environ);
    var r: Runner(State) = undefined;
    r.init(init.gpa, &display, state, with_locale, themeFrom(environ)) catch |err| return why(&display, err);
    defer r.deinit();
    r.files.env = environ;
    desk.settle(@import("dbus").look.limit_ns);
    r.follow(&desk, wish);
    if (options.card) |way| if (card_mod.doorOf(environ)) |door| try r.paintWith(way, door.slice());
    var loop = surface.Loop.init(&display.conn);
    try loop.run(&r);
}

/// Says what was too old on a desktop that zui can't start on (the display keeps the list of what it offers), and hands `err` on.
fn why(display: *const surface.Display, err: anytype) @TypeOf(err) {
    if (err == error.TooOld) if (display.globals.tooOld()) |old| {
        std.log.err("zui: this desktop is too old: it offers {s} {d}, and {d} is the least", .{ old[0].interface(), old[0].version, old[1] });
    };
    return err;
}

/// What of the look is settled, whatever the desktop says. What is null follows the desktop.
pub const Wish = struct {
    /// The app has a theme of its own.
    own: bool = false,
    /// Light, or dark.
    light: ?bool = null,
    /// More contrast, or not.
    strong: ?bool = null,
    /// Things move, or not.
    motion: ?bool = null,
    /// The middle button pastes, or not.
    middle_paste: ?bool = null,

    /// What the environment says (`ZUI_THEME`, `ZUI_CONTRAST`), for an app that has its own theme or not.
    pub fn of(environ: os.Environ, own: bool, motion: ?bool) Wish {
        return .{
            .own = own,
            .light = which(environ.get("ZUI_THEME"), "light", "dark"),
            .strong = which(environ.get("ZUI_CONTRAST"), "more", "normal"),
            .motion = motion,
        };
    }

    fn which(said: ?[]const u8, yes: []const u8, no: []const u8) ?bool {
        const s = said orelse return null;
        return if (std.mem.eql(u8, s, yes)) true else if (std.mem.eql(u8, s, no)) false else null;
    }

    /// Nothing is left to ask the desktop.
    pub fn whole(w: Wish) bool {
        return (w.own or (w.light != null and w.strong != null)) and w.motion != null and w.middle_paste != null;
    }
};

/// The theme the environment asks for: `ZUI_THEME=light`, or dark for anything else, and `ZUI_CONTRAST=more` for
/// the stronger one of it.
pub fn themeFrom(environ: os.Environ) *const ui.Theme {
    const w: Wish = .of(environ, false, null);
    return .of(.{ .light = w.light orelse false, .strong = w.strong orelse false });
}

/// `run` on a display you already have (the scripted compositor's, in tests), with `theme`
/// unless `options.theme` is set.
pub fn runOn(gpa: std.mem.Allocator, display: *surface.Display, comptime State: type, state: *State, options: Options(State), theme: *const ui.Theme) !void {
    var r: Runner(State) = undefined;
    try r.init(gpa, display, state, options, theme);
    defer r.deinit();
    var loop = surface.Loop.init(&display.conn);
    try loop.run(&r);
}

/// The desktop's file window, for the views that ask for files (files.zig).
pub const FileWindow = @import("files.zig").FileWindow;

/// The menus and tips of a window, in windows of their own (popups.zig).
pub const Popups = popups_mod.Popups;
const popups_mod = @import("popups.zig");
const translate_mod = @import("translate.zig");
/// The graphics card, for an app that wants it to paint (card.zig).
pub const card = card_mod;
const card_mod = @import("card.zig");
/// How many threads paint a window: one, and more only while one comes too late.
pub const Sharing = @import("sharing.zig").Sharing;

/// One window, its seat and its UI, as `run` drives them. Exposed for tests and for an app that
/// wants `run`'s behaviour inside its own loop: call `handle` for every message and `update`
/// after them.
pub fn Runner(comptime State: type) type {
    return struct {
        const Self = @This();

        gpa: std.mem.Allocator,
        display: *surface.Display,
        /// The window.
        window: surface.Toplevel,
        /// The seat.
        seat: input.Seat,
        /// The UI.
        ui: ui.Ui,
        /// The clipboard, for text fields: with `Options.text`.
        clipboard: ?FieldClipboard = null,
        /// The desktop's file window, when the view asks for files. Without an `env` there is none (`runOn`).
        files: FileWindow,
        /// Its menus and tips.
        popups: Popups,
        /// What the pointer looks like now.
        pointer: input.Shape = .default,
        /// `Options.bar`, and whether the app draws the window's frame where the desktop doesn't.
        bar: ?*const fn (*ui.Ui) void,
        own: bool,
        title: []const u8,
        /// The window's corners and edges, which edge the pointer is on, and where the person has the buttons.
        chrome: surface.Chrome = .{ .glass = false },
        edge: u32 = 0,
        buttons: ui.ButtonLayout = .{},
        /// The app's fonts, or `shipped`.
        fonts: *const text.Fonts,
        /// The faces zui ships, when the app gave none.
        shipped: text.Fonts,
        cache: text.GlyphCache,
        renderer: text.Renderer,
        /// `Options.tone`.
        tone: draw.Tone,
        /// Big pictures at the small size they are shown at.
        smaller: draw.Smaller,
        /// Helpers for large pictures that would come late, and when they are called.
        crew: os.Crew = .{ .most = 1, .ended = draw.replay_mod.giveBack },
        sharing: Sharing = .{},
        /// Who paints beside the processor: `paintWith`.
        card: ?struct { way: *const card_mod.Way, it: *anyopaque } = null,
        shown_by_card: bool = false,
        state: *State,
        view: *const fn (*ui.Ui, *State) void,
        /// `Options.may_close`.
        may_close: ?*const fn (*State) bool,
        /// The desktop's look, its place in the loop, and what of it doesn't count: `follow`.
        desk: ?struct { it: *Follow, slot: ?usize = null, wish: Wish } = null,
        /// The window was asked to close.
        closing: bool = false,
        /// The size and scale the last build was for.
        built: [3]u32 = .{ 0, 0, 0 },
        /// Builds and presented frames so far (for tests and measurement).
        builds: u64 = 0,
        /// See `builds`.
        presents: u64 = 0,

        /// Sets up in place (the UI points into it): don't move it afterwards.
        pub fn init(r: *Self, gpa: std.mem.Allocator, display: *surface.Display, state: *State, options: Options(State), theme: *const ui.Theme) !void {
            r.* = .{
                .gpa = gpa,
                .display = display,
                .window = undefined,
                .seat = undefined,
                .ui = undefined,
                .files = .{ .gpa = gpa },
                .popups = undefined,
                .fonts = options.fonts orelse &r.shipped,
                .shipped = if (options.fonts == null) ui.fonts.inter() else .{},
                .cache = try .init(gpa, .{ .grid = options.grid }),
                .renderer = undefined,
                .tone = options.tone,
                .smaller = .{ .gpa = gpa },
                .state = state,
                .view = options.view,
                .may_close = options.may_close,
                .bar = options.bar,
                .own = options.bar != null or options.frame != null,
                .title = options.title,
            };
            errdefer r.cache.deinit();
            r.renderer = .{ .fonts = r.fonts, .cache = &r.cache };
            r.ui = .init(gpa, .{ .fonts = r.fonts, .theme = options.theme orelse theme, .motion = options.motion orelse true });
            errdefer r.ui.deinit();
            r.ui.setMiddlePaste(options.middle_paste orelse true);
            r.popups = .{ .gpa = gpa, .display = display, .text = r.renderer.textRenderer(), .tone = options.tone };
            // Keys by position are all buttons and focus need (Tab, Enter, Space, Escape), so
            // libxkbcommon is loaded only for typing.
            try r.seat.init(&display.conn, &display.globals, .{
                .xkb = options.text,
                .keymap = .on_focus,
                .compose = if (options.text) options.compose orelse .named("C") else null,
            });
            errdefer r.seat.deinit();
            if (options.text) r.clipboard = try .init(gpa, display, r.seat.id);
            errdefer if (r.clipboard) |*c| c.deinit();
            const wants: Frame = options.frame orelse if (options.bar != null) .own else .desktop;
            const more: u32 = if (options.bar != null and wants == .own) ui.WindowButtons.bar else 0;
            try r.window.init(display, .{
                .title = options.title,
                .app_id = options.app_id,
                .size = .{ options.size[0], options.size[1] +| more },
                .min_size = if (options.min_size) |m| .{ m[0], m[1] +| more } else null,
                .decorations = if (wants == .own) .client else .server,
                .surface = .{ .format = if (r.own) .argb8888 else .xrgb8888, .pace_resize = options.pace_resize, .reclaim_hidden_ns = options.reclaim_hidden_ns },
            });
        }

        /// Closes the window and frees everything.
        pub fn deinit(r: *Self) void {
            r.popups.deinit();
            r.files.deinit();
            if (r.card) |c| c.way.close(c.it);
            r.window.deinit();
            if (r.clipboard) |*c| c.deinit();
            r.seat.deinit();
            r.ui.deinit();
            r.cache.deinit();
            r.smaller.deinit();
            r.crew.deinit();
            r.* = undefined;
        }

        /// Has `way` paint too, through whoever listens at `door`. `run` does it for `Options.card`.
        pub fn paintWith(r: *Self, way: *const card_mod.Way, door: []const u8) card_mod.Error!void {
            r.card = .{ .way = way, .it = try way.open(r.gpa, &r.window, door) };
        }

        /// Looks as the desktop does from now on, but for what is settled in `wish`. `desk` stays where it is, and
        /// outlives this. `run` does it; an app with its own loop can.
        pub fn follow(r: *Self, desk: *Follow, wish: Wish) void {
            r.desk = .{ .it = desk, .wish = wish };
            r.dress();
        }

        fn dress(r: *Self) void {
            const d = &(r.desk orelse return);
            const now = d.it.now;
            if (!d.wish.own) r.ui.setTheme(.of(.{ .light = d.wish.light orelse !now.dark, .strong = d.wish.strong orelse now.strong }));
            r.ui.setMotion(d.wish.motion orelse !now.still);
            r.ui.setMiddlePaste(d.wish.middle_paste orelse now.middle_paste);
            r.buttons = if (now.buttons) |b| .parse(b.slice()) else .{};
        }

        /// Whether the app draws the window's frame: it wants to, and the desktop doesn't.
        fn framing(r: *const Self) bool {
            return r.own and r.window.decorations == .client;
        }

        /// Says how the window is, for a bar.
        fn tell(r: *Self) void {
            const w = &r.window;
            const Can = wl.protocol.xdg_toplevel.WmCapabilities;
            const can = w.wm_capabilities;
            r.ui.setWindow(.{
                .title = r.title,
                .active = w.states.activated,
                .maximized = w.states.maximized,
                .fullscreen = w.states.fullscreen,
                .framed = w.decorations == .server,
                // 0: it didn't say.
                .can_maximize = can == 0 or can & (1 << Can.maximize) != 0,
                .can_minimize = can == 0 or can & (1 << Can.minimize) != 0,
                .buttons = r.buttons,
            });
        }

        /// Does what the bar asked of the window.
        fn serveWindow(r: *Self) !void {
            const w = &r.window;
            const serial = r.seat.pointer.press_serial;
            switch (r.ui.takeWindowAsk() orelse return) {
                .move => try w.move(r.seat.id, serial),
                .menu => |at| try w.showMenu(r.seat.id, serial, @trunc(at[0]), @trunc(at[1])),
                .minimize => try w.minimize(),
                .maximize => try w.setMaximized(!w.states.maximized),
                .close => r.close(),
            }
        }

        fn close(r: *Self) void {
            if (r.may_close) |may| if (!may(r.state)) return r.ui.refresh();
            r.closing = true;
        }

        /// The edges resize before anything in the window hears of the press. True: this was one.
        fn onEdge(r: *Self, ev: input.Event) bool {
            const f = switch (ev) {
                .pointer => |*f| f,
                else => return false,
            };
            const w = &r.window;
            if (f.target() != w.surface.id) return false;
            for (f.buttons()) |b| if (b.pressed and b.code == input.pointer.button.left) {
                const edge = r.chrome.edgeAt(w, b.x, b.y);
                if (edge == 0) continue;
                // It fails only with the connection, which the next message tells.
                w.resize(r.seat.id, b.serial, edge) catch {};
                return true;
            };
            if (f.left != 0) r.edge = 0 else if (r.seat.pointer.held().len == 0) r.edge = r.chrome.edgeAt(w, f.x, f.y);
            return false;
        }

        /// Takes every Wayland message: the display's, the window's, the seat's.
        pub fn handle(r: *Self, m: wl.Message) !void {
            _ = try r.display.handle(m);
            if (try r.window.handle(m)) |ev| switch (ev) {
                .close => r.close(),
                else => {},
            };
            if (r.card) |c| try c.way.handle(c.it, m);
            if (r.clipboard) |*c| try c.handle(m);
            try r.popups.handle(m);
            if (try r.seat.handle(m)) |ev| r.feed(ev);
            r.feedText(null);
        }

        /// Takes an event of the seat: for an open menu, else for the window.
        pub fn feed(r: *Self, ev: input.Event) void {
            const at = stamp(ev, os.sys.monoNs());
            if (r.popups.feed(ev, &r.ui, at)) return;
            if (r.framing() and r.onEdge(ev)) return;
            var buf: [max_events]ui.Event = undefined;
            const events = translate(ev, r.window.surface.id, &buf);
            if (events.len == 0) return;
            for (events) |e| _ = r.ui.inputAt(e, at);
        }

        /// What the seat committed as typed, for the window, at `woke` or now (taken even when it isn't, so it
        /// can't wait for another surface's next key).
        fn feedText(r: *Self, woke: ?u64) void {
            const c = r.seat.takeCommit() orelse return;
            const now = woke orelse os.sys.monoNs();
            if (r.popups.typed(c.text(), now)) return;
            if (c.surface != r.window.surface.id) return;
            _ = r.ui.inputText(c.text(), stampMs(c.time, now));
        }

        /// After the messages: key repeats, then a build if one is needed and the compositor is
        /// ready, then a frame if the surface wants one, then the next wake.
        pub fn update(r: *Self, loop: *surface.Loop) !void {
            const timer = meter.start();
            defer meter.finish(.update, timer);
            if (r.closing) return loop.stop();
            const now = os.sys.monoNs();
            if (r.desk) |*d| if (d.it.fd >= 0) {
                if (d.slot) |i| {
                    if (loop.ready(i) != 0 and d.it.again()) r.dress();
                } else d.slot = try loop.add(d.it.fd, std.os.linux.POLL.IN);
            };
            while (r.seat.repeat(now)) |ev| r.feed(ev);
            r.feedText(now); // the key that ended a dead-key sequence repeats as text alone
            if (r.clipboard) |*c| try c.update(&r.ui, loop, now);
            r.files.update(&r.ui, loop, &r.window);
            r.popups.update(&r.ui, now);
            if (r.own) {
                r.tell();
                if (r.framing()) {
                    r.chrome.outline = if (draw.color.luminance(r.ui.theme.background) < 0.18) draw.Color.white.withAlpha(0.09) else draw.Color.black.withAlpha(0.16);
                    if (try r.chrome.blur(&r.window)) r.window.surface.damageAll();
                    try r.chrome.markOpaque(&r.window, true);
                }
            }
            if (r.card) |c| if (try c.way.update(c.it, loop, now)) {
                r.presents += 1;
                // What the processor kept to paint with isn't needed while the card does.
                if (!r.shown_by_card) r.letGo();
                r.shown_by_card = true;
            };
            if (r.window.surface.check(now)) |event| if (event == .resting) {
                if (r.card) |c| c.way.rest(c.it);
                r.letGo();
            };
            const s = &r.window.surface;
            const size = r.window.size();
            const scale = s.wanted();
            const fresh = size[0] != r.built[0] or size[1] != r.built[1] or scale.per120 != r.built[2];
            // Hidden, it builds only for the frame that answers a configure: that one has its size.
            const hidden = r.window.states.suspended and !s.must_commit;
            const ready = s.configured and size[0] > 0 and size[1] > 0 and !hidden and !s.waiting();
            if (ready and (fresh or r.ui.needsFrameAt(now))) try r.build(size, scale, now);
            if (r.closing) return loop.stop();
            const pointer: input.Shape = if (r.edge != 0) input.Shape.forEdge(r.edge) orelse .default else if (r.ui.overLink()) .pointer else if (r.clipboard != null and r.ui.overText()) .text else .default;
            if (pointer != r.pointer) {
                r.pointer = pointer;
                _ = try r.seat.setCursor(pointer);
            }
            s.animate(r.ui.animating);
            const buffer_timer = meter.start();
            if (r.window.wantsFrame() and !try r.byCard(now)) if (try r.window.begin()) |frame| {
                meter.finish(.acquire, buffer_timer);
                if (meter.enabled) {
                    meter.count(.redraw_pixels, frame.redraw.area());
                    meter.count(.redraw_rects, frame.redraw.items().len);
                }
                var canvas = frame.canvas();
                canvas.tone = r.tone;
                const pixels = frame.redraw.area();
                const from = os.sys.monoNs();
                r.crew.most = r.sharing.threads(pixels, from);
                draw.replay(&canvas, &r.ui.list, frame.redraw.items(), .{
                    .background = r.ground(),
                    .text = r.renderer.textRenderer(),
                    .smaller = &r.smaller,
                    .helpers = .of(&r.crew),
                });
                r.sharing.painted(pixels, from, os.sys.monoNs(), s.beat());
                if (r.framing()) r.chrome.finish(&r.window, frame.pixels, frame.width, frame.height, frame.scale, frame.redraw.items());
                const commit_timer = meter.start();
                try r.window.present(&frame);
                r.shown_by_card = false;
                meter.finish(.commit, commit_timer);
                r.presents += 1;
            };
            try r.popups.show(.{ .toplevel = &r.window }, &r.ui, &r.seat, loop, now);
            if (r.card) |c| try c.way.wait(c.it, loop);
            if (r.clipboard) |*c| try c.wait(loop);
            try r.files.wait(loop);
            loop.wakeAt(s.deadline());
            loop.wakeAt(r.seat.deadline());
            // A time the view waits for. Once it has passed while the compositor isn't ready, its
            // next message is what to wait for: a deadline in the past would spin the loop.
            if (r.ui.deadline()) |t| if (t > now) loop.wakeAt(t);
        }

        /// Gives back what painting on the processor keeps between pictures.
        fn letGo(r: *Self) void {
            r.smaller.clear();
            r.cache.rest();
            draw.rest();
            os.crew.releaseStack();
        }

        /// Opaque, as the window is, also with a theme for glass.
        fn ground(r: *const Self) draw.Color {
            return r.ui.theme.background.withAlpha(1);
        }

        /// Whether the card paints this frame.
        fn byCard(r: *Self, now: u64) !bool {
            const c = r.card orelse return false;
            return c.way.paint(c.it, &.{
                .list = &r.ui.list,
                .words = &r.renderer,
                .background = r.ground(),
                .tone = r.tone,
                .chrome = if (r.framing()) &r.chrome else null,
            }, now);
        }

        fn build(r: *Self, size: [2]u32, scale: draw.Scale, woke: u64) !void {
            const now = r.window.surface.pictureTime(woke);
            for (0..r.ui.buildLimit()) |_| {
                r.ui.beginFrame(.{ .size = size, .scale = scale, .now = now });
                const view_timer = meter.start();
                if (r.bar) |bar| bar(&r.ui);
                r.view(&r.ui, r.state);
                meter.finish(.view, view_timer);
                const ended = r.ui.endFrame();
                if (r.ui.takeMistake()) |words| std.log.err("zui: {s}", .{words});
                const out = try ended;
                if (meter.enabled) meter.count(.damage_pixels, out.damage.area());
                r.window.surface.damageChange(&out.change, if (r.framing()) r.chrome.edges(&r.window) else .{});
                r.builds += 1;
                if (r.clipboard) |*c| c.serve(&r.ui, r.seat.lastSerial());
                try r.files.serve(&r.ui, &r.window);
                try r.serveWindow();
                // A click changed the app's state: show a frame that agrees with it.
                if (!r.ui.needs) break;
            }
            r.built = .{ size[0], size[1], scale.per120 };
        }
    };
}

/// The clipboard for the text fields of a window: `zui.run` has one, and an app with its own loop can. Nothing
/// waits for another app: what it has copied comes in when it is there, and the window goes on meanwhile.
///
/// Give it every message with `handle`; then in each update call `update` before building, `serve` after each
/// `Ui.endFrame`, and `wait` last.
pub const FieldClipboard = struct {
    /// The clipboard itself.
    it: input.Clipboard,
    /// Its place in the loop, once it has one.
    slot: ?usize = null,
    /// What another app is sending us, and that one's place.
    reading: ?input.clipboard.Reading = null,
    /// See `reading`.
    reading_slot: ?usize = null,

    /// More than this isn't pasted into a line: 1 MB.
    pub const most = 1 << 20;

    /// The clipboard of `seat` (`input.Clipboard.init`).
    pub fn init(gpa: std.mem.Allocator, display: *surface.Display, seat: u32) input.Clipboard.Error!FieldClipboard {
        return .{ .it = try .init(gpa, &display.conn, &display.globals, seat) };
    }

    /// Ends what is on its way and lets it go.
    pub fn deinit(c: *FieldClipboard) void {
        c.drop();
        c.it.deinit();
    }

    /// Takes the clipboard's messages; ignores any other.
    pub fn handle(c: *FieldClipboard, m: wl.Message) wl.Error!void {
        try c.it.handle(m);
    }

    fn drop(c: *FieldClipboard) void {
        if (c.reading) |*r| r.deinit();
        c.reading = null;
    }

    /// Does what a field wanted in the build that just ended. `serial` is `Seat.lastSerial`. Where it can't be
    /// done nothing happens, as with an empty clipboard.
    pub fn serve(c: *FieldClipboard, u: *ui.Ui, serial: u32) void {
        switch (u.takeClip() orelse return) {
            .copy => |words| c.it.copy(.{ .text = words }, serial) catch {},
            .pick => |words| c.it.pick(words, serial) catch {},
            .paste_picked => {
                c.drop();
                c.reading = c.it.pastePicked(most) catch return;
            },
            .paste => {
                c.drop();
                switch (c.it.paste(.text, most) catch return) {
                    .none => {},
                    .now => |words| {
                        defer c.it.gpa.free(words);
                        u.paste(words);
                    },
                    .reading => |r| c.reading = r,
                }
            },
        }
    }

    /// Goes on with what is on its way, out and in: `now` is monotonic ns.
    pub fn update(c: *FieldClipboard, u: *ui.Ui, loop: *surface.Loop, now: u64) surface.loop.Error!void {
        if (c.slot == null) c.slot = try loop.add(c.it.fd, std.os.linux.POLL.IN);
        c.it.step(now);
        if (c.reading_slot) |i| loop.remove(i);
        c.reading_slot = null;
        const r = if (c.reading) |*r| r else return;
        if (r.step(now)) |whole| {
            if (!whole) return;
            u.paste(r.got.items);
        } else |_| {}
        c.drop();
    }

    /// Has the loop wait for what is still to come: last in an update, as a build may have asked for it.
    pub fn wait(c: *FieldClipboard, loop: *surface.Loop) surface.loop.Error!void {
        const r = if (c.reading) |*r| r else return;
        c.reading_slot = try loop.add(r.fd, std.os.linux.POLL.IN);
        loop.wakeAt(r.until);
    }
};

/// When a seat event happened, on our clock, for one received at `now` (monotonic ns).
///
/// Wayland gives pointer and key events a time in ms whose base is the compositor's business. Mutter's
/// is the monotonic clock (checked on 51.2, 2026-12-12); others are expected to be. When it reads as at most `stamp_window`
/// ago on that clock it is used, so motion starts when the button was pressed and not when we got
/// to read it. Otherwise, and for events without a time, it is `now`.
pub fn stamp(ev: input.Event, now: u64) u64 {
    return stampMs(switch (ev) {
        .pointer => |f| f.time,
        .key => |k| k.time,
        else => 0,
    }, now);
}

/// `stamp` for an event time in ms (0: none), such as an `input.Commit`'s.
pub fn stampMs(ms: u32, now: u64) u64 {
    if (ms == 0) return now;
    const now_ms = now / std.time.ns_per_ms;
    const ago = @as(u32, @truncate(now_ms)) -% ms;
    if (ago > stamp_window / std.time.ns_per_ms or ago > now_ms) return now;
    return (now_ms - ago) * std.time.ns_per_ms;
}

/// How old an event's own time may be to be believed: a quarter of a second.
pub const stamp_window: u64 = 250 * std.time.ns_per_ms;

/// The most `ui.Event`s one input event becomes.
pub const max_events = translate_mod.max_events;
/// What one seat event means for a window: `ui.Event`s, in order.
pub const translate = translate_mod.translate;
/// Gives a `text.Field` a key, for an app that takes the seat's keys itself.
pub const fieldKey = translate_mod.fieldKey;

test {
    std.testing.refAllDecls(@This());
    std.testing.refAllDecls(Runner(struct {}));
    _ = @import("tests.zig");
    _ = @import("card_tests.zig");
    _ = @import("monkey_test.zig");
}

fn typedKey(key: input.Key, letters: []const u8, mods: input.Mods) input.KeyEvent {
    var k: input.KeyEvent = .{ .key = key, .state = .pressed, .mods = mods };
    @memcpy(k.text_buf[0..letters.len], letters);
    k.text_len = @intCast(letters.len);
    return k;
}

test "fieldKey: typing, moving, selecting and undoing, and what isn't the field's" {
    const gpa = std.testing.allocator;
    var f: text.Field = .{};
    defer f.deinit(gpa);
    const say = struct {
        fn it(field: *text.Field, key: input.Key, letters: []const u8, mods: input.Mods) bool {
            return fieldKey(field, std.testing.allocator, &typedKey(key, letters, mods));
        }
    }.it;
    for ([_]input.Key{ .o, .n, .e, .space, .t, .w, .o }, [_][]const u8{ "o", "n", "e", " ", "t", "w", "o" }) |k, s| try std.testing.expect(say(&f, k, s, .{}));
    try std.testing.expectEqualStrings("one two", f.text());
    try std.testing.expect(say(&f, .left, "", .{ .ctrl = true, .shift = true }));
    try std.testing.expectEqualStrings("two", f.picked());
    try std.testing.expect(say(&f, .backspace, "", .{}));
    try std.testing.expectEqualStrings("one ", f.text());
    try std.testing.expect(say(&f, .z, "", .{ .ctrl = true }));
    try std.testing.expectEqualStrings("one two", f.text());
    try std.testing.expect(say(&f, .z, "", .{ .ctrl = true, .shift = true }));
    try std.testing.expectEqualStrings("one ", f.text());
    try std.testing.expect(say(&f, .a, "", .{ .ctrl = true }));
    try std.testing.expectEqualStrings("one ", f.picked());
    try std.testing.expect(say(&f, .home, "", .{}));
    try std.testing.expect(say(&f, .delete, "", .{}));
    try std.testing.expectEqualStrings("ne ", f.text());
    for ([_]input.Key{ .enter, .escape, .up, .down, .tab, .f1 }) |k| try std.testing.expect(!say(&f, k, "", .{}));
    try std.testing.expect(!say(&f, .c, "", .{ .ctrl = true }) and !say(&f, .v, "", .{ .ctrl = true }));
    try std.testing.expect(!say(&f, .x, "x", .{ .alt = true }) and !say(&f, .left, "", .{ .alt = true }));
    var up = typedKey(.x, "x", .{});
    up.state = .released;
    try std.testing.expect(!fieldKey(&f, gpa, &up));
    try std.testing.expectEqualStrings("ne ", f.text());
}

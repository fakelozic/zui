//! A headless harness: an app's real view, the real `Ui`, layout, input routing, damage and CPU
//! canvas, with a fake clock and scripted input, and no window (research 2026-12-09 §8).
//!
//! It keeps one buffer that each frame redraws only where the frame's damage says, as a window
//! does, so `expectFullRedraw` can check byte for byte that partial redraws give the pixels a
//! whole redraw gives. Queries find widgets by role and label (`click("Save")`), as a person
//! sees them; `expectGolden` compares the buffer with a PNG in tests/golden/.
//!
//! ```zig
//! var h: zui.ui.testing.Harness = undefined;
//! try h.init(gpa, .{ .size = .{ 320, 200 } });
//! defer h.deinit();
//! _ = try h.frame(view, &state);
//! try h.click("Add one");
//! _ = try h.settle(view, &state);
//! ```

const meter = @import("metrics");
const std = @import("std");
const draw = @import("draw");
const text = @import("text");
const Ui = @import("ui.zig").Ui;
const types = @import("types.zig");
const theme_mod = @import("theme.zig");
const event = @import("event.zig");
const slider_model = @import("slider_model.zig");
const menu_mod = @import("menu.zig");
const fonts_mod = @import("fonts.zig");
const files = @import("files.zig");

/// Plays timed events into a view at any frame rate, to any instant, and writes down what happened.
pub const replay = @import("replay.zig");
/// See `replay`.
pub const Replay = replay.Replay;

/// How a harness starts.
pub const Options = struct {
    /// The window's logical size.
    size: [2]u32 = .{ 320, 200 },
    /// Its scale.
    scale: draw.Scale = .one,
    /// The look.
    theme: theme_mod.Theme = .dark,
    /// The fonts; null uses the faces zui ships. Borrowed, as `zui.run` borrows them.
    fonts: ?*const text.Fonts = null,
    /// Fades (false: reduced motion).
    motion: bool = true,
    /// Draw what moves between pixels, as an app does.
    glide: bool = true,
    /// The buffer's format.
    format: draw.Format = .xrgb8888,
    /// Check every frame against a whole redraw (`expectFullRedraw`).
    check_every_frame: bool = true,
    /// A mistake of the view fails the frame, in every build. False: as in an app that is handed out.
    strict: bool = true,
};

/// What went wrong in a harness call.
pub const Error = types.Error || error{
    /// No widget, or more than one, has that role and label.
    NotFound,
    /// `settle` ran out of frames before the UI went idle.
    NotSettled,
    /// A partial redraw gave other pixels than a whole one.
    DamageMissed,
};

/// One headless window.
pub const Harness = struct {
    gpa: std.mem.Allocator,
    theme: theme_mod.Theme,
    fonts: text.Fonts,
    cache: text.GlyphCache,
    renderer: text.Renderer,
    /// Big pictures drawn small, as `zui.run` keeps them.
    smaller: draw.Smaller,
    /// The UI under test.
    ui: Ui,
    /// Logical size.
    size: [2]u32,
    scale: draw.Scale,
    format: draw.Format,
    /// The buffer frames are drawn into, `width * height`.
    pixels: []u32,
    width: usize,
    height: usize,
    /// The fake clock, monotonic ns. Only `advance` and `settle` move it.
    now: u64 = std.time.ns_per_s,
    check_every_frame: bool,
    /// Frames built so far.
    frames: u64 = 0,
    /// The last frame's damage.
    damage: draw.Region = .{},
    /// Every frame's damage since `forget` (as a window collects it between two shown frames).
    damage_total: draw.Region = .{},
    /// The clipboard: what a text field copied last, or what the test put there, for the next one that pastes.
    clipboard: std.ArrayList(u8) = .empty,
    /// What was picked last, in a text field or by the test (`setPicked`): the middle button pastes it.
    picked_words: std.ArrayList(u8) = .empty,
    /// What the file window that is open asks for (`chooseFiles`).
    asked: ?*const files.Ask = null,
    /// The menu that is open, if one is: `pick` goes through it.
    menu: ?*menu_mod.Open = null,

    /// Sets up in place (the renderer points into it): don't move it afterwards.
    pub fn init(h: *Harness, gpa: std.mem.Allocator, options: Options) !void {
        const buffer = options.scale.bufferSize(options.size[0], options.size[1]);
        const pixels = try gpa.alloc(u32, @as(usize, buffer[0]) * buffer[1]);
        errdefer gpa.free(pixels);
        @memset(pixels, 0);
        h.* = .{
            .gpa = gpa,
            .theme = options.theme,
            .fonts = fonts_mod.inter(),
            .cache = try .init(gpa, .{}),
            .renderer = undefined,
            .smaller = .{ .gpa = gpa },
            .ui = undefined,
            .size = options.size,
            .scale = options.scale,
            .format = options.format,
            .pixels = pixels,
            .width = buffer[0],
            .height = buffer[1],
            .check_every_frame = options.check_every_frame,
        };
        const fonts = options.fonts orelse &h.fonts;
        h.renderer = .{ .fonts = fonts, .cache = &h.cache };
        h.ui = .init(gpa, .{ .fonts = fonts, .theme = &h.theme, .motion = options.motion, .glide = options.glide, .strict = options.strict });
    }

    /// Frees everything.
    pub fn deinit(h: *Harness) void {
        if (h.menu) |o| o.destroy();
        h.ui.deinit();
        h.clipboard.deinit(h.gpa);
        h.picked_words.deinit(h.gpa);
        h.cache.deinit();
        h.smaller.deinit();
        h.gpa.free(h.pixels);
        h.* = undefined;
    }

    /// Gives the window a new logical size, as a compositor does when the window is resized or
    /// resizes itself (`Toplevel.resizeTo`): the next frame is built at it and drawn whole.
    pub fn resize(h: *Harness, size: [2]u32) !void {
        if (std.meta.eql(size, h.size)) return;
        const buffer = h.scale.bufferSize(size[0], size[1]);
        const pixels = try h.gpa.alloc(u32, @as(usize, buffer[0]) * buffer[1]);
        @memset(pixels, 0);
        h.gpa.free(h.pixels);
        h.pixels = pixels;
        h.width = buffer[0];
        h.height = buffer[1];
        h.size = size;
        h.ui.invalidate();
    }

    /// The buffer as a canvas.
    pub fn canvas(h: *Harness) draw.Canvas {
        return .init(h.pixels, h.width, h.height, h.format, h.scale);
    }

    fn replayOptions(h: *Harness) draw.ReplayOptions {
        return .{
            .background = if (h.format == .xrgb8888) h.ui.theme.background else .transparent,
            .text = h.renderer.textRenderer(),
            .smaller = &h.smaller,
        };
    }

    /// Builds one frame of `view(&ui, state)` at the fake clock's time, moves what scrolled and
    /// redraws the rest.
    pub fn frame(h: *Harness, view: anytype, state: anytype) !types.Output {
        h.ui.beginFrame(.{ .size = h.size, .scale = h.scale, .now = h.now });
        const view_timer = meter.start();
        view(&h.ui, state);
        meter.finish(.view, view_timer);
        const out = try h.ui.endFrame();
        h.frames += 1;
        h.damage = out.damage;
        h.damage_total.addRegion(&out.damage);
        var c = h.canvas();
        if (out.change.todo.move) |m| draw.movePixels(h.pixels, h.width, m);
        draw.replay(&c, out.list, out.change.todo.redraw.items(), h.replayOptions());
        if (h.check_every_frame) try h.expectFullRedraw();
        if (h.ui.takeClip()) |wish| switch (wish) {
            .copy => |words| try h.setClipboard(words),
            .paste => h.ui.paste(h.clipboard.items),
            .pick => |words| try h.setPicked(words),
            .paste_picked => if (h.picked_words.items.len > 0) h.ui.paste(h.picked_words.items),
        };
        if (h.ui.takeFileAsk()) |ask| h.asked = ask;
        if (h.ui.takeMenu()) |o| {
            if (h.menu) |old| old.destroy();
            h.menu = o;
        }
        return out;
    }

    /// Builds frames until nothing more is needed: no input waits, nothing moves or fades, and no
    /// time is waited for. A frame that only animates comes 16 ms after the last, and one that waits
    /// for a time comes then. Returns how many were built; `error.NotSettled` after `settle_limit`.
    pub fn settle(h: *Harness, view: anytype, state: anytype) !usize {
        var n: usize = 0;
        while (h.ui.needsFrame() or h.ui.deadline() != null) : (n += 1) {
            if (n == settle_limit) return error.NotSettled;
            if (h.ui.needs) {} else if (h.ui.animating) h.advance(16 * std.time.ns_per_ms) else h.now = @max(h.now, h.ui.deadline().?);
            _ = try h.frame(view, state);
        }
        return n;
    }

    /// Builds one frame, and then more until nothing is needed now. Unlike `settle` it doesn't wait for a time that was asked for
    /// (`Ui.request`), so what goes by itself after some seconds is still there. And it shows what the test itself changed in the
    /// app's state.
    pub fn calm(h: *Harness, view: anytype, state: anytype) !void {
        for (0..settle_limit) |_| {
            _ = try h.frame(view, state);
            if (h.ui.needs) continue;
            if (!h.ui.animating) return;
            h.advance(16 * std.time.ns_per_ms);
        }
        return error.NotSettled;
    }

    /// How many frames `settle` builds before it gives up: 8 seconds of motion.
    pub const settle_limit = 500;

    /// Empties `damage_total`.
    pub fn forget(h: *Harness) void {
        h.damage_total.clear();
    }

    /// Moves the fake clock on.
    pub fn advance(h: *Harness, ns: u64) void {
        h.now += ns;
    }

    /// Sends one input event that happens now, by the fake clock; true if a frame is needed.
    pub fn send(h: *Harness, ev: event.Event) bool {
        return h.ui.inputAt(ev, h.now);
    }

    /// The pointer moves to (x, y).
    pub fn move(h: *Harness, x: f32, y: f32) void {
        _ = h.send(.{ .pointer_move = .{ .x = x, .y = y } });
    }

    /// The left button goes down at (x, y).
    pub fn press(h: *Harness, x: f32, y: f32) void {
        _ = h.send(.{ .pointer_press = .{ .x = x, .y = y } });
    }

    /// The left button comes up at (x, y).
    pub fn release(h: *Harness, x: f32, y: f32) void {
        _ = h.send(.{ .pointer_release = .{ .x = x, .y = y } });
    }

    /// The wheel turns by `notches` clicks where the pointer is; down is positive.
    pub fn wheel(h: *Harness, notches: f32) void {
        _ = h.send(.{ .scroll = .{ .dy = notches * 15, .notches = .{ 0, notches } } });
    }

    /// Fingers on the touchpad scroll by `distance` logical pixels where the pointer is; down is positive.
    pub fn swipe(h: *Harness, distance: f32) void {
        _ = h.send(.{ .scroll = .{ .dy = distance, .fingers = true } });
    }

    /// The fingers are lifted.
    pub fn lift(h: *Harness) void {
        _ = h.send(.{ .scroll = .{ .lifted = .{ false, true } } });
    }

    /// A key goes down (or up).
    pub fn key(h: *Harness, k: event.Key, down: bool, mods: event.Mods) void {
        _ = h.send(.{ .key = .{ .key = k, .down = down, .mods = mods } });
    }

    /// A key goes down and up.
    pub fn tap(h: *Harness, k: event.Key, mods: event.Mods) void {
        h.key(k, true, mods);
        h.key(k, false, mods);
    }

    /// The button labelled `label` in the frame on screen.
    pub fn button(h: *Harness, label: []const u8) Error!types.Node {
        return h.ui.find(.button, label) orelse error.NotFound;
    }

    /// Moves to the button labelled `label`, presses and releases at its centre.
    pub fn click(h: *Harness, label: []const u8) Error!void {
        const c = (try h.button(label)).center();
        h.move(c[0], c[1]);
        h.press(c[0], c[1]);
        h.release(c[0], c[1]);
    }

    /// A key held down repeats once, as the platform's key repeat sends it.
    pub fn repeat(h: *Harness, k: event.Key, mods: event.Mods) void {
        _ = h.send(.{ .key = .{ .key = k, .down = true, .repeat = true, .mods = mods } });
    }

    /// The toggle labelled `label` in the frame on screen.
    pub fn toggle(h: *Harness, label: []const u8) Error!types.Node {
        return h.ui.find(.toggle, label) orelse error.NotFound;
    }

    /// The slider labelled `label` in the frame on screen.
    pub fn slider(h: *Harness, label: []const u8) Error!types.Node {
        return h.ui.find(.slider, label) orelse error.NotFound;
    }

    /// Drags the slider labelled `label` by its thumb to `fraction` of its rail, 0 to 1, and lets go.
    pub fn slide(h: *Harness, label: []const u8, fraction: f32) Error!void {
        const n = try h.slider(label);
        const rail: slider_model.Rail = .inside(n.rect.x, n.rect.w, h.ui.theme.slider_thumb);
        const y = n.target()[1];
        h.move(rail.centre(n.fraction), y);
        h.press(rail.centre(n.fraction), y);
        h.move(rail.centre(fraction), y);
        h.release(rail.centre(fraction), y);
    }

    /// The segmented control labelled `label` in the frame on screen.
    pub fn segmented(h: *Harness, label: []const u8) Error!types.Node {
        return h.ui.find(.segmented, label) orelse error.NotFound;
    }

    /// The choice labelled `label` of the segmented control labelled `group`, in the frame on screen.
    pub fn choice(h: *Harness, group: []const u8, label: []const u8) Error!types.Node {
        return h.ui.findChoice(group, label) orelse error.NotFound;
    }

    /// The picked choice of the segmented control labelled `group`; `error.NotFound` when none is.
    pub fn picked(h: *Harness, group: []const u8) Error!types.Node {
        return h.ui.selectedChoice(group) orelse error.NotFound;
    }

    /// Moves to `n`, presses and releases at the centre of the part of it that shows, as a person
    /// would click it (`Node.target`).
    pub fn clickNode(h: *Harness, n: types.Node) void {
        const c = n.target();
        h.move(c[0], c[1]);
        h.press(c[0], c[1]);
        h.release(c[0], c[1]);
    }

    /// Clicks the toggle labelled `label`.
    pub fn clickToggle(h: *Harness, label: []const u8) Error!void {
        h.clickNode(try h.toggle(label));
    }

    /// Clicks the choice labelled `label` of the segmented control labelled `group`.
    pub fn clickChoice(h: *Harness, group: []const u8, label: []const u8) Error!void {
        h.clickNode(try h.choice(group, label));
    }

    /// The scroll area `key` in the frame on screen.
    pub fn scrollArea(h: *Harness, key_name: []const u8) Error!types.Node {
        return h.ui.find(.scroll, key_name) orelse error.NotFound;
    }

    /// The handle `key` in the frame on screen.
    pub fn handle(h: *Harness, key_name: []const u8) Error!types.Node {
        return h.ui.find(.handle, key_name) orelse error.NotFound;
    }

    /// The text target `key` in the frame on screen.
    pub fn textTarget(h: *Harness, key_name: []const u8) Error!types.Node {
        return h.ui.find(.text, key_name) orelse error.NotFound;
    }

    /// Text typed now, as the platform commits it; true if a text target with focus took it.
    pub fn typeText(h: *Harness, bytes: []const u8) bool {
        return h.ui.inputText(bytes, h.now);
    }

    /// These modifiers are held from now on, for a click with Shift.
    pub fn hold(h: *Harness, mods: event.Mods) void {
        _ = h.send(.{ .modifiers = mods });
    }

    /// Puts words on the clipboard, as another app would.
    pub fn setClipboard(h: *Harness, words: []const u8) !void {
        h.clipboard.clearRetainingCapacity();
        try h.clipboard.appendSlice(h.gpa, words);
    }

    /// Picks words in another app.
    pub fn setPicked(h: *Harness, words: []const u8) !void {
        h.picked_words.clearRetainingCapacity();
        try h.picked_words.appendSlice(h.gpa, words);
    }

    /// The middle button goes down and up at (x, y).
    pub fn middleClick(h: *Harness, x: f32, y: f32) void {
        h.move(x, y);
        _ = h.send(.{ .pointer_press = .{ .x = x, .y = y, .button = .middle } });
        _ = h.send(.{ .pointer_release = .{ .x = x, .y = y, .button = .middle } });
    }

    /// Chooses these paths in the file window that is open, as the person would. None: they close it.
    /// `h.asked` is what it was to ask for.
    pub fn chooseFiles(h: *Harness, paths: []const [:0]const u8) error{NothingAsked}!void {
        if (h.asked == null) return error.NothingAsked;
        h.asked = null;
        h.ui.filesChosen(if (paths.len == 0) .none else .{ .files = paths });
    }

    /// Picks the row that says `words` in the menu that is open (the last one of several), or opens that row's own menu.
    /// The app has it in the next frame.
    pub fn pick(h: *Harness, words: []const u8) Error!void {
        const o = h.menu orelse return error.NotFound;
        const l = &o.levels[o.len - 1];
        for (l.items, 0..) |*i, n| if (i.kind == .row and i.enabled and std.mem.eql(u8, i.words, words)) {
            l.lit = n;
            o.key(.{ .key = .enter, .down = true }, h.now);
            return h.endMenu();
        };
        return error.NotFound;
    }

    /// Closes the menu that is open, if its `result` is there (after telling it something directly).
    pub fn endMenu(h: *Harness) void {
        const o = h.menu orelse return;
        if (o.result == null) return;
        h.menu = null;
        h.ui.menuEnded(o, h.now);
        o.destroy();
    }

    /// The buffer as a PNG file's bytes. The caller frees them.
    pub fn png(h: *Harness, gpa: std.mem.Allocator) ![]u8 {
        const c = h.canvas();
        return draw.png.of(gpa, &c);
    }

    /// The pixel at device (x, y).
    pub fn pixel(h: *const Harness, x: usize, y: usize) u32 {
        return h.pixels[y * h.width + x];
    }

    /// Checks that the buffer, built up from partial redraws, is byte for byte what one whole
    /// redraw of the last frame gives.
    pub fn expectFullRedraw(h: *Harness) !void {
        const whole = try h.gpa.alloc(u32, h.pixels.len);
        defer h.gpa.free(whole);
        @memset(whole, 0);
        var c: draw.Canvas = .init(whole, h.width, h.height, h.format, h.scale);
        draw.replayAll(&c, &h.ui.list, h.replayOptions());
        for (whole, h.pixels, 0..) |want, got, i| if (want != got) {
            std.debug.print("harness: frame {d}: pixel ({d}, {d}) is {x:0>8} after partial redraws, {x:0>8} in a whole one\n", .{ h.frames, i % h.width, i / h.width, got, want });
            return error.DamageMissed;
        };
    }

    /// Compares the buffer with tests/golden/`name`.png (`-Dupdate-goldens=true` writes it).
    pub fn expectGolden(h: *Harness, name: []const u8) !void {
        const c = h.canvas();
        try draw.golden.expect(h.gpa, name, &c);
    }
};

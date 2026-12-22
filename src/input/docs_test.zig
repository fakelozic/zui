//! The examples in docs/concepts/input.md, compiled and run against the scripted seat
//! compositor. Each region between `// snippet:` and `// end-snippet` is copied into the page by
//! `zig build docsnip`.
//!
//! `display` here is a stand-in with the two fields the seat takes from `surface.Display`
//! (`conn`, `globals`), and `Loop` one with what they use of `surface.Loop`: the input layer
//! sits below `surface` and can't import it.

const std = @import("std");
const os = @import("os");
const wl = @import("wl");
const input = @import("root.zig");

const p = wl.protocol;
const testing = std.testing;

// snippet: app
/// An app's input: a slider dragged with the mouse, a field typed into, Ctrl+Q to quit.
const App = struct {
    seat: input.Seat = undefined,
    slider_surface: u32 = 0,
    dragging: bool = false,
    value: f32 = 0,
    typed: [64]u8 = undefined,
    typed_len: usize = 0,
    quit: bool = false,

    /// Every Wayland message goes to the seat too; it ignores what isn't its own.
    pub fn handle(app: *App, m: wl.Message) !void {
        if (try app.seat.handle(m)) |event| try app.onInput(event);
    }

    fn onInput(app: *App, event: input.Event) !void {
        switch (event) {
            .pointer => |f| {
                // A drag stays with the surface it began on, even outside it.
                if (f.target() != app.slider_surface) return;
                if (f.pressed(input.pointer.button.left)) app.dragging = true;
                if (app.dragging and (f.moved or f.entered)) app.value = std.math.clamp(f.x / 200, 0, 1);
                if (f.released(input.pointer.button.left) or f.cancelled) app.dragging = false;
                // Scrolling: logical pixels, positive is down.
                app.value = std.math.clamp(app.value - f.scroll.dy / 1000, 0, 1);
                _ = try app.seat.setCursor(if (f.surface == app.slider_surface) .pointer else .default);
            },
            .key => |k| {
                if (k.is(.q, .{ .ctrl = true })) app.quit = true; // the key marked Q, on any layout
                if (k.is(.backspace, .{}) and app.typed_len > 0) app.typed_len -= 1;
                // Text needs xkb; in positional mode it is always empty.
                const text = k.text();
                if (text.len > 0 and app.typed_len + text.len <= app.typed.len) {
                    @memcpy(app.typed[app.typed_len..][0..text.len], text);
                    app.typed_len += text.len;
                }
            },
            .focus => |f| if (!f.in) {
                app.dragging = false; // held keys, repeat and modifiers are already reset
            },
            .devices => |d| if (d.pointer_left != 0 or d.cancelled) {
                app.dragging = false; // the mouse was unplugged mid-drag
            },
            .modifiers, .keymap => {},
        }
    }

    /// After every message: key repeats that are due, then when to wake for the next.
    pub fn update(app: *App, loop: anytype) !void {
        while (app.seat.repeat(os.sys.monoNs())) |event| try app.onInput(event);
        loop.wakeAt(app.seat.deadline()); // null: no key repeats, no wake-up
    }
};
// end-snippet

// snippet: clipboard
/// Copy and paste. Nothing here waits for the other app.
const Clip = struct {
    gpa: std.mem.Allocator,
    clipboard: input.Clipboard,
    /// A paste on its way from another app, and its place in the loop.
    pasting: ?input.clipboard.Reading = null,
    slot: ?usize = null,
    text: std.ArrayList(u8) = .empty,

    fn copy(app: *Clip, text: []const u8, seat: *const input.Seat) !void {
        try app.clipboard.copy(.{ .text = text }, seat.lastSerial());
    }

    fn paste(app: *Clip) !void {
        app.drop(); // a new paste replaces one still on its way
        switch (try app.clipboard.paste(.text, 1 << 20)) { // 1 MB at most
            .none => {},
            .now => |s| { // what this app copied itself
                defer app.gpa.free(s);
                try app.text.appendSlice(app.gpa, s);
            },
            .reading => |r| app.pasting = r,
        }
    }

    fn drop(app: *Clip) void {
        if (app.pasting) |*r| r.deinit();
        app.pasting = null;
    }

    /// On every update.
    fn step(app: *Clip, loop: anytype, now: u64) !void {
        app.clipboard.step(now); // carries on with what other apps are reading
        loop.wakeAt(app.clipboard.deadline());
        if (app.slot) |i| loop.remove(i);
        app.slot = null;
        const r = if (app.pasting) |*r| r else return;
        const whole = r.step(now) catch return app.drop(); // too long, or the other app hangs
        if (whole) {
            try app.text.appendSlice(app.gpa, r.got.items);
            return app.drop();
        }
        app.slot = try loop.add(r.fd, std.os.linux.POLL.IN);
        loop.wakeAt(r.until);
    }
};
// end-snippet

/// What the examples use of `surface.Loop`.
const Loop = struct {
    deadline: ?u64 = null,
    fds: usize = 0,
    pub fn wakeAt(loop: *Loop, t: ?u64) void {
        const at = t orelse return;
        loop.deadline = if (loop.deadline) |d| @min(d, at) else at;
    }
    pub fn add(loop: *Loop, _: os.sys.fd_t, _: i16) error{TooMany}!usize {
        loop.fds += 1;
        return loop.fds - 1;
    }
    pub fn remove(loop: *Loop, _: usize) void {
        loop.fds -= 1;
    }
};

fn keyArray(codes: []const u32, buf: []u8) wl.Array {
    for (codes, 0..) |c, i| std.mem.writeInt(u32, buf[i * 4 ..][0..4], c, .little);
    return .{ .bytes = buf[0 .. codes.len * 4] };
}

test "the docs' example: a drag, a scroll, typing, a key repeat with the loop, Ctrl+Q" {
    const gpa = testing.allocator;
    const us = try input.testing.keymapOrSkip(gpa, "us");
    defer gpa.free(us);
    var comp: input.testing.Compositor = .{ .keymap = .{ .bytes = us }, .repeat_info = .{ 25, 300 } };
    var display: struct { conn: wl.Conn, globals: wl.Globals = .{} } = .{ .conn = try comp.start() };
    var app: App = .{};
    {
        errdefer {
            display.conn.deinit();
            comp.join() catch {};
        }
        try display.globals.listen(&display.conn);
        var collect: input.testing.Harness.Collect = .{ .globals = &display.globals };
        try display.conn.roundtrip(&collect);
        const compositor = (try display.globals.bind(&display.conn, p.wl_compositor, 6)).?;
        app.slider_surface = try p.wl_compositor.create_surface(&display.conn, compositor);

        // snippet: init
        try app.seat.init(&display.conn, &display.globals, .{}); // binds wl_seat and cursor shapes
        defer app.seat.deinit();
        // end-snippet
        const pump = struct {
            fn run(a: *App, c: *input.testing.Compositor, conn: *wl.Conn) !void {
                for (0..3) |_| {
                    try c.sync(conn);
                    while (try conn.next()) |m| try a.handle(m);
                }
            }
        }.run;
        try pump(&app, &comp, &display.conn);
        // snippet: mode
        switch (app.seat.keyMode()) {
            .xkb => {}, // keysyms and text in the person's layout
            .positional => std.log.info("keys by position only: {s}", .{app.seat.keyboard.why()}),
        }
        // end-snippet
        try testing.expectEqual(input.Mode.xkb, app.seat.keyMode());

        const s = app.slider_surface;
        const L = input.pointer.button.left;
        try comp.send(&display.conn, input.testing.Compositor.pointerEvents, .{&[_]p.wl_pointer.Event{
            .{ .enter = .{ .serial = 1, .surface = s, .surface_x = .fromInt(20), .surface_y = .fromInt(5) } },
            .{ .frame = .{} },
            .{ .button = .{ .serial = 2, .time = 1, .button = L, .state = 1 } },
            .{ .frame = .{} },
            .{ .motion = .{ .time = 2, .surface_x = .fromInt(100), .surface_y = .fromInt(5) } },
            .{ .frame = .{} },
            .{ .motion = .{ .time = 3, .surface_x = .fromInt(500), .surface_y = .fromInt(80) } }, // far outside
            .{ .frame = .{} },
        }});
        try pump(&app, &comp, &display.conn);
        try testing.expect(app.dragging);
        try testing.expectEqual(@as(f32, 1), app.value);
        try testing.expectEqual(@as(u32, @backingInt(input.Shape.pointer)), comp.shapesSet()[comp.shapesSet().len - 1].shape);
        try comp.send(&display.conn, input.testing.Compositor.pointerEvents, .{&[_]p.wl_pointer.Event{
            .{ .button = .{ .serial = 3, .time = 4, .button = L, .state = 0 } },
            .{ .frame = .{} },
            .{ .axis = .{ .time = 5, .axis = 0, .value = .fromInt(100) } },
            .{ .frame = .{} },
        }});
        try pump(&app, &comp, &display.conn);
        try testing.expect(!app.dragging);
        try testing.expectApproxEqAbs(@as(f32, 0.9), app.value, 0.0001);

        // Typing "hi", then holding "x": the loop is told when the repeat is due.
        var none: [4]u8 = undefined;
        try comp.send(&display.conn, input.testing.Compositor.keyboardEvents, .{&[_]p.wl_keyboard.Event{
            .{ .enter = .{ .serial = 4, .surface = s, .keys = keyArray(&.{}, &none) } },
            .{ .key = .{ .serial = 5, .time = 0, .key = input.Key.h.code(), .state = 1 } },
            .{ .key = .{ .serial = 6, .time = 0, .key = input.Key.h.code(), .state = 0 } },
            .{ .key = .{ .serial = 7, .time = 0, .key = input.Key.i.code(), .state = 1 } },
            .{ .key = .{ .serial = 8, .time = 0, .key = input.Key.i.code(), .state = 0 } },
            .{ .key = .{ .serial = 9, .time = 0, .key = input.Key.x.code(), .state = 1 } },
        }});
        try pump(&app, &comp, &display.conn);
        try testing.expectEqualStrings("hix", app.typed[0..app.typed_len]);
        var loop: Loop = .{};
        try app.update(&loop);
        const due = loop.deadline.?;
        try testing.expect(due > os.sys.monoNs()); // 300 ms from the press
        // Past the deadline the update types one more "x".
        while (os.sys.monoNs() < due) os.sys.sleepNs(due - os.sys.monoNs());
        loop = .{};
        try app.update(&loop);
        try testing.expectEqualStrings("hixx", app.typed[0..app.typed_len]);
        try testing.expect(loop.deadline.? > due);

        try comp.send(&display.conn, input.testing.Compositor.keyboardEvents, .{&[_]p.wl_keyboard.Event{
            .{ .key = .{ .serial = 10, .time = 0, .key = input.Key.x.code(), .state = 0 } },
            .{ .modifiers = .{ .serial = 11, .mods_depressed = input.keys.mask.control, .mods_latched = 0, .mods_locked = 0, .group = 0 } },
            .{ .key = .{ .serial = 12, .time = 0, .key = input.Key.q.code(), .state = 1 } },
        }});
        try pump(&app, &comp, &display.conn);
        try testing.expect(app.quit);
        try testing.expectEqualStrings("hixx", app.typed[0..app.typed_len]); // Ctrl+Q typed nothing
    }
    display.conn.deinit();
    try comp.join();
}

// snippet: commit
/// A text field that takes dead keys and Compose: text comes as commits, keys as events.
const Field = struct {
    seat: input.Seat = undefined,
    surface: u32 = 0,
    text: [256]u8 = undefined,
    len: usize = 0,

    pub fn handle(f: *Field, m: wl.Message) !void {
        if (try f.seat.handle(m)) |event| f.onInput(event);
        f.takeText();
    }

    pub fn update(f: *Field, loop: anytype) void {
        while (f.seat.repeat(os.sys.monoNs())) |event| f.onInput(event);
        f.takeText(); // the key that ended a sequence repeats as text alone
        loop.wakeAt(f.seat.deadline());
    }

    fn onInput(f: *Field, event: input.Event) void {
        switch (event) {
            // Keys are for editing and shortcuts; `k.text()` is empty with compose on.
            .key => |k| if (k.state != .released and k.is(.backspace, .{})) f.eraseOne(),
            else => {},
        }
    }

    /// After every message: what was typed. Take it even when nothing wants it, or the next
    /// commit for another surface replaces it.
    fn takeText(f: *Field) void {
        const c = f.seat.takeCommit() orelse return;
        if (c.surface != f.surface) return;
        const t = c.text(); // owned by `c`: up to `input.Commit.max` bytes, never a control
        if (f.len + t.len > f.text.len) return;
        @memcpy(f.text[f.len..][0..t.len], t);
        f.len += t.len;
    }

    fn eraseOne(f: *Field) void {
        // One code point; a real field erases a grapheme (`text.unicode`).
        while (f.len > 0) {
            f.len -= 1;
            if (f.text[f.len] & 0xc0 != 0x80) break;
        }
    }
};
// end-snippet

test "the docs' text field: a dead key, a letter, Backspace, then the repeat of the letter" {
    const gpa = testing.allocator;
    const intl = try input.testing.keymapNamesOrSkip(gpa, .{ .layout = "us", .variant = "intl" });
    defer gpa.free(intl);
    var comp: input.testing.Compositor = .{ .keymap = .{ .bytes = intl }, .repeat_info = .{ 25, 300 } };
    var display: struct { conn: wl.Conn, globals: wl.Globals = .{} } = .{ .conn = try comp.start() };
    var field: Field = .{};
    {
        errdefer {
            display.conn.deinit();
            comp.join() catch {};
        }
        try display.globals.listen(&display.conn);
        var collect: input.testing.Harness.Collect = .{ .globals = &display.globals };
        try display.conn.roundtrip(&collect);
        const compositor = (try display.globals.bind(&display.conn, p.wl_compositor, 6)).?;
        field.surface = try p.wl_compositor.create_surface(&display.conn, compositor);
        // The environment's locale (here none: "C") picks the system's Compose file.
        const env: os.Environ = .empty;
        // snippet: compose
        try field.seat.init(&display.conn, &display.globals, .{ .compose = .of(env) });
        defer field.seat.deinit();
        // end-snippet
        const pump = struct {
            fn run(f: *Field, c: *input.testing.Compositor, conn: *wl.Conn) !void {
                for (0..3) |_| {
                    try c.sync(conn);
                    while (try conn.next()) |m| try f.handle(m);
                }
            }
        }.run;
        try pump(&field, &comp, &display.conn);
        if (field.seat.keyboard.composeWhy().len > 0) {
            std.debug.print("skipped: {s}\n", .{field.seat.keyboard.composeWhy()});
            return error.SkipZigTest;
        }
        const s = field.surface;
        var none: [4]u8 = undefined;
        const apostrophe = input.Key.apostrophe.code();
        try comp.send(&display.conn, input.testing.Compositor.keyboardEvents, .{&[_]p.wl_keyboard.Event{
            .{ .enter = .{ .serial = 1, .surface = s, .keys = keyArray(&.{}, &none) } },
            .{ .key = .{ .serial = 2, .time = 0, .key = apostrophe, .state = 1 } },
            .{ .key = .{ .serial = 3, .time = 0, .key = apostrophe, .state = 0 } },
            .{ .key = .{ .serial = 4, .time = 0, .key = input.Key.e.code(), .state = 1 } },
            .{ .key = .{ .serial = 5, .time = 0, .key = input.Key.e.code(), .state = 0 } },
            .{ .key = .{ .serial = 6, .time = 0, .key = input.Key.a.code(), .state = 1 } },
            .{ .key = .{ .serial = 7, .time = 0, .key = input.Key.a.code(), .state = 0 } },
            .{ .key = .{ .serial = 8, .time = 0, .key = input.Key.backspace.code(), .state = 1 } },
            .{ .key = .{ .serial = 9, .time = 0, .key = input.Key.backspace.code(), .state = 0 } },
            .{ .key = .{ .serial = 10, .time = 0, .key = apostrophe, .state = 1 } },
            .{ .key = .{ .serial = 11, .time = 0, .key = apostrophe, .state = 0 } },
            .{ .key = .{ .serial = 12, .time = 0, .key = input.Key.e.code(), .state = 1 } },
        }});
        try pump(&field, &comp, &display.conn);
        try testing.expectEqualStrings("éé", field.text[0..field.len]);
        // Holding the e that ended "´ e" types e, as text alone.
        var loop: Loop = .{};
        field.update(&loop);
        const due = loop.deadline.?;
        while (os.sys.monoNs() < due) os.sys.sleepNs(due - os.sys.monoNs());
        loop = .{};
        field.update(&loop);
        try testing.expectEqualStrings("éée", field.text[0..field.len]);
    }
    display.conn.deinit();
    try comp.join();
}

test "the docs' example: copy, paste our own, paste another app's in two pieces" {
    const gpa = testing.allocator;
    var h: input.testing.Harness = .{};
    try h.start(.{ .xkb = false });
    defer h.finish() catch {};
    var app: Clip = .{ .gpa = gpa, .clipboard = undefined };
    const display = &h; // `conn` and `globals`, as `surface.Display` has them
    const seat = &h.seat;
    // snippet: clipboard-start
    app.clipboard = try .init(gpa, &display.conn, &display.globals, seat.id);
    defer app.clipboard.deinit();
    // end-snippet
    defer app.drop();
    defer app.text.deinit(gpa);
    var loop: Loop = .{};
    // snippet: clipboard-loop
    _ = try loop.add(app.clipboard.fd, std.os.linux.POLL.IN); // once
    // end-snippet
    try app.copy("ours ", &h.seat);
    try app.paste();
    try testing.expectEqualStrings("ours ", app.text.items);
    // Another app copies: what we had is gone, and its text comes through a pipe.
    try app.clipboard.clear(h.seat.lastSerial());
    try h.send(input.testing.Compositor.offerSelection, .{&[_][]const u8{"text/plain;charset=utf-8"}});
    const pump = struct {
        fn run(a: *Clip, b: *input.testing.Harness) !void {
            for (0..2) |_| {
                try b.comp.sync(&b.conn);
                while (try b.conn.next()) |m| try a.clipboard.handle(m);
            }
        }
    }.run;
    try pump(&app, &h);
    try app.paste();
    try pump(&app, &h);
    const other = h.comp.takeAsked().?;
    try os.sys.writeAll(other, "and ");
    try app.step(&loop, os.sys.monoNs());
    try testing.expect(app.pasting != null and loop.deadline != null and loop.fds == 2);
    try os.sys.writeAll(other, "theirs");
    os.sys.close(other);
    try app.step(&loop, os.sys.monoNs());
    try testing.expectEqualStrings("ours and theirs", app.text.items);
    try testing.expect(app.pasting == null and loop.fds == 1);
}

// snippet: drag
/// Drags `uris` out of `window`, held by the button press `serial` (`Button.serial`).
fn dragOut(clipboard: *input.Clipboard, window: u32, serial: u32, uris: []const u8) !void {
    try clipboard.drag(.{ .uris = uris }, .{ .origin = window, .serial = serial, .move = true });
}

/// After every `clipboard.handle(m)`. Returns where it was dropped in this app's own window.
fn dragSays(clipboard: *input.Clipboard, last: *[2]f64) !?[2]f64 {
    switch (clipboard.takeDrag() orelse return null) {
        .over => |o| { // over one of our own surfaces
            last.* = .{ o.x, o.y };
            try clipboard.acceptDrag(o.x < 100); // only the left side takes it here
        },
        .dropped => return last.*,
        .out, .action, .ended => {},
    }
    return null;
}
// end-snippet

test "docs/concepts/input.md: something is dragged out, and back in" {
    var h: input.testing.Harness = .{};
    try h.start(.{ .xkb = false });
    defer h.finish() catch |err| std.debug.panic("{t}", .{err});
    var clipboard: input.Clipboard = try .init(testing.allocator, &h.conn, &h.globals, h.seat.id);
    defer clipboard.deinit();
    const window = try h.surface();
    try dragOut(&clipboard, window, 3, "file:///a\r\n");
    var last: [2]f64 = .{ 0, 0 };
    const Comp = input.testing.Compositor;
    const says = struct {
        fn says(b: *input.testing.Harness, c: *input.Clipboard, l: *[2]f64) !?[2]f64 {
            var out: ?[2]f64 = null;
            for (0..2) |_| {
                try b.comp.sync(&b.conn);
                while (try b.conn.next()) |m| {
                    try c.handle(m);
                    if (try dragSays(c, l)) |at| out = at;
                }
            }
            return out;
        }
    }.says;
    try testing.expectEqual(null, try says(&h, &clipboard, &last));
    try h.send(Comp.dragEnter, .{ window, 120, 8 });
    try testing.expectEqual(null, try says(&h, &clipboard, &last));
    try testing.expect(!h.comp.drag.accepted);
    try h.send(Comp.dragEvent, .{p.wl_data_device.Event{ .motion = .{ .time = 1, .x = .fromInt(20), .y = .fromInt(8) } }});
    try testing.expectEqual(null, try says(&h, &clipboard, &last));
    try testing.expect(h.comp.drag.accepted);
    try h.send(Comp.dragEvent, .{p.wl_data_device.Event{ .drop = .{} }});
    try testing.expectEqual([2]f64{ 20, 8 }, (try says(&h, &clipboard, &last)).?);
}

// snippet: drag-in
/// What is dragged over the window, from the first `over` until it leaves or is dropped.
const Guest = struct {
    /// The files' addresses, on their way or all there. Its `fd` goes into the loop.
    files: ?input.clipboard.Reading = null,
    whole: bool = false,
    /// Whether letting go would copy or move.
    does: input.clipboard.DragAction = .none,

    /// After every `clipboard.handle(m)`. True: they were dropped here, for `does` to be done.
    fn hear(g: *Guest, clipboard: *input.Clipboard) !bool {
        switch (clipboard.takeIncoming() orelse return false) {
            .over => |o| {
                if (g.files == null) g.files = try clipboard.readIncoming(.uris, 1 << 20);
                // Only the left side takes them, once it is known what they are.
                const ok = g.whole and o.x < 100;
                try clipboard.acceptIncoming(if (ok) .{ .kind = .uris, .move = true } else null);
            },
            .action => |a| g.does = a,
            .out => g.end(),
            .dropped => return true,
        }
        return false;
    }

    fn end(g: *Guest) void {
        if (g.files) |*f| f.deinit();
        g.* = .{};
    }
};
// end-snippet

test "docs/concepts/input.md: files another app drags in" {
    var h: input.testing.Harness = .{};
    try h.start(.{ .xkb = false });
    defer h.finish() catch |err| std.debug.panic("{t}", .{err});
    var clipboard: input.Clipboard = try .init(testing.allocator, &h.conn, &h.globals, h.seat.id);
    defer clipboard.deinit();
    const window = try h.surface();
    var guest: Guest = .{};
    defer guest.end();
    const Comp = input.testing.Compositor;
    const hears = struct {
        fn hears(b: *input.testing.Harness, c: *input.Clipboard, g: *Guest) !bool {
            var dropped = false;
            for (0..2) |_| {
                try b.comp.sync(&b.conn);
                while (try b.conn.next()) |m| {
                    try c.handle(m);
                    if (try g.hear(c)) dropped = true;
                }
            }
            return dropped;
        }
    }.hears;
    const A = p.wl_data_device_manager.DndAction;
    try h.send(Comp.dragIn, .{ window, 50, 8, &[_][]const u8{"text/uri-list"}, A.copy | A.move });
    try testing.expect(!try hears(&h, &clipboard, &guest));
    try testing.expect(!h.comp.incoming.accepted);
    const fd = h.comp.takeAsked().?;
    try os.sys.writeAll(fd, "file:///a\r\n");
    os.sys.close(fd);
    guest.whole = try guest.files.?.step(os.sys.monoNs());
    try h.send(Comp.dragEvent, .{p.wl_data_device.Event{ .motion = .{ .time = 1, .x = .fromInt(20), .y = .fromInt(8) } }});
    try testing.expect(!try hears(&h, &clipboard, &guest));
    try h.send(Comp.dragInLetGo, .{});
    try testing.expect(try hears(&h, &clipboard, &guest));
    try testing.expectEqual(.move, guest.does);
    try testing.expectEqualStrings("file:///a\r\n", guest.files.?.got.items);
    try clipboard.finishIncoming(true);
    try testing.expect(!try hears(&h, &clipboard, &guest));
    try testing.expectEqual(.finished, h.comp.incoming.state);
}

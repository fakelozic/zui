//! A monkey at a window with a bar, a menu, a tip, a field and a dialog, on a compositor that does what it likes: it resizes, hides and
//! rescales the window, closes its menus, and asks it to close. In the end the window shows its page, and nobody broke the rules.

const std = @import("std");
const os = @import("os");
const wl = @import("wl");
const draw = @import("draw");
const surface = @import("surface");
const input = @import("input");
const ui = @import("ui");
const run = @import("root.zig");

const testing = std.testing;
const Compositor = surface.testing.Compositor;
const State = wl.protocol.xdg_toplevel.State;

const Page = struct {
    color: u32 = 0x204060,
    got: u32 = 0,
    asked: u32 = 0,
    words: ui.TextField = .{},

    const more = [_]ui.MenuItem{ .{ .words = "Name", .id = 11 }, .{ .words = "Size", .id = 12 } };
    const items = [_]ui.MenuItem{ .{ .words = "Open", .id = 1 }, .line, .{ .words = "Sort by", .items = &more }, .{ .words = "Delete", .id = 2 } };

    fn bar(u: *ui.Ui) void {
        const w = u.window();
        if (w.framed or w.fullscreen) return;
        const r = u.place(u.available(), ui.WindowButtons.bar);
        u.windowGrip("grip", r);
        if (u.windowButtons(.{ .width = r.w, .can_hide = w.can_minimize, .layout = w.buttons }, .{ .ink = .white, .lit = .white, .plate = .white, .maximized = w.maximized })) |which| u.askWindow(switch (which) {
            .minimize => .minimize,
            .maximize => .maximize,
            .close => .close,
        });
    }

    fn view(u: *ui.Ui, p: *Page) void {
        u.list.box(.{ .x = 20, .y = 60, .w = 20, .h = 20 }, .{ .fill = .hex(@intCast(p.color)) }, null) catch u.fail(error.OutOfMemory);
        const all: draw.Rect = .{ .w = @floatFromInt(u.info.size[0]), .h = @floatFromInt(u.info.size[1]) };
        if (u.contextMenu("page", all, &items)) |id| p.got = id;
        u.row(.{ .pad = 50, .gap = 10 });
        defer u.end();
        if (u.menuButton("File", &items, .{})) |id| p.got = id;
        if (u.button("Count", .{})) p.got += 1;
        u.tip("Adds one");
        _ = u.textField("Words", &p.words, .{});
    }

    fn mayClose(p: *Page) bool {
        p.asked += 1;
        return false;
    }
};

const Walk = struct {
    comp: Compositor,
    display: surface.Display,
    page: Page = .{},
    r: run.Runner(Page),
    loop: surface.Loop,
    rng: os.fuzz.Rng,

    fn turn(w: *Walk) !void {
        w.comp.sync(&w.display.conn) catch |err| {
            std.debug.print("the compositor stopped: {any}\n", .{w.comp.fake.failure});
            return err;
        };
        try w.loop.dispatch(&w.r);
        w.loop.deadline = null;
        try w.r.update(&w.loop);
    }

    /// The window, or a menu of its.
    fn somewhere(w: *Walk) struct { id: u32, size: [2]u32 } {
        for (w.r.popups.sheets) |one| if (one) |s| if (w.rng.chance(60)) return .{ .id = s.popup.surface.id, .size = s.popup.size() };
        return .{ .id = w.r.window.surface.id, .size = w.r.window.size() };
    }

    fn pointer(w: *Walk) void {
        const on = w.somewhere();
        const at: [2]f32 = .{ @floatFromInt(w.rng.below(on.size[0] + 4)), @floatFromInt(w.rng.below(on.size[1] + 4)) };
        var f: input.Frame = .{ .surface = on.id, .x = at[0], .y = at[1], .moved = true };
        if (w.rng.chance(50)) {
            const code = w.rng.pick(u32, &.{ input.pointer.button.left, input.pointer.button.left, input.pointer.button.right });
            f.buttons_buf[0] = .{ .code = code, .pressed = w.rng.chance(60), .serial = 1, .x = at[0], .y = at[1] };
            f.button_count = 1;
            f.capture = on.id;
        }
        w.r.feed(.{ .pointer = f });
    }

    fn step(w: *Walk) !void {
        const c = &w.display.conn;
        const win = w.r.window.surface.id;
        switch (w.rng.below(16)) {
            0...5 => w.pointer(),
            6 => {
                const keys = [_]input.Key{ .tab, .enter, .space, .escape, .down, .up, .right, .left, .a };
                w.r.feed(.{ .key = .{ .key = w.rng.pick(input.Key, &keys), .state = if (w.rng.chance(70)) .pressed else .released, .surface = win } });
            },
            7 => w.r.feed(.{ .focus = .{ .surface = win, .in = w.rng.boolean(), .serial = 1 } }),
            8 => w.r.feed(.{ .devices = .{ .pointer_left = win, .cancelled = w.rng.boolean(), .keyboard_left = if (w.rng.boolean()) win else 0 } }),
            9 => try w.comp.send(c, Compositor.configureToplevel, .{ win, @as(i32, @intCast(w.rng.below(900))), @as(i32, @intCast(w.rng.below(700))) }),
            10 => {
                try w.comp.send(c, states, .{w.rng.pick(u32, &.{ 0, 0, State.suspended, State.maximized, State.resizing, State.fullscreen, State.activated })});
                try w.comp.send(c, Compositor.configureToplevel, .{ win, 0, 0 });
            },
            11 => try w.comp.send(c, Compositor.sendScale, .{ win, w.rng.pick(u32, &.{ 120, 150, 180, 240, 360 }) }),
            12 => for (w.r.popups.sheets) |one| if (one) |s| if (!s.popup.closed and s.popup.surface.configured) {
                try w.comp.send(c, Compositor.closePopup, .{s.popup.surface.id});
                break;
            },
            13 => try w.comp.send(c, Compositor.askClose, .{}),
            14 => {
                w.page.color = @intCast(w.rng.below(0x1000000));
                w.r.ui.refresh();
            },
            else => w.r.ui.setTheme(if (w.rng.boolean()) &ui.Theme.dark else &ui.Theme.light),
        }
        if (w.rng.chance(70)) try w.turn();
    }

    fn states(comp: *Compositor, one: u32) anyerror!void {
        comp.states[0] = one;
        comp.state_count = @intFromBool(one != 0);
    }
};

test "a monkey at a window, its menus and its compositor: no rule is broken, and in the end it shows its page" {
    for (0..@max(os.fuzz.rounds / 60, 8)) |seed| {
        errdefer std.debug.print("monkey {d}\n", .{seed});
        const gpa = testing.allocator;
        const w = try gpa.create(Walk);
        defer gpa.destroy(w);
        w.* = .{ .comp = .{ .decoration_mode = wl.protocol.zxdg_toplevel_decoration_v1.Mode.client_side, .releases = if (seed % 3 == 0) .at_once else .on_replace }, .display = undefined, .r = undefined, .loop = undefined, .rng = .init(seed) };
        defer w.page.words.deinit(gpa);
        const conn = try w.comp.start();
        w.display.initConn(conn) catch |err| {
            w.comp.join() catch {};
            return err;
        };
        {
            errdefer {
                w.display.deinit();
                w.comp.join() catch {};
            }
            try w.r.init(gpa, &w.display, &w.page, .{ .size = .{ 400, 300 }, .bar = Page.bar, .view = Page.view, .may_close = Page.mayClose, .motion = seed % 2 == 0, .reclaim_hidden_ns = 0 }, &ui.Theme.dark);
            defer w.r.deinit();
            w.loop = .init(&w.display.conn);
            for (0..120) |n| {
                errdefer std.debug.print("step {d}\n", .{n});
                try w.step();
            }
            try testing.expect(!w.r.closing);
            // Seen again, with nothing open.
            if (w.r.popups.menu) |o| o.result = .closed;
            w.r.feed(.{ .devices = .{ .pointer_left = w.r.window.surface.id, .cancelled = true, .keyboard_left = w.r.window.surface.id } });
            try w.comp.send(&w.display.conn, Walk.states, .{0});
            try w.comp.send(&w.display.conn, Compositor.configureToplevel, .{ w.r.window.surface.id, 420, 260 });
            var still: usize = 0;
            for (0..2000) |_| {
                try w.turn();
                const busy = w.r.ui.needsFrame() or w.r.window.wantsFrame() or w.r.window.surface.frame_callback != 0;
                still = if (busy) 0 else still + 1;
                if (still == 4) break;
                if (busy) os.sys.sleepNs(200 * std.time.ns_per_us);
            } else return error.NeverStill;
            const s = w.r.window.surface.wanted();
            const at: usize = @intFromFloat(s.px(30));
            const down: usize = @intFromFloat(s.px(70));
            try testing.expectEqual(s.bufferSize(420, 260), [2]u32{ @intCast(w.comp.bufferSize(w.r.window.surface.id).?[0]), @intCast(w.comp.bufferSize(w.r.window.surface.id).?[1]) });
            try testing.expectEqual(@as(?u32, draw.Color.hex(@intCast(w.page.color)).pixel()), w.comp.pixel(w.r.window.surface.id, at, down));
        }
        w.display.deinit();
        try w.comp.join();
        for (0..@min(w.comp.problem_count, 8)) |i| std.debug.print("{s}\n", .{w.comp.problem(i)});
        try testing.expectEqual(0, w.comp.problem_count);
    }
}

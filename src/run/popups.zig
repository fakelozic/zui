//! `Popups`: the menus and tips of a window (`ui.menu`), each in a window of its own, so that they can go past the
//! edges of the window they belong to. `zui.run` has one, and so can an app with its own loop:
//!
//! ```zig
//! try app.popups.handle(m); // every message, before the seat's
//! if (app.popups.feed(ev, &app.ui, at)) return; // every event of the seat: true, it was for a menu
//! app.popups.update(&app.ui, now); // in each update, before building
//! try app.popups.show(.{ .toplevel = &app.window }, &app.ui, &app.seat, loop, now); // and last
//! ```
//!
//! An app without a `Ui` opens a menu itself with `open` and asks `takeResult`.
//!
//! **While a menu is open** the window gets no pointer and no keys, so nothing in it lights up or is pressed. A press outside
//! closes the menu and does nothing else; one of the right button goes on to the window, to open a menu there. The window
//! isn't told that it lost the keyboard to its own menu.
//!
//! **Cost.** With nothing open it holds no memory and no window. What is open has a `ui.Ui` and buffers of its own, freed
//! when it closes.

const std = @import("std");
const wl = @import("wl");
const draw = @import("draw");
const surface = @import("surface");
const input = @import("input");
const ui = @import("ui");
const translate_mod = @import("translate.zig");

const menu = ui.menu;
const Place = surface.popup.Place;

/// What showing one can fail with.
pub const Error = surface.popup.Error || surface.loop.Error || ui.Error;

/// The menus and tips of one window. Keep it where it is while something is open.
pub const Popups = struct {
    gpa: std.mem.Allocator,
    display: *surface.Display,
    /// Draws their letters: the window's own.
    text: draw.TextRenderer,
    /// `run.Options.tone`.
    tone: draw.Tone = .{},
    /// The menu that is open.
    menu: ?*menu.Open = null,
    /// The windows of its levels.
    sheets: [menu.most_levels]?*Sheet = @splat(null),
    /// The tip that shows.
    tip: ?*Sheet = null,
    /// The menu is the app's own (`open`), not the `Ui`'s.
    own: bool = false,
    result: ?menu.Result = null,
    /// When it was picked.
    result_at: u64 = 0,
    /// The compositor closed it, or something else did: the keyboard may be another app's.
    taken: bool = false,
    /// What the window will be told about the keyboard when the menu is closed, if it changed.
    focused: ?bool = null,

    /// One window: a menu or a tip.
    const Sheet = struct {
        popup: surface.Popup,
        ui: ui.Ui,
        serial: u32,
        drawn: bool = false,
        /// Where it is, in the window's pixels.
        box: ?draw.Rect = null,
        built: [3]u32 = .{ 0, 0, 0 },

        fn destroy(s: *Sheet, gpa: std.mem.Allocator) void {
            s.popup.deinit();
            s.ui.deinit();
            gpa.destroy(s);
        }
    };

    /// Closes what is open and frees it. Before the window it belongs to goes.
    pub fn deinit(q: *Popups) void {
        q.drop();
        q.* = undefined;
    }

    /// Closes the menu that is open; nothing is picked. `u` is the window's `Ui`, or null without one.
    pub fn close(q: *Popups, u: ?*ui.Ui) void {
        q.finish(u);
    }

    fn drop(q: *Popups) void {
        q.cut(0);
        if (q.menu) |o| o.destroy();
        q.menu = null;
        if (q.tip) |t| t.destroy(q.gpa);
        q.tip = null;
    }

    /// Closes the windows from `level` on, the last one first.
    fn cut(q: *Popups, level: usize) void {
        var i = q.sheets.len;
        while (i > level) {
            i -= 1;
            if (q.sheets[i]) |s| s.destroy(q.gpa);
            q.sheets[i] = null;
        }
    }

    /// Opens a menu with a copy of `items`, for an app without a `Ui`: `at` is in the window's logical pixels, as the
    /// seat gives them. `show` puts it on the screen; what comes of it, `takeResult` says. An open one is closed.
    pub fn open(q: *Popups, at: menu.At, items: []const ui.MenuItem, by_key: bool, fonts: *const @import("text").Fonts, theme: *const ui.Theme) error{OutOfMemory}!void {
        const o = try menu.Open.create(q.gpa, 0, at, items, by_key, fonts, theme);
        q.drop();
        q.menu = o;
        q.own = true;
        q.result = null;
    }

    /// How the menu from `open` ended, once.
    pub fn takeResult(q: *Popups) ?menu.Result {
        defer q.result = null;
        return q.result;
    }

    /// Whether a menu is open.
    pub fn isOpen(q: *const Popups) bool {
        return q.menu != null;
    }

    /// Takes the messages of its windows; ignores any other.
    pub fn handle(q: *Popups, m: wl.Message) Error!void {
        for (q.sheets) |one| if (one) |s| if (try s.popup.handle(m)) |ev| switch (ev) {
            .closed => if (q.menu) |o| {
                if (o.result == null) {
                    o.result = .closed;
                    q.taken = true;
                }
            },
            else => {},
        };
        if (q.tip) |s| _ = try s.popup.handle(m);
    }

    /// Takes an event of the seat, which happened at `at`. True: it was for the menu, and the window doesn't get it. `u` is
    /// the window's `Ui`, or null without one.
    pub fn feed(q: *Popups, ev: input.Event, u: ?*ui.Ui, at: u64) bool {
        const o = q.menu orelse return false;
        // It is over, and only waits to be closed.
        if (o.result != null and (ev == .pointer or ev == .key)) return true;
        switch (ev) {
            .pointer => |*f| {
                if (f.left != 0 and f.surface == 0) {
                    o.leave();
                    return true;
                }
                const from = q.corner(f.target()) orelse .{ 0, 0 };
                for (f.buttons()) |b| {
                    const x = b.x + from[0];
                    const y = b.y + from[1];
                    if (!b.pressed) o.release(x, y) else if (!o.press(x, y)) {
                        q.result_at = at;
                        if (b.code != input.pointer.button.right) return true;
                        // On to the window: another menu may open there.
                        q.finish(u);
                        return false;
                    }
                }
                if (f.entered or f.moved) o.pointer(f.x + from[0], f.y + from[1], at);
                if (f.scroll.any()) for (q.sheets) |one| if (one) |s| if (s.popup.surface.id == f.target()) {
                    var buf: [translate_mod.max_events]ui.Event = undefined;
                    for (translate_mod.translate(ev, f.target(), &buf)) |e| switch (e) {
                        .scroll => {
                            _ = s.ui.inputAt(.{ .pointer_move = .{ .x = f.x, .y = f.y } }, at);
                            _ = s.ui.inputAt(e, at);
                        },
                        else => {},
                    };
                };
            },
            .key => |*k| {
                var buf: [translate_mod.max_events]ui.Event = undefined;
                const got = translate_mod.translate(ev, k.surface, &buf);
                if (got.len > 0) o.key(got[0].key, at);
                if (k.down() and k.key != .space and !k.mods.ctrl and !k.mods.alt and !k.mods.super) o.typed(k.text(), at);
            },
            .focus => |f| {
                if (!q.has(f.surface)) q.focused = f.in;
            },
            .devices, .modifiers, .keymap => return false,
        }
        if (o.result != null) q.result_at = at;
        return true;
    }

    /// Takes text the seat committed. True: it was for the menu.
    pub fn typed(q: *Popups, letters: []const u8, at: u64) bool {
        const o = q.menu orelse return false;
        o.typed(letters, at);
        return true;
    }

    fn has(q: *const Popups, id: u32) bool {
        for (q.sheets) |one| if (one) |s| if (s.popup.surface.id == id) return true;
        return false;
    }

    /// Where the corner of the surface `id` is, in the window's pixels, if it is one of these.
    fn corner(q: *const Popups, id: u32) ?[2]f32 {
        for (q.sheets) |one| if (one) |s| if (s.popup.surface.id == id) {
            const box = s.box orelse return null;
            const in = s.popup.windowRect();
            return .{ box.x - px(in[0]), box.y - px(in[1]) };
        };
        return null;
    }

    /// What the menu waited for, and what came of it: before the window is built.
    pub fn update(q: *Popups, u: ?*ui.Ui, now: u64) void {
        const o = q.menu orelse return;
        o.update(now);
        if (o.result != null) q.finish(u);
    }

    fn finish(q: *Popups, u: ?*ui.Ui) void {
        const o = q.menu orelse return;
        q.cut(0);
        q.menu = null;
        defer o.destroy();
        if (q.own) q.result = o.result orelse .closed else if (u) |x| x.menuEnded(o, q.result_at);
        // Closed by us, the keyboard comes back on its own. Otherwise it may be another app's now.
        if (u) |x| if (q.taken) if (q.focused) |in| {
            _ = x.input(.{ .window_focus = in });
        };
        q.taken = false;
        q.focused = null;
        q.own = false;
    }

    /// Opens, moves on and draws what is to be seen: last in an update, after the window's own frame. `parent` is the window,
    /// `u` its `Ui` or null.
    pub fn show(q: *Popups, parent: surface.popup.Parent, u: ?*ui.Ui, seat: *const input.Seat, loop: *surface.Loop, now: u64) Error!void {
        if (u) |x| if (x.takeMenu()) |o| {
            q.drop();
            q.menu = o;
            q.own = false;
            q.result_at = now;
            // Nothing in the window is pointed at any more.
            _ = x.input(.pointer_leave);
        };
        if (u) |x| try q.showTip(parent, x, loop, now);
        const o = q.menu orelse return;
        if (parent.surface().size[0] == 0) return;
        for (0..menu.most_levels) |i| {
            if (i >= o.len) {
                // One may still be on its way back into its row.
                const going = if (o.leaving) |*l| if (q.sheets[i]) |s| s.serial == l.serial and !s.popup.closed else false else false;
                if (!going) o.leaving = null else {
                    q.cut(i + 1);
                    if (o.leaving.?.changed) q.sheets[i].?.ui.refresh();
                    try q.put(q.sheets[i].?, loop, now, .{ .leaving = o });
                    loop.wakeAt(now +| o.theme.menu.close_ns);
                }
                if (o.leaving == null) q.cut(i);
                break;
            }
            const l = &o.levels[i];
            if (q.sheets[i]) |s| if (s.serial != l.serial) q.cut(i);
            if (q.sheets[i] == null) {
                // The one it belongs to must be on the screen first.
                if (i > 0 and !((q.sheets[i - 1] orelse break).drawn and o.levels[i - 1].grown >= 1)) break;
                q.sheets[i] = try q.make(parent, o, i, seat, if (u) |x| x.motion else true);
            }
            const s = q.sheets[i].?;
            if (!s.popup.surface.configured) break;
            const inside = if (i == 0) insideOf(parent) else .{ o.levels[i - 1].box.?.x, o.levels[i - 1].box.?.y };
            s.box = .{ .x = inside[0] + px(s.popup.at[0]), .y = inside[1] + px(s.popup.at[1]), .w = px(s.popup.window[0]), .h = px(s.popup.window[1]) };
            o.placed(i, s.box.?);
            if (l.changed) s.ui.refresh();
            try q.put(s, loop, now, .{ .menu = .{ .open = o, .level = i } });
        }
        if (o.deadline()) |t| loop.wakeAt(t);
    }

    fn insideOf(parent: surface.popup.Parent) [2]f32 {
        return switch (parent) {
            .layer => .{ 0, 0 },
            inline .toplevel, .popup => |s| .{ px(s.windowRect()[0]), px(s.windowRect()[1]) },
        };
    }

    fn make(q: *Popups, parent: surface.popup.Parent, o: *menu.Open, level: usize, seat: *const input.Seat, motion: bool) Error!*Sheet {
        const l = &o.levels[level];
        const size: [2]u32 = .{ whole(l.size[0]), whole(l.size[1]) };
        const place: Place = if (level > 0) beside: {
            const r = o.rowOf(level);
            break :beside .beside(.{ near(r.x), near(r.y), near(r.w), near(r.h) }, size);
        } else at: {
            const in = insideOf(parent);
            break :at switch (o.at) {
                .below, .choice => |r| blk: {
                    var p: Place = .below(.{ near(r.x - in[0]), near(r.y - in[1]), near(r.w), near(r.h) }, size);
                    p.offset = .{ 0, 4 };
                    break :blk p;
                },
                .point => |p| .at(.{ near(p[0] - in[0]), near(p[1] - in[1]) }, size),
            };
        };
        const serial = seat.lastSerial();
        return q.sheet(if (level == 0) parent else .{ .popup = &q.sheets[level - 1].?.popup }, .{
            .place = place,
            .margin = margin(if (level == 0) menu.shadowRoom(o.theme) else menu.roomBeside(o.theme)),
            // Without a press to show for it the compositor refuses to hold the keys and clicks for us.
            .grab = if (serial != 0 and seat.id != 0) .{ .seat = seat.id, .serial = serial } else null,
        }, o.fonts, o.theme, motion, l.serial);
    }

    fn sheet(q: *Popups, parent: surface.popup.Parent, options: surface.popup.Options, fonts: *const @import("text").Fonts, theme: *const ui.Theme, motion: bool, serial: u32) Error!*Sheet {
        const s = try q.gpa.create(Sheet);
        errdefer q.gpa.destroy(s);
        s.* = .{ .popup = undefined, .ui = .init(q.gpa, .{ .fonts = fonts, .theme = theme, .motion = motion }), .serial = serial };
        errdefer s.ui.deinit();
        try s.popup.init(parent, options);
        return s;
    }

    fn margin(r: [4]f32) surface.toplevel.Margin {
        return .{ .left = whole(r[0]), .top = whole(r[1]), .right = whole(r[2]), .bottom = whole(r[3]) };
    }

    fn showTip(q: *Popups, parent: surface.popup.Parent, u: *ui.Ui, loop: *surface.Loop, now: u64) Error!void {
        const it = if (q.menu == null) u.tipNow() else null;
        // Other words, or about something else: that is another tip.
        const serial = if (it) |t| serialOf(t) else 0;
        if (q.tip) |s| if (it == null or s.serial != serial) {
            s.destroy(q.gpa);
            q.tip = null;
        };
        const t = it orelse return;
        if (q.tip == null) {
            const size = t.size(u.fonts, u.theme);
            const in = insideOf(parent);
            q.tip = try q.sheet(parent, .{
                .place = .{
                    .by = .{ near(t.by.x - in[0]), near(t.by.y - in[1]), near(t.by.w), near(t.by.h) },
                    .size = .{ whole(size[0]), whole(size[1]) },
                    .from = .bottom,
                    .to = .bottom,
                    .offset = .{ 0, 6 },
                },
                .margin = margin(menu.shadowRoom(u.theme)),
                .pointer = false,
            }, u.fonts, u.theme, false, serial);
        }
        try q.put(q.tip.?, loop, now, .{ .tip = t });
    }

    fn serialOf(t: menu.Tip) u32 {
        var h: std.hash.Wyhash = .init(0);
        h.update(t.words);
        h.update(std.mem.asBytes(&[4]f32{ t.by.x, t.by.y, t.by.w, t.by.h }));
        return @truncate(h.final() | 1);
    }

    const What = union(enum) { menu: struct { open: *menu.Open, level: usize }, leaving: *menu.Open, tip: menu.Tip };

    fn put(q: *Popups, s: *Sheet, loop: *surface.Loop, now: u64, what: What) Error!void {
        const f = &s.popup.surface;
        _ = f.check(now);
        const size = s.popup.size();
        if (!f.configured or s.popup.closed or size[0] == 0 or size[1] == 0) return;
        const scale = f.wanted();
        const now_for: [3]u32 = .{ size[0], size[1], scale.per120 };
        if (!f.waiting() and (!std.meta.eql(now_for, s.built) or s.ui.needsFrameAt(now))) {
            const made = f.pictureTime(now);
            for (0..s.ui.buildLimit()) |_| {
                s.ui.beginFrame(.{ .size = size, .scale = scale, .now = made });
                const r = s.popup.windowRect();
                const box: draw.Rect = .{ .x = px(r[0]), .y = px(r[1]), .w = px(r[2]), .h = px(r[3]) };
                switch (what) {
                    .menu => |m| m.open.paint(&s.ui, m.level, box),
                    .leaving => |o| o.paintLeaving(&s.ui, box),
                    .tip => |t| t.paint(&s.ui, box),
                }
                const out = try s.ui.endFrame();
                f.damageChange(&out.change, .{});
                if (!s.ui.needs) break;
            }
            s.built = now_for;
        }
        f.animate(s.ui.animating);
        if (s.popup.wantsFrame()) if (try s.popup.begin()) |frame| {
            var canvas = frame.canvas();
            canvas.tone = q.tone;
            draw.replay(&canvas, &s.ui.list, frame.redraw.items(), .{ .background = .transparent, .text = q.text });
            try s.popup.present(&frame);
            s.drawn = true;
        };
        loop.wakeAt(f.deadline());
        if (s.ui.deadline()) |t| if (t > now) loop.wakeAt(t);
    }

    fn px(v: anytype) f32 {
        return @floatFromInt(v);
    }
    fn near(v: f32) i32 {
        return draw.geom.toInt(@round(v));
    }
    fn whole(v: f32) u32 {
        return @intCast(@max(near(v), 0));
    }
};

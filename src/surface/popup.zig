//! Popups (`xdg_popup`): small windows that belong to another one, such as menus and tips. They may reach past
//! the edges of the window they belong to, and the compositor places them: next to a rectangle of it, and
//! turned to the other side, moved or made smaller where the screen ends.
//!
//! - `Popup`: one of them, on a `Toplevel`, a `LayerSurface` or another `Popup`.
//! - `Place`: where it goes, as the compositor is told.
//!
//! **Closing.** With `Options.grab` the compositor closes it when the person clicks elsewhere, on another app
//! or on the desktop, and the keyboard is the popup's while it is open. Then `Event.closed` comes: destroy it. Popups
//! that belong to one another are destroyed the last one first; anything else is an error that ends the connection.
//!
//! **Scale.** It starts at the scale of what it belongs to. A new surface hears its own only once it is on a screen, so
//! its first picture would be drawn at 1 and shown blurred, and then all again.

const std = @import("std");
const wl = @import("wl");
const surface_mod = @import("surface.zig");
const toplevel_mod = @import("toplevel.zig");
const layer_mod = @import("layer.zig");
const display_mod = @import("display.zig");

const p = wl.protocol;
const Display = display_mod.Display;
const Surface = surface_mod.Surface;
const Event = surface_mod.Event;
const Frame = surface_mod.Frame;
const Margin = toplevel_mod.Margin;

/// What making or moving a popup can fail with.
pub const Error = toplevel_mod.Error;

/// A side or a corner.
pub const Side = enum(u32) {
    /// The middle.
    none = 0,
    /// The middle of the top edge, or upwards.
    top = 1,
    /// The middle of the bottom edge, or downwards.
    bottom = 2,
    /// The middle of the left edge, or to the left.
    left = 3,
    /// The middle of the right edge, or to the right.
    right = 4,
    /// The top left corner, or up and to the left.
    top_left = 5,
    /// The bottom left corner, or down and to the left.
    bottom_left = 6,
    /// The top right corner, or up and to the right.
    top_right = 7,
    /// The bottom right corner, or down and to the right.
    bottom_right = 8,
};

/// Where a popup goes. All in logical pixels.
pub const Place = struct {
    /// What it is next to: x, y, w, h in the window it belongs to, without that one's shadow margin. The part outside
    /// that window is cut off. A click's place is a rectangle of no size.
    by: [4]i32,
    /// Its own size, without `Options.margin`.
    size: [2]u32,
    /// The point of `by` it starts from.
    from: Side = .bottom_left,
    /// The way it goes from there.
    to: Side = .bottom_right,
    /// Moved by this from there; turned to the other side where it is turned.
    offset: [2]i32 = .{ 0, 0 },
    /// What the compositor may do where there is no room, in this order.
    fit: Fit = .{},

    /// Below a button, its left edge on the button's; above it where there is no room below.
    pub fn below(by: [4]i32, size: [2]u32) Place {
        return .{ .by = by, .size = size };
    }

    /// At a click: down and to the right of it, or to another side.
    pub fn at(point: [2]i32, size: [2]u32) Place {
        return .{ .by = .{ point[0], point[1], 0, 0 }, .size = size, .from = .top_left };
    }

    /// Beside a row of a menu, for what it opens: to the right, or to the left where there is no room.
    pub fn beside(row: [4]i32, size: [2]u32) Place {
        return .{ .by = row, .size = size, .from = .top_right };
    }
};

/// What the compositor may do with a popup that doesn't fit on the screen: first turn it to the other side, then
/// move it, then make it smaller.
pub const Fit = struct {
    /// To the other side, left or right.
    flip_x: bool = true,
    /// To the other side, above or below.
    flip_y: bool = true,
    /// Sideways, over what it is next to if need be.
    slide_x: bool = true,
    /// Up or down, the same.
    slide_y: bool = true,
    /// Narrower.
    resize_x: bool = false,
    /// Lower: a menu longer than the screen, whose rows then scroll.
    resize_y: bool = true,

    fn bits(f: Fit) u32 {
        const A = p.xdg_positioner.ConstraintAdjustment;
        var out: u32 = 0;
        if (f.flip_x) out |= A.flip_x;
        if (f.flip_y) out |= A.flip_y;
        if (f.slide_x) out |= A.slide_x;
        if (f.slide_y) out |= A.slide_y;
        if (f.resize_x) out |= A.resize_x;
        if (f.resize_y) out |= A.resize_y;
        return out;
    }
};

/// What a popup belongs to. It must be on the screen already, and outlive the popup.
pub const Parent = union(enum) {
    /// A window.
    toplevel: *const toplevel_mod.Toplevel,
    /// A panel.
    layer: *const layer_mod.LayerSurface,
    /// Another popup: a menu that opens from a menu. If this one grabs, that one must too.
    popup: *const Popup,

    /// Its `wl_surface` part.
    pub fn surface(parent: Parent) *const Surface {
        return switch (parent) {
            inline else => |s| &s.surface,
        };
    }

    fn window(parent: Parent) [2]u32 {
        return switch (parent) {
            .toplevel => |t| t.window,
            .layer => |l| l.surface.size,
            .popup => |o| o.window,
        };
    }
};

/// How a popup starts.
pub const Options = struct {
    /// Where it goes.
    place: Place,
    /// Room around it for its shadow, drawn by the app. Clicks there go to what is below.
    margin: Margin = .{},
    /// A menu: the click or key that opened it (`input.Seat.id` and `lastSerial`). The compositor then closes it on
    /// a click elsewhere and gives it the keyboard. Null for a tip: it takes no keyboard, and the app closes it.
    grab: ?struct { seat: u32, serial: u32 } = null,
    /// Whether the pointer can be on it. Off for a tip, which would otherwise be in the way.
    pointer: bool = true,
    /// Pixels, buffers and scale. See-through, for round corners and the shadow.
    surface: surface_mod.Options = .{ .format = .argb8888 },
};

/// One popup. Make it in place with `init` and don't move it.
pub const Popup = struct {
    /// The `wl_surface` part: buffers, scale, frames.
    surface: Surface,
    /// The `xdg_surface`.
    xdg_surface: u32 = 0,
    /// The `xdg_popup`, or 0 once closed.
    popup: u32 = 0,
    /// Room around it for its shadow.
    margin: Margin,
    /// Its size without the margin, as the compositor configured it: lower than asked for where the screen is.
    window: [2]u32 = .{ 0, 0 },
    /// Where it is, from the corner of the window it belongs to: which side it is on after all.
    at: [2]i32 = .{ 0, 0 },
    /// The compositor closed it: nothing of it is on the screen, and it can only be destroyed.
    closed: bool = false,
    /// Whether the pointer can be on it.
    pointer: bool,
    asked: [2]u32,
    pending: struct { at: [2]i32 = .{ 0, 0 }, size: [2]u32 = .{ 0, 0 } } = .{},
    /// The window geometry last sent.
    sent: ?[4]i32 = null,
    moves: u32 = 0,

    /// Makes the popup and commits it without a buffer; the compositor answers with its place and size. Nothing
    /// shows until the first `present`.
    pub fn init(o: *Popup, parent: Parent, options: Options) Error!void {
        const above = parent.surface();
        const d = above.display;
        if (d.wm_base == 0) return error.NoShell;
        o.* = .{ .surface = undefined, .margin = options.margin, .pointer = options.pointer, .asked = sizeOf(options.place) };
        try o.surface.init(d, options.surface);
        // The role's objects go before the wl_surface (destroying it first is a protocol error).
        errdefer o.deinit();
        o.surface.whole = above.whole;
        o.surface.fractional_scale = above.fractional_scale;
        const c = &d.conn;
        o.xdg_surface = try p.xdg_wm_base.get_xdg_surface(c, d.wm_base, o.surface.id);
        {
            const rules = try positioner(d, parent.window(), options.place);
            defer p.xdg_positioner.destroy(c, rules) catch {};
            o.popup = try p.xdg_surface.get_popup(c, o.xdg_surface, switch (parent) {
                .toplevel => |t| t.xdg_surface,
                .popup => |up| up.xdg_surface,
                .layer => 0,
            }, rules);
        }
        if (parent == .layer) try p.zwlr_layer_surface_v1.get_popup(c, parent.layer.role, o.popup);
        if (options.grab) |g| try p.xdg_popup.grab(c, o.popup, g.seat, g.serial);
        try p.wl_surface.commit(c, o.surface.id);
    }

    /// Destroys the popup: it leaves the screen at once. Those that belong to it go first.
    pub fn deinit(o: *Popup) void {
        const c = &o.surface.display.conn;
        if (o.popup != 0) p.xdg_popup.destroy(c, o.popup) catch {};
        if (o.xdg_surface != 0) p.xdg_surface.destroy(c, o.xdg_surface) catch {};
        o.popup = 0;
        o.xdg_surface = 0;
        o.surface.deinit();
    }

    fn sizeOf(place: Place) [2]u32 {
        return .{ std.math.clamp(place.size[0], 1, surface_mod.max_side), std.math.clamp(place.size[1], 1, surface_mod.max_side) };
    }

    /// The rules for the compositor, for a window of `inside` that it belongs to.
    fn positioner(d: *Display, inside: [2]u32, place: Place) Error!u32 {
        const c = &d.conn;
        const rules = try p.xdg_wm_base.create_positioner(c, d.wm_base);
        errdefer p.xdg_positioner.destroy(c, rules) catch {};
        const its = sizeOf(place);
        try p.xdg_positioner.set_size(c, rules, @intCast(its[0]), @intCast(its[1]));
        const by = cut(place.by, inside);
        try p.xdg_positioner.set_anchor_rect(c, rules, by[0], by[1], by[2], by[3]);
        try p.xdg_positioner.set_anchor(c, rules, @backingInt(place.from));
        try p.xdg_positioner.set_gravity(c, rules, @backingInt(place.to));
        try p.xdg_positioner.set_constraint_adjustment(c, rules, place.fit.bits());
        if (place.offset[0] != 0 or place.offset[1] != 0) try p.xdg_positioner.set_offset(c, rules, place.offset[0], place.offset[1]);
        // It stays on the screen when the window it belongs to moves.
        if (c.version(rules) >= 3) try p.xdg_positioner.set_reactive(c, rules);
        return rules;
    }

    /// `by` within a window of `inside`, and at least a pixel of it: the protocol allows no other.
    fn cut(by: [4]i32, inside: [2]u32) [4]i32 {
        var out: [4]i32 = undefined;
        for (0..2) |i| {
            const most: i64 = @max(1, @min(inside[i], surface_mod.max_side));
            const from = std.math.clamp(@as(i64, by[i]), 0, most - 1);
            const to = std.math.clamp(@as(i64, by[i]) + @max(by[i + 2], 0), from + 1, most);
            out[i] = @intCast(from);
            out[i + 2] = @intCast(to - from);
        }
        return out;
    }

    /// Takes this popup's messages. `configure` says that it has a place and a size, or new ones; `closed` that the
    /// compositor closed it.
    pub fn handle(o: *Popup, m: wl.Message) Error!?Event {
        const c = &o.surface.display.conn;
        if (o.popup != 0 and m.id == o.popup and m.is(p.xdg_popup)) {
            switch (try m.decode(p.xdg_popup)) {
                .configure => |e| o.pending = .{ .at = .{ e.x, e.y }, .size = .{ proposed(e.width), proposed(e.height) } },
                .popup_done => {
                    if (o.closed) return null;
                    o.closed = true;
                    return .closed;
                },
                .repositioned => {},
            }
            return null;
        }
        if (o.xdg_surface != 0 and m.id == o.xdg_surface and m.is(p.xdg_surface)) {
            switch (try m.decode(p.xdg_surface)) {
                .configure => |e| {
                    try p.xdg_surface.ack_configure(c, o.xdg_surface, e.serial);
                    o.at = o.pending.at;
                    for (&o.window, o.pending.size, o.asked) |*to, given, asked| to.* = if (given > 0) given else asked;
                    const outer = o.surfaceSize();
                    o.surface.configure(outer[0], outer[1]);
                    try o.surface.answer();
                    return .configure;
                },
            }
        }
        return o.surface.handle(m);
    }

    fn proposed(v: i32) u32 {
        return if (v <= 0 or v > surface_mod.max_side) 0 else @intCast(v);
    }

    /// Gives it another place or size while it is open; `configure` comes when it has them. `parent` is what it
    /// was made with. False when the compositor can't (xdg-shell older than 3): then close it and make a new one.
    pub fn move(o: *Popup, parent: Parent, place: Place) Error!bool {
        const d = o.surface.display;
        const c = &d.conn;
        if (o.closed or o.popup == 0 or c.version(o.popup) < 3) return false;
        const rules = try positioner(d, parent.window(), place);
        defer p.xdg_positioner.destroy(c, rules) catch {};
        o.asked = sizeOf(place);
        o.moves +%= 1;
        try p.xdg_popup.reposition(c, o.popup, rules, o.moves);
        return true;
    }

    /// The logical size of the surface: the popup and its margin.
    pub fn size(o: *const Popup) [2]u32 {
        return o.surface.size;
    }

    /// Where the popup is in its surface (x, y, w, h, logical): draw it there and its shadow around it.
    pub fn windowRect(o: *const Popup) [4]i32 {
        return .{ @intCast(o.margin.left), @intCast(o.margin.top), @intCast(o.window[0]), @intCast(o.window[1]) };
    }

    fn surfaceSize(o: *const Popup) [2]u32 {
        const m = o.margin;
        return .{ o.window[0] + m.left + m.right, o.window[1] + m.top + m.bottom };
    }

    /// Whether drawing a frame now would be shown (see `Surface.wantsFrame`).
    pub fn wantsFrame(o: *const Popup) bool {
        return !o.closed and o.surface.wantsFrame();
    }

    /// A buffer to draw the next frame into (see `Surface.begin`).
    pub fn begin(o: *Popup) Error!?Frame {
        return if (o.closed) null else o.surface.begin();
    }

    /// Shows a frame from `begin`, and says which part of it is the popup itself.
    pub fn present(o: *Popup, f: *const Frame) Error!void {
        if (!try o.surface.outdated(f)) {
            const g = o.windowRect();
            if (o.sent == null or !std.meta.eql(o.sent.?, g)) {
                try p.xdg_surface.set_window_geometry(&o.surface.display.conn, o.xdg_surface, g[0], g[1], g[2], g[3]);
                if (!o.pointer) try o.surface.setInputRegion(&.{}) else if (!o.margin.isZero()) try o.surface.setInputRegion(&.{g});
                o.sent = g;
            }
        }
        try o.surface.present(f);
    }

    /// Asks the compositor to blur behind `rects` (logical surface pixels, null to stop). KWin reads them from the
    /// popup's corner without its margin, as with `Toplevel.setBlur`. Applies at the next commit.
    pub fn setBlur(o: *Popup, rects: ?[]const [4]i32) Error!void {
        if (!o.surface.display.kwin) return o.surface.setBlur(rects);
        const g = o.windowRect();
        return o.surface.setBlurAt(rects, -g[0], -g[1]);
    }
};

test "what a popup is next to is cut to its window, and never empty" {
    const cut = Popup.cut;
    try std.testing.expectEqual([4]i32{ 10, 20, 30, 5 }, cut(.{ 10, 20, 30, 5 }, .{ 100, 100 }));
    // A click, one at the very edge, and one beside the window.
    try std.testing.expectEqual([4]i32{ 7, 9, 1, 1 }, cut(.{ 7, 9, 0, 0 }, .{ 100, 100 }));
    try std.testing.expectEqual([4]i32{ 99, 99, 1, 1 }, cut(.{ 100, 100, 0, 0 }, .{ 100, 100 }));
    try std.testing.expectEqual([4]i32{ 0, 99, 1, 1 }, cut(.{ -50, 400, 20, 20 }, .{ 100, 100 }));
    // A row that is partly scrolled out of sight.
    try std.testing.expectEqual([4]i32{ 0, 0, 100, 12 }, cut(.{ -5, -8, 300, 20 }, .{ 100, 100 }));
    const low = std.math.minInt(i32);
    const high = std.math.maxInt(i32);
    try std.testing.expectEqual([4]i32{ 0, 0, 1, 1 }, cut(.{ low, low, low, high }, .{ 0, 0 }));
    try std.testing.expectEqual([4]i32{ 99, 0, 1, 100 }, cut(.{ high, 0, high, high }, .{ 100, 100 }));
}

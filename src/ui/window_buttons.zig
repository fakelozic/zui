//! Minimize, maximize and close, in an app's own title bar: at its right end, or where the desktop has them (`Layout`). Every
//! app that uses this has them in the same place, of the same size and drawn the same, whatever else its bar holds.
//!
//! `Ui.windowButtons` draws them and says which one was clicked. An app that draws without a `Ui` has the same in two parts:
//! `WindowButtons` says where they are and which one the mouse is on, and `draw` paints one, into a `draw.List` or onto a
//! `draw.Canvas`. What a click does is the app's: `Toplevel.minimize`, `setMaximized`, and its own way to close.
//! In a window that isn't in use they are paler, but they stay: somebody may want to close it without a click before.

const std = @import("std");
const draw_mod = @import("draw");
const id_mod = @import("id.zig");
const Ui = @import("ui.zig").Ui;
const Rect = draw_mod.Rect;
const Color = draw_mod.Color;

/// One of them.
pub const Button = enum { minimize, maximize, close };

/// On which side of the bar the buttons are, and in which order. People choose that in KDE and in GNOME.
pub const Layout = struct {
    left: Side = .{},
    right: Side = .{ .all = .{ .minimize, .maximize, .close }, .len = 3 },

    /// The buttons of one side, from left to right.
    pub const Side = struct {
        all: [3]Button = @splat(.close),
        len: u8 = 0,

        /// Them.
        pub fn slice(s: *const Side) []const Button {
            return s.all[0..s.len];
        }
    };

    /// Reads it as GNOME writes it, `dbus.look.Look.buttons` too: "close:minimize,maximize" has close on the left. What isn't one
    /// of the three is left out, and so is one that comes twice.
    pub fn parse(words: []const u8) Layout {
        var out: Layout = .{ .right = .{} };
        var seen: [3]bool = @splat(false);
        var sides = std.mem.splitScalar(u8, words, ':');
        for ([_]*Side{ &out.left, &out.right }) |s| {
            var each = std.mem.tokenizeAny(u8, sides.next() orelse return out, ", ");
            while (each.next()) |word| {
                const b = std.meta.stringToEnum(Button, word) orelse continue;
                if (seen[@backingInt(b)]) continue;
                seen[@backingInt(b)] = true;
                s.all[s.len] = b;
                s.len += 1;
            }
        }
        return out;
    }
};

/// Where the buttons are in a window.
pub const WindowButtons = struct {
    /// The window's width, and how high its title bar is.
    width: f32,
    high: f32 = bar,
    /// Without it there is no button to maximize.
    can_grow: bool = true,
    /// Without it there is none to minimize.
    can_hide: bool = true,
    /// The sides and the order.
    layout: Layout = .{},

    /// How high title bars are.
    pub const bar = 36;
    /// How wide one button is.
    pub const wide = 28;
    /// And how high, where the bar has room for it.
    pub const tall = 26;
    /// Between two of them.
    pub const gap = 2;
    /// From the last one to the window's edge.
    pub const side = 8;
    /// Above and below them in a low bar, at least.
    pub const air = 2;

    fn has(b: *const WindowButtons, which: Button) bool {
        return switch (which) {
            .minimize => b.can_hide,
            .maximize => b.can_grow,
            .close => true,
        };
    }

    /// So much of the bar's right end is theirs.
    pub fn room(b: *const WindowButtons) f32 {
        return b.roomOf(&b.layout.right);
    }

    /// And so much of its left end.
    pub fn roomLeft(b: *const WindowButtons) f32 {
        return b.roomOf(&b.layout.left);
    }

    fn roomOf(b: *const WindowButtons, s: *const Layout.Side) f32 {
        var n: f32 = 0;
        for (s.slice()) |which| n += @floatFromInt(@intFromBool(b.has(which)));
        return if (n == 0) 0 else side + n * wide + (n - 1) * gap;
    }

    /// On which side one is, and how many are between it and the window's edge.
    fn placeOf(b: *const WindowButtons, which: Button) ?struct { left: bool, n: f32 } {
        if (!b.has(which)) return null;
        for ([_]*const Layout.Side{ &b.layout.left, &b.layout.right }, [_]bool{ true, false }) |s, left| {
            const at_ = std.mem.findScalar(Button, s.slice(), which) orelse continue;
            var n: f32 = 0;
            for (if (left) s.slice()[0..at_] else s.slice()[at_ + 1 ..]) |other| n += @floatFromInt(@intFromBool(b.has(other)));
            return .{ .left = left, .n = n };
        }
        return null;
    }

    /// Where one is. Null: this window hasn't got it, or it is too narrow and keeps those nearer to its edge, or the bar is
    /// too low for any.
    pub fn at(b: *const WindowButtons, which: Button) ?Rect {
        const p = b.placeOf(which) orelse return null;
        const off = side + p.n * (wide + gap);
        const x = if (p.left) off else b.width - off - wide;
        const h = @min(tall, b.high - 2 * air);
        const fits = if (p.left) x + wide <= b.width - b.room() else x >= 0;
        return if (!fits or !(h > 0)) null else .{ .x = x, .y = @round((b.high - h) / 2), .w = wide, .h = h };
    }

    /// The part of the bar where a click means this one.
    pub fn reach(b: *const WindowButtons, which: Button) ?Rect {
        const r = b.at(which) orelse return null;
        const p = b.placeOf(which).?;
        const from = if (p.left and p.n == 0) 0 else r.x - gap / 2.0;
        const to = if (!p.left and p.n == 0) b.width else r.right() + gap / 2.0;
        return .{ .x = from, .y = 0, .w = to - from, .h = b.high };
    }

    /// Which one is meant at a place in the window. They reach up to its edge, and the last one to its corner: there a
    /// maximized window's is the easiest thing to hit.
    pub fn under(b: *const WindowButtons, x: f32, y: f32) ?Button {
        for (std.enums.values(Button)) |which| if (b.reach(which)) |r| if (r.contains(x, y)) return which;
        return null;
    }
};

/// The colours, and what to draw them for.
pub const Style = struct {
    /// The sign's colour, and under the mouse.
    ink: Color,
    lit: Color,
    /// What lies under the sign then.
    plate: Color,
    /// The corners of that plate.
    radius: f32 = 5,
    exponent: f32 = 3.3,
    /// How large the sign is, and how thick its lines are.
    sign: f32 = 16,
    line: f32 = 1.75,
    /// The window is the one in use.
    active: bool = true,
    maximized: bool = false,
    /// How much the mouse is on it, 0 to 1.
    over: f32 = 0,
};

/// `Ui.windowButtons`.
pub fn show(ui: *Ui, b: WindowButtons, s: Style) ?Button {
    var hit: ?Button = null;
    for (std.enums.values(Button)) |which| {
        const r = b.at(which) orelse continue;
        const reach = b.reach(which).?;
        const name = switch (which) {
            .minimize => "Minimize",
            .maximize => "Maximize",
            .close => "Close window",
        };
        const h = ui.handle(name, reach);
        while (ui.dragged(h)) |d| if (d.phase == .release and reach.contains(d.x, d.y)) {
            hit = which;
        };
        ui.list.element(id_mod.of(ui.scopeId(), name)) catch |e| ui.fail(e);
        var one = s;
        one.over = if (h.hovered or h.held) 1 else 0;
        draw(&ui.list, which, r, one) catch |e| ui.fail(e);
    }
    return hit;
}

/// How much of a sign is left in a window that isn't in use.
pub const quiet = 0.6;

/// Paints one at `r`, into a `*List` or onto a `*Canvas`.
pub fn draw(on: anytype, which: Button, r: Rect, s: Style) !void {
    const list = @TypeOf(on) == *draw_mod.List;
    const over = std.math.clamp(s.over, 0, 1);
    if (over > 0) {
        const plate: draw_mod.BoxStyle = .{ .radius = s.radius, .exponent = s.exponent, .fill = s.plate.fade(over) };
        if (list) try on.box(r, plate, null) else on.box(r, plate);
    }
    const plain = if (s.active) s.ink else s.ink.fade(quiet);
    const box: Rect = .{ .x = r.x + (r.w - s.sign) / 2, .y = r.y + (r.h - s.sign) / 2, .w = s.sign, .h = s.sign };
    const style: draw_mod.canvas.PathStyle = .{ .stroke = plain.mix(s.lit, over), .stroke_width = s.line, .sharp = if (which == .close) 0 else 1 };
    const d = switch (which) {
        .minimize => "M4 8h8",
        .maximize => if (s.maximized) "M4 6h5a1 1 0 0 1 1 1v5a1 1 0 0 1-1 1h-5a1 1 0 0 1-1-1v-5a1 1 0 0 1 1-1ZM6 3h5a2 2 0 0 1 2 2v5" else "M5 4h6a1 1 0 0 1 1 1v6a1 1 0 0 1-1 1h-6a1 1 0 0 1-1-1v-6a1 1 0 0 1 1-1Z",
        .close => "M4 4l8 8M12 4l-8 8",
    };
    if (list) return on.svg(box, .{ 16, 16 }, d, style);
    // A canvas has no memory of its own for a path.
    var room: [16384]u8 = undefined;
    var fixed: std.heap.FixedBufferAllocator = .init(&room);
    var one: draw_mod.List = .init(fixed.allocator());
    try one.svg(box, .{ 16, 16 }, d, style);
    const p = &one.commands.items[0].path;
    on.symbol(box, .{ 16, 16 }, one.pointsOf(p), one.endsOf(p), style);
}

const testing = std.testing;

test "where they are, and that the corner is the last one's" {
    const b: WindowButtons = .{ .width = 400 };
    try testing.expectEqual(Rect{ .x = 364, .y = 5, .w = 28, .h = 26 }, b.at(.close).?);
    try testing.expectEqual(@as(f32, 334), b.at(.maximize).?.x);
    try testing.expectEqual(@as(f32, 304), b.at(.minimize).?.x);
    try testing.expectEqual(@as(f32, 400) - b.at(.minimize).?.x, b.room());
    try testing.expectEqual(.close, b.under(399.5, 0));
    try testing.expectEqual(.close, b.under(363, 35.5));
    try testing.expectEqual(.maximize, b.under(362, 20));
    try testing.expectEqual(.minimize, b.under(304, 20));
    try testing.expectEqual(null, b.under(302, 20));
    try testing.expectEqual(null, b.under(380, 36));
    const narrow: WindowButtons = .{ .width = 70 };
    try testing.expect(narrow.at(.minimize) == null and narrow.at(.maximize) != null and narrow.under(1, 5) == null);
    for ([_]f32{ 0, 2, 4 }) |high| {
        const low: WindowButtons = .{ .width = 400, .high = high };
        try testing.expect(low.at(.close) == null and low.reach(.close) == null and low.under(399, 0) == null);
    }
    const small: WindowButtons = .{ .width = 400, .can_grow = false };
    try testing.expectEqual(null, small.at(.maximize));
    try testing.expectEqual(b.at(.maximize), small.at(.minimize));
    try testing.expectEqual(@as(f32, 400) - small.at(.minimize).?.x, small.room());
}

test "on the side and in the order that was chosen" {
    const L = Layout;
    try testing.expectEqual(L{}, L.parse("icon:minimize,maximize,close"));
    try testing.expectEqual(L{}, L.parse("appmenu,foo : minimize, maximize ,close,close"));
    try testing.expectEqual(@as(u8, 0), L.parse("").right.len);
    try testing.expectEqual(@as(u8, 0), L.parse("nothing").left.len);
    const mac: WindowButtons = .{ .width = 400, .layout = .parse("close,minimize,maximize:") };
    try testing.expectEqual(Rect{ .x = 8, .y = 5, .w = 28, .h = 26 }, mac.at(.close).?);
    try testing.expectEqual(@as(f32, 68), mac.at(.maximize).?.x);
    try testing.expectEqual(@as(f32, 96), mac.roomLeft());
    try testing.expectEqual(@as(f32, 0), mac.room());
    try testing.expectEqual(.close, mac.under(0, 0));
    try testing.expectEqual(null, mac.under(98, 10));
    try testing.expectEqual(null, mac.under(399, 10));
    // Both sides, and one of them gone: the others close up.
    const both: WindowButtons = .{ .width = 400, .can_hide = false, .layout = .parse("close:minimize,maximize") };
    try testing.expectEqual(@as(f32, 364), both.at(.maximize).?.x);
    try testing.expect(both.at(.minimize) == null);
    try testing.expectEqual(.maximize, both.under(399.5, 0));
    try testing.expectEqual(@as(f32, 36), both.room());
    // Only close, as GNOME has it from the start.
    const one: WindowButtons = .{ .width = 400, .layout = .parse("appmenu:close") };
    try testing.expect(one.at(.minimize) == null and one.at(.maximize) == null and one.at(.close).?.x == 364);
    // In a window too narrow for both sides the right one stays.
    const narrow: WindowButtons = .{ .width = 70, .layout = .parse("close:maximize,minimize") };
    try testing.expect(narrow.at(.close) == null and narrow.at(.minimize) != null);
}

test "a list and a canvas show the same, at every scale, and nothing lies outside" {
    for ([_]draw_mod.Scale{ .one, .{ .per120 = 150 }, .whole(2), .whole(3) }) |scale| for (std.enums.values(Button)) |which| for ([_]bool{ false, true }) |maximized| {
        const size: usize = @trunc(@ceil(scale.device(36)));
        var pixels: [2][108 * 108]u32 = @splat(@splat(0xff202020));
        const r: Rect = .{ .x = 4, .y = 5, .w = 28, .h = 26 };
        const style: Style = .{ .ink = .white, .lit = .white, .plate = .hex(0x808080), .maximized = maximized, .over = 0.5 };
        var c: draw_mod.Canvas = .init(pixels[0][0 .. size * size], size, size, .xrgb8888, scale);
        try draw(&c, which, r, style);
        var list: draw_mod.List = .init(testing.allocator);
        defer list.deinit();
        try draw(&list, which, r, style);
        var other: draw_mod.Canvas = .init(pixels[1][0 .. size * size], size, size, .xrgb8888, scale);
        draw_mod.replay(&other, &list, &.{other.whole()}, .{ .background = .hex(0x202020) });
        try testing.expectEqualSlices(u32, pixels[1][0 .. size * size], pixels[0][0 .. size * size]);
        try testing.expect(pixels[0][0] == pixels[0][1] and std.mem.findScalar(u32, pixels[0][0 .. size * size], 0xffffffff) != null);
    };
}

const Shown = struct {
    window: WindowButtons = .{ .width = 400 },
    active: bool = true,
    hits: [3]u32 = @splat(0),

    fn view(ui: *Ui, v: *Shown) void {
        if (ui.windowButtons(v.window, .{ .ink = .white, .lit = .white, .plate = .hex(0x808080), .active = v.active })) |which| v.hits[@backingInt(which)] += 1;
    }
};

test "a click on one is told once, also in the corner, and a press that leaves it is nothing" {
    const Harness = @import("testing.zig").Harness;
    var h: Harness = undefined;
    try h.init(testing.allocator, .{ .size = .{ 400, 60 } });
    defer h.deinit();
    var v: Shown = .{};
    _ = try h.frame(Shown.view, &v);
    const calm = h.pixel(366, 7);
    const Try = struct { [2]f32, [2]f32, [3]u32 };
    for ([_]Try{
        .{ .{ 399, 0 }, .{ 399, 0 }, .{ 0, 0, 1 } },
        .{ .{ 348, 18 }, .{ 350, 20 }, .{ 0, 1, 1 } },
        .{ .{ 318, 35 }, .{ 318, 35 }, .{ 1, 1, 1 } },
        .{ .{ 318, 18 }, .{ 200, 18 }, .{ 1, 1, 1 } },
        .{ .{ 318, 18 }, .{ 348, 18 }, .{ 1, 1, 1 } },
        .{ .{ 280, 18 }, .{ 280, 18 }, .{ 1, 1, 1 } },
    }) |t| {
        h.press(t[0][0], t[0][1]);
        _ = try h.settle(Shown.view, &v);
        h.release(t[1][0], t[1][1]);
        _ = try h.settle(Shown.view, &v);
        try testing.expectEqual(t[2], v.hits);
    }
    try testing.expectEqual(calm, h.pixel(366, 7));
    h.move(370, 18);
    _ = try h.settle(Shown.view, &v);
    try testing.expect(calm != h.pixel(370, 7));
    // Paler, but there, once another window is in use.
    h.move(10, 50);
    _ = try h.settle(Shown.view, &v);
    const strong = h.pixel(378, 18);
    v.active = false;
    h.ui.refresh();
    _ = try h.settle(Shown.view, &v);
    try testing.expect(h.pixel(378, 18) < strong and h.pixel(378, 18) > calm);
}

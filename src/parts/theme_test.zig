//! Every size and colour of a theme does something: with another one, something looks different. So an option that nothing asks for
//! any more is found, and so is a number written in where the theme's belongs.

const std = @import("std");
const draw = @import("draw");
const ui_layer = @import("ui");
const parts = @import("root.zig");

const testing = std.testing;
const Ui = ui_layer.Ui;
const Theme = ui_layer.Theme;
const Harness = ui_layer.testing.Harness;
const menu = ui_layer.menu;

/// An app with one of everything.
const App = struct {
    on: bool = true,
    off: bool = false,
    one: usize = 0,
    tab: usize = 0,
    level: f32 = 0.4,
    field: ui_layer.TextField = .{},
    secret: ui_layer.TextField = .{},

    fn view(ui: *Ui, a: *App) void {
        ui.flex(.{ .w = .grow, .pad = 12, .gap = 8, .lines = true });
        defer ui.end();
        ui.heading("Heading");
        ui.note("A note", .{});
        _ = ui.richText(&.{ .{ .words = "Read " }, .{ .words = "the licence", .link = 1 }, .{ .words = " first." } }, .{});
        if (ui.button("Main", .{ .kind = .primary })) {}
        if (ui.button("Other", .{})) {}
        if (ui.button("Ok", .{ .kind = .plain })) {}
        if (ui.button("Not now", .{ .kind = .primary, .enabled = false })) {}
        if (ui.button("Pick", .{ .arrow = true })) {}
        if (ui.toggle("On", &a.on)) {}
        if (ui.toggle("Off", &a.off)) {}
        if (ui.segmented("Size", &a.one, &.{ .{ .label = "S" }, .{ .label = "Medium" }, .{ .label = "L" } }, .{})) {}
        if (ui.tabs("Pages", &a.tab, &.{ .{ .label = "First" }, .{ .label = "Second" } }, .{})) {}
        if (ui.slider("Volume", &a.level, .{})) {}
        ui.progressBar("Copying", 0.5, .{});
        _ = ui.textField("Name", &a.field, .{ .hint = "Your name" });
        _ = ui.textField("Password", &a.secret, .{ .secret = .{} });
    }

    fn ask(ui: *Ui, _: *App) void {
        _ = parts.dialog(ui, "Delete it?", .{ .words = "It is gone then." });
    }
};

const inner = [_]menu.Item{ .{ .words = "Name", .chosen = true }, .{ .words = "Size" }, .{ .words = "Date" } };
const rows = [_]menu.Item{ .heading("Sort"), .{ .words = "By", .items = &inner }, .line, .{ .words = "Delete", .hint = "Del" }, .{ .words = "Not now", .enabled = false }, .{ .words = "Open", .symbol = .{ .paint = dot } } };
const long = [_]menu.Item{.{ .words = "A row with so many words that no menu is ever wide enough to show all of them, however wide it may be made here" }};

fn dot(_: ?*const anyopaque, list: *draw.List, box: draw.Rect, inks: menu.Inks) error{OutOfMemory}!void {
    try list.box(box, .{ .fill = inks.line }, null);
}

const Menus = struct {
    o: *menu.Open,
    at: draw.Rect = .{ .x = 30, .y = 30 },

    fn first(ui: *Ui, m: Menus) void {
        m.put(ui, 0, m.at.x);
    }
    fn both(ui: *Ui, m: Menus) void {
        const l = &m.o.levels;
        l[0].box = .{ .x = m.at.x, .y = m.at.y, .w = l[0].size[0], .h = l[0].size[1] };
        l[1].box = .{ .x = l[0].box.?.right() - ui.theme.menu.pad, .y = m.at.y + 60, .w = l[1].size[0], .h = l[1].size[1] };
        for (0..2) |i| m.o.paint(ui, i, l[i].box.?);
    }
    fn put(m: Menus, ui: *Ui, level: usize, x: f32) void {
        const s = m.o.levels[level].size;
        m.o.paint(ui, level, .{ .x = x, .y = m.at.y, .w = s[0], .h = s[1] });
    }
    fn tip(ui: *Ui, _: void) void {
        const t: menu.Tip = .{ .words = "Go back", .by = .{} };
        const s = t.size(ui.fonts, ui.theme);
        t.paint(ui, .{ .x = 20, .y = 16, .w = s[0], .h = s[1] });
    }
};

/// Pictures of everything in every state, one after another. True as soon as one isn't as in `known`, or what they are into `known`.
const Pictures = struct {
    known: [64]u64 = undefined,
    n: usize = 0,
    keeps: bool = true,
    at: usize = 0,

    fn take(p: *Pictures, h: *Harness, view: anytype, state: anytype) !void {
        h.ui.invalidate();
        _ = try h.settle(view, state);
        const now = std.hash.Wyhash.hash(0, std.mem.sliceAsBytes(h.pixels));
        defer p.at += 1;
        if (p.keeps) {
            p.known[p.at] = now;
            p.n = p.at + 1;
        } else if (p.known[p.at] != now) return error.Different;
    }

    fn all(p: *Pictures, theme: Theme) !void {
        p.at = 0;
        var h: Harness = undefined;
        try h.init(testing.allocator, .{ .size = .{ 560, 760 }, .theme = theme, .motion = false, .check_every_frame = false });
        defer h.deinit();
        var app: App = .{};
        defer app.field.deinit(testing.allocator);
        defer app.secret.deinit(testing.allocator);
        try p.take(&h, App.view, &app);
        for ([_]struct { ui_layer.Role, []const u8 }{ .{ .button, "Main" }, .{ .button, "Other" }, .{ .button, "Ok" }, .{ .link, "the licence" }, .{ .toggle, "Off" }, .{ .slider, "Volume" } }) |w| {
            const c = (h.ui.find(w[0], w[1]) orelse return error.NoSuchWidget).center();
            h.move(c[0], c[1]);
            try p.take(&h, App.view, &app);
            h.press(c[0], c[1]);
            try p.take(&h, App.view, &app);
            h.move(1, 1);
            h.release(1, 1);
        }
        // The keyboard on each in turn.
        for (0..12) |_| {
            h.tap(.tab, .{});
            try p.take(&h, App.view, &app);
        }
        try p.take(&h, App.ask, &app);
        try p.take(&h, Menus.tip, {});
        for ([_][]const menu.Item{ &rows, inner[1..2], &long }) |items| {
            const o = try menu.Open.create(testing.allocator, 7, .{ .point = .{ 0, 0 } }, items, true, &h.fonts, &h.theme);
            defer o.destroy();
            try p.take(&h, Menus.first, Menus{ .o = o });
            if (items.len < 3) continue;
            for ([_]ui_layer.event.Key{ .right, .down }) |k| o.key(.{ .key = k, .down = true }, 0);
            try p.take(&h, Menus.both, Menus{ .o = o });
        }
    }
};

/// Tracks and menus have their colours from the same struct as buttons, and no use for all of them.
const no_use = [_][]const u8{ "Theme.track.shadow", "Theme.menu.colors.pressed" };

/// Changes each number and colour in `part` of `theme` by itself and asks whether that is seen.
fn each(comptime path: []const u8, comptime T: type, theme: *Theme, part: *T, pictures: *Pictures, unseen: *usize) !void {
    const was = part.*;
    switch (T) {
        f32 => part.* = was * 1.5 + 1,
        draw.Color, ?draw.Color => part.* = .hex(0xff00ff),
        u16 => part.* = if (was > 600) 400 else 700, // a weight
        // How long something takes: pictures of things at rest don't show it.
        u64 => return,
        else => switch (@typeInfo(T)) {
            .@"struct" => |s| {
                inline for (s.field_names, s.field_types) |name, F| try each(path ++ "." ++ name, F, theme, &@field(part, name), pictures, unseen);
                return;
            },
            .array => |a| {
                inline for (0..a.len) |i| try each(path ++ std.fmt.comptimePrint("[{d}]", .{i}), a.child, theme, &part[i], pictures, unseen);
                return;
            },
            .optional => |o| return each(path, o.child, theme, &(part.* orelse return), pictures, unseen),
            .@"enum" => part.* = if (@backingInt(was) == 0) @fromBackingInt(1) else @fromBackingInt(0),
            else => @compileError("a theme has a " ++ @typeName(T) ++ " now: say how to change it"),
        },
    }
    defer part.* = was;
    for (no_use) |name| if (std.mem.eql(u8, name, path)) return;
    if (pictures.all(theme.*)) |_| {
        std.debug.print("nothing shows {s}\n", .{path});
        unseen.* += 1;
    } else |e| if (e != error.Different) return e;
}

test "every size and colour of a theme is seen somewhere" {
    var theme: Theme = .dark;
    var pictures: Pictures = .{};
    try pictures.all(theme);
    pictures.keeps = false;
    try pictures.all(theme);
    var unseen: usize = 0;
    try each("Theme", Theme, &theme, &theme, &pictures, &unseen);
    try testing.expectEqual(0, unseen);
}

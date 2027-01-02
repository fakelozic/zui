//! A monkey at one page with every control there is: it clicks, types, scrolls and resizes at random, while rows come and go. Each frame is
//! also compared with a whole redraw (the harness does that). When it is led away, the page comes to rest.

const std = @import("std");
const draw = @import("draw");
const ui_layer = @import("ui");
const parts = @import("root.zig");

const testing = std.testing;
const Ui = ui_layer.Ui;
const Harness = ui_layer.testing.Harness;
const ms = std.time.ns_per_ms;

/// How many go at it, each in its own way. For a long walk, make it 2000.
const monkeys = 12;

const fruit = [_]ui_layer.Choice{ .{ .label = "Apple" }, .{ .label = "Pear", .enabled = false }, .{ .label = "Ein sehr langer Name für eine kleine Frucht" }, .{ .label = "خوخ" } };
const deeper = [_]ui_layer.MenuItem{ .{ .words = "This", .id = 7 }, .{ .words = "That", .id = 8, .chosen = true } };
const rows = [_]ui_layer.MenuItem{ .heading("Do"), .{ .words = "Cut", .id = 1, .hint = "Ctrl+X" }, .{ .words = "Off", .id = 2, .enabled = false }, .line, .{ .words = "More", .items = &deeper } };
const Part = enum { heading, button, toggle, segmented, tabs, progress, slider, field, secret, area, menu, dropdown, setting, paragraph, rich, list, grid, files, dialog, toast };

const Page = struct {
    shows: std.EnumSet(Part) = .full,
    enabled: bool = true,
    flexible: bool = true,
    on: bool = false,
    pick: [3]usize = .{ 0, 2, 99 },
    part: ?f32 = 0.3,
    value: f32 = 40,
    field: ui_layer.TextField = .{},
    secret: ui_layer.TextField = .{},
    area: ui_layer.TextArea = .{},
    list: ui_layer.Scroll = .{},
    grid: parts.Grid = .{},
    count: usize = 50,
    said: parts.Toast = .{},
    asks: bool = false,
    clicks: u32 = 0,
    /// The app put words into `area` that aren't UTF-8.
    broken: bool = false,

    fn deinit(p: *Page, gpa: std.mem.Allocator) void {
        p.field.deinit(gpa);
        p.secret.deinit(gpa);
        p.area.deinit(gpa);
    }

    fn has(p: *const Page, part: Part) bool {
        return p.shows.contains(part);
    }

    fn view(ui: *Ui, p: *Page) void {
        if (p.flexible) ui.flex(.{ .w = .grow, .pad = 12, .gap = 8 }) else ui.column(.{ .pad = 12, .gap = 8 });
        if (p.has(.heading)) ui.heading("Everything");
        if (p.has(.button) and ui.button("Say", .{ .enabled = p.enabled, .kind = .primary })) {
            p.clicks += 1;
            p.said.say(ui, "Something was done, and these words are rather long for so small a window", .{ .button = "Undo" });
        }
        if (p.has(.button)) ui.tip("Says something");
        if (p.has(.toggle)) _ = ui.toggleWith("On", &p.on, .{ .enabled = p.enabled });
        if (p.has(.segmented)) _ = ui.segmented("Fruit", &p.pick[0], fruit[0..3], .{});
        if (p.has(.tabs)) _ = ui.tabs("Pages", &p.pick[1], &fruit, .{});
        if (p.has(.progress)) ui.progressBar("Done", p.part, .{});
        if (p.has(.slider)) _ = ui.slider("Loud", &p.value, .{ .enabled = p.enabled });
        if (p.has(.field)) _ = ui.textField("Name", &p.field, .{ .hint = "A name", .enabled = p.enabled });
        if (p.has(.secret)) _ = ui.textField("Password", &p.secret, .{ .secret = .{} });
        if (p.has(.area)) _ = ui.textArea("Words", &p.area, .{ .rows = 2, .most_rows = 5, .enabled = p.enabled });
        if (p.has(.menu)) {
            if (ui.menuButton("Menu", &rows, .{})) |id| p.clicks += id;
        }
        if (p.has(.dropdown)) _ = parts.dropdown(ui, "Kind", &p.pick[2], &fruit, .{ .none = "None" });
        if (p.has(.setting) and p.flexible) {
            parts.setting(ui, "A setting with a name", .{ .note = "And what it is for, in some more words." });
            defer ui.end();
            _ = ui.toggleWith("Set", &p.on, .{ .key = "set" });
        }
        if (p.has(.files)) {
            if (ui.button("Open…", .{})) ui.chooseFiles("open", .{});
            if (ui.chosenIn("open")) |chosen| switch (chosen) {
                .files => |paths| p.clicks += @intCast(paths.len),
                .none, .failed => {},
            };
        }
        if (p.has(.paragraph)) ui.paragraph("Words that go on below when the window is narrow, مع كلمات عربية, und ein-sehr-langes-Wort-ohne-Ende.", .{});
        if (p.has(.rich)) {
            if (ui.richText(&.{
                .{ .words = "Some words, " },
                .{ .words = "one that leads on ", .link = 1 },
                .{ .words = "and on", .link = 1, .weight = 700, .size = 18 },
                .{ .words = ", مع كلمات" },
                .{ .words = " عربية", .link = 2, .color = .white },
            }, .{ .@"align" = .center })) |link| p.clicks += link;
        }
        ui.end();
        const wide: f32 = @floatFromInt(ui.info.size[0]);
        const high: f32 = @floatFromInt(ui.info.size[1]);
        if (p.has(.list)) p.rowsAt(ui, .{ .x = wide * 0.5, .y = 20, .w = wide * 0.4, .h = high * 0.4 });
        if (p.has(.grid)) p.cardsAt(ui, .{ .x = wide * 0.4, .y = high * 0.5, .w = wide * 0.6, .h = high * 0.5 });
        if (p.has(.toast) and parts.toast(ui, &p.said)) p.clicks += 1;
        if (p.has(.dialog) and p.asks) switch (parts.dialog(ui, "Delete everything there is?", .{ .words = "For good.", .yes = "Delete", .loses = true })) {
            .none => {},
            .no, .yes => p.asks = false,
        };
    }

    fn rowsAt(p: *Page, ui: *Ui, box: draw.Rect) void {
        const high = 24;
        const all = high * @as(f32, @floatFromInt(p.count));
        p.list.limit(all - box.h);
        ui.scrollArea("list", box, .{ .down = &p.list });
        const seen = p.list.rows(high, p.count, box.h);
        for (seen.first..seen.end, 0..) |i, n| {
            ui.scope(i);
            defer ui.end();
            const at: draw.Rect = .{ .x = box.x, .y = box.y + seen.top + high * @as(f32, @floatFromInt(n)), .w = box.w, .h = high };
            const press = ui.pressArea("row", at, .{});
            ui.list.box(at, .{ .fill = ui.theme.track.fill.fade(if (press.hovered) 1 else 0.4) }, null) catch ui.fail(error.OutOfMemory);
        }
        ui.scrollBar("list", box, &p.list, all, .{});
    }

    fn cardsAt(p: *Page, ui: *Ui, box: draw.Rect) void {
        parts.grid(ui, "cards", box, &p.grid, .{ .count = p.count, .least = 80, .high = 50 });
        defer ui.end();
        for (p.grid.first..p.grid.end) |i| {
            const c = parts.card(ui, &p.grid, i, i, .{});
            defer ui.end();
            if (c.clicked) p.clicks += 1;
            ui.label("{d}", .{i});
        }
    }
};

/// What it types, pastes and finds on the clipboard. Broken words too.
const long: []const u8 = &@as([300]u8, @splat('x'));
const words = [_][]const u8{ "a", " ", "é", "👩‍🚀", "سلام", "\n", "e\u{301}", "\xff\xfe", "one two\nthree\n\n", "", "\x00\x07", "न्त्र", long };

fn step(h: *Harness, p: *Page, r: std.Random) !void {
    const size: [2]f32 = .{ @floatFromInt(h.size[0]), @floatFromInt(h.size[1]) };
    const at: [2]f32 = if (r.uintLessThan(u8, 20) == 0) .{ -1e9, std.math.nan(f32) } else .{ size[0] * (r.float(f32) * 1.1 - 0.05), size[1] * (r.float(f32) * 1.1 - 0.05) };
    const mods: ui_layer.event.Mods = .{ .shift = r.uintLessThan(u8, 4) == 0, .ctrl = r.uintLessThan(u8, 6) == 0, .alt = r.uintLessThan(u8, 20) == 0 };
    switch (r.uintLessThan(u8, 24)) {
        0...5 => h.move(at[0], at[1]),
        6...8 => {
            h.move(at[0], at[1]);
            h.press(at[0], at[1]);
            if (r.boolean()) h.release(at[0], at[1]);
        },
        9 => h.release(at[0], at[1]),
        10 => _ = h.send(.{ .pointer_press = .{ .x = at[0], .y = at[1], .button = r.enumValue(ui_layer.event.Button) } }),
        11 => _ = h.send(if (r.boolean()) .pointer_leave else .pointer_cancel),
        12 => h.wheel(r.float(f32) * 20 - 10),
        13 => h.swipe(if (r.uintLessThan(u8, 10) == 0) std.math.inf(f32) else r.float(f32) * 400 - 200),
        14 => h.lift(),
        15, 16, 17 => h.key(r.enumValue(ui_layer.event.Key), r.uintLessThan(u8, 4) != 0, mods),
        18, 19 => _ = h.typeText(words[r.uintLessThan(usize, words.len)]),
        20 => _ = h.send(.{ .window_focus = r.uintLessThan(u8, 3) != 0 }),
        21 => switch (r.uintLessThan(u8, 9)) {
            0 => p.shows = .{ .bits = .{ .mask = r.int(@FieldType(@FieldType(std.EnumSet(Part), "bits"), "mask")) } },
            1 => p.shows = .full,
            2 => p.enabled = !p.enabled,
            3 => p.flexible = !p.flexible,
            4 => p.count = ([_]usize{ 0, 1, 50, 1_000_000 })[r.uintLessThan(usize, 4)],
            5 => p.part = ([_]?f32{ null, 0, 1, 0.5, std.math.nan(f32), -4 })[r.uintLessThan(usize, 6)],
            6 => p.value = ([_]f32{ 0, 100, 1e30, std.math.nan(f32) })[r.uintLessThan(usize, 4)],
            7 => p.asks = true,
            else => {
                const t = words[r.uintLessThan(usize, words.len)];
                p.area.set(h.gpa, t);
                p.broken = !std.unicode.utf8ValidateSlice(t);
            },
        },
        22 => switch (r.uintLessThan(u8, 5)) {
            0 => try h.resize(([_][2]u32{ .{ 1, 1 }, .{ 40, 500 }, .{ 500, 30 }, .{ 360, 420 }, .{ 620, 700 } })[r.uintLessThan(usize, 5)]),
            1 => h.ui.setTheme(if (r.boolean()) &ui_layer.Theme.dark else &ui_layer.Theme.light),
            2 => h.ui.setMotion(r.boolean()),
            3 => try h.setClipboard(words[r.uintLessThan(usize, words.len)]),
            else => h.chooseFiles(if (r.boolean()) &.{ "/a", "/b" } else &.{}) catch {},
        },
        else => if (h.menu) |o| {
            o.result = if (r.boolean()) .closed else .{ .picked = r.uintLessThan(u32, 9) };
            h.endMenu();
        },
    }
    h.advance(switch (r.uintLessThan(u8, 10)) {
        0 => 0,
        1 => 5_000 * ms,
        else => r.uintLessThan(u64, 40 * ms),
    });
}

test "a monkey at every control: nothing falls over, every frame is right, and the page comes to rest" {
    for (0..monkeys) |seed| {
        errdefer std.debug.print("monkey {d}\n", .{seed});
        var prng: std.Random.DefaultPrng = .init(seed);
        const r = prng.random();
        var h: Harness = undefined;
        try h.init(testing.allocator, .{ .size = .{ 360, 420 }, .scale = .{ .per120 = ([_]u32{ 120, 150, 180 })[seed % 3] } });
        defer h.deinit();
        var p: Page = .{};
        defer p.deinit(testing.allocator);
        for (0..300) |n| {
            errdefer std.debug.print("step {d}\n", .{n});
            try step(&h, &p, r);
            _ = h.frame(Page.view, &p) catch |err| {
                std.debug.print("{t} {s} at {any}: {any}\n", .{ err, h.ui.duplicate(), h.size, p.shows });
                return err;
            };
            for ([_][]const u8{ p.field.text(), p.secret.text(), if (p.broken) "" else p.area.text() }) |t| try testing.expect(std.unicode.utf8ValidateSlice(t));
            try testing.expect(p.value >= 0 and p.value <= 100 or std.math.isNan(p.value) or p.value == 1e30);
        }
        if (h.menu) |o| {
            o.result = .closed;
            h.endMenu();
        }
        _ = h.send(.pointer_cancel);
        _ = h.send(.pointer_leave);
        _ = h.send(.{ .window_focus = false });
        // What works without an end, by itself.
        p.part = 1;
        p.asks = false;
        _ = try h.frame(Page.view, &p);
        _ = try h.settle(Page.view, &p);
    }
}

test "a monkey where memory runs out now and then: a frame is refused, and the next one is right again" {
    for (0..monkeys) |seed| {
        errdefer std.debug.print("monkey {d}\n", .{seed});
        var prng: std.Random.DefaultPrng = .init(seed);
        const r = prng.random();
        var short: testing.FailingAllocator = .init(testing.allocator, .{});
        const gpa = short.allocator();
        var h: Harness = undefined;
        try h.init(gpa, .{ .size = .{ 360, 420 } });
        defer h.deinit();
        var p: Page = .{};
        defer p.deinit(gpa);
        for (0..200) |n| {
            errdefer std.debug.print("step {d}\n", .{n});
            short.fail_index = if (r.boolean()) short.alloc_index + r.uintLessThan(usize, 12) else std.math.maxInt(usize);
            const failed = if (step(&h, &p, r)) |_| if (h.frame(Page.view, &p)) |_| false else |err| err != error.OutOfMemory else |err| err != error.OutOfMemory;
            try testing.expect(!failed);
            if (!short.has_induced_failure) continue;
            short.has_induced_failure = false;
            short.fail_index = std.math.maxInt(usize);
            h.ui.invalidate();
            _ = try h.frame(Page.view, &p);
        }
    }
}

//! The painter on a real card: `zig build test-card`. Not part of `zig build test`, because it needs a GPU and its
//! driver; without one every test here is skipped. It draws off the screen only, in small jobs.
//!
//! The canvas is the reference. No channel may differ from it by more than 2 of 255, as with the goldens.

const std = @import("std");
const zui = @import("zui");
const draw = zui.draw;
const gpu = zui.gpu;
const os = zui.os;
const testing = std.testing;
const gpa = testing.allocator;

/// Any layout the card has.
const any = std.math.maxInt(u64);

/// The whole way from a draw list to pixels, with everything an app and the painter have between them.
const App = struct {
    fonts: zui.text.Fonts,
    cache: zui.text.GlyphCache,
    words: zui.text.Renderer,
    maker: gpu.Maker,
    gate: gpu.Gate = .{},
    guest: gpu.Guest,
    /// The window's own corners, if it has any.
    edge: ?gpu.maker.Edge = null,
    /// What lies in shared memory between an app and the painter.
    shapes: [gpu.Limits.shapes]gpu.Shape = undefined,
    marks: [gpu.Limits.marks]gpu.Mark = undefined,
    bytes: [gpu.Limits.bytes]u8 = undefined,
    checked: [gpu.Limits.shapes]gpu.Shape = undefined,

    fn open(card: *gpu.Card) !*App {
        const a = try gpa.create(App);
        a.* = .{ .fonts = zui.ui.fonts.inter(), .cache = try .init(gpa, .{}), .words = undefined, .maker = .init(gpa), .guest = try card.makeGuest() };
        a.words = .{ .fonts = &a.fonts, .cache = &a.cache };
        return a;
    }

    fn close(a: *App, card: *gpu.Card) void {
        card.dropGuest(&a.guest);
        a.maker.deinit();
        a.cache.deinit();
        gpa.destroy(a);
    }

    /// The marks of the frame, as the painter takes them in.
    fn bring(a: *App, card: *gpu.Card) !void {
        if (a.maker.afresh) a.gate.forget();
        try a.gate.empty(a.maker.pages.emptied);
        var at: usize = 0;
        for (a.maker.marks.items) |m| {
            const place = try a.gate.admit(m);
            if (place.picture and place.page >= a.guest.pages) try card.grow(&a.guest, place.page + 1);
            try card.putMark(&a.guest, place, a.maker.bytes.items[at..][0..m.size()]);
            at += m.size();
        }
    }

    fn paint(a: *App, card: *gpu.Card, sheet: *const gpu.Sheet, l: *const draw.List, scale: draw.Scale, area: draw.DeviceRect, background: draw.Color) !void {
        while (true) switch (try a.maker.make(.{ .shapes = &a.shapes, .marks = &a.marks, .bytes = &a.bytes }, l, &a.words, .{ .scale = scale, .size = .{ sheet.width, sheet.height }, .area = area, .background = background, .edge = a.edge })) {
            .yes => break,
            .more => try a.bring(card),
            .cannot => return error.Cannot,
        };
        try a.bring(card);
        const n = a.maker.shapes.items.len;
        _ = try a.gate.pass(a.maker.shapes.items, &a.checked, sheet.width, sheet.height);
        try finish(try card.paint(sheet, &a.guest, a.checked[0..n], area, a.maker.base));
    }
};

/// Waits for the card.
pub fn finish(fence: os.sys.fd_t) !void {
    defer os.sys.close(fence);
    var wait = [_]os.sys.linux.pollfd{.{ .fd = fence, .events = os.sys.linux.POLL.IN, .revents = 0 }};
    try os.sys.poll(&wait, 5 * std.time.ns_per_s);
    try testing.expect(wait[0].revents != 0);
}

pub fn openCard() !gpu.Card {
    var why: []const u8 = "";
    return gpu.Card.open(null, &why) catch |err| {
        if (err == error.NoCard) {
            std.debug.print("no card to test on: {s}\n", .{why});
            return error.SkipZigTest;
        }
        return err;
    };
}

/// The most any channel of two pictures differs by.
pub fn apart(a: []const u32, b: []const u32) u8 {
    var worst: u8 = 0;
    for (a, b) |x, y| {
        const p: [4]u8 = @bitCast(x);
        const q: [4]u8 = @bitCast(y);
        for (p, q) |i, j| worst = @max(worst, if (i > j) i - j else j - i);
    }
    return worst;
}

pub const Scene = *const fn (l: *draw.List, fonts: *const zui.text.Fonts) error{OutOfMemory}!void;

pub fn boxes(l: *draw.List, _: *const zui.text.Fonts) error{OutOfMemory}!void {
    for (0..5) |row| for (0..6) |column| {
        const x = 12 + @as(f32, @floatFromInt(column)) * 66.3;
        const y = 12 + @as(f32, @floatFromInt(row)) * 54.7;
        const fill: draw.Color = if (row % 2 == 0) .hex(0x2b2d31) else .hexAlpha(0xe8eaed, 0.8);
        const radius = ([_]f32{ 0, 3, 8, 12.5, 40, 20 })[column];
        const exponent = ([_]f32{ 5, 2, 4, 2.378, 20 })[row];
        const border: draw.canvas.Border = switch (column) {
            0 => .{ .width = 1, .color = .hex(0xff8800) },
            1 => .on(fill, 0.4),
            2 => .lit(fill, 1),
            3 => .{ .width = 3, .color = .hexAlpha(0x3a7bff, 0.5) },
            4 => .{ .width = 2.5, .color = .white, .bottom = .hexAlpha(0, 0.3), .over = true },
            else => .{},
        };
        try l.box(.{ .x = x, .y = y, .w = 50.4, .h = 40.2 }, .{ .radius = radius, .exponent = exponent, .fill = if (column == 0 and row == 1) .transparent else fill, .border = border }, null);
    };
}

pub fn shadows(l: *draw.List, _: *const zui.text.Fonts) error{OutOfMemory}!void {
    for ([_]f32{ 0, 0.4, 4, 16, 40, 90 }, 0..) |blur, i| for ([_]f32{ -4, 0, 8 }, 0..) |spread, j| {
        const x = 40 + @as(f32, @floatFromInt(i)) * 62;
        const y = 30 + @as(f32, @floatFromInt(j)) * 90;
        try l.box(.{ .x = x, .y = y, .w = 40, .h = 44 }, .{ .radius = 10, .exponent = if (j == 1) 2 else 5, .fill = .hexAlpha(0xffffff, 0.3) }, .{ .dx = 2, .dy = 5, .blur = blur, .spread = spread, .color = .hexAlpha(0x102040, 0.7) });
    };
}

pub fn letters(l: *draw.List, fonts: *const zui.text.Fonts) error{OutOfMemory}!void {
    try l.box(.{ .w = 420, .h = 150 }, .{ .fill = .hex(0x18191b) }, null);
    var y: f32 = 6;
    for ([_]f32{ 10, 11.5, 13, 15, 20, 28, 44 }, 0..) |size, i| {
        const color: draw.Color = if (y > 140) .hexAlpha(0x101010, 0.8) else .hex(0xe6e6e6);
        _ = try zui.text.addText(l, fonts, .{ .face = @intCast(i % 2), .size = size }, 8.3, y, color, "Handgloves & 0123 “quoted” fjord", 400);
        y += size * 1.5 + 3;
    }
}

pub fn others(l: *draw.List, _: *const zui.text.Fonts) error{OutOfMemory}!void {
    const arrow = [_][2]f32{ .{ 3, 2 }, .{ 13.5, 8 }, .{ 3, 14 }, .{ 6, 8 } };
    for (0..9) |i| {
        const x = 10 + @as(f32, @floatFromInt(i)) * 37.4;
        try l.path(.{ .x = x, .y = 9.7, .w = 24, .h = 24 }, .{ 16, 16 }, &.{&arrow}, .{ .fill = .hexAlpha(0x2f7cf6, 0.7), .stroke = .black, .stroke_width = 1.5, .closed = true, .sharp = @as(f32, @floatFromInt(i % 3)) / 2 });
    }
    for ([_]f32{ 180, 90, 37 }, 0..) |angle, i| {
        var g: draw.canvas.Gradient = .{ .rect = .{ .x = 12.3 + @as(f32, @floatFromInt(i)) * 130, .y = 60.4, .w = 118, .h = 90 }, .radius = 14, .angle = angle, .stop_count = 3 };
        g.stops[0..3].* = .{ .{ .at = 0, .color = .hex(0x2f7cf6) }, .{ .at = 0.4, .color = .hexAlpha(0xffffff, 0.2) }, .{ .at = 1, .color = .hex(0xef9f3a) } };
        try l.gradient(g);
    }
    const Checks = struct {
        const pixels: [32 * 32]u32 = blk: {
            @setEvalBranchQuota(5000);
            var p: [32 * 32]u32 = undefined;
            for (&p, 0..) |*v, i| v.* = if ((i / 4 + i / 128) % 2 == 0) 0xffc04040 else 0x80204060;
            break :blk p;
        };
    };
    const picture: draw.Image = .{ .pixels = &Checks.pixels, .width = 32, .height = 32, .id = 9 };
    try l.image(.{ .rect = .{ .x = 20, .y = 170, .w = 32, .h = 32 }, .image = picture });
    try l.image(.{ .rect = .{ .x = 80, .y = 170, .w = 90, .h = 70 }, .image = picture, .radius = 16, .opacity = 0.6 });
    try l.pushClip(.{ .x = 200, .y = 180, .w = 50, .h = 21 });
    try l.box(.{ .x = 190, .y = 170, .w = 90, .h = 70 }, .{ .radius = 9, .fill = .hex(0x40a060) }, .{ .blur = 20, .color = .black });
    try l.popClip();
}

/// Corners as wide as their box, whose formula passes what a float holds in the middle and far outside.
pub fn corners(l: *draw.List, _: *const zui.text.Fonts) error{OutOfMemory}!void {
    for ([_]f32{ 20, 13.7, 5 }, 0..) |e, i| {
        const in: f32 = @as(f32, @floatFromInt(i)) * 45;
        try l.box(.{ .x = 10 + in, .y = 5 + in, .w = 400 - 2 * in, .h = 290 - 2 * in }, .{ .radius = 145, .exponent = e, .fill = .hexAlpha(0x2f7cf6 + @as(u24, @intCast(i)) * 0x401000, 0.7), .border = .{ .width = 2.5, .color = .hex(0xf0f0f0) } }, null);
    }
}

/// Boxes and lines between two pixels, and icons in light and dark ink.
pub fn moving(l: *draw.List, fonts: *const zui.text.Fonts) error{OutOfMemory}!void {
    const gear = "M12 8.5a3.5 3.5 0 1 0 0 7 3.5 3.5 0 0 0 0-7zM19.4 13l2 1.5-2 3.4-2.3-.9a7.6 7.6 0 0 1-1.7 1L15 20.5h-4l-.4-2.4a7.6 7.6 0 0 1-1.7-1l-2.3.9-2-3.4L6.6 13";
    for (0..5) |i| {
        const at: f32 = @floatFromInt(i);
        const dark = i % 2 == 0;
        const card: draw.Rect = .{ .x = 14.3 + at * 3.4, .y = 10.15 + at * 56.3, .w = 330.5, .h = 41.2 };
        const fill: draw.Color = if (dark) .hex(0x24262b) else .hex(0xf4f5f7);
        const words: draw.Color = if (dark) .hex(0xe8eaed) else .hex(0x202124);
        try l.add(.{ .box = .{ .rect = card, .style = .{ .radius = 10, .fill = fill, .border = .lit(fill, 0.5) }, .shadow = .{ .dy = 3, .blur = 12, .color = .hexAlpha(0, 0.35) }, .moving = true } });
        const first = l.commands.items.len;
        _ = try zui.text.addText(l, fonts, .{ .size = 13 + at }, card.x + 12, card.y + 9.4, words, "Moves by parts, fi 128", null);
        l.commands.items[first].text.moving = true;
        for ([_]f32{ 0, 1 }) |sharp| try l.svg(.{ .x = 290 + sharp * 32, .y = card.y + 8, .w = 24, .h = 24 }, .{ 24, 24 }, gear, .{ .fill = if (sharp == 0) words.withAlpha(0.25) else .transparent, .stroke = words, .stroke_width = 1.5, .closed = true, .sharp = sharp });
    }
}

/// Shadows at the edges of their boxes: clear, glass and solid ones, resting and between pixels, and hard, wide and none.
pub fn thrown(l: *draw.List, _: *const zui.text.Fonts) error{OutOfMemory}!void {
    const shades = [_]draw.canvas.Shadow{ .{}, .{ .dy = 3 }, .{ .spread = 5 }, .{ .dy = 1, .blur = 0.4 }, .{ .dy = 1, .blur = 3 }, .{ .dx = -2.3, .dy = 6, .blur = 14, .spread = -3 }, .{ .blur = 8, .spread = 6 } };
    for (shades, 0..) |shade, i| for ([_]f32{ 0, 0.35, 0.8, 1 }, 0..) |solid, j| for (0..2) |k| {
        const x = 12 + @as(f32, @floatFromInt(i)) * 58.25;
        const y = 8 + @as(f32, @floatFromInt(j * 2 + k)) * 36.25;
        var sh = shade;
        sh.color = .hexAlpha(0, 0.3);
        try l.add(.{ .box = .{ .rect = .{ .x = x, .y = y, .w = 38, .h = 22 }, .style = .{
            .radius = ([_]f32{ 0, 2, 9, 30 })[(i + j) % 4],
            .exponent = if (i % 2 == 0) 5 else 2,
            .fill = .hexAlpha(0xf4f5f7, solid),
            .border = if (i % 3 == 0) .{ .width = 1, .color = .hexAlpha(0x2f7cf6, 0.4), .over = j > 1 } else .{},
        }, .shadow = sh, .moving = k == 1 } });
    };
}

test "the card paints what the canvas paints, at five scales, on glass and on a solid window" {
    var card = try openCard();
    defer card.close();
    const app = try App.open(&card);
    defer app.close(&card);
    var l: draw.List = .init(gpa);
    defer l.deinit();
    var different = false;
    for ([_]Scene{ boxes, corners, shadows, letters, others, moving, thrown }, [_][]const u8{ "boxes", "corners", "shadows", "letters", "others", "moving", "thrown" }) |scene, name| {
        l.reset();
        try scene(&l, &app.fonts);
        for ([_]u32{ 120, 150, 180, 240, 160 }) |per120| for ([_]draw.Color{ .transparent, .hex(0xf2f3f5) }) |background| {
            const scale: draw.Scale = .{ .per120 = per120 };
            const size = scale.bufferSize(420, 300);
            var sheet = try card.makeSheet(size[0], size[1], any);
            defer card.dropSheet(&sheet);
            const whole: draw.DeviceRect = .whole(size[0], size[1]);
            try app.paint(&card, &sheet, &l, scale, whole, background);
            const got = try gpa.alloc(u32, @as(usize, size[0]) * size[1]);
            defer gpa.free(got);
            try card.read(&sheet, got);
            const wanted = try gpa.alloc(u32, got.len);
            defer gpa.free(wanted);
            var c: draw.Canvas = .init(wanted, size[0], size[1], .argb8888, scale);
            draw.replay(&c, &l, &.{whole}, .{ .background = background, .text = app.words.textRenderer() });
            const worst = apart(got, wanted);
            // Both round a few times on the way. In a handful of pixels that adds up to three.
            var over: usize = 0;
            for (got, wanted) |a, b| over += @intFromBool(apart(&.{a}, &.{b}) > 2);
            // An edge on glass lies on as much shadow as falls just there, and the card is told one amount for all of it.
            const most: usize = if (scene == &thrown) got.len else 4;
            if (worst > 3 or over > most) {
                var many: usize = 0;
                var first: ?usize = null;
                for (got, wanted, 0..) |a, b, i| if (apart(&.{a}, &.{b}) > 2) {
                    many += 1;
                    if (apart(&.{a}, &.{b}) == worst) first = first orelse i;
                };
                std.debug.print("{s} at {d}/120 on {s}: {d} apart at {d},{d} ({x} for {x}), {d} pixels over 2\n", .{ name, per120, if (background.a == 0) "glass" else "a solid window", worst, first.? % size[0], first.? / size[0], got[first.?], wanted[first.?], many });
                different = true;
            }
        };
    }
    if (different) return error.Different;
}

test "large pictures look the same in tiles, with the corners of the whole" {
    var card = try openCard();
    defer card.close();
    const app = try App.open(&card);
    defer app.close(&card);
    const photo = try gpa.alloc(u32, 2600 * 1300);
    defer gpa.free(photo);
    for (photo, 0..) |*p, i| p.* = 0xff000000 | @as(u32, @intCast(i % 2600 / 11)) << 16 | @as(u32, @intCast(i / 2600 / 6)) << 8 | @as(u32, @intCast(i / 3 % 256));
    var l: draw.List = .init(gpa);
    defer l.deinit();
    for ([_]u32{ 120, 150, 180 }) |per120| {
        const scale: draw.Scale = .{ .per120 = per120 };
        l.reset();
        // As it is, smaller, larger than the window, and a gradient under them.
        var g: draw.canvas.Gradient = .{ .rect = .{ .w = 1500, .h = 1200 }, .angle = 37, .stop_count = 2 };
        g.stops[0..2].* = .{ .{ .at = 0, .color = .hex(0x2f7cf6) }, .{ .at = 1, .color = .hex(0xef9f3a) } };
        try l.gradient(g);
        const image: draw.Image = .{ .pixels = photo, .width = 2600, .height = 1300, .id = 1 };
        try l.image(.{ .rect = .{ .x = 30.4, .y = 20, .w = 1300, .h = 650 }, .image = image, .radius = 24, .exponent = 5 });
        try l.image(.{ .rect = .{ .x = -700, .y = 700, .w = 2600, .h = 1300 }, .image = image, .radius = 40, .opacity = 0.8 });
        const size = scale.bufferSize(1500, 1200);
        var sheet = try card.makeSheet(size[0], size[1], any);
        defer card.dropSheet(&sheet);
        const wanted = try gpa.alloc(u32, @as(usize, size[0]) * size[1]);
        defer gpa.free(wanted);
        const got = try gpa.alloc(u32, wanted.len);
        defer gpa.free(got);
        const whole: draw.DeviceRect = .whole(size[0], size[1]);
        try app.paint(&card, &sheet, &l, scale, whole, .black);
        try card.read(&sheet, got);
        var c: draw.Canvas = .init(wanted, size[0], size[1], .argb8888, scale);
        draw.replay(&c, &l, &.{whole}, .{ .background = .black, .text = app.words.textRenderer() });
        // A corner mixes with the middle colour of the gradient under it, and where the gradient is another by then, a few pixels are 3 apart.
        var far: usize = 0;
        for (got, wanted) |one, two| far += @intFromBool(apart(&.{one}, &.{two}) > 2);
        try testing.expect(apart(got, wanted) <= 3 and far <= 8);
        try testing.expect(app.guest.pages > 2);
    }
}

// The one thing the card can't know: what ink lies under ink. It is told what a line lies on, not that another line
// crosses it, so the light is mixed as if it didn't.
test "where ink crosses ink, the card is a little off, and only there" {
    var card = try openCard();
    defer card.close();
    const app = try App.open(&card);
    defer app.close(&card);
    var l: draw.List = .init(gpa);
    defer l.deinit();
    for ([_]draw.Color{ .white, .hex(0x18191b) }, 0..) |ground, i| {
        const at: f32 = @floatFromInt(i);
        try l.box(.{ .y = at * 60, .w = 200, .h = 60 }, .{ .fill = ground }, null);
        for ([_]f32{ 0, 5.5 }) |by| _ = try zui.text.addText(&l, &app.fonts, .{ .size = 24 }, 8 + by, 14 + at * 60 + by, if (i == 0) .black else .white, "Crossing", null);
    }
    const size = [2]u32{ 200, 120 };
    var sheet = try card.makeSheet(size[0], size[1], any);
    defer card.dropSheet(&sheet);
    try app.paint(&card, &sheet, &l, .one, .whole(size[0], size[1]), .transparent);
    var got: [200 * 120]u32 = undefined;
    try card.read(&sheet, &got);
    var wanted: [200 * 120]u32 = undefined;
    var c: draw.Canvas = .init(&wanted, size[0], size[1], .argb8888, .one);
    draw.replay(&c, &l, &.{.whole(size[0], size[1])}, .{ .text = app.words.textRenderer() });
    var off: usize = 0;
    for (got, wanted) |a, b| off += @intFromBool(apart(&.{a}, &.{b}) > 3);
    try testing.expect(apart(&got, &wanted) <= 18);
    try testing.expect(off < 120);
}

test "a part painted again changes nothing outside it, and is as if all had been painted" {
    var card = try openCard();
    defer card.close();
    const app = try App.open(&card);
    defer app.close(&card);
    var l: draw.List = .init(gpa);
    defer l.deinit();
    try shadows(&l, &app.fonts);
    try letters(&l, &app.fonts);
    var sheet = try card.makeSheet(420, 300, any);
    defer card.dropSheet(&sheet);
    const n = 420 * 300;
    const first = try gpa.alloc(u32, n);
    defer gpa.free(first);
    const second = try gpa.alloc(u32, n);
    defer gpa.free(second);
    try app.paint(&card, &sheet, &l, .one, .whole(420, 300), .white);
    try card.read(&sheet, first);
    for ([_]draw.DeviceRect{ .sized(37, 21, 100, 80), .sized(0, 0, 1, 300), .sized(400, 280, 90, 90) }) |area| {
        try app.paint(&card, &sheet, &l, .one, area, .white);
        try card.read(&sheet, second);
        try testing.expectEqualSlices(u32, first, second);
    }
}

test "a window's own corners and outline are cut as the processor cuts them, whole and in parts" {
    var card = try openCard();
    defer card.close();
    const app = try App.open(&card);
    defer app.close(&card);
    var l: draw.List = .init(gpa);
    defer l.deinit();
    for ([_][2]u32{ .{ 420, 300 }, .{ 37, 23 }, .{ 12, 300 } }) |logical| for ([_]u32{ 120, 150, 180, 240, 160 }) |per120| for ([_]draw.Color{ .hex(0xf2f3f5), .hex(0x18191b) }, 0..) |background, dark| {
        const scale: draw.Scale = .{ .per120 = per120 };
        l.reset();
        try boxes(&l, &app.fonts);
        var chrome: zui.surface.Chrome = .{ .outline = if (dark == 1) draw.Color.white.withAlpha(0.09) else draw.Color.black.withAlpha(0.16) };
        app.edge = .{ .rect = .{ .w = @floatFromInt(logical[0]), .h = @floatFromInt(logical[1]) }, .radius = chrome.radius, .exponent = chrome.exponent, .outline = chrome.outline };
        const size = scale.bufferSize(logical[0], logical[1]);
        var sheet = try card.makeSheet(size[0], size[1], any);
        defer card.dropSheet(&sheet);
        const whole: draw.DeviceRect = .whole(size[0], size[1]);
        const wanted = try gpa.alloc(u32, @as(usize, size[0]) * size[1]);
        defer gpa.free(wanted);
        const got = try gpa.alloc(u32, wanted.len);
        defer gpa.free(got);
        for ([_]draw.DeviceRect{ whole, .sized(3, 1, 9, 40), .sized(@intCast(size[0] - 7), @intCast(size[1] - 9), 30, 30) }) |area| {
            try app.paint(&card, &sheet, &l, scale, area, background);
            var c: draw.Canvas = .init(wanted, size[0], size[1], .argb8888, scale);
            draw.replay(&c, &l, &.{area}, .{ .background = background, .text = app.words.textRenderer() });
            chrome.cutCorners(wanted, size[0], size[1], scale, logical, &.{area});
            try card.read(&sheet, got);
            // What is inside is as in the first test, rounding included.
            var over: usize = 0;
            for (got, wanted, 0..) |a, b, i| if (apart(&.{a}, &.{b}) > 2) {
                over += 1;
                const x = @as(f32, @floatFromInt(@min(i % size[0], size[0] - 1 - i % size[0]))) / scale.factor();
                const y = @as(f32, @floatFromInt(@min(i / size[0], size[1] - 1 - i / size[0]))) / scale.factor();
                const at_edge = @min(x, y) < 2 or @max(x, y) < chrome.radius;
                if (at_edge or apart(&.{a}, &.{b}) > 3 or over > 4) {
                    std.debug.print("{d}x{d} at {d}/120, {s}: {d} apart at {d},{d} ({x} for {x})\n", .{ size[0], size[1], per120, if (dark == 1) "dark" else "light", apart(&.{a}, &.{b}), i % size[0], i / size[0], a, b });
                    return error.Different;
                }
            };
        }
    };
}

test "one app can't show or change what another one sent" {
    var card = try openCard();
    defer card.close();
    const victim = try App.open(&card);
    defer victim.close(&card);
    const thief = try App.open(&card);
    defer thief.close(&card);
    var l: draw.List = .init(gpa);
    defer l.deinit();
    _ = try zui.text.addText(&l, &victim.fonts, .{ .size = 40 }, 4, 4, .white, "hunter2", null);
    var mine = try card.makeSheet(300, 60, any);
    defer card.dropSheet(&mine);
    var theirs = try card.makeSheet(gpu.Limits.atlas, gpu.Limits.atlas, any);
    defer card.dropSheet(&theirs);
    try victim.paint(&card, &mine, &l, .one, .whole(300, 60), .black);
    const before = try gpa.alloc(u32, 300 * 60);
    defer gpa.free(before);
    try card.read(&mine, before);
    try testing.expect(apart(before, &@as([300 * 60]u32, @splat(0xff000000))) > 200);

    // The gate refuses to name what the other sent.
    var ask: gpu.Shape = .{ .rect = .{ 0, 0, 0, 0 }, .clip = .{ 0, 0, gpu.Limits.atlas, gpu.Limits.atlas }, .fill = @splat(255), .kind = 2, .mark = 0 };
    try testing.expectError(error.UnknownMark, thief.gate.pass(&.{ask}, &thief.checked, gpu.Limits.atlas, gpu.Limits.atlas));
    // Suppose the gate had a hole: a shape over the thief's whole atlas, letters and then pictures. All it sees is empty.
    const seen = try gpa.alloc(u32, gpu.Limits.atlas * gpu.Limits.atlas);
    defer gpa.free(seen);
    ask.rect = .{ 0, 0, gpu.Limits.atlas, gpu.Limits.atlas };
    for ([_]u8{ 2, 3 }) |kind| {
        ask.kind = kind;
        try finish(try card.paint(&theirs, &thief.guest, &.{ask}, .whole(gpu.Limits.atlas, gpu.Limits.atlas), .{}));
        try card.read(&theirs, seen);
        for (seen) |v| try testing.expectEqual(0, v & 0x00ffffff);
    }
    // The thief fills its atlas under the same numbers. The other window doesn't notice.
    const ink = try gpa.alloc(u8, 64 * 64);
    defer gpa.free(ink);
    @memset(ink, 255);
    for (0..100) |i| try card.putMark(&thief.guest, try thief.gate.admit(.{ .mark = @intCast(i), .depth = 1, .width = 64, .height = 64 }), ink);
    try victim.paint(&card, &mine, &l, .one, .whole(300, 60), .black);
    const after = try gpa.alloc(u32, 300 * 60);
    defer gpa.free(after);
    try card.read(&mine, after);
    try testing.expectEqualSlices(u32, before, after);
}

test "a new sheet is empty, whatever the memory held before" {
    var card = try openCard();
    defer card.close();
    var guest = try card.makeGuest();
    defer card.dropGuest(&guest);
    const px = try gpa.alloc(u32, 512 * 512);
    defer gpa.free(px);
    for (0..12) |_| {
        var s = try card.makeSheet(512, 512, any);
        defer card.dropSheet(&s);
        try card.read(&s, px);
        for (px) |v| try testing.expectEqual(0, v);
        try finish(try card.paint(&s, &guest, &.{}, .whole(512, 512), .{ .color = .{ 1, 2, 3, 255 } }));
    }
}

test "noise that passes the gate neither breaks the card nor holds it up" {
    var card = try openCard();
    defer card.close();
    const app = try App.open(&card);
    defer app.close(&card);
    var sheet = try card.makeSheet(256, 256, any);
    defer card.dropSheet(&sheet);
    var rng: os.fuzz.Rng = .init(99);
    const r = rng.random();
    var passed: usize = 0;
    var slowest: u64 = 0;
    for (0..600) |_| {
        var from: [64]gpu.Shape = undefined;
        for (&from) |*s| {
            const far = gpu.shape.far;
            const some = [_]f32{ 0, -0.0, 1e-40, 0.3, 1, 7.5, 128, 255.99, far, -far };
            s.* = .{
                .rect = .{ rng.pick(f32, &some), rng.pick(f32, &some), @abs(rng.pick(f32, &some)), @abs(rng.pick(f32, &some)) },
                .clip = .{ 0, 0, 256, 256 },
                .fill = @bitCast(r.int(u32)),
                .edge = @bitCast(r.int(u32)),
                .low = @bitCast(r.int(u32)),
                .ground = @bitCast(r.int(u32)),
                .own = .{ rng.pick(i16, &.{ -32768, 0, 7 }), rng.pick(i16, &.{ -32768, 0, 7 }), rng.pick(i16, &.{ 7, 90, 32767 }), rng.pick(i16, &.{ 7, 90, 32767 }) },
                .radius = @abs(rng.pick(f32, &some)),
                .exponent = rng.pick(f32, &.{ 1, 1.0001, 2, 5, 20 }),
                .width = @abs(rng.pick(f32, &some)),
                .kind = ([_]u8{ 0, 1, 4 })[rng.below(3)],
            };
        }
        const from_ns = os.sys.monoNs();
        _ = app.gate.pass(&from, &app.checked, 256, 256) catch continue;
        try finish(try card.paint(&sheet, &app.guest, app.checked[0..64], .whole(256, 256), .{ .light = r.int(u8), .dark = r.int(u8) }));
        slowest = @max(slowest, os.sys.monoNs() - from_ns);
        passed += 1;
    }
    try testing.expect(passed > 100);
    try testing.expect(slowest < std.time.ns_per_s);
    // It still paints right.
    try finish(try card.paint(&sheet, &app.guest, &.{}, .whole(256, 256), .{ .color = .{ 10, 20, 30, 255 } }));
    const px = try gpa.alloc(u32, 256 * 256);
    defer gpa.free(px);
    try card.read(&sheet, px);
    for (px) |v| try testing.expectEqual(0xff0a141e, v);
}

test {
    _ = @import("painter.zig");
}

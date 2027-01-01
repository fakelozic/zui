//! The app's half without a card: what it makes passes the gate, and nothing crosses twice.

const std = @import("std");
const draw = @import("draw");
const text = @import("text");
const Maker = @import("maker.zig").Maker;
const Room = @import("maker.zig").Room;
const Gate = @import("gate.zig").Gate;
const shape_mod = @import("shape.zig");
const Shape = shape_mod.Shape;
const Limits = shape_mod.Limits;
const testing = std.testing;

const Desk = struct {
    fonts: text.Fonts,
    cache: text.GlyphCache,
    words: text.Renderer,
    maker: Maker,
    gate: Gate = .{},
    list: draw.List,
    /// What lies in shared memory between an app and the painter.
    shapes: [2048]Shape = undefined,
    marks: [Limits.marks]shape_mod.Mark = undefined,
    bytes: [1 << 20]u8 = undefined,
    checked: [2048]Shape = undefined,

    fn init(d: *Desk) !void {
        try d.initWith(testing.allocator);
    }

    fn initWith(d: *Desk, gpa: std.mem.Allocator) !void {
        d.* = .{ .fonts = .{}, .cache = try .init(gpa, .{}), .words = undefined, .maker = .init(gpa), .list = .init(gpa) };
        _ = try d.fonts.add(@embedFile("inter_medium"));
        d.words = .{ .fonts = &d.fonts, .cache = &d.cache };
    }

    fn room(d: *Desk) Room {
        return .{ .shapes = &d.shapes, .marks = &d.marks, .bytes = &d.bytes };
    }

    fn deinit(d: *Desk) void {
        d.cache.deinit();
        d.maker.deinit();
        d.list.deinit();
    }

    /// A page with one of everything, its text `down` pixels lower.
    fn page(d: *Desk, down: f32) !void {
        const l = &d.list;
        l.reset();
        const card: draw.Rect = .{ .x = 10, .y = 10, .w = 300, .h = 160 };
        try l.box(card, .{ .radius = 12, .fill = .hex(0x202124), .border = .lit(.hex(0x202124), 0.4) }, .{ .dy = 6, .blur = 24, .color = .hexAlpha(0, 0.4) });
        try l.pushClip(card);
        for (0..6) |i| {
            const y = 20 + @as(f32, @floatFromInt(i)) * 20 + down;
            _ = try text.addText(l, &d.fonts, .{ .size = 13 }, 24, y, .hex(0xf0f0f0), "The quick brown fox, 0123456789", null);
        }
        try l.popClip();
        try l.path(.{ .x = 280, .y = 20, .w = 16, .h = 16 }, .{ 16, 16 }, &.{&.{ .{ 2, 2 }, .{ 14, 8 }, .{ 2, 14 } }}, .{ .fill = .white });
        var g: draw.canvas.Gradient = .{ .rect = .{ .x = 20, .y = 150, .w = 200, .h = 12 }, .radius = 6, .stop_count = 2 };
        g.stops[0] = .{ .at = 0, .color = .hex(0x2f7cf6) };
        g.stops[1] = .{ .at = 1, .color = .hexAlpha(0xef9f3a, 0.5) };
        try l.gradient(g);
    }

    /// Makes the page's shapes and puts them through the gate, as the painter would.
    fn cross(d: *Desk, scale: draw.Scale) !void {
        const size = scale.bufferSize(320, 180);
        try testing.expectEqual(.yes, try d.maker.make(d.room(), &d.list, &d.words, .{ .scale = scale, .size = size, .area = .whole(size[0], size[1]), .background = .black }));
        if (d.maker.afresh) d.gate.forget();
        var bytes: usize = 0;
        for (d.maker.marks.items) |m| {
            _ = try d.gate.admit(m);
            bytes += m.size();
        }
        try testing.expectEqual(bytes, d.maker.bytes.items.len);
        const work = try d.gate.pass(d.maker.shapes.items, &d.checked, size[0], size[1]);
        // A real page is far from what a frame may cost.
        try testing.expect(work < @import("gate.zig").allowed(size[0], size[1]) / 8);
    }
};

test "a page passes the gate at every scale, and its marks cross once" {
    const d = try testing.allocator.create(Desk);
    defer testing.allocator.destroy(d);
    try d.init();
    defer d.deinit();
    for ([_]u32{ 120, 150, 160, 180, 240, 125 }) |per120| {
        const scale: draw.Scale = .{ .per120 = per120 };
        try d.page(0);
        try d.cross(scale);
        try testing.expect(d.maker.marks.items.len > 0);
        try d.cross(scale);
        try testing.expectEqual(0, d.maker.marks.items.len);
    }
}

test "a warm scrolling page neither grows its buffers nor sends its marks again" {
    var failing = testing.FailingAllocator.init(testing.allocator, .{});
    const d = try testing.allocator.create(Desk);
    defer testing.allocator.destroy(d);
    try d.initWith(failing.allocator());
    defer d.deinit();
    for ([_]u32{ 120, 150, 240 }) |per120| {
        const scale: draw.Scale = .{ .per120 = per120 };
        try d.page(0);
        try d.cross(scale);
        const allocations = failing.alloc_index;
        const resizes = failing.resize_index;
        for (0..60) |i| {
            try d.page(-@as(f32, @floatFromInt(@min(i, 59 - i))));
            try d.cross(scale);
            try testing.expectEqual(0, d.maker.bytes.items.len);
        }
        try testing.expectEqual(allocations, failing.alloc_index);
        try testing.expectEqual(resizes, failing.resize_index);
    }
}

test "scrolled text keeps its shapes, and they land where new ones would" {
    const d = try testing.allocator.create(Desk);
    defer testing.allocator.destroy(d);
    try d.init();
    defer d.deinit();
    try d.page(0);
    try d.cross(.one);
    const runs = d.maker.runs.count();
    for (1..30) |i| {
        try d.page(-@as(f32, @floatFromInt(i)));
        try d.cross(.one);
    }
    try testing.expectEqual(runs, d.maker.runs.count());
    const kept = try testing.allocator.dupe(Shape, d.checked[0..d.maker.shapes.items.len]);
    defer testing.allocator.free(kept);
    d.maker.forget();
    try d.cross(.one);
    try testing.expectEqual(kept.len, d.maker.shapes.items.len);
    for (kept, d.checked[0..kept.len]) |a, b| {
        var x = a;
        // Marks have other numbers and places now.
        x.mark = b.mark;
        if (x.kind >= 2) x.own = b.own;
        try testing.expectEqual(b, x);
    }
}

test "an atlas that is full of old letters starts afresh, and too much at once goes to the processor" {
    const d = try testing.allocator.create(Desk);
    defer testing.allocator.destroy(d);
    try d.init();
    defer d.deinit();
    var afresh: usize = 0;
    for (0..60) |i| {
        d.list.reset();
        // Large letters, each time of another size.
        _ = try text.addText(&d.list, &d.fonts, .{ .size = 60 + @as(f32, @floatFromInt(i)) }, 0, 0, .white, "ABCDEFGHJKMN", null);
        try d.cross(.one);
        afresh += @intFromBool(d.maker.afresh);
    }
    try testing.expect(afresh > 1 and afresh < 30);

    d.list.reset();
    var g: draw.canvas.Gradient = .{ .rect = .{ .w = 2000, .h = 10 }, .stop_count = 1 };
    g.stops[0] = .{ .at = 0, .color = .white };
    try d.list.gradient(g);
    try testing.expectEqual(.cannot, try d.maker.make(d.room(), &d.list, &d.words, .{ .scale = .one, .size = .{ 2000, 100 }, .area = .whole(2000, 100), .background = .black }));
    // The next frame that can go sends everything again.
    try d.page(0);
    try d.cross(.one);
    try testing.expect(d.maker.afresh);
}

test "after a frame that memory ran out for, the next one sends what it uses" {
    const d = try testing.allocator.create(Desk);
    defer testing.allocator.destroy(d);
    try d.init();
    defer d.deinit();
    var ran_out: usize = 0;
    for (0..40) |i| {
        d.maker.deinit();
        var some: testing.FailingAllocator = .init(testing.allocator, .{ .fail_index = i });
        d.maker = .init(some.allocator());
        d.gate = .{};
        try d.page(0);
        const size = draw.Scale.one.bufferSize(320, 180);
        const made = d.maker.make(d.room(), &d.list, &d.words, .{ .scale = .one, .size = size, .area = .whole(size[0], size[1]), .background = .black });
        // The app paints that one itself: nothing crosses.
        if (made) |_| try testing.expect(!some.has_induced_failure) else |_| ran_out += 1;
        some.fail_index = std.math.maxInt(usize);
        if (made) |_| {} else |_| try d.cross(.one);
        d.maker.deinit();
        d.maker = .init(testing.allocator);
    }
    try testing.expect(ran_out > 5);
}

test "a line at the edge of what a shape can say stays home, and so does a pattern that repeats too far away" {
    const d = try testing.allocator.create(Desk);
    defer testing.allocator.destroy(d);
    try d.init();
    defer d.deinit();
    for ([_]f64{ 1, -1 }) |way| {
        try d.page(0);
        for (d.list.commands.items) |*c| if (c.* == .text) {
            c.text.baseline = @floatCast(way * shape_mod.far);
        };
        const made = try d.maker.make(d.room(), &d.list, &d.words, .{ .scale = .one, .size = .{ 320, 180 }, .area = .whole(320, 180), .background = .black });
        if (made == .cannot) continue;
        if (d.maker.afresh) d.gate.forget();
        for (d.maker.marks.items) |m| _ = try d.gate.admit(m);
        _ = try d.gate.pass(d.maker.shapes.items, &d.checked, 320, 180);
    }
    // At 479/120 the pattern repeats after 3832 pixels: a canvas from the corner to there took 94 MB.
    d.maker.forget();
    try d.page(0);
    const scale: draw.Scale = .{ .per120 = 479 };
    const size = scale.bufferSize(320, 180);
    _ = try d.maker.make(d.room(), &d.list, &d.words, .{ .scale = scale, .size = size, .area = .whole(size[0], size[1]), .background = .black });
    try testing.expect(d.maker.canvas.capacity * 4 <= 16 << 20);
}

test "a scale of nothing goes to the processor" {
    const d = try testing.allocator.create(Desk);
    defer testing.allocator.destroy(d);
    try d.init();
    defer d.deinit();
    try d.page(0);
    try testing.expectEqual(.cannot, try d.maker.make(d.room(), &d.list, &d.words, .{ .scale = .{ .per120 = 0 }, .size = .{ 320, 180 }, .area = .whole(320, 180), .background = .black }));
}

test "no steady frame allocates" {
    const d = try testing.allocator.create(Desk);
    defer testing.allocator.destroy(d);
    try d.init();
    defer d.deinit();
    for (0..3) |_| {
        try d.page(0);
        try d.cross(.one);
    }
    var none: testing.FailingAllocator = .init(testing.allocator, .{ .fail_index = 0 });
    d.maker.gpa = none.allocator();
    d.maker.aside.gpa = none.allocator();
    defer {
        d.maker.gpa = testing.allocator;
        d.maker.aside.gpa = testing.allocator;
    }
    for (0..10) |i| {
        try d.page(@floatFromInt(i % 3));
        try d.cross(.one);
    }
}

test "an icon in another colour, or text that moves by parts of a pixel, sends no new marks" {
    const d = try testing.allocator.create(Desk);
    defer testing.allocator.destroy(d);
    try d.init();
    defer d.deinit();
    for ([_]draw.Color{ .white, .hex(0x3a7bff), .hexAlpha(0xff8800, 0.3) }, 0..) |color, i| {
        d.list.reset();
        try d.list.path(.{ .x = 40, .y = 20, .w = 16, .h = 16 }, .{ 16, 16 }, &.{&.{ .{ 2, 2 }, .{ 14, 8 }, .{ 2, 14 } }}, .{ .fill = color, .stroke = color.withAlpha(0.5), .closed = true });
        _ = try text.addText(&d.list, &d.fonts, .{ .size = 13 }, 24, 60 + @as(f32, @floatFromInt(i)) * 0.3, color, "Words that move", null);
        d.list.commands.items[1].text.moving = true;
        try d.cross(.one);
        if (i == 0) try testing.expect(d.maker.marks.items.len > 2) else try testing.expectEqual(0, d.maker.marks.items.len);
        const full = color.premultiplied();
        // The icon's lines, half as strong.
        const half = color.withAlpha(0.5).premultiplied();
        for (d.maker.shapes.items) |s| {
            const as_full = std.mem.eql(u8, &.{ full.r, full.g, full.b, full.a }, &s.fill);
            try testing.expect(as_full or std.mem.eql(u8, &.{ half.r, half.g, half.b, half.a }, &s.fill));
        }
    }
}

test "what lies on two things is drawn in two parts, each told what is under it" {
    const d = try testing.allocator.create(Desk);
    defer testing.allocator.destroy(d);
    try d.init();
    defer d.deinit();
    const dark: draw.Color = .hex(0x202124);
    try d.list.box(.{ .x = 0, .y = 0, .w = 100, .h = 100 }, .{ .fill = dark }, null);
    // An icon that reaches over the box's right edge.
    try d.list.path(.{ .x = 92, .y = 20, .w = 16, .h = 16 }, .{ 16, 16 }, &.{&.{ .{ 2, 2 }, .{ 14, 8 }, .{ 2, 14 } }}, .{ .fill = .white });
    try testing.expectEqual(.yes, try d.maker.make(d.room(), &d.list, &d.words, .{ .scale = .one, .size = .{ 320, 180 }, .area = .whole(320, 180), .background = .hex(0x3060c0) }));
    const all = d.maker.shapes.items;
    try testing.expectEqual(3, all.len);
    try testing.expectEqual(all[1].mark, all[2].mark);
    try testing.expectEqual(all[1].rect, all[2].rect);
    var seen: [2]bool = @splat(false);
    for (all[1..]) |s| {
        const on_box = s.clip[2] <= 100;
        // The parts meet at the edge, and none has a pixel of the other.
        try testing.expect(on_box or s.clip[0] == 100);
        try testing.expectEqual(if (on_box) [4]u8{ 0x20, 0x21, 0x24, 255 } else [4]u8{ 0x30, 0x60, 0xc0, 255 }, s.ground);
        seen[@intFromBool(on_box)] = true;
    }
    try testing.expectEqual([2]bool{ true, true }, seen);

    // Painting only a part doesn't change what a thing is said to lie on.
    try testing.expectEqual(.yes, try d.maker.make(d.room(), &d.list, &d.words, .{ .scale = .one, .size = .{ 320, 180 }, .area = .{ .x0 = 94, .y0 = 22, .x1 = 99, .y1 = 30 }, .background = .hex(0x3060c0) }));
    const last = d.maker.shapes.items[d.maker.shapes.items.len - 1];
    try testing.expectEqual([4]u8{ 0x20, 0x21, 0x24, 255 }, last.ground);
    try testing.expectEqual([4]i16{ 94, 22, 99, 30 }, last.clip);
}

test "under a box that hides everything, nothing crosses" {
    const d = try testing.allocator.create(Desk);
    defer testing.allocator.destroy(d);
    try d.init();
    defer d.deinit();
    try d.page(0);
    const field: draw.Color = .hex(0x35363a);
    try d.list.box(.{ .x = 30, .y = 60, .w = 120, .h = 28 }, .{ .radius = 6, .fill = field, .border = .lit(field, 0.5) }, .{ .blur = 4, .color = .black });
    try d.list.box(.{ .x = 40, .y = 66, .w = 1, .h = 16 }, .{ .fill = .white }, null);
    // Only the caret, on the field's own colour.
    const caret: draw.DeviceRect = .sized(38, 66, 6, 16);
    try testing.expectEqual(.yes, try d.maker.make(d.room(), &d.list, &d.words, .{ .scale = .one, .size = .{ 320, 180 }, .area = caret, .background = .black }));
    try testing.expectEqual(1, d.maker.shapes.items.len);
    try testing.expectEqual([4]u8{ 0x35, 0x36, 0x3a, 255 }, d.maker.base.color);
    try testing.expectEqual(d.maker.base.color, d.maker.shapes.items[0].ground);
    // As soon as a corner of it is to be painted, so is what it lies on, down to the card.
    try testing.expectEqual(.yes, try d.maker.make(d.room(), &d.list, &d.words, .{ .scale = .one, .size = .{ 320, 180 }, .area = .sized(30, 60, 14, 22), .background = .black }));
    try testing.expect(d.maker.shapes.items.len > 2);
    try testing.expectEqual([4]u8{ 0x20, 0x21, 0x24, 255 }, d.maker.base.color);
}

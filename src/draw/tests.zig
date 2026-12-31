//! Tests across the draw layer: the damage rules (PLAN.md §4.5, plus paint order), replay against full
//! redraws in both pixel formats, buffer age, steady frames allocating nothing, and the canvas
//! goldens in tests/golden/.

const std = @import("std");
const testing = std.testing;
const color_mod = @import("color.zig");
const geom = @import("geom.zig");
const canvas_mod = @import("canvas.zig");
const list_mod = @import("list.zig");
const damage_mod = @import("damage.zig");
const shift = @import("shift.zig");
const replay_mod = @import("replay.zig");
const golden = @import("golden.zig");

const Color = color_mod.Color;
const Rect = geom.Rect;
const DeviceRect = geom.DeviceRect;
const Scale = geom.Scale;
const Canvas = canvas_mod.Canvas;
const List = list_mod.List;

/// What differs between the frames of the damage tests.
const Variant = struct {
    /// The badge's colour.
    badge: Color = Color.hex(0x3d7eff),
    /// Whether the card is there.
    card: bool = true,
    /// Where the chip is.
    chip_x: f32 = 20,
};

/// A small screen: a background panel, a card with a shadow, a badge, a chip, and an icon path,
/// all inside a clip.
fn scene(l: *List, v: Variant) !void {
    l.reset();
    try l.element(1);
    try l.box(.{ .x = 0, .y = 0, .w = 96, .h = 64 }, .{ .fill = Color.hex(0x202028).withAlpha(0.9) }, null);
    try l.pushClip(.{ .x = 2, .y = 2, .w = 92, .h = 60 });
    if (v.card) {
        try l.element(2);
        try l.box(.{ .x = 8, .y = 8, .w = 40, .h = 24 }, .{
            .radius = 6,
            .fill = Color.hex(0x30303a).withAlpha(0.8),
            .border = .{ .width = 1, .color = Color.white.withAlpha(0.12) },
        }, .{ .dy = 2, .blur = 8, .color = Color.black.withAlpha(0.5) });
    }
    try l.element(3);
    try l.box(.{ .x = 60, .y = 10, .w = 20, .h = 12 }, .{ .radius = 6, .exponent = 2, .fill = v.badge }, null);
    try l.element(4);
    try l.box(.{ .x = v.chip_x, .y = 44, .w = 18, .h = 10 }, .{ .radius = 3, .fill = Color.hex(0xe0e0e0).withAlpha(0.7) }, null);
    try l.element(5);
    try l.path(.{ .x = 70, .y = 36, .w = 16, .h = 16 }, .{ 24, 24 }, &.{&.{ .{ 4, 4 }, .{ 20, 12 }, .{ 4, 20 } }}, .{
        .fill = Color.hex(0xffcc00),
        .stroke = Color.white.withAlpha(0.5),
        .stroke_width = 1.5,
        .closed = true,
    });
    try l.popClip();
}

fn boundsOf(l: *const List, key: u64, scale: Scale) DeviceRect {
    var out: DeviceRect = .{};
    var g = l.groups();
    var clips: list_mod.ClipStack = .init(.whole(1 << 20, 1 << 20));
    while (g.next()) |grp| {
        for (l.commands.items[grp.first..grp.end]) |*cmd| {
            clips.apply(cmd, scale);
            if (grp.key == key) out = out.join(list_mod.paintBounds(cmd, scale).meet(clips.top));
        }
    }
    return out;
}

test "damage: changing one element damages only its paint rect" {
    var l: List = .init(testing.allocator);
    defer l.deinit();
    var d: damage_mod.Damage = .init(testing.allocator);
    defer d.deinit();
    const s: Scale = .{ .per120 = 150 };
    try scene(&l, .{});
    const first = try d.compute(&l, s, 120, 80);
    try testing.expectEqual(@as(u64, 120 * 80), first.area()); // a first frame is whole
    try scene(&l, .{});
    try testing.expect((try d.compute(&l, s, 120, 80)).isEmpty()); // nothing changed
    try scene(&l, .{ .badge = Color.hex(0xff5555) });
    const changed = try d.compute(&l, s, 120, 80);
    try testing.expectEqual(@as(usize, 1), changed.len);
    try testing.expectEqual(boundsOf(&l, 3, s), changed.rects[0]);
}

test "damage: a removed element damages its old rect, shadow included" {
    var l: List = .init(testing.allocator);
    defer l.deinit();
    var d: damage_mod.Damage = .init(testing.allocator);
    defer d.deinit();
    try scene(&l, .{});
    const card = boundsOf(&l, 2, .one);
    // The paint bounds reach past the card's layout rect (8, 8, 48, 32): the shadow spills.
    try testing.expect(card.x0 < 8 and card.y1 > 32);
    _ = try d.compute(&l, .one, 96, 64);
    try scene(&l, .{ .card = false });
    const gone = try d.compute(&l, .one, 96, 64);
    try testing.expectEqual(@as(usize, 1), gone.len);
    try testing.expectEqual(card, gone.rects[0]);
}

test "damage: a moved element damages its old and new rects" {
    var l: List = .init(testing.allocator);
    defer l.deinit();
    var d: damage_mod.Damage = .init(testing.allocator);
    defer d.deinit();
    try scene(&l, .{});
    const before = boundsOf(&l, 4, .one);
    _ = try d.compute(&l, .one, 96, 64);
    try scene(&l, .{ .chip_x = 50 });
    const after = boundsOf(&l, 4, .one);
    const moved = try d.compute(&l, .one, 96, 64);
    try testing.expectEqual(@as(usize, 2), moved.len);
    var saw_before = false;
    var saw_after = false;
    for (moved.items()) |r| {
        saw_before = saw_before or r.eql(before);
        saw_after = saw_after or r.eql(after);
    }
    try testing.expect(saw_before and saw_after);
}

test "damage: a scale change or invalidate damages everything" {
    var l: List = .init(testing.allocator);
    defer l.deinit();
    var d: damage_mod.Damage = .init(testing.allocator);
    defer d.deinit();
    try scene(&l, .{});
    _ = try d.compute(&l, .one, 96, 64);
    try testing.expectEqual(@as(u64, 144 * 96), (try d.compute(&l, .{ .per120 = 180 }, 144, 96)).area());
    d.invalidate();
    try testing.expectEqual(@as(u64, 144 * 96), (try d.compute(&l, .{ .per120 = 180 }, 144, 96)).area());
}

fn replayMatchesFullRedraw(format: canvas_mod.Format) !void {
    const s: Scale = .{ .per120 = 180 };
    const w = 144;
    const h = 96;
    const bg = if (format == .xrgb8888) Color.hex(0x101014) else Color.transparent;
    var a_px: [w * h]u32 = undefined;
    var b_px: [w * h]u32 = undefined;
    var a: Canvas = .init(&a_px, w, h, format, s);
    var b: Canvas = .init(&b_px, w, h, format, s);
    var l: List = .init(testing.allocator);
    defer l.deinit();
    var d: damage_mod.Damage = .init(testing.allocator);
    defer d.deinit();

    try scene(&l, .{});
    _ = try d.compute(&l, s, w, h);
    replay_mod.replayAll(&a, &l, .{ .background = bg });

    for ([_]Variant{ .{ .badge = Color.hex(0xff5555).withAlpha(0.6) }, .{ .card = false }, .{ .chip_x = 44 }, .{} }) |v| {
        try scene(&l, v);
        const dirty = try d.compute(&l, s, w, h);
        try testing.expect(!dirty.isEmpty());
        // Twice: a second replay of the same rectangles must not build anything up.
        replay_mod.replay(&a, &l, dirty.items(), .{ .background = bg });
        replay_mod.replay(&a, &l, dirty.items(), .{ .background = bg });
        replay_mod.replayAll(&b, &l, .{ .background = bg });
        try testing.expectEqualSlices(u32, &b_px, &a_px);
    }
}

test "replay: dirty rects on ARGB, twice, match a full redraw (no alpha build-up)" {
    try replayMatchesFullRedraw(.argb8888);
}

test "replay: dirty rects on XRGB, twice, match a full redraw" {
    try replayMatchesFullRedraw(.xrgb8888);
}

test "replay: two buffers drawn from their buffer age match a full redraw" {
    const s: Scale = .one;
    const w = 96;
    const h = 64;
    var bufs: [2][w * h]u32 = undefined;
    var full: [w * h]u32 = undefined;
    var l: List = .init(testing.allocator);
    defer l.deinit();
    var d: damage_mod.Damage = .init(testing.allocator);
    defer d.deinit();
    var age: damage_mod.BufferAge = .{};
    const frames = [_]Variant{ .{}, .{ .chip_x = 30 }, .{ .chip_x = 40 }, .{ .badge = Color.hex(0x22aa55) }, .{ .card = false }, .{ .chip_x = 12 } };
    for (frames, 0..) |v, n| {
        // snippet: frame
        try scene(&l, v); // build this frame's list: l.reset(), l.element(key), l.box(...)
        const changed = try d.changes(&l, s, w, h); // what changed since the last frame
        age.frame(&changed.todo);
        const i = n % 2; // the buffer the compositor gave back
        const todo = age.take(i, w, h); // what that buffer is missing
        var c: Canvas = .init(&bufs[i], w, h, .argb8888, s);
        if (todo.move) |m| shift.movePixels(&bufs[i], w, m); // what only scrolled
        replay_mod.replay(&c, &l, todo.redraw.items(), .{});
        // end-snippet
        var f: Canvas = .init(&full, w, h, .argb8888, s);
        replay_mod.replayAll(&f, &l, .{});
        try testing.expectEqualSlices(u32, &full, &bufs[i]);
    }
}

test "damage: two unchanged elements that swap paint order damage where they overlap" {
    const w = 64;
    const h = 48;
    var part: [w * h]u32 = undefined;
    var full: [w * h]u32 = undefined;
    var l: List = .init(testing.allocator);
    defer l.deinit();
    var d: damage_mod.Damage = .init(testing.allocator);
    defer d.deinit();
    const red: Rect = .{ .x = 4, .y = 4, .w = 30, .h = 20 };
    const blue: Rect = .{ .x = 20, .y = 12, .w = 30, .h = 20 };
    for ([_]bool{ false, true, true, false }, 0..) |swap, n| {
        l.reset();
        try l.element(if (swap) 2 else 1);
        try l.box(if (swap) blue else red, .{ .fill = if (swap) Color.hex(0x3050ff) else Color.hex(0xff3030) }, null);
        try l.element(if (swap) 1 else 2);
        try l.box(if (swap) red else blue, .{ .fill = if (swap) Color.hex(0xff3030) else Color.hex(0x3050ff) }, null);
        const dirty = try d.compute(&l, .one, w, h);
        if (n == 2) try testing.expect(dirty.isEmpty()); // the same order twice: nothing
        if (n == 1 or n == 3) {
            // Only the overlap: x 20..34, y 12..24.
            try testing.expectEqual(@as(u64, 14 * 12), dirty.area());
        }
        var c: Canvas = .init(&part, w, h, .xrgb8888, .one);
        replay_mod.replay(&c, &l, dirty.items(), .{ .background = Color.hex(0x101010) });
        var f: Canvas = .init(&full, w, h, .xrgb8888, .one);
        replay_mod.replayAll(&f, &l, .{ .background = Color.hex(0x101010) });
        try testing.expectEqualSlices(u32, &full, &part);
    }
}

test "damage: random reorders, changes and removals give a full redraw's pixels" {
    const w = 80;
    const h = 60;
    const count = 12;
    var bufs: [2][w * h]u32 = undefined;
    var full: [w * h]u32 = undefined;
    var l: List = .init(testing.allocator);
    defer l.deinit();
    var d: damage_mod.Damage = .init(testing.allocator);
    defer d.deinit();
    var age: damage_mod.BufferAge = .{};
    var prng: std.Random.DefaultPrng = .init(2026_12_12);
    const r = prng.random();
    const Box = struct { rect: Rect, fill: Color, shown: bool, moving: bool = false, slant: ?f32 = null };
    var boxes: [count]Box = undefined;
    for (&boxes) |*b| b.* = .{
        .rect = .{ .x = r.float(f32) * 60, .y = r.float(f32) * 44, .w = 8 + r.float(f32) * 24, .h = 6 + r.float(f32) * 18 },
        .fill = Color.hex(r.int(u24)).withAlpha(0.4 + r.float(f32) * 0.6),
        .shown = true,
    };
    var order: [count]u8 = undefined;
    for (&order, 0..) |*o, k| o.* = @intCast(k);
    for (0..600) |n| {
        switch (r.uintLessThan(u8, 12)) {
            0...4 => r.shuffle(u8, order[0..r.intRangeAtMost(usize, 2, count)]), // a few swap places
            5 => { // one moves to the top
                const k = r.uintLessThan(usize, count);
                const top = order[k];
                std.mem.copyForwards(u8, order[k .. count - 1], order[k + 1 ..]);
                order[count - 1] = top;
            },
            6 => boxes[r.uintLessThan(usize, count)].fill = Color.hex(r.int(u24)),
            7 => boxes[r.uintLessThan(usize, count)].rect.x = r.float(f32) * 60,
            8 => boxes[r.uintLessThan(usize, count)].shown = r.boolean(),
            else => { // it glides, or stops; or it is a gradient now
                const b = &boxes[r.uintLessThan(usize, count)];
                b.moving = !b.moving;
                b.rect.y += r.float(f32) - 0.5;
                if (r.uintLessThan(u8, 3) == 0) b.slant = r.float(f32) * 360;
            },
        }
        l.reset();
        for (order) |k| if (boxes[k].shown) {
            try l.element(k + 1);
            const b = &boxes[k];
            if (b.slant) |angle| {
                var g: canvas_mod.Gradient = .{ .rect = b.rect, .radius = 3, .angle = angle, .stop_count = 2 };
                g.stops[0] = .{ .at = 0, .color = b.fill };
                g.stops[1] = .{ .at = 1, .color = Color.hex(0x203040).withAlpha(0.8) };
                try l.gradient(g);
                continue;
            }
            try l.box(b.rect, .{ .radius = 3, .fill = b.fill }, if (k % 3 == 0) .{ .dy = 1, .blur = 4, .color = Color.black.withAlpha(0.5) } else null);
            l.commands.items[l.commands.items.len - 1].box.moving = b.moving;
        };
        const changed = try d.compute(&l, .one, w, h);
        age.frame(&.{ .redraw = changed });
        const i = n % 2;
        const todo = age.take(i, w, h);
        var c: Canvas = .init(&bufs[i], w, h, .argb8888, .one);
        replay_mod.replay(&c, &l, todo.redraw.items(), .{});
        var f: Canvas = .init(&full, w, h, .argb8888, .one);
        replay_mod.replayAll(&f, &l, .{});
        try testing.expectEqualSlices(u32, &full, &bufs[i]);
    }
}

/// Four boxes whose keys start at `first`.
fn manyBoxes(l: *List, first: u64) !void {
    l.reset();
    for (0..4) |i| {
        try l.element(first + i);
        try l.box(.{ .x = @floatFromInt(i * 20), .y = 4, .w = 12, .h = 12 }, .{ .fill = Color.white }, null);
    }
}

test "damage: after a frame that ran out of memory, the next one is whole" {
    var failing: std.testing.FailingAllocator = .init(testing.allocator, .{});
    var l: List = .init(testing.allocator);
    defer l.deinit();
    var d: damage_mod.Damage = .init(failing.allocator());
    defer d.deinit();
    // Two frames with nothing in common but their number of elements: both fingerprint lists
    // have their memory, the paint-order check has needed none.
    for ([_]u64{ 1, 100 }) |first| {
        try manyBoxes(&l, first);
        _ = try d.compute(&l, .one, 96, 64);
    }
    failing.fail_index = failing.alloc_index;
    try manyBoxes(&l, 100);
    try testing.expectError(error.OutOfMemory, d.compute(&l, .one, 96, 64));
    failing.fail_index = std.math.maxInt(usize);
    try testing.expectEqual(@as(u64, 96 * 64), (try d.compute(&l, .one, 96, 64)).area());
    try testing.expect((try d.compute(&l, .one, 96, 64)).isEmpty());
}

test "steady frames allocate nothing" {
    var counting: std.testing.FailingAllocator = .init(testing.allocator, .{});
    const gpa = counting.allocator();
    var l: List = .init(gpa);
    defer l.deinit();
    var d: damage_mod.Damage = .init(gpa);
    defer d.deinit();
    var px: [96 * 64]u32 = undefined;
    var c: Canvas = .init(&px, 96, 64, .argb8888, .one);
    var at_ten: usize = 0;
    for (0..21) |frame| {
        if (frame == 10) at_ten = counting.allocations;
        // The chip moves every frame, like a clock ticking: damage and replay every time.
        try scene(&l, .{ .chip_x = 10 + @as(f32, @floatFromInt(frame % 5)) * 4 });
        const dirty = try d.compute(&l, .one, 96, 64);
        replay_mod.replay(&c, &l, dirty.items(), .{});
    }
    try testing.expect(at_ten > 0);
    try testing.expectEqual(at_ten, counting.allocations);
}

/// One thing in a scrolled list of the test below.
const Item = struct {
    kind: enum { plain, card, shaded, icon, picture, words, blend, dots, dot },
    x: f32,
    y: f32,
    w: f32,
    h: f32,
    color: Color,
};

/// Draws a run as stripes that depend on where it is to the part of a pixel, like glyphs.
fn stripes(_: *anyopaque, c: *Canvas, run: *const list_mod.Text, words: []const u8) void {
    const y = c.scale.snap(run.baseline);
    for (words, 0..) |b, i| {
        const x = run.x + @as(f32, @floatFromInt(i)) * run.size;
        const top = c.scale.fromDevice(geom.toInt(y)) - run.size * (0.4 + @as(f32, @floatFromInt(b % 8)) / 16);
        c.box(.{ .x = x, .y = top, .w = run.size * 0.7, .h = c.scale.fromDevice(geom.toInt(y)) - top }, .{ .fill = run.color });
    }
}

test "scrolling: moving what moved and drawing the rest gives a full redraw's pixels" {
    // Two lists that scroll by any amount under and over things that stand still, on 3 buffers of
    // which any may be next, with frames that are never shown and a frame painted over the edges.
    var picture: [16 * 12]u32 = undefined;
    for (&picture, 0..) |*q, i| q.* = 0xff000000 | @as(u32, @truncate(i *% 2654435761));
    var ctx: u8 = 0;
    const options: replay_mod.Options = .{ .text = .{ .ctx = &ctx, .drawRun = stripes } };
    var moved: usize = 0;
    for ([_]u32{ 120, 150, 180, 240 }, 0..) |per, round| {
        const s: Scale = .{ .per120 = per };
        const size = s.bufferSize(100, 80);
        const w: usize = size[0];
        const h: usize = size[1];
        const memory = try testing.allocator.alloc(u32, w * h * 4);
        defer testing.allocator.free(memory);
        @memset(memory, 0);
        const full = memory[w * h * 3 ..];
        var l: List = .init(testing.allocator);
        defer l.deinit();
        var d: damage_mod.Damage = .init(testing.allocator);
        defer d.deinit();
        d.least_move = 0;
        var age: damage_mod.BufferAge = .{};
        var prng: std.Random.DefaultPrng = .init(2026_12_23 + round);
        const r = prng.random();
        var items: [40]Item = undefined;
        for (&items) |*it| it.* = randomItem(r);
        const edges: shift.Edges = if (round % 2 == 0) .{ .corner = 9, .line = 2 } else .{};
        // Round once, square once: its curves would have the window's corners drawn again.
        const panel: canvas_mod.BoxStyle = if (round < 2) .{ .fill = Color.hex(0x202028) } else .{ .radius = 6, .fill = Color.hex(0x202028).withAlpha(0.8), .border = .{ .width = 1, .color = Color.white.withAlpha(0.2) } };
        var at: [2]f32 = .{ 0, 0 };
        var hover: usize = 0;
        for (0..400) |_| {
            switch (r.uintLessThan(u8, 10)) {
                0 => items[r.uintLessThan(usize, items.len)] = randomItem(r), // one changes
                1 => hover = r.uintLessThan(usize, items.len),
                2 => at[1] = r.float(f32) * 200,
                3 => at[0] += (r.float(f32) - 0.5) * 6,
                4 => std.mem.swap(Item, &items[r.uintLessThan(usize, 14)], &items[r.uintLessThan(usize, 14)]),
                else => {},
            }
            at[0] += s.fromDevice(r.intRangeAtMost(i32, -8, 8));
            l.reset();
            try l.element(1);
            try l.box(.{ .x = 0, .y = 0, .w = 100, .h = 80 }, panel, null);
            for (at, [_]Rect{ .{ .x = 1, .y = 2, .w = 67, .h = 73 }, .{ .x = 72, .y = 9, .w = 28, .h = 71 } }, 0..) |offset, area, k| {
                try l.pushClip(area);
                for (items[k * 20 ..][0..14], 0..) |it, i| {
                    try l.element(100 + k * 100 + i);
                    if (k * 20 + i == hover) try l.box(.{ .x = area.x, .y = area.y + it.y - offset, .w = area.w, .h = it.h }, .{ .radius = 3, .fill = Color.white.withAlpha(0.1) }, null);
                    try drawItem(&l, it, area.x, area.y - offset, &picture);
                }
                try l.element(90 + k);
                try l.box(.{ .x = area.right() - 4, .y = area.y + @mod(offset, 40), .w = 3, .h = 20 }, .{ .radius = 1.5, .fill = Color.white.withAlpha(0.4) }, null);
                try l.popClip();
            }
            try l.element(2);
            try l.box(.{ .x = 8, .y = 60, .w = 14, .h = 8 }, .{ .radius = 3, .fill = Color.hex(0x4060a0).withAlpha(0.7) }, .{ .dy = 1, .blur = 2, .color = Color.black.withAlpha(0.5) });

            var changed = (try d.changes(&l, s, w, h)).todo;
            if (changed.move != null) moved += 1;
            changed.stands(edges, w, h);
            age.frame(&changed);
            if (r.uintLessThan(u8, 4) == 0) continue;
            const i = r.uintLessThan(usize, 3);
            const buf = memory[w * h * i ..][0 .. w * h];
            const todo = age.take(i, w, h);
            if (todo.move) |m| shift.movePixels(buf, w, m);
            var c: Canvas = .init(buf, w, h, .argb8888, s);
            replay_mod.replay(&c, &l, todo.redraw.items(), options);
            paintEdges(buf, w, h, edges, todo.redraw.items());
            var f: Canvas = .init(full, w, h, .argb8888, s);
            replay_mod.replayAll(&f, &l, options);
            paintEdges(full, w, h, edges, &.{.whole(w, h)});
            for (full, buf, 0..) |want, got, n| if (want != got) {
                std.debug.print("scale {d}: pixel ({d}, {d}) is {x:0>8}, not {x:0>8}\n", .{ per, n % w, n / w, got, want });
                return error.WrongPixel;
            };
        }
    }
    // Else it proves nothing.
    if (moved < 400) std.debug.print("only {d} frames moved\n", .{moved});
    try testing.expect(moved >= 400);
}

fn randomItem(r: std.Random) Item {
    return .{
        .kind = switch (r.uintLessThan(u8, 6)) {
            0, 1 => r.enumValue(@FieldType(Item, "kind")),
            2 => .icon,
            else => .words,
        },
        .x = r.float(f32) * 30,
        .y = r.float(f32) * 260 - 60,
        .w = 8 + r.float(f32) * 40,
        .h = 4 + r.float(f32) * 12,
        .color = Color.hex(r.int(u24)).withAlpha(0.3 + r.float(f32) * 0.7),
    };
}

fn drawItem(l: *List, it: Item, x: f32, y: f32, picture: []const u32) !void {
    const rect: Rect = .{ .x = x + it.x, .y = y + it.y, .w = it.w, .h = it.h };
    switch (it.kind) {
        .plain => try l.box(rect, .{ .fill = it.color }, null),
        .card => try l.box(rect, .{ .radius = 4, .fill = it.color, .border = .{ .width = 1, .color = Color.white.withAlpha(0.3), .bottom = if (it.color.r > 0.5) .black else null, .over = it.color.g > 0.5 } }, null),
        .shaded => try l.box(rect, .{ .radius = 3, .fill = it.color }, .{ .dy = 1, .blur = 5, .color = Color.black.withAlpha(0.6) }),
        .icon => try l.path(rect, .{ 24, 24 }, &.{&.{ .{ 4, 4 }, .{ 20, 12 }, .{ 4, 20 } }}, .{ .fill = it.color, .stroke = Color.white.withAlpha(0.5), .stroke_width = 1.5, .closed = true, .sharp = if (it.color.r > 0.5) 1 else 0 }),
        .picture => try l.image(.{ .rect = rect, .radius = 3, .image = .{ .pixels = picture, .width = 16, .height = 12 } }),
        .words => try l.text(.{ .bounds = rect.inset(-1), .x = rect.x, .baseline = rect.bottom() - 1, .face = 0, .size = 5, .color = it.color }, "scrolled"),
        .blend => {
            var g: canvas_mod.Gradient = .{ .rect = rect, .radius = 3, .angle = 30, .stop_count = 2 };
            g.stops[0] = .{ .at = 0, .color = it.color };
            g.stops[1] = .{ .at = 1, .color = Color.hex(0x203040).withAlpha(0.8) };
            try l.gradient(g);
        },
        .dot => try l.circle(rect.x, rect.y, it.h / 2, it.color),
        .dots => try l.dithered(rect, .{ .wipe = .{ .t = 0.4, .under = it.color, .edge = Color.white } }),
    }
}

/// As a window's frame does: the corners cleared, a faint line along the sides.
fn paintEdges(pixels: []u32, w: usize, h: usize, e: shift.Edges, redraw: []const DeviceRect) void {
    const k: usize = @intCast(e.corner);
    const line: usize = @intCast(e.line);
    for (redraw) |part| {
        const q = part.meet(.whole(w, h));
        for (@intCast(q.y0)..@intCast(q.y1)) |y| for (@intCast(q.x0)..@intCast(q.x1)) |x| {
            const in_x = @min(x, w - 1 - x);
            const in_y = @min(y, h - 1 - y);
            const p = &pixels[y * w + x];
            if (in_x < k and in_y < k and in_x + in_y < k) p.* = 0 else if (in_x < line or in_y < line) p.* = p.* / 2 & 0x7f7f7f7f;
        };
    }
}

test "scrolling: rows that look alike, each full of dots, leave few rectangles and one area" {
    // The mark on the row under the pointer stands still, and rows scroll past below it. Taken for
    // the mark of another row, it would have every dot of the rows between drawn on its own.
    var l: List = .init(testing.allocator);
    defer l.deinit();
    var d: damage_mod.Damage = .init(testing.allocator);
    defer d.deinit();
    const area: Rect = .{ .x = 0, .y = 50, .w = 600, .h = 447 };
    var both: shift.Todo = .{};
    for ([_]f32{ 0, 40, 47, 7, 87 }, 0..) |offset, frame| {
        l.reset();
        try l.element(1);
        try l.box(.{ .x = 0, .y = 0, .w = 600, .h = 500 }, .{ .fill = Color.hex(0x202028) }, null);
        try l.pushClip(area);
        for (0..40) |row| {
            const y = area.y + @as(f32, @floatFromInt(row)) * 20 - offset;
            try l.element(10 + row);
            if (y <= 300 and 300 < y + 20) try l.box(.{ .x = 0, .y = y, .w = 600, .h = 20 }, .{ .fill = Color.white.withAlpha(0.1) }, null);
            // Its name, which no other row has.
            try l.box(.{ .x = 8, .y = y + 4, .w = 180, .h = 12 }, .{ .fill = Color.hex(@intCast(0x406000 + row)) }, null);
            for (0..60) |i| try l.box(.{ .x = 200 + @as(f32, @floatFromInt(i % 20)) * 4, .y = y + 4 + @as(f32, @floatFromInt(i / 20)) * 4, .w = 2, .h = 2 }, .{ .fill = Color.hex(0x4060a0) }, null);
        }
        try l.popClip();
        const c = try d.changes(&l, .one, 600, 500);
        if (frame == 0) continue;
        try testing.expectEqual(DeviceRect{ .x0 = 0, .y0 = 50, .x1 = 600, .y1 = 497 }, c.todo.move.?.area);
        try testing.expect(c.todo.redraw.len <= 4);
        try testing.expect(c.todo.redraw.area() < 600 * 160);
        if (frame > 2) continue;
        both.then(&c.todo);
        try testing.expectEqual(@as(i32, if (frame == 1) -40 else -47), both.move.?.dy);
    }
}

test "blur region: the list's glass shape as region rectangles" {
    var l: List = .init(testing.allocator);
    defer l.deinit();
    try l.blurRegion(.{ .rect = .{ .x = 0, .y = 0, .w = 108, .h = 42 }, .radius = 9, .exponent = 2 });
    var out: [64]DeviceRect = undefined;
    const rows = try replay_mod.blurRegion(&l, &out);
    try testing.expect(rows.len > 2);
    try testing.expectEqual(@as(i32, 0), rows[0].y0);
    try testing.expectEqual(@as(i32, 42), rows[rows.len - 1].y1);
}

test "blur region: clips cut the shape, and a list with too little room says so" {
    var l: List = .init(testing.allocator);
    defer l.deinit();
    var out: [64]DeviceRect = undefined;
    // A clip inside a square panel: only what shows of it, 20 × 12 and not 80 × 40.
    try l.pushClip(.{ .x = 10, .y = 8, .w = 20, .h = 12 });
    try l.blurRegion(.{ .rect = .{ .w = 80, .h = 40 } });
    try l.popClip();
    try testing.expectEqualSlices(DeviceRect, &.{.sized(10, 8, 20, 12)}, try replay_mod.blurRegion(&l, &out));
    // Nested clips, one of which leaves nothing, then a panel under no clip at all.
    l.reset();
    try l.pushClip(.{ .x = 0, .y = 0, .w = 30, .h = 100 });
    try l.pushClip(.{ .x = 20, .y = 10, .w = 50, .h = 10 });
    try l.blurRegion(.{ .rect = .{ .w = 80, .h = 40 } });
    try l.pushClip(.{ .x = 60, .y = 0, .w = 9, .h = 9 });
    try l.blurRegion(.{ .rect = .{ .w = 80, .h = 40 } });
    try l.popClip();
    try l.popClip();
    try l.popClip();
    try l.blurRegion(.{ .rect = .{ .x = 5, .y = 50, .w = 8, .h = 9 } });
    try testing.expectEqualSlices(DeviceRect, &.{ .sized(20, 10, 10, 10), .sized(5, 50, 8, 9) }, try replay_mod.blurRegion(&l, &out));
    // A clip cuts a round panel's rows; it doesn't make new round corners at the cut.
    l.reset();
    try l.blurRegion(.{ .rect = .{ .w = 40, .h = 40 }, .radius = 20, .exponent = 2 });
    var full: [64]DeviceRect = undefined;
    const whole = try replay_mod.blurRegion(&l, &full);
    l.reset();
    const cut: DeviceRect = .sized(0, 5, 17, 19);
    try l.pushClip(.{ .x = 0, .y = 5, .w = 17, .h = 19 });
    try l.blurRegion(.{ .rect = .{ .w = 40, .h = 40 }, .radius = 20, .exponent = 2 });
    try l.popClip();
    const got = try replay_mod.blurRegion(&l, &out);
    var y: i32 = 0;
    while (y < 40) : (y += 1) {
        var x: i32 = 0;
        while (x < 40) : (x += 1) {
            const at: DeviceRect = .sized(x, y, 1, 1);
            var want = false;
            for (whole) |r| want = want or !r.meet(at).meet(cut).isEmpty();
            var has: usize = 0;
            for (got) |r| has += @intFromBool(!r.meet(at).isEmpty());
            try testing.expectEqual(@as(usize, @intFromBool(want)), has);
        }
    }
    // A circle and a square: as many places as rectangles are enough, one fewer isn't, and
    // nothing goes missing without a word.
    l.reset();
    try l.blurRegion(.{ .rect = .{ .w = 40, .h = 40 }, .radius = 20, .exponent = 2 });
    try l.blurRegion(.{ .rect = .{ .x = 80, .w = 20, .h = 20 } });
    const n = (try replay_mod.blurRegion(&l, &out)).len;
    try testing.expectEqual(n, (try replay_mod.blurRegion(&l, out[0..n])).len);
    for ([_]usize{ 0, 1, n - 1 }) |room| try testing.expectError(error.NoSpaceLeft, replay_mod.blurRegion(&l, out[0..room]));
    // Rows far outside every clip cost nothing: this one is a thousand million rows tall.
    l.reset();
    try l.pushClip(.{ .w = 100, .h = 100 });
    try l.blurRegion(.{ .rect = .{ .x = -10, .y = -5e8, .w = 200, .h = 1e9 }, .radius = 9 });
    try testing.expectEqualSlices(DeviceRect, &.{.sized(0, 0, 100, 100)}, try replay_mod.blurRegion(&l, &out));
}

// ── Goldens ─────────────────────────────────────────────────────────────────────────────────

const golden_scales = [_]struct { Scale, []const u8 }{ .{ .one, "1x" }, .{ .{ .per120 = 180 }, "1.5x" }, .{ .whole(2), "2x" } };

fn renderGolden(comptime name: []const u8, format: canvas_mod.Format, bg: Color, comptime w: u32, comptime h: u32, draw: fn (*List) anyerror!void) !void {
    var l: List = .init(testing.allocator);
    defer l.deinit();
    try draw(&l);
    for (golden_scales) |entry| {
        const s = entry[0];
        const size = s.bufferSize(w, h);
        const px = try testing.allocator.alloc(u32, size[0] * size[1]);
        defer testing.allocator.free(px);
        var c: Canvas = .init(px, size[0], size[1], format, s);
        replay_mod.replayAll(&c, &l, .{ .background = bg });
        var name_buf: [64]u8 = undefined;
        const full = try std.fmt.bufPrint(&name_buf, "{s}-{s}", .{ name, entry[1] });
        try golden.expect(testing.allocator, full, &c);
    }
}

fn drawBoxes(l: *List) !void {
    const fill = Color.hex(0x6a8cff);
    // Top row: square, G2 radius 8, circular radius 8, G2 radius 14, exponent 3, exponent 10.
    const radii = [_]struct { f32, f32 }{ .{ 0, 5 }, .{ 8, 5 }, .{ 8, 2 }, .{ 14, 5 }, .{ 10, 3 }, .{ 10, 10 } };
    for (radii, 0..) |re, i| {
        try l.box(.{ .x = 6 + @as(f32, @floatFromInt(i)) * 25.5, .y = 6, .w = 21, .h = 28 }, .{ .radius = re[0], .exponent = re[1], .fill = fill }, null);
    }
    // Bottom row: borders of 1, 0.5 (hairline) and 2 px, on fills and alone, at an odd x so edges
    // must snap; then a circle and a half-transparent box over another.
    try l.box(.{ .x = 6.4, .y = 42.3, .w = 30, .h = 20 }, .{ .radius = 6, .fill = Color.hex(0x2a2a33), .border = .{ .width = 1, .color = Color.hex(0xb0b8ff) } }, null);
    try l.box(.{ .x = 42.4, .y = 42.3, .w = 30, .h = 20 }, .{ .radius = 6, .border = .{ .width = 0.5, .color = Color.white } }, null);
    try l.box(.{ .x = 78.4, .y = 42.3, .w = 30, .h = 20 }, .{ .radius = 10, .fill = Color.hex(0x44aa77), .border = .{ .width = 2, .color = Color.hex(0xffffff).withAlpha(0.5) } }, null);
    try l.add(.{ .box = .{ .rect = .{ .x = 114, .y = 42, .w = 20, .h = 20 }, .style = .{ .radius = 10, .exponent = 2, .fill = Color.hex(0xff7a59) } } });
    try l.box(.{ .x = 138, .y = 42, .w = 16, .h = 16 }, .{ .radius = 3, .fill = Color.hex(0xffd84a) }, null);
    try l.box(.{ .x = 144, .y = 48, .w = 12, .h = 12 }, .{ .radius = 3, .fill = Color.hex(0x3050ff).withAlpha(0.5) }, null);
    // A 1 px rule across.
    try l.box(.{ .x = 6, .y = 38, .w = 148, .h = 1 }, .{ .fill = Color.white.withAlpha(0.25) }, null);
}

fn drawShadows(l: *List) !void {
    const card = Color.hex(0xffffff);
    try l.box(.{ .x = 12, .y = 12, .w = 40, .h = 30 }, .{ .radius = 8, .fill = card }, .{ .dy = 4, .blur = 12, .color = Color.black.withAlpha(0.35) });
    try l.box(.{ .x = 66, .y = 14, .w = 36, .h = 14 }, .{ .radius = 7, .exponent = 2, .fill = card }, .{ .dy = 1, .blur = 3, .color = Color.black.withAlpha(0.4) });
    try l.box(.{ .x = 66, .y = 40, .w = 36, .h = 20 }, .{ .radius = 4, .fill = card }, .{ .blur = 6, .spread = 3, .color = Color.hex(0x3d7eff).withAlpha(0.5) });
    try l.box(.{ .x = 116, .y = 12, .w = 30, .h = 50 }, .{ .radius = 12, .fill = card, .border = .{ .width = 1, .color = Color.black.withAlpha(0.1) } }, .{ .dx = 3, .dy = 6, .blur = 16, .color = Color.black.withAlpha(0.3) });
    try l.box(.{ .x = 16, .y = 58, .w = 30, .h = 22 }, .{ .fill = card }, .{ .dy = 2, .blur = 0, .color = Color.black.withAlpha(0.3) });
}

/// ryos's prototype glass: the glass colour at .62, a hairline highlight border, the frost sheen
/// (CSS `linear-gradient(160deg, hl .06, hl .015 40%, transparent 65%)`) and a 1 px top highlight.
fn drawGlass(l: *List) !void {
    const rect: Rect = .{ .x = 10, .y = 10, .w = 140, .h = 70 };
    try l.blurRegion(.{ .rect = rect, .radius = 14 });
    try l.box(rect, .{
        .radius = 14,
        .fill = Color.hex(0x16161c).withAlpha(0.62),
        .border = .{ .width = 1, .color = Color.white.withAlpha(0.10) },
    }, .{ .dy = 3, .blur = 10, .color = Color.black.withAlpha(0.35) });
    var g: canvas_mod.Gradient = .{ .rect = rect, .radius = 14, .angle = 160, .stop_count = 3 };
    g.stops[0] = .{ .at = 0, .color = Color.white.withAlpha(0.06) };
    g.stops[1] = .{ .at = 0.4, .color = Color.white.withAlpha(0.015) };
    g.stops[2] = .{ .at = 0.65, .color = Color.white.withAlpha(0) };
    try l.gradient(g);
    try l.box(.{ .x = 24, .y = 11, .w = 112, .h = 1 }, .{ .fill = Color.white.withAlpha(0.06) }, null);
    try l.box(.{ .x = 22, .y = 24, .w = 26, .h = 26 }, .{ .radius = 13, .exponent = 2, .fill = Color.hex(0x7c9cff) }, null);
    try l.box(.{ .x = 56, .y = 26, .w = 80, .h = 8 }, .{ .radius = 4, .fill = Color.white.withAlpha(0.85) }, null);
    try l.box(.{ .x = 56, .y = 40, .w = 56, .h = 6 }, .{ .radius = 3, .fill = Color.white.withAlpha(0.4) }, null);
    try l.box(.{ .x = 22, .y = 60, .w = 114, .h = 10 }, .{ .radius = 5, .fill = Color.white.withAlpha(0.08), .border = .{ .width = 1, .color = Color.white.withAlpha(0.12) } }, null);
    try l.box(.{ .x = 22, .y = 60, .w = 70, .h = 10 }, .{ .radius = 5, .fill = Color.hex(0x7c9cff).withAlpha(0.9) }, null);
}

fn drawIcons(l: *List) !void {
    // tape's "play" triangle and a check mark, as straight-line paths in a 24 × 24 view.
    try l.path(.{ .x = 8, .y = 8, .w = 24, .h = 24 }, .{ 24, 24 }, &.{&.{ .{ 7.5, 5.4 }, .{ 19.6, 12 }, .{ 7.5, 18.6 } }}, .{ .fill = Color.white });
    try l.path(.{ .x = 40, .y = 8, .w = 24, .h = 24 }, .{ 24, 24 }, &.{&.{ .{ 5, 12 }, .{ 10, 17 }, .{ 19, 7 } }}, .{ .stroke = Color.hex(0x66dd99), .stroke_width = 2.6 });
    try l.path(.{ .x = 72, .y = 8, .w = 24, .h = 24 }, .{ 24, 24 }, &.{ &.{ .{ 7, 5 }, .{ 11, 5 }, .{ 11, 19 }, .{ 7, 19 } }, &.{ .{ 13, 5 }, .{ 17, 5 }, .{ 17, 19 }, .{ 13, 19 } } }, .{ .fill = Color.hex(0xffcc55) });
}

/// From faint to sharp, twice: edges on a card's own fill, and one symbol. Then a picture made small.
fn drawSharpness(l: *List) !void {
    for ([_]u24{ 0x20222c, 0xffffff }, 0..) |hex, i| {
        const y: f32 = 8 + @as(f32, @floatFromInt(i)) * 34;
        for ([_]f32{ 0.1, 0.2, 0.5, 1 }, 0..) |strength, n| {
            const fill = Color.hex(hex);
            try l.box(.{ .x = 8 + @as(f32, @floatFromInt(n)) * 34, .y = y, .w = 28, .h = 26 }, .{ .radius = 8, .exponent = 2.378, .fill = fill, .border = if (n % 2 == 0) .on(fill, strength) else .lit(fill, strength) }, null);
        }
    }
    const window = [_][2]f32{ .{ 3, 4 }, .{ 21, 4 }, .{ 21, 17 }, .{ 3, 17 } };
    const ring = comptime blk: {
        @setEvalBranchQuota(10_000);
        var p: [32][2]f32 = undefined;
        for (&p, 0..) |*q, i| {
            const turn = std.math.tau * @as(f32, @floatFromInt(i)) / 32;
            q.* = .{ 15 + 3.5 * @cos(turn), 10.5 + 3.5 * @sin(turn) };
        }
        break :blk p;
    };
    for ([_]f32{ 0, 0.5, 1 }, 0..) |sharp, n| {
        try l.path(.{ .x = 148.3, .y = 8.4 + @as(f32, @floatFromInt(n)) * 20, .w = 16, .h = 16 }, .{ 24, 24 }, &.{ &window, &.{ .{ 9, 4 }, .{ 9, 17 } }, &.{ .{ 6, 21 }, .{ 18, 21 } }, &ring }, .{ .stroke = .hex(0xc9cbd7), .stroke_width = 1.17, .closed = true, .sharp = sharp });
    }
    // Thin rings, which a picture drawn small loses first.
    const rings = struct {
        const pixels = blk: {
            @setEvalBranchQuota(200_000);
            var p: [96 * 96]u32 = @splat(0);
            for (0..96) |y| for (0..96) |x| {
                const dx = @as(f32, @floatFromInt(x)) - 47.5;
                const dy = @as(f32, @floatFromInt(y)) - 47.5;
                const far = @sqrt(dx * dx + dy * dy);
                if (far < 47) p[y * 96 + x] = if (@mod(far, 12) < 2) 0xffffffff else 0xff3355cc;
            };
            break :blk p;
        };
    };
    try l.image(.{ .rect = .{ .x = 172, .y = 8, .w = 24, .h = 24 }, .image = .{ .pixels = &rings.pixels, .width = 96, .height = 96 } });
    try l.image(.{ .rect = .{ .x = 172, .y = 40, .w = 16, .h = 16 }, .image = .{ .pixels = &rings.pixels, .width = 96, .height = 96 } });
}

test "golden: edges and symbols from faint to sharp, and a picture made small" {
    try renderGolden("sharpness", .xrgb8888, Color.hex(0x101116), 204, 76, drawSharpness);
}

test "golden: boxes, radii, corner exponents and borders" {
    try renderGolden("boxes", .xrgb8888, Color.hex(0x18181c), 160, 68, drawBoxes);
}

test "golden: shadows" {
    try renderGolden("shadows", .xrgb8888, Color.hex(0xe8ebf0), 160, 86, drawShadows);
}

test "golden: see-through glass on ARGB" {
    try renderGolden("glass", .argb8888, .transparent, 160, 92, drawGlass);
}

test "golden: icon paths" {
    try renderGolden("icons", .xrgb8888, Color.hex(0x202024), 104, 40, drawIcons);
}

test "the Glow look's light, painted once and laid in a pane's corner" {
    const glow = @import("glow.zig");
    var painter: glow.Painter = .{ .gpa = testing.allocator };
    defer painter.deinit();
    var pixels: [240 * 200]u32 = undefined;
    var canvas: Canvas = .init(&pixels, 240, 200, .xrgb8888, .{ .per120 = 150 });
    const pane: Rect = .{ .w = 192, .h = 160 };
    var first: u64 = 0;
    for (0..2) |i| {
        // snippet: glow
        const c = glow.colors(true);
        canvas.fillRect(pane.snap(canvas.scale), c.bg);
        const size = 0.5;
        const box = (Rect{ .x = pane.x, .y = pane.bottom() - glow.Picture.tall * size, .w = pane.w, .h = glow.Picture.tall * size }).snapped(canvas.scale);
        const across = box.snap(canvas.scale);
        // Does nothing when this picture is painted already.
        try painter.want(.{ .width = across.width(), .height = across.height(), .scale = canvas.scale.factor(), .dark = true, .size = size });
        canvas.image(box, 0, 2, painter.image(), 1);
        // end-snippet
        if (i == 0) first = painter.id else try testing.expectEqual(first, painter.id);
    }
    const ground = glow.dark.bg.premultiplied().pixel() | 0xff000000;
    try testing.expectEqual(ground, pixels[0]);
    try testing.expect(pixels[pixels.len - 1] != ground);
}

test "a symbol from its SVG's path and from code are the same, and round at any size" {
    var a: List = .init(testing.allocator);
    defer a.deinit();
    const at: Rect = .{ .x = 4, .y = 4, .w = 240, .h = 240 };
    var l = &a;
    // snippet: curves
    // A magnifying glass, as its SVG file has it. As smooth at 400 pixels as at 24.
    try l.svg(at, .{ 24, 24 }, "M4 11a7 7 0 1 0 14 0a7 7 0 1 0-14 0M16 16l5 5", .{ .stroke = .white, .stroke_width = 1.5 });
    // The same from code.
    var pen = l.pen(at, .{ 24, 24 });
    pen.circle(.{ 11, 11 }, .{ 7, 7 });
    pen.moveTo(.{ 16, 16 });
    pen.lineTo(.{ 21, 21 });
    try pen.finish(.{ .stroke = .white, .stroke_width = 1.5 });
    // end-snippet
    // How far every cut lies from the circle, in logical pixels.
    var n: usize = 0;
    for (l.points.items) |p| {
        if (p[0] >= 16 and p[1] >= 16) continue;
        n += 1;
        try testing.expectApproxEqAbs(@as(f32, 70), std.math.hypot(p[0] - 11, p[1] - 11) * 10, 0.02);
    }
    // Two circles of 70 pixels, cut to a hundredth of a pixel: over 90 lines each.
    try testing.expect(n > 180);
}

test "a card and its app icon, sharp at any scale" {
    var fitted: @import("root.zig").Fitted = .{ .gpa = testing.allocator };
    defer fitted.deinit();
    fitted.begin();
    const from: [64 * 64]u32 = @splat(0xff3355cc);
    const icon: canvas_mod.Image = .{ .pixels = &from, .width = 64, .height = 64 };
    const line = [_][2]f32{ .{ 5, 5 }, .{ 5, 19 }, .{ 19, 19 } };
    var l: List = .init(testing.allocator);
    defer l.deinit();
    const scale: Scale = .{ .per120 = 150 };
    const card: Rect = .{ .x = 4, .y = 4, .w = 72, .h = 40 };
    // snippet: sharp
    const flat = Color.hex(0x20222c);
    // Lit from above, and faint: 0.2 of the way to a line anyone can point at.
    try l.box(card, .{ .radius = 10, .fill = flat, .border = .lit(flat, 0.2) }, null);
    // The icon as big as it is on this screen, made once and kept.
    const at: Rect = .{ .x = card.x + 8, .y = card.y + 8, .w = 24, .h = 24 };
    const size = at.snap(scale);
    try l.image(.{ .rect = at, .image = fitted.get(icon, size.width(), size.height()) });
    // A symbol on whole pixels.
    try l.path(.{ .x = card.x + 44, .y = card.y + 12, .w = 16, .h = 16 }, .{ 24, 24 }, &.{&line}, .{ .stroke = .white, .stroke_width = 1.2, .sharp = 1 });
    // end-snippet
    var px: [100 * 60]u32 = undefined;
    var c: Canvas = .init(&px, 100, 60, .xrgb8888, scale);
    replay_mod.replayAll(&c, &l, .{ .background = .hex(0x101116) });
    fitted.trim();
    try testing.expectEqual(1, fitted.kept.items.len);
    try testing.expectEqual(@as(u32, 0xff3355cc), px[30 * 100 + 30]);
}

test "no number an app hands over stops the painter" {
    // zui review 2026-12-24, D-3 to D-6. Every place a number goes, one odd at a time.
    const inf = std.math.inf(f32);
    const most = std.math.floatMax(f32);
    const odd = [_]f32{ std.math.nan(f32), inf, -inf, most, -most, 1e30, -1e30, 3e6, -3e6, 1e-40, 0, -0.0, -1 };
    const w = 48;
    const h = 32;
    var px: [w * h]u32 = @splat(0xff808080);
    const points = [_][2]f32{ .{ 2, 2 }, .{ 20, 9 }, .{ 7, 21 }, .{ 23, 23 } };
    const ends = [_]u32{ 2, 4 };
    for ([_]Scale{ .one, .{ .per120 = 150 } }) |s| {
        var c: Canvas = .init(&px, w, h, .argb8888, s);
        for (odd) |v| {
            for (0..4) |i| {
                var at = [4]f32{ 4.25, 3.5, 30, 20 };
                at[i] = v;
                const rect: Rect = .{ .x = at[0], .y = at[1], .w = at[2], .h = at[3] };
                const style: canvas_mod.BoxStyle = .{ .radius = 6, .exponent = 5, .fill = .white, .border = .{ .width = 1, .color = .black } };
                const sh: canvas_mod.Shadow = .{ .dy = 2, .blur = 6, .spread = 1, .color = .black };
                c.box(rect, style);
                c.boxBetween(rect, style, sh);
                c.shadow(rect, 6, 5, sh);
                c.gradient(.{ .rect = rect, .stop_count = 2, .stops = .{ .{ .at = 0, .color = .white }, .{ .at = 1, .color = .black }, undefined, undefined } });
                c.symbol(rect, .{ 24, 24 }, &points, &ends, .{ .fill = .white, .stroke = .black, .stroke_width = 2, .closed = true, .sharp = 1 });
            }
            const rect: Rect = .{ .x = 4.25, .y = 3.5, .w = 30, .h = 20 };
            for (0..5) |i| {
                var k = [5]f32{ 6, 5, 1, 0, 0.5 };
                k[i] = v;
                const style: canvas_mod.BoxStyle = .{ .radius = k[0], .exponent = k[1], .fill = .white, .border = .{ .width = k[2], .color = .black } };
                c.box(rect, style);
                c.boxBetween(rect, style, null);
                c.circle(k[3], 9, k[0], .white);
                c.symbol(rect, .{ 24, 24 }, &points, &ends, .{ .stroke = .black, .stroke_width = k[2], .closed = true, .sharp = k[4] });
                c.symbol(rect, .{ 24 + k[3], 24 }, &points, &ends, .{ .fill = .black, .stroke_width = k[2] });
                var moved = points;
                moved[i % 4][i / 4] = v;
                c.path(rect, .{ 24, 24 }, &moved, &ends, .white);
                c.stroke(rect, .{ 24, 24 }, &moved, &ends, false, 2, .black);
            }
            for (0..4) |i| {
                var k = [4]f32{ 0, 2, 6, 1 };
                k[i] = v;
                const sh: canvas_mod.Shadow = .{ .dx = k[0], .dy = k[1], .blur = k[2], .spread = k[3], .color = .black };
                c.shadow(rect, 6, 5, sh);
                c.boxBetween(rect, .{ .radius = 6, .fill = .white }, sh);
            }
            for ([_][4]f32{ .{ v, 0, 0.5, 1 }, .{ 30, v, 0.5, 1 }, .{ 30, 0, v, 1 }, .{ 30, 0, 0.5, v }, .{ 90, 0, v, v }, .{ 90, v, v, v } }) |k| {
                c.gradient(.{ .rect = rect, .angle = k[0], .stop_count = 3, .stops = .{ .{ .at = k[1], .color = .white }, .{ .at = k[2], .color = .black }, .{ .at = k[3], .color = .white }, undefined } });
            }
            _ = @import("dither.zig").cellPx(s, v);
        }
    }

    // A line wider than all there is covers it, and one of stops nearly on each other is an edge.
    for ([_]f32{ 1e4, 3e6, 1e30, inf }) |width| {
        @memset(&px, 0);
        var c: Canvas = .init(&px, w, h, .argb8888, .one);
        c.stroke(.{ .x = 0, .y = 0, .w = w, .h = h }, .{ w, h }, &.{ .{ 4, 4 }, .{ 30, 20 } }, &.{2}, false, width, .white);
        try testing.expectEqual(0, std.mem.count(u32, &px, &.{0}));
    }
    var c: Canvas = .init(&px, w, h, .argb8888, .one);
    c.gradient(.{ .rect = .{ .x = 0, .y = 0, .w = w, .h = h }, .angle = 90, .stop_count = 2, .stops = .{ .{ .at = 0, .color = .black }, .{ .at = 1e-40, .color = .black }, undefined, undefined } });
    for (px) |v| try testing.expectEqual(@as(u32, 0xff000000), v);
}

/// The error function to 3e-7 (Abramowitz and Stegun 7.1.28).
fn erf(x: f64) f64 {
    const a = @abs(x);
    var p: f64 = 0.0000430638;
    for ([_]f64{ 0.0002765672, 0.0001520143, 0.0092705272, 0.0422820123, 0.0705230784, 1 }) |k| p = p * a + k;
    const v = 1 - std.math.pow(f64, p, -16);
    return if (x < 0) -v else v;
}

test "a shadow meets the edge of its box, clear, glass or solid, resting or between two pixels" {
    // Down the middle of a wide box it is a matter of one line: what of each pixel is above the edge, with shadow, and what
    // is below, without. The truth is worked out at 32 heights in each pixel.
    const w = 64;
    const h = 72;
    var px: [w * h]u32 = undefined;
    const Cast = canvas_mod.Cast;
    for ([_]u32{ 120, 150 }) |per120| for ([_]f32{ 0, 0.25, 0.5, 0.75 }) |off| for ([_]bool{ false, true }) |moves| for ([_]f32{ 0, 1.0 / 3.0, 2.0 / 3.0, 1 }) |solid| {
        for ([_]canvas_mod.Shadow{ .{}, .{ .dy = 3 }, .{ .spread = 4 }, .{ .dy = 1, .blur = 3 }, .{ .dy = 4, .blur = 12 }, .{ .dy = 6, .blur = 16, .spread = -4 } }) |look| {
            const s: Scale = .{ .per120 = per120 };
            const k = s.factor();
            var sh = look;
            sh.color = Color.black.withAlpha(0.4);
            const rect: Rect = .{ .x = -60, .y = (20 + off) / k, .w = 200, .h = 30 / k };
            const style: canvas_mod.BoxStyle = .{ .fill = Color.white.withAlpha(solid) };
            @memset(&px, 0xffffffff);
            var c: Canvas = .init(&px, w, h, .xrgb8888, s);
            if (moves) c.boxBetween(rect, style, sh) else {
                c.shadowOf(rect, style, sh);
                c.box(rect, style);
            }
            const rests = rect.snap(s);
            const top: f64 = if (moves) 20 + @as(f64, off) else @floatFromInt(rests.y0);
            const tall: f64 = if (moves) 30 else @floatFromInt(rests.height());
            const cast: Cast = .of(sh, s);
            const sigma = @as(f64, @max(sh.blur, 0)) * k / 2;
            for (0..h) |y| {
                var light: f64 = 0;
                for (0..32) |i| {
                    const at = @as(f64, @floatFromInt(y)) + (@as(f64, @floatFromInt(i)) + 0.5) / 32 - top;
                    if (at > 0 and at < tall) {
                        light += 1.0 / 32.0;
                        continue;
                    }
                    const above = at - cast.dy + cast.spread;
                    const below = tall + cast.dy + cast.spread - at;
                    const shade: f64 = if (sigma == 0)
                        @floatFromInt(@intFromBool(above > 0 and below > 0))
                    else
                        0.5 * (erf(above / sigma / std.math.sqrt2) + erf(below / sigma / std.math.sqrt2));
                    light += (1 - 0.4 * shade) / 32;
                }
                const got: f64 = @floatFromInt(px[y * w + w / 2] & 0xff);
                try testing.expectApproxEqAbs(light * 255, got, 6);
            }
        }
    };
}

test "a shadow that isn't seen is not painted, and a wide one keeps square corners" {
    const w = 60;
    const h = 60;
    const Cast = canvas_mod.Cast;
    var a: [w * h]u32 = @splat(0xffffffff);
    var b: [w * h]u32 = @splat(0xffffffff);
    for ([_]f32{ 10, 10.25, 10.5 }) |at| for ([_]f32{ 0, 0.5, 1 }) |solid| for ([_]f32{ 0, -3 }) |spread| {
        const rect: Rect = .{ .x = at, .y = at, .w = 30, .h = 24 };
        const style: canvas_mod.BoxStyle = .{ .radius = 9, .fill = Color.white.withAlpha(solid) };
        const none: canvas_mod.Shadow = .{ .spread = spread, .color = .black };
        var c: [2]Canvas = .{ .init(&a, w, h, .argb8888, .one), .init(&b, w, h, .argb8888, .one) };
        c[0].boxBetween(rect, style, none);
        c[1].boxBetween(rect, style, null);
        c[0].shadowOf(rect, style, none);
        try testing.expect(c[0].shadowBounds(rect, none).isEmpty());
        try testing.expectEqualSlices(u32, &b, &a);
    };
    // As CSS says: r + s * (1 + (r / s - 1)^3), and no curve from none.
    const box: canvas_mod.Shape = .{ .cx = 50, .cy = 50, .hw = 40, .hh = 30, .r = 0, .e = 5 };
    for ([_][3]f32{ .{ 0, 6, 0 }, .{ 1, 6, 3.5277777 }, .{ 5, 6, 10.972222 }, .{ 6, 6, 12 }, .{ 10, 6, 16 }, .{ 10, -4, 6 }, .{ 3, -4, 0 }, .{ 30, -35, 0 } }) |t| {
        var one = box;
        one.r = t[0];
        try testing.expectApproxEqAbs(t[2], Cast.of(.{ .spread = t[1] }, .one).shape(one).r, 1e-3);
    }
}

test "the Glow look in a desktop's own colours keeps its greys, and the light is painted in them" {
    const glow = @import("glow.zig");
    const green: glow.Accent = .{ .hot = 0x7fcf9a, .hot_ink = 0x101112, .cool = 0x7fcf9a, .blue = 0x30a060, .deep = 0x0a2a16, .warm = 0xe0ffe8 };
    for ([_]bool{ true, false }) |is_dark| {
        const own = glow.colors(is_dark);
        try testing.expectEqual(own.*, glow.with(is_dark, null));
        const c = glow.with(is_dark, green);
        try testing.expectEqual(Color.hex(0x7fcf9a), c.hot);
        try testing.expectEqual(c.hot, c.sel.withAlpha(1));
        inline for (.{ "bg", "ink", "txt", "sub", "dim", "hair", "flat", "elev", "pop", "fade", "bad", "good", "track" }) |name| try testing.expectEqual(@field(own, name), @field(c, name));
    }
    var painter: glow.Painter = .{ .gpa = testing.allocator };
    defer painter.deinit();
    var pic: glow.Picture = .{ .width = 320, .height = 232, .scale = 1, .dark = true };
    try painter.want(pic);
    const first = painter.id;
    pic.accent = green;
    try painter.want(pic);
    try testing.expect(painter.id != first);
    var sum: [3]u64 = @splat(0);
    for (painter.pixels) |p| for (&sum, [_]u5{ 16, 8, 0 }) |*s, by| {
        s.* += p >> by & 0xff;
    };
    try testing.expect(sum[1] > sum[0] and sum[1] > sum[2]);
}

test "damage: reordering long lists finds overlaps across runs and in the short last run" {
    // The first and last items overlap each other only. The items between are disjoint,
    // including one whose bounds are empty after clipping.
    var l: List = .init(testing.allocator);
    defer l.deinit();
    for ([_]usize{ 17, 63, 65, 1025, 2049 }) |count| {
        var d: damage_mod.Damage = .init(testing.allocator);
        defer d.deinit();
        for ([_]bool{ false, true, false }, 0..) |reverse, frame| {
            l.reset();
            for (0..count) |i| {
                const key = if (reverse) count - i else i + 1;
                const x: f32 = if (key == count) 1 else if (key == 2) -12 else @floatFromInt((key - 1) * 4);
                try l.element(key);
                try l.box(.{ .x = x, .w = 3, .h = 4 }, .{ .fill = if (key == count) Color.black else Color.white }, null);
            }
            const dirty = try d.compute(&l, .one, count * 4, 4);
            if (frame > 0) try testing.expectEqualSlices(DeviceRect, &.{.sized(1, 0, 2, 4)}, dirty.items());
        }
    }
}

test "numbers that make no sense never stop a picture, in any command" {
    const gpa = testing.allocator;
    const nan = std.math.nan(f32);
    const inf = std.math.inf(f32);
    const odd = [_]f32{ nan, inf, -inf, 0, -0.0, -1, -40, 1e-40, 1e-9, 3e9, -3e9, 1e20, -1e20, std.math.floatMax(f32), -std.math.floatMax(f32), 16384.5, 2147483648, -2147483904 };
    const Pick = struct {
        rnd: std.Random,
        wild: u8,
        fn n(p: @This(), usual: f32) f32 {
            if (p.rnd.uintLessThan(u8, 100) < p.wild) return odd[p.rnd.uintLessThan(usize, odd.len)];
            return usual * p.rnd.float(f32) * 1.5;
        }
        fn rect(p: @This()) Rect {
            return .{ .x = p.n(60) - 10, .y = p.n(40) - 10, .w = p.n(60), .h = p.n(40) };
        }
        fn color(p: @This()) Color {
            return .{ .r = p.n(1), .g = p.n(1), .b = p.n(1), .a = p.n(1) };
        }
        fn e(p: @This()) f32 {
            return if (p.rnd.boolean()) 5 else p.n(5);
        }
    };
    var prng: std.Random.DefaultPrng = .init(testing.random_seed);
    const pixels = try gpa.alloc(u32, 160 * 120);
    defer gpa.free(pixels);
    const picture: [64]u32 = @splat(0xff204060);
    const near: [64]u8 = @splat(200);
    const cache = try gpa.create(canvas_mod.PaintCache);
    defer gpa.destroy(cache);
    cache.* = .{};
    var damage: damage_mod.Damage = .init(gpa);
    defer damage.deinit();
    var glide: @import("glide.zig").Glide = .init(gpa);
    defer glide.deinit();
    var l: List = .init(gpa);
    defer l.deinit();
    for (0..@as(usize, if (@import("builtin").mode == .debug) 100 else 4000)) |round| {
        const p: Pick = .{ .rnd = prng.random(), .wild = if (round % 2 == 0) 8 else 40 };
        l.reset();
        for (0..6) |i| {
            try l.element(i);
            switch (p.rnd.uintLessThan(u8, 9)) {
                0, 1 => try l.box(p.rect(), .{ .radius = p.n(12), .exponent = p.e(), .fill = p.color(), .border = .{ .width = p.n(2), .color = p.color(), .bottom = if (p.rnd.boolean()) p.color() else null, .over = p.rnd.boolean() } }, if (p.rnd.boolean()) .{ .dx = p.n(4), .dy = p.n(8), .blur = p.n(16), .spread = p.n(3), .color = p.color() } else null),
                2 => {
                    var g: canvas_mod.Gradient = .{ .rect = p.rect(), .radius = p.n(12), .exponent = p.e(), .angle = p.n(360), .stop_count = p.rnd.uintLessThan(u8, 5) };
                    for (&g.stops) |*s| s.* = .{ .at = p.n(1), .color = p.color() };
                    try l.gradient(g);
                },
                3 => try l.image(.{ .rect = p.rect(), .radius = p.n(8), .exponent = p.e(), .image = .{ .pixels = &picture, .width = 8, .height = 8 }, .opacity = p.n(1) }),
                4, 5 => {
                    const style: list_mod.PathStyle = .{ .fill = p.color(), .stroke = p.color(), .stroke_width = p.n(3), .closed = p.rnd.boolean(), .sharp = p.n(1) };
                    if (p.rnd.boolean()) {
                        try l.svg(p.rect(), .{ p.n(16), p.n(16) }, "M4 6h5a1 1 0 0 1 1 1v5L2 2C1 1 5 5 9 1Z", style);
                    } else {
                        const points = [_][2]f32{ .{ p.n(16), p.n(16) }, .{ p.n(16), p.n(16) }, .{ p.n(16), p.n(16) } };
                        try l.path(p.rect(), .{ 16, 16 }, &.{&points}, style);
                    }
                },
                6 => try l.dithered(p.rect(), if (p.rnd.boolean()) .{ .wipe = .{ .t = p.n(1), .under = p.color(), .edge = p.color(), .dot = p.n(3), .round = p.rnd.boolean(), .band = p.n(1) } } else .{ .burst = .{ .radius = p.n(8), .exponent = p.e(), .light = .{ .from = .{ p.n(60), p.n(40) }, .t = p.n(1), .color = p.color(), .dot = p.n(3), .alpha = p.n(1) } } }),
                7 => try l.glow(p.rect(), .{ .t = p.n(1), .color = p.color(), .dot = p.n(3), .alpha = p.n(1), .gain = p.n(3) }, 8, 8, &near),
                else => try l.pushClip(p.rect()),
            }
        }
        const scale: Scale = .{ .per120 = ([_]u32{ 120, 150, 180, 360 })[p.rnd.uintLessThan(usize, 4)] };
        glide.mark(&l, scale, true);
        const region = try damage.compute(&l, scale, 160, 120);
        var c: Canvas = .init(pixels, 160, 120, .argb8888, scale);
        if (p.rnd.boolean()) c.cache = cache;
        replay_mod.replay(&c, &l, region.items(), .{ .background = p.color() });
    }
}

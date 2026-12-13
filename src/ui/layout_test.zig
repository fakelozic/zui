//! Tests for layout.zig: worked examples, invalid input and limits, storage, and random trees
//! against `Ref`, a separate recursive solver in f64 that finds each distribution level by
//! bisection instead of scanning breakpoints.

const std = @import("std");
const layout = @import("layout.zig");

const Node = layout.Node;
const Rect = layout.Rect;
const Size = layout.Size;
const Layout = layout.Layout;
const Tree = layout.Tree;
const gpa = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectError = std.testing.expectError;
const inf = std.math.inf(f32);

const big: Rect = .{ .w = 1000, .h = 1000 };

fn leaf(w: f32, h: f32) Node {
    return .{ .content = .{ .w = w, .h = h } };
}

fn sized(w: Size, h: Size) Node {
    return .{ .w = w, .h = h };
}

fn expectRect(want: Rect, got: Rect) !void {
    if (@abs(want.x - got.x) > 1e-3 or @abs(want.y - got.y) > 1e-3 or
        @abs(want.w - got.w) > 1e-3 or @abs(want.h - got.h) > 1e-3)
    {
        std.debug.print("want {any}\n got {any}\n", .{ want, got });
        return error.TestExpectedEqual;
    }
}

/// Lays out a root row holding `kids` (no grandchildren) in a `w` × 100 area.
fn rowOf(l: *Layout, root: Node, kids: []const Node, w: f32) ![]const layout.Box {
    var t: Tree = .{};
    defer t.deinit(gpa);
    const r = try t.open(gpa, root);
    for (kids) |k| _ = try t.leaf(gpa, k);
    t.close(r);
    const boxes = try l.solve(gpa, t.nodes.items, .{ .w = w, .h = 100 });
    // `t` dies here; the boxes live in `l`.
    return boxes;
}

// ---- worked examples ----

test "an empty tree lays out to nothing" {
    var l: Layout = .{};
    defer l.deinit(gpa);
    try expectEqual(@as(usize, 0), (try l.solve(gpa, &.{}, big)).len);
}

test "a lone leaf fits its content and padding, capped by the area" {
    var l: Layout = .{};
    defer l.deinit(gpa);
    var n = leaf(30, 10);
    n.end = 1;
    n.pad = .all(5);
    var b = try l.solve(gpa, &.{n}, big);
    try expectRect(.{ .w = 40, .h = 20 }, b[0].rect);
    try expectRect(big, b[0].clip);
    b = try l.solve(gpa, &.{n}, .{ .x = 7, .y = 9, .w = 25, .h = 15 });
    // Unbreakable content: its floor holds against the small area, and the content shows overflow.
    try expectRect(.{ .x = 7, .y = 9, .w = 40, .h = 20 }, b[0].rect);
    n.content.min_w = 0;
    n.content.min_h = 0;
    b = try l.solve(gpa, &.{n}, .{ .x = 7, .y = 9, .w = 25, .h = 15 });
    try expectRect(.{ .x = 7, .y = 9, .w = 25, .h = 15 }, b[0].rect);
    try expectRect(.{ .x = 7, .y = 9, .w = 25, .h = 15 }, b[0].content);
}

test "growth raises the smallest grower first and freezes each at its max" {
    var l: Layout = .{};
    defer l.deinit(gpa);
    var a: Node = .{ .w = .grow, .content = .{ .w = 20, .h = 10 } };
    const b: Node = .{ .w = .grow, .content = .{ .w = 80, .h = 10 } };
    var out = try rowOf(&l, .{ .dir = .row, .w = .fixed(140) }, &.{ a, b }, 500);
    try expectEqual(@as(f32, 60), out[1].rect.w);
    try expectEqual(@as(f32, 80), out[2].rect.w);
    try expectEqual(@as(f32, 60), out[2].rect.x);
    a.w.max = 40;
    out = try rowOf(&l, .{ .dir = .row, .w = .fixed(140) }, &.{ a, b }, 500);
    try expectEqual(@as(f32, 40), out[1].rect.w);
    try expectEqual(@as(f32, 100), out[2].rect.w);
}

test "equal growers split evenly, and capped growers leave space to alignment" {
    var l: Layout = .{};
    defer l.deinit(gpa);
    const g: Node = .{ .w = .{ .rule = .grow, .max = 30 }, .content = .{ .w = 10, .h = 10 } };
    var out = try rowOf(&l, .{ .dir = .row, .w = .fixed(100), .gap = 5 }, &.{ g, g }, 500);
    try expectEqual(@as(f32, 30), out[1].rect.w);
    try expectEqual(@as(f32, 35), out[2].rect.x);
    out = try rowOf(&l, .{ .dir = .row, .w = .fixed(100), .gap = 5, .align_x = .end }, &.{ g, g }, 500);
    try expectEqual(@as(f32, 35), out[1].rect.x);
    try expectEqual(@as(f32, 70), out[2].rect.x);
    out = try rowOf(&l, .{ .dir = .row, .w = .fixed(100), .gap = 5, .align_x = .center }, &.{ g, g }, 500);
    try expectEqual(@as(f32, 17.5), out[1].rect.x);
}

test "shrinking lowers the largest first down to floors, then overflows" {
    var l: Layout = .{};
    defer l.deinit(gpa);
    const a: Node = .{ .content = .{ .w = 50, .min_w = 10, .h = 10 } };
    const b: Node = .{ .content = .{ .w = 100, .min_w = 30, .h = 10 } };
    const f: Node = .{ .w = .fixed(20), .content = .{ .w = 5, .h = 5 } };
    // 170 wanted, 120 given: 100 falls to 50 first, then both fall to 50 - 0 = 50 + 50 = 100 = 120 - 20.
    var out = try rowOf(&l, .{ .dir = .row, .w = .fixed(120) }, &.{ a, b, f }, 500);
    try expectEqual(@as(f32, 50), out[1].rect.w);
    try expectEqual(@as(f32, 50), out[2].rect.w);
    try expectEqual(@as(f32, 20), out[3].rect.w);
    // 60 given: floors 10 and 30, fixed 20 stays: everything exhausted, no overflow yet.
    out = try rowOf(&l, .{ .dir = .row, .w = .fixed(60) }, &.{ a, b, f }, 500);
    try expectEqual(@as(f32, 10), out[1].rect.w);
    try expectEqual(@as(f32, 30), out[2].rect.w);
    try expectEqual(@as(f32, 60), out[0].content.w);
    // 40 given: still floors, and the content reports the 20 that overflow.
    out = try rowOf(&l, .{ .dir = .row, .w = .fixed(40) }, &.{ a, b, f }, 500);
    try expectEqual(@as(f32, 10), out[1].rect.w);
    try expectEqual(@as(f32, 30), out[2].rect.w);
    try expectEqual(@as(f32, 40), out[3].rect.x);
    try expectEqual(@as(f32, 40), out[0].rect.w);
    try expectEqual(@as(f32, 60), out[0].content.w);
    // A clip on the row's x cuts the children's clip to the row's width; y stays the area's.
    out = try rowOf(&l, .{ .dir = .row, .w = .fixed(40), .overflow_x = .clip }, &.{ a, b, f }, 500);
    try expectRect(.{ .w = 40, .h = 100 }, out[3].clip);
}

test "a min clamp stops shrinking and beats content; a max below content wins" {
    var l: Layout = .{};
    defer l.deinit(gpa);
    const a: Node = .{ .w = .{ .min = 45 }, .content = .{ .w = 50, .min_w = 0, .h = 1 } };
    const b: Node = .{ .w = .{ .max = 20 }, .content = .{ .w = 50, .h = 1 } };
    const out = try rowOf(&l, .{ .dir = .row, .w = .fixed(50) }, &.{ a, b }, 500);
    try expectEqual(@as(f32, 45), out[1].rect.w);
    try expectEqual(@as(f32, 20), out[2].rect.w);
}

test "fixed, fit, grow and percent together; percentages over 100% overflow" {
    var l: Layout = .{};
    defer l.deinit(gpa);
    const p: Node = .{ .w = .percent(0.25), .content = .{ .w = 999, .h = 1 } };
    const fx: Node = .{ .w = .fixed(30), .content = .{ .w = 1, .h = 1 } };
    const ft: Node = .{ .content = .{ .w = 20, .h = 1 } };
    const gr: Node = .{ .w = .grow, .content = .{ .w = 0, .h = 1 } };
    // inner 210 - 3 gaps of 10 = 180: percent 45, fixed 30, fit 20, grow takes the remaining 85.
    var out = try rowOf(&l, .{ .dir = .row, .w = .fixed(210), .gap = 10 }, &.{ p, fx, ft, gr }, 500);
    try expectEqual(@as(f32, 45), out[1].rect.w);
    try expectEqual(@as(f32, 85), out[4].rect.w);
    try expectEqual(@as(f32, 210), out[4].rect.x + out[4].rect.w);
    const half: Node = .{ .w = .percent(0.75), .content = .{ .w = 1, .h = 1 } };
    out = try rowOf(&l, .{ .dir = .row, .w = .fixed(100) }, &.{ half, half }, 500);
    try expectEqual(@as(f32, 75), out[2].rect.w);
    try expectEqual(@as(f32, 150), out[0].content.w);
}

test "a percentage adds only its min to a parent sized by content" {
    var l: Layout = .{};
    defer l.deinit(gpa);
    var t: Tree = .{};
    defer t.deinit(gpa);
    const col = try t.open(gpa, .{});
    _ = try t.leaf(gpa, .{ .w = .{ .rule = .{ .percent = 0.5 }, .min = 12 }, .content = .{ .w = 500, .h = 4 } });
    _ = try t.leaf(gpa, leaf(80, 6));
    t.close(col);
    const out = try l.solve(gpa, t.nodes.items, big);
    try expectEqual(@as(f32, 80), out[0].rect.w);
    try expectEqual(@as(f32, 40), out[1].rect.w);
}

test "padding larger than the box leaves no negative space" {
    var l: Layout = .{};
    defer l.deinit(gpa);
    const g: Node = .{ .w = .grow, .h = .grow, .content = .{ .w = 0, .h = 0 } };
    const pc: Node = .{ .w = .percent(1), .content = .{ .w = 0, .h = 0 } };
    const out = try rowOf(&l, .{ .dir = .row, .w = .fixed(10), .h = .fixed(10), .pad = .all(20) }, &.{ g, pc }, 500);
    try expectRect(.{ .x = 20, .y = 20, .w = 0, .h = 0 }, out[1].rect);
    try expectEqual(@as(f32, 0), out[2].rect.w);
    try expectEqual(@as(f32, 40), out[0].content.w);
    try expectEqual(@as(f32, 0), l.innerWidth(1));
}

test "gaps count only between children" {
    var l: Layout = .{};
    defer l.deinit(gpa);
    var out = try rowOf(&l, .{ .dir = .row, .gap = 7 }, &.{}, 500);
    try expectEqual(@as(f32, 0), out[0].rect.w);
    out = try rowOf(&l, .{ .dir = .row, .gap = 7 }, &.{leaf(10, 1)}, 500);
    try expectEqual(@as(f32, 10), out[0].rect.w);
    out = try rowOf(&l, .{ .dir = .row, .gap = 7 }, &.{ leaf(10, 1), leaf(10, 1), leaf(10, 1) }, 500);
    try expectEqual(@as(f32, 44), out[0].rect.w);
    try expectEqual(@as(f32, 34), out[3].rect.x);
}

test "cross alignment, grow across and a stack's two axes" {
    var l: Layout = .{};
    defer l.deinit(gpa);
    const kids = [_]Node{ leaf(10, 10), .{ .h = .grow, .content = .{ .w = 10, .h = 5 } }, .{ .h = .{ .rule = .fit, .max = 4 }, .content = .{ .w = 10, .h = 10, .min_h = 0 } } };
    var out = try rowOf(&l, .{ .dir = .row, .h = .fixed(30), .align_y = .end }, &kids, 500);
    try expectRect(.{ .x = 0, .y = 20, .w = 10, .h = 10 }, out[1].rect);
    try expectRect(.{ .x = 10, .y = 0, .w = 10, .h = 30 }, out[2].rect);
    try expectRect(.{ .x = 20, .y = 26, .w = 10, .h = 4 }, out[3].rect);
    out = try rowOf(&l, .{ .dir = .stack, .w = .fixed(50), .h = .fixed(30), .align_x = .center, .align_y = .center }, &kids, 500);
    try expectRect(.{ .x = 20, .y = 10, .w = 10, .h = 10 }, out[1].rect);
    try expectRect(.{ .x = 20, .y = 0, .w = 10, .h = 30 }, out[2].rect);
    try expectRect(.{ .x = 0, .y = 0, .w = 50, .h = 30 }, out[0].content);
}

test "nested rows and columns switch axes" {
    var l: Layout = .{};
    defer l.deinit(gpa);
    var t: Tree = .{};
    defer t.deinit(gpa);
    const root = try t.open(gpa, .{ .w = .grow, .h = .grow, .pad = .all(10), .gap = 10 });
    const row = try t.open(gpa, .{ .dir = .row, .w = .grow, .gap = 4, .align_y = .center });
    _ = try t.leaf(gpa, .{ .w = .grow, .content = .{ .w = 50, .h = 20 } });
    _ = try t.leaf(gpa, .{ .w = .fixed(80), .h = .fixed(30) });
    t.close(row);
    const col = try t.open(gpa, .{ .w = .percent(0.5), .h = .grow });
    _ = try t.leaf(gpa, .{ .w = .grow, .h = .grow });
    t.close(col);
    t.close(root);
    const out = try l.solve(gpa, t.nodes.items, .{ .w = 300, .h = 200 });
    try expectRect(.{ .w = 300, .h = 200 }, out[0].rect);
    try expectRect(.{ .x = 10, .y = 10, .w = 280, .h = 30 }, out[1].rect);
    try expectRect(.{ .x = 10, .y = 15, .w = 196, .h = 20 }, out[2].rect);
    try expectRect(.{ .x = 210, .y = 10, .w = 80, .h = 30 }, out[3].rect);
    try expectRect(.{ .x = 10, .y = 50, .w = 140, .h = 140 }, out[4].rect);
    try expectRect(.{ .x = 10, .y = 50, .w = 140, .h = 140 }, out[5].rect);
}

test "wrapped text: widths first, then the caller's height at that width" {
    var l: Layout = .{};
    defer l.deinit(gpa);
    var t: Tree = .{};
    defer t.deinit(gpa);
    const row = try t.open(gpa, .{ .dir = .row, .w = .grow, .gap = 8, .pad = .all(4) });
    const para = try t.leaf(gpa, .{ .w = .grow, .pad = .xy(2, 0), .content = .{ .w = 600, .min_w = 70, .h = 16, .baseline = 12 } });
    _ = try t.leaf(gpa, .{ .w = .fixed(60), .h = .fixed(24) });
    t.close(row);
    for ([_]f32{ 200, 400, 1000 }) |area_w| {
        try l.widths(gpa, t.nodes.items, .{ .w = area_w, .h = 500 });
        const wrap = l.innerWidth(para);
        try expectEqual(area_w - 8 - 8 - 60 - 4, wrap);
        // A pretend wrap: 6 px a character, 600 px of text.
        const lines = @ceil(596 / wrap);
        try l.measured(para, lines * 16, 12);
        try l.place();
        const out = l.boxes();
        try expectEqual(lines * 16, out[para].rect.h);
        try expectEqual(@max(lines * 16, 24) + 8, out[row].rect.h);
        try expectEqual(@as(?f32, 4 + 12), out[para].baseline);
        try expectEqual(@as(?f32, 4 + 12), out[row].baseline);
    }
    // Not wrapping below the widest word: the paragraph overflows the row instead.
    try l.widths(gpa, t.nodes.items, .{ .w = 50, .h = 500 });
    try expectEqual(@as(f32, 70), l.innerWidth(para));
}

test "a baseline row shares one line across font sizes and centres controls" {
    var l: Layout = .{};
    defer l.deinit(gpa);
    var t: Tree = .{};
    defer t.deinit(gpa);
    const row = try t.open(gpa, .{ .dir = .row, .align_y = .baseline, .pad = .all(1) });
    const small = try t.leaf(gpa, .{ .content = .{ .w = 10, .h = 12, .baseline = 9 } });
    const large = try t.leaf(gpa, .{ .pad = .{ .top = 2 }, .content = .{ .w = 10, .h = 24, .baseline = 18 } });
    const ctl = try t.leaf(gpa, .{ .content = .{ .w = 10, .h = 40 } });
    t.close(row);
    var out = try l.solve(gpa, t.nodes.items, big);
    // Group: ascent 20 (large), descent max(3, 6) = 6: 26 tall, centred in the 40 the control needs.
    try expectEqual(@as(f32, 42), out[row].rect.h);
    const line_y = 1 + 7 + 20;
    try expectEqual(@as(?f32, line_y), out[small].baseline);
    try expectEqual(@as(?f32, line_y), out[large].baseline);
    try expectEqual(@as(?f32, line_y), out[row].baseline);
    try expectEqual(@as(f32, line_y - 9), out[small].rect.y);
    try expectEqual(@as(f32, 1), out[ctl].rect.y);
    try expectEqual(@as(?f32, null), out[ctl].baseline);
    // Without the control the row is exactly the group.
    t.nodes.items[ctl].content.h = 0;
    out = try l.solve(gpa, t.nodes.items, big);
    try expectEqual(@as(f32, 28), out[row].rect.h);
    try expectEqual(@as(?f32, 21), out[small].baseline);
}

test "a baseline row grows to fit the shared line" {
    var l: Layout = .{};
    defer l.deinit(gpa);
    var t: Tree = .{};
    defer t.deinit(gpa);
    const row = try t.open(gpa, .{ .dir = .row, .align_y = .baseline });
    const low = try t.leaf(gpa, .{ .content = .{ .w = 10, .h = 10, .baseline = 9 } });
    const high = try t.leaf(gpa, .{ .content = .{ .w = 10, .h = 10, .baseline = 1 } });
    t.close(row);
    const out = try l.solve(gpa, t.nodes.items, big);
    // Ascent 9 and descent 9: taller than either child.
    try expectEqual(@as(f32, 18), out[row].rect.h);
    try expectEqual(@as(f32, 0), out[low].rect.y);
    try expectEqual(@as(f32, 8), out[high].rect.y);
    try expectEqual(@as(f32, 18), out[row].content.h);
}

test "a tight column preserves the descent of a baseline row before the next control" {
    var l: Layout = .{};
    defer l.deinit(gpa);
    const nodes = [_]Node{
        .{ .end = 5, .h = .fixed(20) },
        .{ .end = 4, .dir = .row, .align_y = .baseline },
        .{ .end = 3, .content = .{ .w = 10, .h = 10, .baseline = 9 } },
        .{ .end = 4, .content = .{ .w = 10, .h = 10, .baseline = 1 } },
        .{ .end = 5, .h = .fixed(10) },
    };
    const b = try l.solve(gpa, &nodes, big);
    try expectEqual(@as(f32, 18), b[1].rect.h);
    try expectEqual(b[3].rect.y + b[3].rect.h, b[4].rect.y);
    try expectEqual(@as(f32, 28), b[0].content.h);
}

test "a fixed column aligned to the bottom contributes its actual baseline to a row" {
    var l: Layout = .{};
    defer l.deinit(gpa);
    const nodes = [_]Node{
        .{ .end = 4, .dir = .row, .align_y = .baseline },
        .{ .end = 3, .align_y = .end, .h = .fixed(30) },
        .{ .end = 3, .content = .{ .w = 20, .h = 10, .baseline = 8 } },
        .{ .end = 4, .content = .{ .w = 20, .h = 20, .baseline = 10 } },
    };
    const b = try l.solve(gpa, &nodes, big);
    try expectEqual(@as(f32, 38), b[0].rect.h);
    try expectEqual(b[2].baseline, b[3].baseline);
    try expectEqual(b[0].rect.h, b[3].rect.y + b[3].rect.h);
}

test "a baseline row can still surrender its flexible height" {
    var l: Layout = .{};
    defer l.deinit(gpa);
    const nodes = [_]Node{
        .{ .end = 3, .dir = .row, .align_y = .baseline },
        .{ .end = 2, .content = .{ .w = 20, .h = 30, .min_h = 10, .baseline = 6 } },
        .{ .end = 3, .content = .{ .w = 20, .h = 10, .baseline = 6 } },
    };
    const b = try l.solve(gpa, &nodes, .{ .w = 60, .h = 12 });
    try expectEqual(@as(f32, 12), b[0].rect.h);
    try expectEqual(b[1].baseline, b[2].baseline);
    try expectEqual(b[0].rect.h, b[0].content.h);
}

test "a column's baseline is its first child's, wherever it sits" {
    var l: Layout = .{};
    defer l.deinit(gpa);
    var t: Tree = .{};
    defer t.deinit(gpa);
    const col = try t.open(gpa, .{ .h = .fixed(100), .align_y = .end, .gap = 2 });
    _ = try t.leaf(gpa, leaf(5, 10));
    const text = try t.leaf(gpa, .{ .content = .{ .w = 5, .h = 10, .baseline = 8 } });
    t.close(col);
    const out = try l.solve(gpa, t.nodes.items, big);
    try expectEqual(@as(f32, 90), out[text].rect.y);
    try expectEqual(@as(?f32, 98), out[col].baseline);
}

test "a scroll area: viewport, content, clamped offset, clips" {
    var l: Layout = .{};
    defer l.deinit(gpa);
    var t: Tree = .{};
    defer t.deinit(gpa);
    const sv = try t.open(gpa, .{ .w = .grow, .h = .fixed(100), .pad = .all(5), .gap = 10, .overflow_y = .scroll, .scroll_y = 50 });
    var rows: [5]u32 = undefined;
    for (&rows) |*r| r.* = try t.leaf(gpa, .{ .w = .grow, .h = .percent(0.5), .content = .{ .w = 10, .h = 40 } });
    t.close(sv);
    var out = try l.solve(gpa, t.nodes.items, .{ .x = 10, .y = 20, .w = 200, .h = 300 });
    // Percent acts as fit along the scrolling axis; no shrinking: 5 * 40 + 4 * 10 + 10 = 250.
    try expectRect(.{ .x = 10, .y = 20, .w = 200, .h = 100 }, out[sv].rect);
    try expectRect(.{ .x = 10, .y = -30, .w = 200, .h = 250 }, out[sv].content);
    try expectRect(.{ .x = 15, .y = -25, .w = 190, .h = 40 }, out[rows[0]].rect);
    try expectRect(.{ .x = 10, .y = 20, .w = 200, .h = 100 }, out[rows[0]].clip);
    try expect(out[rows[0]].clip.h == 100);
    // Past the end: clamped to the 150 range.
    t.nodes.items[sv].scroll_y = 1e9;
    out = try l.solve(gpa, t.nodes.items, .{ .x = 10, .y = 20, .w = 200, .h = 300 });
    try expectEqual(@as(f32, -130), out[sv].content.y);
    try expectEqual(@as(f32, 20 + 5 - 150 + 4 * 50), out[rows[4]].rect.y);
    t.nodes.items[sv].scroll_y = -5;
    out = try l.solve(gpa, t.nodes.items, .{ .x = 10, .y = 20, .w = 200, .h = 300 });
    try expectEqual(@as(f32, 20), out[sv].content.y);
}

test "a scroll area with little content lets growers fill the viewport" {
    var l: Layout = .{};
    defer l.deinit(gpa);
    var t: Tree = .{};
    defer t.deinit(gpa);
    const sv = try t.open(gpa, .{ .w = .fixed(50), .h = .fixed(100), .overflow_y = .scroll, .scroll_y = 30 });
    const g = try t.leaf(gpa, .{ .h = .grow, .content = .{ .w = 10, .h = 10 } });
    t.close(sv);
    const out = try l.solve(gpa, t.nodes.items, big);
    try expectEqual(@as(f32, 100), out[g].rect.h);
    try expectEqual(@as(f32, 0), out[g].rect.y);
    try expectRect(out[sv].rect, out[sv].content);
}

test "nested clips intersect; a clip on one axis leaves the other open" {
    var l: Layout = .{};
    defer l.deinit(gpa);
    var t: Tree = .{};
    defer t.deinit(gpa);
    const outer = try t.open(gpa, .{ .w = .fixed(100), .h = .fixed(100), .pad = .{ .left = 50 }, .overflow_x = .clip, .overflow_y = .clip });
    const mid = try t.open(gpa, .{ .w = .fixed(100), .h = .fixed(40), .overflow_x = .clip });
    const inner = try t.leaf(gpa, .{ .w = .fixed(300), .h = .fixed(300) });
    t.close(mid);
    t.close(outer);
    const out = try l.solve(gpa, t.nodes.items, .{ .w = 80, .h = 1000 });
    try expectRect(.{ .w = 80, .h = 1000 }, out[outer].clip);
    try expectRect(.{ .w = 80, .h = 100 }, out[mid].clip);
    try expectRect(.{ .x = 50, .w = 30, .h = 100 }, out[inner].clip);
    try expectRect(.{ .x = 50, .w = 300, .h = 300 }, out[mid].content);
    // A clipped axis no longer pushes its parent's floor: the clipped box shrinks below content.
    t.nodes.items[mid].w = .{ .rule = .grow };
    t.nodes.items[outer].w = .{ .rule = .fit };
    const out2 = try l.solve(gpa, t.nodes.items, .{ .w = 80, .h = 1000 });
    try expectEqual(@as(f32, 80), out2[outer].rect.w);
    try expectEqual(@as(f32, 30), out2[mid].rect.w);
}

test "fractional sizes: neighbours share edges exactly" {
    var l: Layout = .{};
    defer l.deinit(gpa);
    var t: Tree = .{};
    defer t.deinit(gpa);
    const row = try t.open(gpa, .{ .dir = .row, .w = .grow, .pad = .{ .left = 0.3 } });
    for (0..7) |k| _ = try t.leaf(gpa, .{ .w = .{ .rule = .grow, .max = if (k == 3) 13.37 else inf }, .content = .{ .w = @as(f32, @floatFromInt(k)) * 1.1, .h = 1 } });
    t.close(row);
    for ([_]f32{ 100, 101.25, 333.333, 1.5, 0.1 }) |w| {
        const out = try l.solve(gpa, t.nodes.items, .{ .x = 0.7, .w = w, .h = 10 });
        var k: usize = 2;
        while (k < out.len) : (k += 1) {
            try expectEqual(out[k - 1].rect.x + out[k - 1].rect.w, out[k].rect.x);
        }
    }
    const out = try l.solve(gpa, t.nodes.items, .{ .w = 100, .h = 10 });
    try expectEqual(@as(f32, 13.37), out[4].rect.w);
    try expect(@abs(out[7].rect.x + out[7].rect.w - 100) < 1e-4);
}

// ---- invalid input, limits, storage ----

test "invalid values fail with the node at fault" {
    var l: Layout = .{};
    defer l.deinit(gpa);
    const nan = std.math.nan(f32);
    const bad = [_]Node{
        .{ .w = .fixed(-1) },
        .{ .w = .fixed(nan) },
        .{ .w = .fixed(inf) },
        .{ .w = .percent(1.5) },
        .{ .h = .percent(nan) },
        .{ .w = .{ .min = 5, .max = 4 } },
        .{ .w = .{ .min = -1 } },
        .{ .w = .{ .max = nan } },
        .{ .pad = .{ .left = -1 } },
        .{ .gap = inf },
        .{ .content = .{ .w = nan } },
        .{ .content = .{ .w = 5, .min_w = 6 } },
        .{ .content = .{ .h = 5, .min_h = -1 } },
        .{ .content = .{ .baseline = inf } },
        .{ .scroll_y = nan },
        .{ .align_x = .baseline },
        .{ .dir = .column, .align_y = .baseline },
    };
    for (bad) |b| {
        var nodes = [_]Node{ .{ .end = 2 }, b };
        nodes[1].end = 2;
        try expectError(error.InvalidValue, l.widths(gpa, &nodes, big));
        try expectEqual(@as(?u32, 1), l.bad);
    }
    try expectError(error.InvalidValue, l.solve(gpa, &.{.{ .end = 1 }}, .{ .w = -1 }));
    try expectError(error.InvalidValue, l.solve(gpa, &.{.{ .end = 1 }}, .{ .x = inf }));
}

test "malformed trees fail" {
    var l: Layout = .{};
    defer l.deinit(gpa);
    const cases = [_][]const Node{
        &.{.{ .end = 0 }},
        &.{.{ .end = 2 }},
        &.{ .{ .end = 1 }, .{ .end = 2 } },
        &.{ .{ .end = 3 }, .{ .end = 3 }, .{ .end = 2 } },
        &.{ .{ .end = 3 }, .{ .end = 2 }, .{ .end = 4 } },
        &.{ .{ .end = 4 }, .{ .end = 2 }, .{ .end = 4 }, .{ .end = 3 } },
    };
    for (cases) |c| try expectError(error.InvalidTree, l.solve(gpa, c, big));
}

test "calls out of order fail" {
    var l: Layout = .{};
    defer l.deinit(gpa);
    try expectError(error.OutOfOrder, l.place());
    try expectError(error.OutOfOrder, l.measured(0, 1, null));
    const nodes = [_]Node{ .{ .end = 2 }, .{ .end = 2 } };
    try l.widths(gpa, &nodes, big);
    try expectError(error.InvalidValue, l.measured(0, 1, null));
    try expectError(error.InvalidValue, l.measured(2, 1, null));
    try expectError(error.InvalidValue, l.measured(1, -1, null));
    try expectError(error.InvalidValue, l.measured(1, std.math.nan(f32), null));
    try expectError(error.InvalidValue, l.measured(1, 1, inf));
    try l.measured(1, 1, null);
    try l.place();
    try expectError(error.OutOfOrder, l.place());
    try expectError(error.InvalidValue, l.widths(gpa, &.{.{ .end = 1, .gap = -1 }}, big));
    try expectError(error.OutOfOrder, l.place());
}

fn chain(t: *Tree, depth: usize) !void {
    t.clear();
    for (0..depth) |_| _ = try t.open(gpa, .{ .pad = .all(0.5), .w = .grow });
    var k = depth;
    while (k > 0) {
        k -= 1;
        t.close(@intCast(k));
    }
}

test "zero depth permits only the empty tree" {
    var l: Layout = .{ .limits = .{ .depth = 0 } };
    defer l.deinit(gpa);
    try expectEqual(@as(usize, 0), (try l.solve(gpa, &.{}, big)).len);
    try expectError(error.TooDeep, l.solve(gpa, &.{.{ .end = 1 }}, big));
    try expectEqual(@as(?u32, 0), l.bad);
}

test "limits: node count and depth fail before any work" {
    var l: Layout = .{ .limits = .{ .nodes = 100, .depth = 50 } };
    defer l.deinit(gpa);
    var t: Tree = .{};
    defer t.deinit(gpa);
    try chain(&t, 50);
    const out = try l.solve(gpa, t.nodes.items, big);
    try expectEqual(@as(f32, 50), out[0].rect.h);
    try expectEqual(@as(f32, 1000 - 49), out[49].rect.w);
    try chain(&t, 51);
    try expectError(error.TooDeep, l.solve(gpa, t.nodes.items, big));
    try expectEqual(@as(?u32, 50), l.bad);
    t.clear();
    const r = try t.open(gpa, .{});
    for (0..100) |_| _ = try t.leaf(gpa, .{});
    t.close(r);
    try expectError(error.TooManyNodes, l.solve(gpa, t.nodes.items, big));
}

test "a failed frame leaves the last boxes readable" {
    var fa: std.testing.FailingAllocator = .init(gpa, .{});
    const a = fa.allocator();
    var l: Layout = .{};
    defer l.deinit(a);
    const good = [_]Node{ .{ .end = 2, .dir = .row }, .{ .end = 2, .content = .{ .w = 33, .h = 4 } } };
    _ = try l.solve(a, &good, big);
    const bad = [_]Node{ .{ .end = 2 }, .{ .end = 2, .content = .{ .w = -1 } } };
    try expectError(error.InvalidValue, l.solve(a, &bad, big));
    try expectEqual(@as(f32, 33), l.boxes()[1].rect.w);
    var many: [64]Node = @splat(.{});
    for (&many, 0..) |*n, k| n.end = if (k == 0) 64 else @intCast(k + 1);
    fa.fail_index = fa.alloc_index;
    fa.resize_fail_index = 0;
    try expectError(error.OutOfMemory, l.solve(a, &many, big));
    try expectEqual(@as(usize, 2), l.boxes().len);
    try expectEqual(@as(f32, 33), l.boxes()[1].rect.w);
}

test "steady frames allocate nothing" {
    var fa: std.testing.FailingAllocator = .init(gpa, .{});
    const a = fa.allocator();
    var l: Layout = .{};
    defer l.deinit(a);
    var t: Tree = .{};
    defer t.deinit(gpa);
    try settings(&t, 30);
    _ = try l.solve(a, t.nodes.items, .{ .w = 800, .h = 600 });
    const allocs = fa.allocations;
    for (0..20) |k| {
        _ = try l.solve(a, t.nodes.items, .{ .w = 800 - @as(f32, @floatFromInt(k)), .h = 600 });
    }
    try expectEqual(allocs, fa.allocations);
    try expect(l.retained() < 2 * 120 * t.nodes.items.len);
}

/// A settings page: a header, `rows` rows of label, description and control, in a scroll area.
pub fn settings(t: *Tree, rows: usize) !void {
    t.clear();
    const root = try t.open(gpa, .{ .w = .grow, .h = .grow });
    _ = try t.leaf(gpa, .{ .w = .grow, .pad = .all(12), .content = .{ .w = 120, .h = 28, .baseline = 22 } });
    const list = try t.open(gpa, .{ .w = .grow, .h = .grow, .pad = .xy(16, 8), .gap = 4, .overflow_y = .scroll, .scroll_y = 40 });
    for (0..rows) |k| {
        const row = try t.open(gpa, .{ .dir = .row, .w = .grow, .pad = .all(8), .gap = 12, .align_y = .center });
        const text = try t.open(gpa, .{ .w = .grow, .gap = 2 });
        _ = try t.leaf(gpa, .{ .content = .{ .w = 80 + @as(f32, @floatFromInt(k % 7)) * 9, .h = 18, .baseline = 14 } });
        _ = try t.leaf(gpa, .{ .w = .grow, .content = .{ .w = 300, .min_w = 60, .h = 16, .baseline = 12 } });
        t.close(text);
        _ = try t.leaf(gpa, .{ .w = .fixed(44), .h = .fixed(24) });
        t.close(row);
    }
    t.close(list);
    t.close(root);
}

test "a settings page lays out at narrow and wide sizes" {
    var l: Layout = .{};
    defer l.deinit(gpa);
    var t: Tree = .{};
    defer t.deinit(gpa);
    try settings(&t, 60);
    try expectEqual(@as(usize, 303), t.nodes.items.len);
    for ([_]f32{ 300, 1600 }) |w| {
        const out = try l.solve(gpa, t.nodes.items, .{ .w = w, .h = 600 });
        try expectEqual(w, out[0].rect.w);
        const list = out[2];
        try expectEqual(@as(f32, 600 - 52), list.rect.h);
        try expect(list.content.h > list.rect.h);
        // Every control sits at the right edge of its row, inside the list's padding.
        var i: usize = 3;
        while (i < out.len) : (i = t.nodes.items[i].end) {
            const ctl = out[t.nodes.items[i].end - 1];
            try expectEqual(w - 16 - 8, ctl.rect.x + ctl.rect.w);
            try expectEqual(list.rect, ctl.clip);
        }
    }
}

// ---- random trees against a reference ----

const Ref = struct {
    nodes: []const Node,
    fit: [][2]f64,
    floor: [][2]f64,
    size: [][2]f64,
    rect: [][4]f64,
    clip: [][4]f64,
    content: [][4]f64,

    fn get(n: Node, a: usize) Size {
        return if (a == 0) n.w else n.h;
    }
    fn ov(n: Node, a: usize) layout.Overflow {
        return if (a == 0) n.overflow_x else n.overflow_y;
    }
    fn padSum(n: Node, a: usize) f64 {
        return if (a == 0) n.pad.left + n.pad.right else n.pad.top + n.pad.bottom;
    }
    fn clampS(s: Size, v: f64) f64 {
        return @min(@max(v, s.min), s.max);
    }
    fn mainOf(n: Node) ?usize {
        return switch (n.dir) {
            .row => 0,
            .column => 1,
            .stack => null,
        };
    }
    fn kids(r: Ref, i: usize, buf: []usize) []usize {
        var k: usize = 0;
        var c = i + 1;
        while (c < r.nodes[i].end) : (c = r.nodes[c].end) {
            buf[k] = c;
            k += 1;
        }
        return buf[0..k];
    }
    fn contrib(r: Ref, c: usize, a: usize, scrolls: bool) f64 {
        const s = get(r.nodes[c], a);
        return switch (s.rule) {
            .fixed => |v| clampS(s, v),
            .percent => if (scrolls) r.fit[c][a] else s.min,
            else => r.fit[c][a],
        };
    }
    fn measure(r: Ref, i: usize, a: usize) void {
        const n = r.nodes[i];
        var buf: [16]usize = undefined;
        const ks = r.kids(i, &buf);
        for (ks) |c| r.measure(c, a);
        var pref: f64 = 0;
        var floor: f64 = 0;
        if (ks.len == 0) {
            pref = if (a == 0) n.content.w else n.content.h;
            floor = if (a == 0) n.content.min_w orelse n.content.w else n.content.min_h orelse n.content.h;
        } else for (ks) |c| {
            if (mainOf(n) == a) {
                pref += r.contrib(c, a, ov(n, a) == .scroll);
                floor += r.floor[c][a];
            } else {
                pref = @max(pref, r.contrib(c, a, ov(n, a) == .scroll));
                floor = @max(floor, r.floor[c][a]);
            }
        }
        if (mainOf(n) == a and ks.len > 1) {
            pref += n.gap * @as(f64, @floatFromInt(ks.len - 1));
            floor += n.gap * @as(f64, @floatFromInt(ks.len - 1));
        }
        const s = get(n, a);
        r.fit[i][a] = clampS(s, pref + padSum(n, a));
        r.floor[i][a] = switch (s.rule) {
            .fixed => |v| clampS(s, v),
            .percent => s.min,
            else => clampS(s, if (ov(n, a) != .visible) padSum(n, a) else floor + padSum(n, a)),
        };
    }
    fn across(r: Ref, c: usize, a: usize, inner: f64, scrolls: bool) f64 {
        const s = get(r.nodes[c], a);
        return switch (s.rule) {
            .fixed => |v| clampS(s, v),
            .percent => |f| if (scrolls) r.fit[c][a] else clampS(s, f * inner),
            .grow => clampS(s, @max(inner, if (scrolls) r.fit[c][a] else r.floor[c][a])),
            .fit => if (scrolls) r.fit[c][a] else @max(@min(r.fit[c][a], inner), r.floor[c][a]),
        };
    }
    /// Finds by bisection the level where the moved children have taken `amount`.
    fn level(r: Ref, ks: []usize, a: usize, amount: f64, grow: bool) void {
        const Moved = struct {
            fn at(rr: Ref, kk: []usize, ax: usize, lv: f64, g: bool, base: []const f64) f64 {
                var sum: f64 = 0;
                for (kk, base) |c, b| sum += @abs(rr.moved(c, ax, lv, g, b) - b);
                return sum;
            }
        };
        var base: [16]f64 = undefined;
        for (ks, 0..) |c, k| base[k] = r.size[c][a];
        var lo: f64 = -1e7;
        var hi: f64 = 1e7;
        if (Moved.at(r, ks, a, if (grow) hi else lo, grow, base[0..ks.len]) <= amount) {
            lo = if (grow) hi else lo;
            hi = lo;
        }
        for (0..200) |_| {
            const mid = (lo + hi) / 2;
            const m = Moved.at(r, ks, a, mid, grow, base[0..ks.len]);
            if ((m < amount) == grow) lo = mid else hi = mid;
        }
        for (ks, 0..) |c, k| r.size[c][a] = r.moved(c, a, (lo + hi) / 2, grow, base[k]);
    }
    fn moved(r: Ref, c: usize, a: usize, lv: f64, grow: bool, b: f64) f64 {
        const s = get(r.nodes[c], a);
        if (grow) {
            if (s.rule != .grow) return b;
            return @max(b, @min(lv, s.max));
        }
        if (s.rule != .grow and s.rule != .fit) return b;
        return @min(b, @max(lv, r.floor[c][a]));
    }
    fn assign(r: Ref, i: usize, a: usize) void {
        const n = r.nodes[i];
        var buf: [16]usize = undefined;
        const ks = r.kids(i, &buf);
        const inner = @max(0, r.size[i][a] - padSum(n, a));
        const scrolls = ov(n, a) == .scroll;
        if (mainOf(n) == a) {
            const gaps = if (ks.len > 1) n.gap * @as(f64, @floatFromInt(ks.len - 1)) else 0;
            var total: f64 = 0;
            for (ks) |c| {
                const s = get(r.nodes[c], a);
                r.size[c][a] = switch (s.rule) {
                    .fixed => |v| clampS(s, v),
                    .percent => |f| if (scrolls) r.fit[c][a] else clampS(s, f * @max(0, inner - gaps)),
                    else => r.fit[c][a],
                };
                total += r.size[c][a];
            }
            const free = inner - gaps - total;
            if (free > 0) r.level(ks, a, free, true) else if (free < 0 and !scrolls) r.level(ks, a, -free, false);
        } else for (ks) |c| {
            r.size[c][a] = r.across(c, a, inner, scrolls);
        }
        for (ks) |c| r.assign(c, a);
    }
    fn alignOff(how: layout.Align, inner: f64, size: f64) f64 {
        const spare = @max(0, inner - size);
        return switch (how) {
            .start => 0,
            .end => spare,
            else => spare / 2,
        };
    }
    fn place(r: Ref, i: usize, x: f64, y: f64, clip: [4]f64) void {
        const n = r.nodes[i];
        var buf: [16]usize = undefined;
        const ks = r.kids(i, &buf);
        r.rect[i] = .{ x, y, r.size[i][0], r.size[i][1] };
        r.clip[i] = clip;
        var own = clip;
        var origin: [2]f64 = undefined;
        for (0..2) |a| {
            const inner = @max(0, r.size[i][a] - padSum(n, a));
            var span: f64 = 0;
            if (ks.len == 0) {
                span = if (a == 0) n.content.min_w orelse n.content.w else n.content.min_h orelse n.content.h;
            } else if (mainOf(n) == a) {
                for (ks) |c| span += r.size[c][a];
                span += n.gap * @as(f64, @floatFromInt(ks.len - 1));
            } else for (ks) |c| {
                const al = if (a == 0) n.align_x else n.align_y;
                span = @max(span, alignOff(al, inner, r.size[c][a]) + r.size[c][a]);
            }
            const full = @max(r.size[i][a], padSum(n, a) + span);
            const want: f64 = if (a == 0) n.scroll_x else n.scroll_y;
            const off: f64 = if (ov(n, a) == .scroll) @min(@max(want, 0), full - r.size[i][a]) else 0;
            const start = r.rect[i][a] - off;
            r.content[i][a] = start;
            r.content[i][a + 2] = full;
            origin[a] = start + (if (a == 0) n.pad.left else n.pad.top);
            if (ov(n, a) != .visible) {
                const lo = @max(own[a], r.rect[i][a]);
                const hi = @max(@min(own[a] + own[a + 2], r.rect[i][a] + r.size[i][a]), lo);
                own[a] = lo;
                own[a + 2] = hi - lo;
            }
            if (mainOf(n) == a) {
                const al = if (a == 0) n.align_x else n.align_y;
                origin[a] += alignOff(al, inner, span);
            }
        }
        var pos: [2]f64 = origin;
        for (ks) |c| {
            var at: [2]f64 = undefined;
            for (0..2) |a| {
                if (mainOf(n) == a) {
                    at[a] = pos[a];
                    pos[a] += r.size[c][a] + n.gap;
                } else {
                    const inner = @max(0, r.size[i][a] - padSum(n, a));
                    const al = if (a == 0) n.align_x else n.align_y;
                    at[a] = origin[a] + alignOff(al, inner, r.size[c][a]);
                }
            }
            r.place(c, at[0], at[1], own);
        }
    }
};

fn randomTree(rand: std.Random, t: *Tree, depth: u32) anyerror!void {
    const kids: u32 = if (depth >= 4) 0 else rand.uintLessThan(u32, if (depth == 0) 6 else 5);
    var n: Node = .{};
    n.dir = rand.enumValue(layout.Dir);
    inline for (.{ &n.w, &n.h }) |s| {
        s.rule = switch (rand.uintLessThan(u8, 6)) {
            0, 1 => .fit,
            2, 3 => .grow,
            4 => .{ .fixed = @floatFromInt(rand.uintLessThan(u32, 200)) },
            else => .{ .percent = @as(f32, @floatFromInt(rand.uintLessThan(u32, 101))) / 100 },
        };
        if (rand.boolean()) s.min = @floatFromInt(rand.uintLessThan(u32, 60));
        if (rand.boolean()) s.max = s.min + @as(f32, @floatFromInt(rand.uintLessThan(u32, 150)));
    }
    if (rand.uintLessThan(u8, 3) == 0) n.pad = .{ .left = rand.float(f32) * 10, .top = 3, .right = 0.5, .bottom = rand.float(f32) * 30 };
    if (rand.boolean()) n.gap = @floatFromInt(rand.uintLessThan(u32, 12));
    n.align_x = @fromBackingInt(@intCast(rand.uintLessThan(u8, 3)));
    n.align_y = @fromBackingInt(@intCast(rand.uintLessThan(u8, 3)));
    n.overflow_x = @fromBackingInt(@intCast(rand.uintLessThan(u8, 3)));
    n.overflow_y = @fromBackingInt(@intCast(rand.uintLessThan(u8, 3)));
    n.scroll_x = rand.float(f32) * 300 - 20;
    n.scroll_y = rand.float(f32) * 300 - 20;
    const cw: f32 = rand.float(f32) * 250;
    const ch: f32 = rand.float(f32) * 80;
    n.content = .{ .w = cw, .min_w = cw * rand.float(f32), .h = ch, .min_h = if (rand.boolean()) ch else 0 };
    const i = try t.open(gpa, n);
    for (0..kids) |_| try randomTree(rand, t, depth + 1);
    t.close(i);
}

fn near(a: f32, b: f64) bool {
    return @abs(@as(f64, a) - b) <= 2e-3 * (1 + @abs(b));
}

fn nearRect(a: Rect, b: [4]f64) bool {
    return near(a.x, b[0]) and near(a.y, b[1]) and near(a.w, b[2]) and near(a.h, b[3]);
}

/// A row of up to 15 leaves with small whole sizes, so starts, caps and floors tie often.
fn randomRow(rand: std.Random, t: *Tree, depth: u32) !void {
    _ = depth;
    const r = try t.open(gpa, .{
        .dir = if (rand.boolean()) .row else .column,
        .w = .fixed(@floatFromInt(rand.uintLessThan(u32, 120))),
        .h = .fixed(@floatFromInt(rand.uintLessThan(u32, 120))),
        .gap = @floatFromInt(rand.uintLessThan(u32, 3)),
        .overflow_y = if (rand.uintLessThan(u8, 4) == 0) .scroll else .visible,
    });
    for (0..rand.uintLessThan(u32, 16)) |_| {
        var n: Node = .{};
        inline for (.{ &n.w, &n.h }) |s| {
            s.rule = switch (rand.uintLessThan(u8, 5)) {
                0 => .fit,
                1, 2 => .grow,
                3 => .{ .fixed = @floatFromInt(rand.uintLessThan(u32, 8)) },
                else => .{ .percent = @as(f32, @floatFromInt(rand.uintLessThan(u32, 5))) / 4 },
            };
            if (rand.boolean()) s.min = @floatFromInt(rand.uintLessThan(u32, 4));
            if (rand.boolean()) s.max = s.min + @as(f32, @floatFromInt(rand.uintLessThan(u32, 12)));
        }
        const cw: f32 = @floatFromInt(rand.uintLessThan(u32, 12));
        const ch: f32 = @floatFromInt(rand.uintLessThan(u32, 12));
        n.content = .{ .w = cw, .min_w = @floor(cw * rand.float(f32)), .h = ch, .min_h = @floor(ch * rand.float(f32)) };
        _ = try t.leaf(gpa, n);
    }
    t.close(r);
}

/// Lays out `rounds` trees from `gen` and compares every box with `Ref`.
fn compareRandom(seed: u64, rounds: usize, gen: *const fn (std.Random, *Tree, u32) anyerror!void) !usize {
    var prng: std.Random.DefaultPrng = .init(seed);
    const rand = prng.random();
    var l: Layout = .{};
    defer l.deinit(gpa);
    var t: Tree = .{};
    defer t.deinit(gpa);
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var nodes_seen: usize = 0;
    for (0..rounds) |round| {
        _ = arena.reset(.retain_capacity);
        const a = arena.allocator();
        t.clear();
        try gen(rand, &t, 0);
        const nodes = t.nodes.items;
        nodes_seen += nodes.len;
        const area: Rect = .{ .x = rand.float(f32) * 10, .y = 2, .w = rand.float(f32) * 600, .h = rand.float(f32) * 400 };
        const out = try l.solve(gpa, nodes, area);
        const r: Ref = .{
            .nodes = nodes,
            .fit = try a.alloc([2]f64, nodes.len),
            .floor = try a.alloc([2]f64, nodes.len),
            .size = try a.alloc([2]f64, nodes.len),
            .rect = try a.alloc([4]f64, nodes.len),
            .clip = try a.alloc([4]f64, nodes.len),
            .content = try a.alloc([4]f64, nodes.len),
        };
        for (0..2) |ax| {
            r.measure(0, ax);
            const len: f64 = if (ax == 0) area.w else area.h;
            r.size[0][ax] = r.across(0, ax, len, false);
            r.assign(0, ax);
        }
        r.place(0, area.x, area.y, .{ area.x, area.y, area.w, area.h });
        for (out, 0..) |b, k| {
            if (!nearRect(b.rect, r.rect[k]) or !nearRect(b.clip, r.clip[k]) or !nearRect(b.content, r.content[k])) {
                std.debug.print("round {d} node {d}/{d}: {any}\n {any}\n {any}\n {any}\n", .{ round, k, nodes.len, nodes[k], b, r.rect[k], r.content[k] });
                return error.TestExpectedEqual;
            }
        }
    }
    return nodes_seen;
}

test "random trees agree with the reference" {
    try expect(try compareRandom(0x7a75_1a40, 3000, randomTree) > 20_000);
}

test "random rows with tied breakpoints agree with the reference" {
    try expect(try compareRandom(0x51de_b0a7, 3000, randomRow) > 20_000);
}

test "pathological: many zero-size, unbounded and fully capped children" {
    var l: Layout = .{};
    defer l.deinit(gpa);
    var t: Tree = .{};
    defer t.deinit(gpa);
    const r = try t.open(gpa, .{ .dir = .row, .w = .fixed(1e6) });
    for (0..2000) |k| _ = try t.leaf(gpa, .{ .w = .{ .rule = .grow, .max = if (k % 2 == 0) inf else 0 } });
    t.close(r);
    var out = try l.solve(gpa, t.nodes.items, .{ .w = 1e6, .h = 1 });
    try expectEqual(@as(f32, 1000), out[1].rect.w);
    try expectEqual(@as(f32, 0), out[2].rect.w);
    for (t.nodes.items[1..]) |*n| n.w.max = 0;
    out = try l.solve(gpa, t.nodes.items, .{ .w = 1e6, .h = 1 });
    try expectEqual(@as(f32, 0), out[2000].rect.x);
    try expectEqual(@as(f32, 0), out[0].rect.h);
    // Every length at the bound, on the most nodes allowed: still finite everywhere.
    const m = layout.max_length;
    t.clear();
    const r2 = try t.open(gpa, .{ .dir = .row, .gap = m, .pad = .all(m) });
    for (0..l.limits.nodes - 1) |_| _ = try t.leaf(gpa, .{ .w = .grow, .pad = .all(m), .content = .{ .w = m, .h = m, .baseline = m } });
    t.close(r2);
    out = try l.solve(gpa, t.nodes.items, .{ .x = -m, .y = m, .w = m, .h = m });
    for (out) |b| {
        inline for (.{ b.rect, b.clip, b.content }) |q| {
            try expect(std.math.isFinite(q.x) and std.math.isFinite(q.y) and std.math.isFinite(q.w) and std.math.isFinite(q.h));
        }
        try expect(std.math.isFinite(b.baseline.?));
    }
    // One step past it fails.
    t.nodes.items[1].content.w = m * 2;
    try expectError(error.InvalidValue, l.solve(gpa, t.nodes.items, big));
    try expectError(error.InvalidValue, l.solve(gpa, &.{.{ .end = 1 }}, .{ .w = m * 2 }));
}

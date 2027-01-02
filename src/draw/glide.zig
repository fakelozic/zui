//! Gliding: text and round boxes that move are drawn between pixels, not from one pixel row to the
//! next. At rest everything sits on whole pixels and is sharp, but something that eases to a stop
//! moves less than a pixel a frame: on whole pixels it stands still for some frames, jumps, and its
//! text moves at other times than its box.
//!
//! `Glide.mark` compares a frame's list with that of the picture before and marks what moved by a part of a
//! pixel (`Text.moving`, `Box.moving`). `zui.ui` calls it while something animates; the frame that
//! ends the movement isn't one of those, so it is drawn sharp.
//!
//! A box that glides one way only stays on whole pixels the other way. Otherwise one that lies between two pixel
//! rows and slides sideways would go up a pixel as it starts, and down again as it stops.

const std = @import("std");
const geom = @import("geom.zig");
const list_mod = @import("list.zig");
const List = list_mod.List;
const Rect = geom.Rect;
const Scale = geom.Scale;

/// The most device pixels per frame that still glide. Past it nobody sees parts of a pixel, and a
/// list that jumps a row stays sharp.
pub const max_step = 24;

/// Less than this, in device pixels, isn't a movement: what the sums of a place may be off by on a screen 8192 wide, twice over. It is
/// the step of one picture, so it has to be small: 1/64 was 2 px a second at 144 Hz, and what came to rest slowly went in whole pixels.
const least_step = 1.0 / 512.0;

/// Remembers where text and boxes were in the picture before, and where they are in this one.
pub const Glide = struct {
    gpa: std.mem.Allocator,
    last: Frame = .{},
    now: Frame = .{},
    scale: Scale = .one,
    /// The time `now` is for.
    at: u64 = 0,

    const Element = struct { key: u64, first: u32 };
    /// A box's four edges, or a text's baseline twice and nothing else.
    const Place = struct { edges: [4]f32 };
    const Frame = struct {
        elements: std.ArrayList(Element) = .empty,
        /// One for each command.
        places: std.ArrayList(Place) = .empty,

        fn clear(f: *Frame) void {
            f.elements.clearRetainingCapacity();
            f.places.clearRetainingCapacity();
        }
    };
    /// Where a command is that never glides.
    const still: Place = .{ .edges = @splat(std.math.nan(f32)) };

    /// Memory comes from `gpa`; the first frame has nothing to compare with.
    pub fn init(gpa: std.mem.Allocator) Glide {
        return .{ .gpa = gpa };
    }

    /// Frees its memory.
    pub fn deinit(g: *Glide) void {
        for ([_]*Frame{ &g.last, &g.now }) |f| {
            f.elements.deinit(g.gpa);
            f.places.deinit(g.gpa);
        }
        g.* = undefined;
    }

    /// Forgets the last frame.
    pub fn forget(g: *Glide) void {
        g.last.clear();
        g.now.clear();
    }

    /// Marks what glides in `l`, the picture of the time `at`, when something is `animating`, and remembers it. Out of
    /// memory only means that nothing glides.
    ///
    /// A picture is often built twice, the second time with what a click or a drag changed. Both are for one time, and both are
    /// compared with the picture before: compared with each other nothing would have moved.
    pub fn mark(g: *Glide, l: *List, scale: Scale, animating: bool, at: u64) void {
        if (at != g.at) std.mem.swap(Frame, &g.last, &g.now);
        g.at = at;
        // Nothing moves and nothing was remembered: most frames.
        if (!animating) return g.forget();
        if (g.scale.per120 != scale.per120) g.forget();
        g.scale = scale;
        g.remember(l, scale) catch return g.forget();
        const old = g.last.elements.items;
        // Lists hardly change their order: the next element is nearly always the next one then.
        var next: usize = 0;
        // After many at once went, it is further on. Looked for as far as one walk over the whole list.
        var left = old.len;
        for (g.now.elements.items, 0..) |e, i| {
            const j = find(old, e.key, next) orelse far: {
                const from = @min(old.len, next + near);
                for (old[from..][0..@min(left, old.len - from)], from..) |o, place_| {
                    left -= 1;
                    if (o.key == e.key) break :far place_;
                }
                continue;
            };
            next = j + 1;
            const from = g.last.places.items[old[j].first..if (j + 1 < old.len) old[j + 1].first else g.last.places.items.len];
            const end = if (i + 1 < g.now.elements.items.len) g.now.elements.items[i + 1].first else g.now.places.items.len;
            const n = @min(from.len, end - e.first);
            for (from[0..n], g.now.places.items[e.first..][0..n], l.commands.items[e.first..][0..n]) |a, b, *cmd| {
                if (!glides(a, b)) continue;
                switch (cmd.*) {
                    .box => |*x| {
                        // A dot is always where it is.
                        if (x.moving) continue;
                        x.moving = true;
                        const sharp = x.rect.snapped(scale);
                        if (stands(a, b, 0)) {
                            x.rect.x = sharp.x;
                            x.rect.w = sharp.w;
                        }
                        if (stands(a, b, 1)) {
                            x.rect.y = sharp.y;
                            x.rect.h = sharp.h;
                        }
                    },
                    .text => |*t| t.moving = true,
                    else => {},
                }
            }
        }
    }

    fn remember(g: *Glide, l: *const List, scale: Scale) error{OutOfMemory}!void {
        g.now.clear();
        try g.now.places.ensureTotalCapacity(g.gpa, l.commands.items.len);
        var groups = l.groups();
        while (groups.next()) |group| {
            try g.now.elements.append(g.gpa, .{ .key = group.key, .first = @intCast(group.first) });
            for (l.commands.items[group.first..group.end]) |*cmd| g.now.places.appendAssumeCapacity(switch (cmd.*) {
                // Square plain boxes are backgrounds and panes: side by side, two soft edges
                // would let a line of what is behind them through.
                .box => |b| if (b.style.radius > 0 or b.style.border.width > 0) place(b.rect, scale) else still,
                .text => |t| .{ .edges = @splat(scale.px(t.baseline)) },
                else => still,
            });
        }
    }

    fn place(r: Rect, scale: Scale) Place {
        return .{ .edges = .{ scale.px(r.x), scale.px(r.y), scale.px(r.right()), scale.px(r.bottom()) } };
    }

    /// How far `find` looks.
    const near = 64;

    /// `key` in `old`, looking from `from` on, then a little before it.
    fn find(old: []const Element, key: u64, from: usize) ?usize {
        for (old[@min(from, old.len)..@min(from + near, old.len)], from..) |e, i| if (e.key == key) return i;
        const back = from -| near;
        for (old[back..@min(from, old.len)], back..) |e, i| if (e.key == key) return i;
        return null;
    }

    /// Both edges of a box are where they were: the left and the right one (0), or the upper and the lower one (1).
    fn stands(a: Place, b: Place, way: usize) bool {
        return @max(@abs(a.edges[way] - b.edges[way]), @abs(a.edges[way + 2] - b.edges[way + 2])) <= least_step;
    }

    /// An edge moved by a part of a pixel, and none jumped.
    fn glides(a: Place, b: Place) bool {
        const V = @Vector(4, f32);
        const d = @abs(@as(V, b.edges) - @as(V, a.edges));
        // NaN is never within reach.
        if (!@reduce(.And, d <= @as(V, @splat(max_step)))) return false;
        const part = @abs(d - @round(d));
        return @reduce(.Or, part > @as(V, @splat(least_step)));
    }
};

const testing = std.testing;

fn card(l: *List, key: u64, y: f32) !void {
    try l.element(key);
    try l.box(.{ .x = 10, .y = y, .w = 200, .h = 40 }, .{ .fill = .white, .radius = 8 }, null);
    try l.text(.{ .bounds = .{ .x = 20, .y = y + 8, .w = 100, .h = 16 }, .x = 20, .baseline = y + 20, .face = 0, .size = 14, .color = .black }, "Settings");
    try l.box(.{ .x = 0, .y = y, .w = 400, .h = 90 }, .{ .fill = .black }, null);
}

test "what moves by a part of a pixel glides; whole steps, jumps, and rest are sharp" {
    var l: List = .init(testing.allocator);
    defer l.deinit();
    var g: Glide = .init(testing.allocator);
    defer g.deinit();
    const Step = struct { y: f32, animating: bool = true, glides: bool };
    for ([_]Step{
        .{ .y = 100, .glides = false }, // nothing to compare with
        .{ .y = 100.3, .glides = true },
        .{ .y = 100.3, .glides = false }, // stands still
        .{ .y = 103.3, .glides = false }, // whole pixels
        .{ .y = 140.7, .glides = false }, // a jump
        .{ .y = 142.2, .glides = true },
        .{ .y = 142.9, .animating = false, .glides = false }, // the last frame
        .{ .y = 143.5, .glides = false }, // the first again
        .{ .y = 143.9, .glides = true },
    }, 0..) |s, i| {
        l.reset();
        // Another element comes and goes in front of it.
        if (i % 2 == 0) try card(&l, 5, 300);
        try card(&l, 9, s.y);
        g.mark(&l, .one, s.animating, i);
        const mine = l.commands.items[l.commands.items.len - 3 ..];
        try testing.expectEqual(s.glides, mine[0].box.moving);
        try testing.expectEqual(s.glides, mine[1].text.moving);
        try testing.expect(!mine[2].box.moving);
        if (i % 2 == 0) try testing.expect(!l.commands.items[0].box.moving and !l.commands.items[1].text.moving);
    }
    // Another scale is another grid.
    l.reset();
    try card(&l, 9, 144.2);
    g.mark(&l, .{ .per120 = 150 }, true, 100);
    try testing.expect(!l.commands.items[0].box.moving);
}

test "a picture that is built twice glides as if it was built once" {
    for ([_]usize{ 1, 2, 3 }) |builds| {
        var l: List = .init(testing.allocator);
        defer l.deinit();
        var g: Glide = .init(testing.allocator);
        defer g.deinit();
        for (0..20) |i| for (0..builds) |_| {
            l.reset();
            try card(&l, 9, 100 + 0.3 * @as(f32, @floatFromInt(i)));
            g.mark(&l, .one, true, i);
            try testing.expectEqual(i > 0, l.commands.items[0].box.moving);
            try testing.expectEqual(i > 0, l.commands.items[1].text.moving);
        };
    }
}

test "what moves very slowly glides too, at 240 pictures a second" {
    var l: List = .init(testing.allocator);
    defer l.deinit();
    var g: Glide = .init(testing.allocator);
    defer g.deinit();
    for (0..240) |i| {
        l.reset();
        // 1 px a second, at the far end of a wide screen.
        try card(&l, 9, 4000 + @as(f32, @floatFromInt(i)) / 240.0);
        g.mark(&l, .one, true, i);
        try testing.expectEqual(i > 0, l.commands.items[0].box.moving);
    }
}

test "what is left of a list glides on, however many went at once" {
    for ([_]usize{ 1, 64, 65, 100, 512 }) |gone| {
        var l: List = .init(testing.allocator);
        defer l.deinit();
        var g: Glide = .init(testing.allocator);
        defer g.deinit();
        for (0..gone + 128) |i| try card(&l, i + 1, @as(f32, @floatFromInt(i)) * 50);
        g.mark(&l, .one, true, 0);
        l.reset();
        for (gone..gone + 128) |i| try card(&l, i + 1, @as(f32, @floatFromInt(i)) * 50 + 0.4);
        g.mark(&l, .one, true, 1);
        for (0..128) |i| try testing.expect(l.commands.items[3 * i].box.moving and l.commands.items[3 * i + 1].text.moving);
    }
}

test "a dot stays where it is, moving or not" {
    var l: List = .init(testing.allocator);
    defer l.deinit();
    var g: Glide = .init(testing.allocator);
    defer g.deinit();
    for ([_]f32{ 10.3, 10.3, 10.7, 13.7 }, 0..) |x, i| {
        l.reset();
        try l.element(1);
        try l.circle(x, 20.4, 5, .white);
        const as_drawn = l.commands.items[0].box;
        g.mark(&l, .one, true, i);
        try testing.expectEqual(as_drawn, l.commands.items[0].box);
        try testing.expect(as_drawn.moving);
    }
}

test "a box that slides one way stays on whole pixels the other way" {
    var l: List = .init(testing.allocator);
    defer l.deinit();
    for ([_]u32{ 120, 150, 180, 240 }) |per| for ([_]bool{ false, true }) |down| {
        const scale: Scale = .{ .per120 = per };
        var g: Glide = .init(testing.allocator);
        defer g.deinit();
        // It lies between two pixels, and slides, and grows a little.
        for (0..30) |i| {
            const on = 40.3 + 1.37 * @as(f32, @floatFromInt(i));
            const long = 60 + 0.21 * @as(f32, @floatFromInt(i));
            const rect: Rect = if (down) .{ .x = 20.92, .y = on, .w = 28, .h = long } else .{ .x = on, .y = 20.92, .w = long, .h = 28 };
            l.reset();
            try l.element(1);
            try l.box(rect, .{ .fill = .white, .radius = 8 }, .{ .dy = 1, .blur = 3, .color = .black });
            g.mark(&l, scale, true, i);
            const got = l.commands.items[0].box;
            try testing.expectEqual(i > 0, got.moving);
            if (i == 0) continue;
            const sharp = rect.snapped(scale);
            if (down) {
                try testing.expectEqual([2]f32{ sharp.x, sharp.w }, [2]f32{ got.rect.x, got.rect.w });
                try testing.expectEqual([2]f32{ rect.y, rect.h }, [2]f32{ got.rect.y, got.rect.h });
            } else {
                try testing.expectEqual([2]f32{ sharp.y, sharp.h }, [2]f32{ got.rect.y, got.rect.h });
                try testing.expectEqual([2]f32{ rect.x, rect.w }, [2]f32{ got.rect.x, got.rect.w });
            }
        }
    };
}

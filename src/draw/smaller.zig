//! Big pictures drawn small, kept from one redraw to the next. `Canvas.image` reads all of a picture each
//! time it makes it smaller: 180 µs for one of 512 px. `Smaller` keeps what came out, so the same picture at the
//! same size is only copied. The pixels are the same with and without it.
//! docs/concepts/drawing.md#sharp-pictures-symbols-and-edges

const std = @import("std");
const canvas_mod = @import("canvas.zig");
const geom = @import("geom.zig");
const list_mod = @import("list.zig");

const DeviceRect = geom.DeviceRect;
const Image = canvas_mod.Image;

/// Give one to every `replay` of a window (`ReplayOptions.smaller`); `zui.run` does. Only for pictures with an `id`, which
/// says when their pixels change.
pub const Smaller = struct {
    gpa: std.mem.Allocator,
    kept: std.ArrayList(Kept) = .empty,
    bytes: usize = 0,
    /// Counts the redraws.
    round: u64 = 0,
    /// The most memory for pictures.
    room: usize = 8 * 1024 * 1024,

    /// The most pictures at once.
    pub const most = 256;
    /// After so many redraws without it, a picture goes.
    pub const rounds = 240;
    /// A picture with fewer pixels than this is quicker made smaller than looked up.
    const least = 32 * 32;

    const Key = struct { from: usize, id: u64, width: u32, height: u32, stride: u32, w: u32, h: u32 };
    /// No pixels: seen once at this size, which may be on its way to another.
    const Kept = struct { key: Key, pixels: []u32 = &.{}, used: u64 };

    /// Frees every picture.
    pub fn deinit(s: *Smaller) void {
        for (s.kept.items) |k| s.gpa.free(k.pixels);
        s.kept.deinit(s.gpa);
        s.* = undefined;
    }

    /// Lets go of every picture, for a window nobody sees: each is made again when it is drawn.
    pub fn clear(s: *Smaller) void {
        while (s.kept.items.len > 0) s.drop(s.kept.items.len - 1);
    }

    /// `image` at the size of `dest`, if it is kept. Changes nothing: several threads may ask at once.
    pub fn look(s: *const Smaller, image: Image, dest: DeviceRect) ?Image {
        const key = keyOf(image, dest) orelse return null;
        for (s.kept.items) |k| if (std.meta.eql(k.key, key)) {
            return if (k.pixels.len == 0) null else .{ .pixels = k.pixels, .width = key.w, .height = key.h, .id = image.id, .ink = image.ink };
        };
        return null;
    }

    /// Before a redraw of `dirty`: makes what it will show and showed before at the same size, and lets go of what
    /// hasn't been shown for long. Without memory for one, it is drawn as it is.
    pub fn prepare(s: *Smaller, list: *const list_mod.List, whole: DeviceRect, scale: geom.Scale, dirty: []const DeviceRect) void {
        s.round += 1;
        var clips: list_mod.ClipStack = .init(whole);
        for (list.commands.items) |*cmd| switch (cmd.*) {
            .clip_push, .clip_pop => clips.apply(cmd, scale),
            .image => |i| {
                const dest = i.image.place(i.rect, scale);
                const key = keyOf(i.image, dest) orelse continue;
                const seen = dest.meet(clips.top);
                for (dirty) |d| if (!d.meet(seen).isEmpty()) break s.want(key, i.image);
            },
            else => {},
        };
        var i = s.kept.items.len;
        while (i > 0) {
            i -= 1;
            if (s.kept.items[i].used + rounds < s.round) s.drop(i);
        }
    }

    fn want(s: *Smaller, key: Key, image: Image) void {
        for (s.kept.items) |*k| if (std.meta.eql(k.key, key)) {
            const before = k.used;
            k.used = s.round;
            if (k.pixels.len == 0 and before != s.round) s.make(k, image);
            return;
        };
        if (s.kept.items.len >= most and !s.dropOldest()) return;
        s.kept.append(s.gpa, .{ .key = key, .used = s.round }) catch {};
    }

    fn make(s: *Smaller, entry: *Kept, image: Image) void {
        const key = entry.key;
        const n = @as(usize, key.w) * key.h;
        if (n > s.room / 4) return;
        // Dropping moves the others about.
        var k = entry;
        while (s.bytes + n * 4 > s.room) {
            if (!s.dropOldest()) return;
            k = for (s.kept.items) |*one| {
                if (std.meta.eql(one.key, key)) break one;
            } else return;
        }
        const pixels = s.gpa.alloc(u32, n) catch return;
        @memset(pixels, 0);
        var c: canvas_mod.Canvas = .init(pixels, key.w, key.h, .argb8888, .one);
        // In its own colours: whoever draws it puts the one colour in.
        var plain = image;
        plain.ink = null;
        c.image(.{ .x = 0, .y = 0, .w = @floatFromInt(key.w), .h = @floatFromInt(key.h) }, 0, 2, plain, 1);
        k.pixels = pixels;
        s.bytes += n * 4;
    }

    /// Never one that this redraw or the one before it showed: with more pictures than room they would take turns, each made
    /// again every time.
    fn dropOldest(s: *Smaller) bool {
        var oldest: ?usize = null;
        for (s.kept.items, 0..) |k, i| {
            if (k.used + 1 < s.round and (oldest == null or k.used < s.kept.items[oldest.?].used)) oldest = i;
        }
        s.drop(oldest orelse return false);
        return true;
    }

    fn drop(s: *Smaller, i: usize) void {
        const k = s.kept.swapRemove(i);
        s.bytes -= k.pixels.len * 4;
        s.gpa.free(k.pixels);
    }

    /// Null for one that isn't made smaller, or isn't worth keeping.
    fn keyOf(image: Image, dest: DeviceRect) ?Key {
        const w = dest.width();
        const h = dest.height();
        if (image.id == 0 or w == 0 or h == 0 or w > image.width or h > image.height) return null;
        if (w == image.width and h == image.height) return null;
        if (@as(usize, image.width) * image.height < least) return null;
        const stride = if (image.stride == 0) image.width else image.stride;
        if (image.pixels.len < @as(usize, stride) * (image.height - 1) + image.width) return null;
        return .{ .from = @intFromPtr(image.pixels.ptr), .id = image.id, .width = image.width, .height = image.height, .stride = stride, .w = w, .h = h };
    }
};

const testing = std.testing;
const replay = @import("replay.zig");

fn noise(gpa: std.mem.Allocator, r: std.Random, n: usize) ![]u32 {
    const pixels = try gpa.alloc(u32, n);
    for (pixels) |*p| {
        const a: u32 = switch (r.uintLessThan(u8, 3)) {
            0 => 0,
            1 => 255,
            else => r.int(u8),
        };
        p.* = a << 24 | r.uintAtMost(u32, a) << 16 | r.uintAtMost(u32, a) << 8 | r.uintAtMost(u32, a);
    }
    return pixels;
}

test "kept or not, every pixel is the same, at any place, corner, strength, scale and clip" {
    const gpa = testing.allocator;
    var prng: std.Random.DefaultPrng = .init(5);
    const r = prng.random();
    const from = try noise(gpa, r, 700 * 90);
    defer gpa.free(from);
    const a = try gpa.alloc(u32, 420 * 200);
    defer gpa.free(a);
    const b = try gpa.alloc(u32, a.len);
    defer gpa.free(b);
    var list: list_mod.List = .init(gpa);
    defer list.deinit();
    var used: usize = 0;
    for (0..300) |n| {
        list.reset();
        const image: Image = .{ .pixels = from, .width = r.intRangeAtMost(u32, 40, 700), .height = r.intRangeAtMost(u32, 40, 90), .stride = 700, .id = n + 1 };
        try list.pushClip(.{ .x = r.float(f32) * 30, .y = r.float(f32) * 30, .w = 200, .h = 80 });
        try list.image(.{
            .rect = .{ .x = r.float(f32) * 60 - 20, .y = r.float(f32) * 60 - 20, .w = 1 + r.float(f32) * 330, .h = 1 + r.float(f32) * 60 },
            .radius = if (r.boolean()) 0 else r.float(f32) * 20,
            .exponent = if (r.boolean()) 2 else 5,
            .image = image,
            .opacity = if (r.boolean()) 1 else r.float(f32),
        });
        try list.popClip();
        const scale: geom.Scale = .{ .per120 = ([_]u32{ 120, 150, 160 })[n % 3] };
        const format: canvas_mod.Format = if (n % 2 == 0) .argb8888 else .xrgb8888;
        var ca: canvas_mod.Canvas = .init(a, 420, 200, format, scale);
        var cb: canvas_mod.Canvas = .init(b, 420, 200, format, scale);
        var s: Smaller = .{ .gpa = gpa };
        defer s.deinit();
        for (0..3) |_| {
            replay.replayAll(&ca, &list, .{ .background = .hexAlpha(0x204060, 0.6) });
            replay.replayAll(&cb, &list, .{ .background = .hexAlpha(0x204060, 0.6), .smaller = &s });
            try testing.expectEqualSlices(u32, a, b);
        }
        for (s.kept.items) |k| used += @intFromBool(k.pixels.len > 0);
    }
    try testing.expect(used > 60);
}

test "a picture is made at its second redraw, once, and goes when it is long unseen" {
    const gpa = testing.allocator;
    const from: [64 * 64]u32 = @splat(0xff336699);
    var pixels: [40 * 40]u32 = undefined;
    var c: canvas_mod.Canvas = .init(&pixels, 40, 40, .argb8888, .one);
    var list: list_mod.List = .init(gpa);
    defer list.deinit();
    var s: Smaller = .{ .gpa = gpa };
    defer s.deinit();
    var image: Image = .{ .pixels = &from, .width = 64, .height = 64, .id = 7 };
    const at: DeviceRect = .sized(4, 4, 20, 20);
    try list.image(.{ .rect = .{ .x = 4, .y = 4, .w = 20, .h = 20 }, .image = image });
    // Two parts of one redraw are one.
    replay.replay(&c, &list, &.{ .sized(4, 4, 5, 5), .sized(12, 12, 5, 5) }, .{ .smaller = &s });
    try testing.expectEqual(null, s.look(image, at));
    // One that doesn't reach it isn't one.
    replay.replay(&c, &list, &.{.sized(30, 30, 5, 5)}, .{ .smaller = &s });
    try testing.expectEqual(null, s.look(image, at));
    replay.replayAll(&c, &list, .{ .smaller = &s });
    const small = s.look(image, at).?;
    try testing.expectEqual(20, small.width);
    replay.replayAll(&c, &list, .{ .smaller = &s });
    try testing.expectEqual(small.pixels.ptr, s.look(image, at).?.pixels.ptr);
    // Other pixels, another size: not this one. And one without a number is never kept.
    image.id = 8;
    try testing.expectEqual(null, s.look(image, at));
    image.id = 7;
    try testing.expectEqual(null, s.look(image, .sized(4, 4, 21, 20)));
    image.id = 0;
    try testing.expectEqual(null, Smaller.keyOf(image, at));
    list.reset();
    for (0..Smaller.rounds + 1) |_| replay.replayAll(&c, &list, .{ .smaller = &s });
    try testing.expectEqual(0, s.kept.items.len);
    try testing.expectEqual(0, s.bytes);
}

test "a window nobody sees lets go of all of them, and makes them again" {
    var pixels: [64 * 64]u32 = @splat(0xff336699);
    var s: Smaller = .{ .gpa = testing.allocator };
    defer s.deinit();
    var l: list_mod.List = .init(testing.allocator);
    defer l.deinit();
    try l.image(.{ .rect = .{ .x = 0, .y = 0, .w = 20, .h = 20 }, .image = .{ .pixels = &pixels, .width = 64, .height = 64, .id = 1 } });
    for (0..2) |_| {
        for (0..2) |_| s.prepare(&l, .whole(40, 40), .one, &.{.whole(40, 40)});
        try testing.expectEqual(20 * 20 * 4, s.bytes);
        s.clear();
        try testing.expect(s.bytes == 0 and s.kept.items.len == 0);
    }
}

test "more pictures than there is room for: the oldest go, the ones on screen stay, and nothing leaks" {
    const gpa = testing.allocator;
    const from: [64 * 64]u32 = @splat(0xff336699);
    var pixels: [32 * 32]u32 = undefined;
    var c: canvas_mod.Canvas = .init(&pixels, 32, 32, .argb8888, .one);
    var list: list_mod.List = .init(gpa);
    defer list.deinit();
    for ([_]usize{ std.math.maxInt(usize), 0, 1, 2, 5, 9 }) |fail| {
        var failing: testing.FailingAllocator = .init(gpa, .{ .fail_index = fail });
        // Room for four.
        var s: Smaller = .{ .gpa = failing.allocator(), .room = 4 * 32 * 32 * 4 };
        defer s.deinit();
        for (0..20) |page| {
            list.reset();
            for (0..3) |n| try list.image(.{ .rect = .{ .x = 0, .y = 0, .w = 32, .h = 32 }, .image = .{ .pixels = &from, .width = 64, .height = 64, .id = 1 + page * 3 + n } });
            for (0..4) |_| replay.replayAll(&c, &list, .{ .smaller = &s });
            try testing.expect(s.bytes <= s.room);
            if (fail == std.math.maxInt(usize)) for (0..3) |n| try testing.expect(s.look(.{ .pixels = &from, .width = 64, .height = 64, .id = 1 + page * 3 + n }, .sized(0, 0, 32, 32)) != null);
        }
        // Far more at once than may be known.
        list.reset();
        for (0..Smaller.most + 50) |n| try list.image(.{ .rect = .{ .x = 0, .y = 0, .w = 2, .h = 2 }, .image = .{ .pixels = &from, .width = 64, .height = 64, .id = 1000 + n } });
        for (0..4) |_| replay.replayAll(&c, &list, .{ .smaller = &s });
        try testing.expect(s.kept.items.len <= Smaller.most);
    }
}

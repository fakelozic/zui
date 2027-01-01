//! Pictures at the size they are drawn: app icons, covers, photos. `Canvas.image` makes a bigger picture
//! smaller by the mean of all that each pixel covers, every time it draws. `resize` does it once, and
//! sharper; `Fitted` keeps the outcome for as long as it is shown. docs/concepts/drawing.md#sharp-pictures-symbols-and-edges

const std = @import("std");
const Image = @import("canvas.zig").Image;

/// How sharp `resize` makes a picture, for most: crisp, with next to nothing along its edges (the Catmull-Rom curve).
pub const crisp: f32 = 0.5;

const Four = @Vector(4, f32);

/// What one new pixel takes from a row or a column: `weights[from..][0..count]` of the pixels from `at` on.
const Taps = struct { at: u32, count: u32, from: u32 };

/// The cubic of the Keys family with the slope `-a` at 1.
fn cubic(a: f32, x: f32) f32 {
    const t = @abs(x);
    if (t < 1) return ((2 - a) * t + (a - 3)) * t * t + 1;
    if (t < 2) return ((-a * t + 5 * a) * t - 8 * a) * t + 4 * a;
    return 0;
}

const Axis = struct {
    taps: []Taps,
    weights: []f32,
    most: u32,

    fn init(gpa: std.mem.Allocator, new: u32, old: u32, sharp: f32) error{OutOfMemory}!Axis {
        const ratio = @as(f64, @floatFromInt(old)) / @as(f64, @floatFromInt(new));
        // Made smaller, a pixel takes in all it covers and a little round it.
        const wide = @max(ratio, 1);
        const most: u32 = @intFromFloat(@min(@ceil(4 * wide) + 1, @as(f64, @floatFromInt(old))));
        const taps = try gpa.alloc(Taps, new);
        errdefer gpa.free(taps);
        const weights = try gpa.alloc(f32, @as(usize, new) * most);
        for (taps, 0..) |*t, i| {
            const middle = (@as(f64, @floatFromInt(i)) + 0.5) * ratio;
            const first: u32 = @intFromFloat(@max(@floor(middle - 2 * wide), 0));
            const end = @min(first + most, old);
            const mine = weights[i * most ..][0 .. end - first];
            var sum: f32 = 0;
            for (mine, first..) |*w, at| {
                w.* = cubic(sharp, @floatCast((@as(f64, @floatFromInt(at)) + 0.5 - middle) / wide));
                sum += w.*;
            }
            for (mine) |*w| w.* /= sum;
            t.* = .{ .at = first, .count = end - first, .from = @intCast(i * most) };
        }
        return .{ .taps = taps, .weights = weights, .most = most };
    }
    fn deinit(a: *Axis, gpa: std.mem.Allocator) void {
        gpa.free(a.taps);
        gpa.free(a.weights);
    }
    fn of(a: *const Axis, t: Taps) []const f32 {
        return a.weights[t.from..][0..t.count];
    }
};

/// Fills `out` (`w` × `h` device pixels, row after row) with the whole of `image`, smaller or bigger. `sharp` goes from 0
/// (soft) by `crisp` to 1 (hard, with a thin line of the opposite brightness along the edges). Needs some memory
/// from `gpa` while it works. Not for every frame: a 512 px icon takes half a millisecond. A picture with too few
/// pixels for its size gives a clear one.
pub fn resize(gpa: std.mem.Allocator, out: []u32, w: u32, h: u32, image: Image, sharp: f32) error{OutOfMemory}!void {
    std.debug.assert(out.len >= @as(usize, w) * h);
    if (w == 0 or h == 0) return;
    const stride: usize = if (image.stride == 0) image.width else image.stride;
    if (image.width == 0 or image.height == 0 or image.pixels.len < stride * (image.height - 1) + image.width) return @memset(out[0 .. @as(usize, w) * h], 0);
    if (w == image.width and h == image.height) {
        for (0..h) |y| @memcpy(out[y * w ..][0..w], image.pixels[y * stride ..][0..w]);
        return;
    }
    const hard = if (sharp > 0) @min(sharp, 1) else 0;
    var across: Axis = try .init(gpa, w, image.width, hard);
    defer across.deinit(gpa);
    var down: Axis = try .init(gpa, h, image.height, hard);
    defer down.deinit(gpa);
    // The rows of the picture that a new row takes from, already as wide as the new one, each at its number
    // modulo the most there can be.
    const rows = try gpa.alloc(Four, @as(usize, w) * down.most);
    defer gpa.free(rows);
    const line = try gpa.alloc(Four, w);
    defer gpa.free(line);
    var ready: u32 = 0;
    for (0..h) |y| {
        const t = down.taps[y];
        ready = @max(ready, t.at);
        while (ready < t.at + t.count) : (ready += 1) {
            const from = image.pixels[ready * stride ..][0..image.width];
            for (rows[@as(usize, ready % down.most) * w ..][0..w], across.taps) |*sum, a| {
                sum.* = @splat(0);
                for (from[a.at..][0..a.count], across.of(a)) |p, weight| sum.* += channels(p) * @as(Four, @splat(weight));
            }
        }
        @memset(line, @splat(0));
        for (down.of(t), t.at..) |weight, at| {
            for (line, rows[(at % down.most) * w ..][0..w]) |*sum, p| sum.* += p * @as(Four, @splat(weight));
        }
        for (out[y * w ..][0..w], line) |*p, sum| {
            // Past an edge a channel may come out above the alpha, or below nothing.
            const alpha = @min(@max(sum[3], 0), 255);
            const kept = @round(@min(@max(sum, @as(Four, @splat(0))), @as(Four, @splat(alpha))));
            p.* = @bitCast(@as(@Vector(4, u8), @intFromFloat(kept)));
        }
    }
}

fn channels(p: u32) Four {
    return @floatFromInt(@as(@Vector(4, u8), @bitCast(p)));
}

/// Pictures at the size they are shown in, each made once (`resize`) and let go when it is no longer shown.
/// Call `begin` before each build, and `get` for each picture in it. Before the first `begin` nothing can be asked for.
pub const Fitted = struct {
    gpa: std.mem.Allocator,
    /// As for `resize`.
    sharp: f32 = crisp,
    kept: std.ArrayList(Kept) = .empty,
    made: u64 = 0,
    begun: bool = false,

    const Kept = struct { from: [*]const u32, id: u64, size: [2]u32, image: Image, shown: bool = true };

    /// Frees every picture.
    pub fn deinit(f: *Fitted) void {
        for (f.kept.items) |k| f.gpa.free(k.image.pixels);
        f.kept.deinit(f.gpa);
        f.* = undefined;
    }

    /// `image` as `w` × `h` device pixels: `rect.snap(scale)`'s size for one drawn in `rect`. The pixels stay
    /// until the `begin` or `trim` after a build that didn't ask for it. Without memory for it, `image` itself, which
    /// `Canvas.image` then makes smaller each time.
    pub fn get(f: *Fitted, image: Image, w: u32, h: u32) Image {
        std.debug.assert(f.begun);
        if (w == 0 or h == 0 or (image.width == w and image.height == h)) return image;
        for (f.kept.items) |*k| {
            if (k.from != image.pixels.ptr or k.id != image.id or k.size[0] != image.width or k.size[1] != image.height or k.image.width != w or k.image.height != h) continue;
            k.shown = true;
            return inked(k.image, image.ink);
        }
        f.kept.ensureUnusedCapacity(f.gpa, 1) catch return image;
        const pixels = f.gpa.alloc(u32, @as(usize, w) * h) catch return image;
        resize(f.gpa, pixels, w, h, image, f.sharp) catch {
            f.gpa.free(pixels);
            return image;
        };
        // A number of its own: its pixels may lie where those of one let go lay, and the damage tracker tells
        // pictures apart by place and number.
        f.made += 1;
        const small: Image = .{ .pixels = pixels, .width = w, .height = h, .id = std.hash.Wyhash.hash(f.made, std.mem.asBytes(&[_]u64{ @intFromPtr(image.pixels.ptr), image.id })) };
        f.kept.appendAssumeCapacity(.{ .from = image.pixels.ptr, .id = image.id, .size = .{ image.width, image.height }, .image = small });
        return inked(small, image.ink);
    }

    fn inked(image: Image, ink: @FieldType(Image, "ink")) Image {
        var i = image;
        i.ink = ink;
        return i;
    }

    /// Starts a build: lets go of what the last one didn't ask for. The pictures of the last one stay until the
    /// next `begin`, so its list can be drawn, and drawn again, until this one's list takes its place.
    pub fn begin(f: *Fitted) void {
        f.trim();
        for (f.kept.items) |*k| k.shown = false;
        f.begun = true;
    }

    /// Lets go at once of what the build that just ended didn't ask for, for a window that may not build again for long.
    /// Only once no older list will be drawn. Does nothing more the second time.
    pub fn trim(f: *Fitted) void {
        var i = f.kept.items.len;
        while (i > 0) {
            i -= 1;
            if (!f.kept.items[i].shown) f.gpa.free(f.kept.swapRemove(i).image.pixels);
        }
    }
};

const testing = std.testing;

fn whole(pixels: []const u32, w: u32, h: u32) Image {
    return .{ .pixels = pixels, .width = w, .height = h };
}

test "one colour stays that colour, see-through or not, at every size and sharpness" {
    var from: [37 * 23]u32 = undefined;
    var out: [64 * 64]u32 = undefined;
    for ([_]u32{ 0xffffffff, 0xff102030, 0x80402010, 0 }) |colour| {
        @memset(&from, colour);
        for ([_][2]u32{ .{ 1, 1 }, .{ 5, 3 }, .{ 36, 22 }, .{ 37, 5 }, .{ 64, 64 }, .{ 3, 60 } }) |size| for ([_]f32{ 0, 0.5, 1, 9, std.math.nan(f32) }) |sharp| {
            try resize(testing.allocator, &out, size[0], size[1], whole(&from, 37, 23), sharp);
            for (out[0 .. size[0] * size[1]]) |p| try testing.expectEqual(colour, p);
        };
    }
}

test "every line of a picture counts, and a sharper one has harder edges" {
    // One white column in 64: a pixel in the middle of eight others would have missed it.
    var from: [64 * 8]u32 = @splat(0xff000000);
    for (0..8) |y| from[y * 64 + 26] = 0xffffffff;
    var out: [8]u32 = undefined;
    try resize(testing.allocator, &out, 8, 1, whole(&from, 64, 8), crisp);
    var light: u32 = 0;
    for (out) |p| light += p & 0xff;
    try testing.expect(light >= 28 and light <= 45);

    // An edge between grey and lighter grey: how much of the step falls between two pixels beside it.
    for (&from, 0..) |*p, i| p.* = if (i % 64 < 28) 0xff404040 else 0xffc0c0c0;
    var steps: [3]i32 = undefined;
    for ([_]f32{ 0, 0.5, 1 }, &steps) |sharp, *step| {
        try resize(testing.allocator, &out, 8, 1, whole(&from, 64, 8), sharp);
        step.* = @as(i32, @intCast(out[4] & 0xff)) - @as(i32, @intCast(out[2] & 0xff));
    }
    try testing.expect(steps[0] < steps[1] and steps[1] < steps[2]);
}

test "no channel ends up above the alpha, whatever the picture" {
    var prng: std.Random.DefaultPrng = .init(9);
    const r = prng.random();
    var from: [40 * 30]u32 = undefined;
    var out: [50 * 50]u32 = undefined;
    for (0..200) |_| {
        for (&from) |*p| {
            const a: u32 = if (r.boolean()) 0 else r.int(u8);
            p.* = a << 24 | r.uintAtMost(u32, a) << 16 | r.uintAtMost(u32, a) << 8 | r.uintAtMost(u32, a);
        }
        // A part of a wider picture.
        const image: Image = .{ .pixels = &from, .width = r.intRangeAtMost(u32, 1, 40), .height = r.intRangeAtMost(u32, 1, 30), .stride = 40 };
        const w = r.intRangeAtMost(u32, 1, 50);
        const h = r.intRangeAtMost(u32, 1, 50);
        try resize(testing.allocator, &out, w, h, image, r.float(f32));
        for (out[0 .. w * h]) |p| {
            const a = p >> 24;
            try testing.expect(p >> 16 & 0xff <= a and p >> 8 & 0xff <= a and p & 0xff <= a);
        }
    }
}

test "pictures are made once, kept while they are shown, and known apart" {
    const from: [32 * 32]u32 = @splat(0xff336699);
    var f: Fitted = .{ .gpa = testing.allocator };
    defer f.deinit();
    f.begin();
    const big = whole(&from, 32, 32);
    // As big as it is: nothing to make.
    try testing.expectEqual(big.pixels.ptr, f.get(big, 32, 32).pixels.ptr);
    const small = f.get(big, 16, 16);
    const smaller = f.get(big, 8, 8);
    try testing.expectEqual(small, f.get(big, 16, 16));
    try testing.expect(small.id != smaller.id);
    f.begin();
    try testing.expectEqual(small, f.get(big, 16, 16));
    // The list with the other may still be drawn, until this one is.
    try testing.expectEqual(2, f.kept.items.len);
    f.trim();
    f.trim();
    try testing.expectEqual(1, f.kept.items.len);
    // Drawn again and again without a build, it stays; a build without it lets it go.
    try testing.expectEqual(small.pixels[0], f.kept.items[0].image.pixels[0]);
    f.begin();
    f.begin();
    try testing.expectEqual(0, f.kept.items.len);
    // Made again, perhaps at the same address: another number, or the damage tracker would take it for the old.
    try testing.expect(f.get(big, 16, 16).id != small.id);
}

test "without memory a picture is drawn as it is, and nothing leaks" {
    const from: [32 * 32]u32 = @splat(0xff336699);
    const big = whole(&from, 32, 32);
    for (0..8) |n| {
        var failing: std.testing.FailingAllocator = .init(testing.allocator, .{ .fail_index = n });
        var f: Fitted = .{ .gpa = failing.allocator() };
        defer f.deinit();
        f.begin();
        const got = f.get(big, 9, 9);
        try testing.expect(got.pixels.ptr == big.pixels.ptr or got.width == 9);
    }
}

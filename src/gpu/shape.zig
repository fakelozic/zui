//! What an app hands the painter: flat records of numbers, and nothing the card would run.
//!
//! A window is a list of `Shape`s, each a rectangle that one small shader fills: a box with its border, a shadow, a
//! letter or a small picture. Letters and pictures are `Mark`s: their pixels cross once, and shapes then name them by
//! number. There are no pointers, offsets, sizes of buffers or programs in here, so there is little to get wrong and
//! nothing to run.

const std = @import("std");
const draw = @import("draw");

/// How a shape is filled.
pub const Kind = enum(u8) {
    /// A box with round corners and a border, or either.
    box = 0,
    /// A box's shadow, left out under the box itself.
    shadow = 1,
    /// A mark of one byte a pixel, in the shape's colour.
    letter = 2,
    /// A mark in its own colours, premultiplied, with round corners if it has a radius: a picture, or one tile of a large one.
    picture = 3,
    /// What lies outside a box with round corners goes: a window's own corners. It has no colour.
    cut = 4,
};

/// One rectangle to fill, in device pixels. Colours are premultiplied `r, g, b, a`.
pub const Shape = extern struct {
    /// Left, top, width, height: between pixels, for a box that moves. For a letter or a picture only the first two
    /// count: its mark has the size.
    rect: [4]f32,
    /// The pixels it may touch: left, top, right, bottom. Never outside the window.
    clip: [4]i16,
    fill: [4]u8 = @splat(0),
    /// A box: its border's colour at the top. A shadow: the box's corner radius in 256ths of a pixel (`radiusBytes`). A picture:
    /// how far right and down in the whole one this tile begins, two bytes each (`pairBytes`).
    edge: [4]u8 = @splat(0),
    /// A box: its border's colour at the bottom. A picture: how wide and high the whole one is, whose corners are round.
    low: [4]u8 = @splat(0),
    /// What it lies on, as far as the app knows. Edges mix by light (`draw.Tone`), and for that the shader has to know
    /// both colours, but can't read what is there. A wrong one costs a little of the edge's look.
    ground: [4]u8 = @splat(0),
    /// A shadow: how far it is moved right and down from its box and how much bigger it is on each side, in 64ths of a
    /// pixel, then `BoxStyle.solid` (`draw.canvas.Cast`). A letter or picture: the painter puts its place in the atlas
    /// and its page here; what the app wrote is dropped.
    own: [4]i16 = @splat(0),
    radius: f32 = 0,
    exponent: f32 = 2,
    /// A box: the border's width. A shadow: the Gaussian's standard deviation, 0 for a hard one. A letter or picture: how much of a pixel
    /// lower it lies, under 1, for one that moves.
    width: f32 = 0,
    /// A `Kind`, as a plain number: the other side may have written anything.
    kind: u8,
    spare: u8 = 0,
    /// Which mark, for a letter or a picture.
    mark: u16 = 0,

    /// A shape as the processor moves it best: written in small pieces and read again as large ones, each costs it some ten
    /// cycles of waiting.
    pub const Halves = [2]@Vector(8, u32);

    /// Its halves, where it lies.
    pub inline fn halves(s: *Shape) *align(@alignOf(Shape)) Halves {
        return @ptrCast(s);
    }

    /// Whether every number is one the shader can work with, and none is far outside any window.
    pub inline fn sane(s: *const Shape) bool {
        const all: @Vector(8, f32) = s.rect ++ [4]f32{ s.radius, s.exponent, s.width, 0 };
        // Not a number is not within anything.
        return @reduce(.And, @abs(all) <= @as(@Vector(8, f32), @splat(far)));
    }

    comptime {
        // The shader reads it as it lies (card.zig).
        std.debug.assert(@sizeOf(Shape) == 64 and @sizeOf(Halves) == 64);
        std.debug.assert(@offsetOf(Shape, "clip") == 16 and @offsetOf(Shape, "fill") == 24 and @offsetOf(Shape, "edge") == 28);
        std.debug.assert(@offsetOf(Shape, "low") == 32 and @offsetOf(Shape, "ground") == 36 and @offsetOf(Shape, "own") == 40 and @offsetOf(Shape, "radius") == 48 and @offsetOf(Shape, "kind") == 60);
    }
};

/// A radius for a shadow's `edge`, to a 256th of a pixel.
pub fn radiusBytes(radius: f32) [4]u8 {
    var out: [4]u8 = undefined;
    std.mem.writeInt(u32, &out, @intFromFloat(@round(std.math.clamp(radius, 0, far) * 256)), .little);
    return out;
}

/// Two whole numbers for a picture's `edge` or `low`.
pub fn pairBytes(a: u16, b: u16) [4]u8 {
    var out: [4]u8 = undefined;
    std.mem.writeInt(u16, out[0..2], a, .little);
    std.mem.writeInt(u16, out[2..4], b, .little);
    return out;
}

/// What a window's shapes lie on, and how their edges mix with it.
pub const Base = extern struct {
    /// Premultiplied `r, g, b, a`.
    color: [4]u8 = @splat(0),
    /// `draw.Tone`, in 255ths.
    light: u8 = 0,
    dark: u8 = 0,
    spare: [2]u8 = @splat(0),

    /// `background` with edges mixed as `tone` says.
    pub fn of(background: draw.Color, tone: draw.Tone) Base {
        const p = background.premultiplied();
        return .{ .color = .{ p.r, p.g, p.b, p.a }, .light = draw.color.byte(tone.light), .dark = draw.color.byte(tone.dark) };
    }
};

/// The farthest any coordinate may lie from the window's corner, and the largest size.
pub const far: f32 = 1 << 20;

/// What one app may ask for.
pub const Limits = struct {
    /// Shapes in a frame.
    pub const shapes = 16384;
    /// Letters and pictures at a time.
    pub const marks = 4096;
    /// Bytes of new marks in a frame.
    pub const bytes = 4 << 20;
    /// The side of a window, in device pixels. `Shape.clip` can hold it.
    pub const window = 16384;
    /// The side of an atlas: one byte a pixel for letters, four for pictures. Larger pictures come in tiles of this size.
    pub const atlas = 1024;
    /// How many atlases an app may fill with pictures, 4 MB each: what a 4K window shows, and half as much again.
    pub const pages = 16;
    /// The largest side of a picture that goes into the first of them, which is only ever emptied with all the others.
    pub const small = 256;
};

/// A letter or small picture that crosses to the painter, before the shapes that use it.
pub const Mark = extern struct {
    /// Which number it gets. One already in use is refused.
    mark: u16,
    /// 1 for a letter, 4 for a picture: bytes a pixel.
    depth: u8,
    /// Which atlas it goes into; 0 for a letter.
    page: u8 = 0,
    width: u16,
    height: u16,

    /// How many bytes its pixels take, rows close together.
    pub fn size(m: Mark) usize {
        return @as(usize, m.width) * m.height * m.depth;
    }
};

/// Puts marks into a square, in rows. The app and the painter both do it, in the same order, so the app knows by itself
/// when an atlas is full, and the painter never takes the app's word for a place.
pub const Shelves = struct {
    x: u32 = 0,
    y: u32 = 0,
    tall: u32 = 0,

    /// A place for `width` × `height`, or null when there is none.
    pub fn place(s: *Shelves, width: u32, height: u32) ?[2]u16 {
        const side = Limits.atlas;
        if (width == 0 or height == 0 or width > side or height > side) return null;
        if (s.x + width > side) s.* = .{ .y = s.y + s.tall };
        if (s.y + height > side) return null;
        defer {
            s.x += width;
            s.tall = @max(s.tall, height);
        }
        return .{ @intCast(s.x), @intCast(s.y) };
    }
};

test "marks never overlap and never leave the atlas" {
    var rng: std.Random.DefaultPrng = .init(7);
    const r = rng.random();
    var taken: [Limits.atlas / 8][Limits.atlas / 8]bool = @splat(@splat(false));
    var s: Shelves = .{};
    var n: usize = 0;
    while (true) : (n += 1) {
        // Multiples of 8, so that a grid of 8 × 8 tells an overlap.
        const w = 8 * r.intRangeAtMost(u32, 1, 12);
        const h = 8 * r.intRangeAtMost(u32, 1, 12);
        const at = s.place(w, h) orelse break;
        try std.testing.expect(at[0] + w <= Limits.atlas and at[1] + h <= Limits.atlas);
        for (at[1] / 8..(at[1] + h) / 8) |y| for (at[0] / 8..(at[0] + w) / 8) |x| {
            try std.testing.expect(!taken[y][x]);
            taken[y][x] = true;
        };
    }
    try std.testing.expect(n > 150);
    var t: Shelves = .{};
    try std.testing.expectEqual(null, t.place(0, 4));
    try std.testing.expectEqual(null, t.place(Limits.atlas + 1, 1));
    try std.testing.expect(t.place(Limits.atlas, Limits.atlas) != null);
    try std.testing.expectEqual(null, t.place(1, 1));
}

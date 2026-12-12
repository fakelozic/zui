//! 2D transforms: `Transform`, a matrix that moves points, and `Pose`, the parts a person thinks in
//! (place, turn, size, slant, around a pivot), which `mix` can go between.
//!
//! Axes are the screen's: x to the right, y **down**, so a positive angle turns clockwise. Angles are
//! in radians (`std.math.degreesToRadians`).
//!
//! Draw a transformed shape by moving its points and giving them to `draw.List.path`
//! (docs/concepts/motion.md has the code). Text and images aren't transformed.

const std = @import("std");

/// A 2D affine transform. A point goes to (a·x + c·y + x0, b·x + d·y + y0): the six numbers in the
/// order of CSS's and SVG's `matrix(a, b, c, d, x0, y0)`.
pub const Transform = struct {
    a: f32 = 1,
    b: f32 = 0,
    c: f32 = 0,
    d: f32 = 1,
    /// Moved across by this, last.
    x0: f32 = 0,
    /// Moved down by this, last.
    y0: f32 = 0,

    /// Changes nothing.
    pub const identity: Transform = .{};

    /// Moves by (x, y).
    pub fn translation(x: f32, y: f32) Transform {
        return .{ .x0 = x, .y0 = y };
    }

    /// Turns clockwise by `angle` radians around (0, 0).
    pub fn rotation(angle: f32) Transform {
        const s = @sin(angle);
        const c = @cos(angle);
        return .{ .a = c, .b = s, .c = -s, .d = c };
    }

    /// Multiplies x by `x` and y by `y`.
    pub fn scaling(x: f32, y: f32) Transform {
        return .{ .a = x, .d = y };
    }

    /// Slants: x moves by y·tan(`x`), y by x·tan(`y`) (radians, as CSS's `skew`).
    pub fn skewing(x: f32, y: f32) Transform {
        return .{ .b = @tan(y), .c = @tan(x) };
    }

    /// This one first, then `next`: `scaling(2, 2).then(translation(10, 0))` moves by 10, not 20.
    pub fn then(t: Transform, next: Transform) Transform {
        return .{
            .a = next.a * t.a + next.c * t.b,
            .b = next.b * t.a + next.d * t.b,
            .c = next.a * t.c + next.c * t.d,
            .d = next.b * t.c + next.d * t.d,
            .x0 = next.a * t.x0 + next.c * t.y0 + next.x0,
            .y0 = next.b * t.x0 + next.d * t.y0 + next.y0,
        };
    }

    /// The same transform done around (x, y) instead of (0, 0).
    pub fn around(t: Transform, x: f32, y: f32) Transform {
        return translation(-x, -y).then(t).then(translation(x, y));
    }

    /// Where a point goes.
    pub fn apply(t: Transform, p: [2]f32) [2]f32 {
        return .{ t.a * p[0] + t.c * p[1] + t.x0, t.b * p[0] + t.d * p[1] + t.y0 };
    }

    /// Where the corners of the box from (x, y), `w` × `h`, go: clockwise from its top left.
    pub fn corners(t: Transform, x: f32, y: f32, w: f32, h: f32) [4][2]f32 {
        return .{ t.apply(.{ x, y }), t.apply(.{ x + w, y }), t.apply(.{ x + w, y + h }), t.apply(.{ x, y + h }) };
    }

    /// How much it changes areas; negative when it mirrors.
    pub fn determinant(t: Transform) f32 {
        return t.a * t.d - t.b * t.c;
    }

    /// The transform that undoes it, for finding what is under the pointer. Null when it squashes
    /// everything onto a line, or its numbers aren't finite.
    pub fn inverse(t: Transform) ?Transform {
        const det = t.determinant();
        if (!std.math.isNormal(det)) return null;
        const a = t.d / det;
        const b = -t.b / det;
        const c = -t.c / det;
        const d = t.a / det;
        const out: Transform = .{ .a = a, .b = b, .c = c, .d = d, .x0 = -(a * t.x0 + c * t.y0), .y0 = -(b * t.x0 + d * t.y0) };
        inline for (.{ a, b, c, d, out.x0, out.y0 }) |v| if (!std.math.isFinite(v)) return null;
        return out;
    }
};

/// The smallest box around `points`: x, y, width, height. All 0 without points.
pub fn bounds(points: []const [2]f32) [4]f32 {
    if (points.len == 0) return .{ 0, 0, 0, 0 };
    var lo = points[0];
    var hi = points[0];
    for (points[1..]) |p| for (0..2) |i| {
        lo[i] = @min(lo[i], p[i]);
        hi[i] = @max(hi[i], p[i]);
    };
    return .{ lo[0], lo[1], hi[0] - lo[0], hi[1] - lo[1] };
}

/// A transform by its parts. `mix` between two goes the way a person expects (a turn turns), which
/// going between two matrices doesn't.
pub const Pose = struct {
    /// Moved across, logical pixels.
    x: f32 = 0,
    /// Moved down.
    y: f32 = 0,
    /// Turned clockwise, radians.
    angle: f32 = 0,
    /// Wider by this factor.
    scale_x: f32 = 1,
    /// Taller by this factor.
    scale_y: f32 = 1,
    /// Slanted across, radians.
    skew_x: f32 = 0,
    /// Slanted down, radians.
    skew_y: f32 = 0,
    /// The point that stays put in a turn, scale or slant: across, then down.
    pivot_x: f32 = 0,
    /// See `pivot_x`.
    pivot_y: f32 = 0,

    /// The matrix, in this order: scale, slant and turn, all around the pivot, then move.
    pub fn transform(p: Pose) Transform {
        return Transform.scaling(p.scale_x, p.scale_y)
            .then(.skewing(p.skew_x, p.skew_y))
            .then(.rotation(p.angle))
            .around(p.pivot_x, p.pivot_y)
            .then(.translation(p.x, p.y));
    }
};

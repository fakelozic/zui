//! Driving many properties from one sample: `mix` goes between two values of any type made of
//! floats, and `unmix` is the way back for a number.
//!
//! One progress value shared this way keeps a card's place, size and colour together at every
//! instant, also when the progress is a spring that turns round half way.

const std = @import("std");

/// `t` of the way from `a` to `b`, for a float, or an array, vector or struct made only of them (a
/// `draw.Rect`, a `draw.Color`, a `Pose`). Exactly `a` at 0 and `b` at 1. A bouncing spring's `t`
/// passes 1, and so does the result: cut it with `unit` first for a colour or an opacity.
pub fn mix(a: anytype, b: @TypeOf(a), t: f32) @TypeOf(a) {
    const T = @TypeOf(a);
    switch (@typeInfo(T)) {
        .float => return if (t == 1) b else a + (b - a) * @as(T, t),
        .array => {
            var out: T = undefined;
            for (&out, a, b) |*o, x, y| o.* = mix(x, y, t);
            return out;
        },
        .vector => |info| {
            if (@typeInfo(info.child) != .float) @compileError("mix needs floats, not " ++ @typeName(T));
            return if (t == 1) b else a + (b - a) * @as(T, @splat(t));
        },
        .@"struct" => |info| {
            var out: T = undefined;
            inline for (info.field_names) |name| @field(out, name) = mix(@field(a, name), @field(b, name), t);
            return out;
        },
        else => @compileError("mix needs floats, or arrays, vectors and structs of them, not " ++ @typeName(T)),
    }
}

/// How far `v` is from `from` to `to`: 0 at `from`, 1 at `to`, not cut. 1 when the two are the same.
pub fn unmix(from: f32, to: f32, v: f32) f32 {
    if (from == to) return 1;
    return (v - from) / (to - from);
}

/// `v` cut to 0 to 1 (0 when it is not a number).
pub fn unit(v: f32) f32 {
    return if (v > 0) @min(v, 1) else 0;
}

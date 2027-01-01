//! Sums that are written once and work for one number or for as many as the processor takes at a time.

const std = @import("std");

/// Pixels per step of the vector blends: 8 with AVX2, 4 with SSE2 or NEON. Zig 0.17 doesn't
/// vectorize loops by itself (knowledge bank, lesson 2026-12-11), so the hot loops say it. Each
/// gives exactly the bytes its plain version gives: the same integer arithmetic, and the same
/// float operations in the same order (Zig doesn't fuse or reorder them unless asked); the tests
/// compare them pixel for pixel.
pub const lanes = std.simd.suggestVectorLength(u32) orelse 4;

/// A number for each pixel.
pub const Floats = @Vector(lanes, f32);

/// A byte for each pixel.
pub const PerPixel = @Vector(lanes, u8);

/// `color.byte` on every lane: 0 for NaN and below, 255 from 1 up, rounded between.
pub fn bytesOf(v: Floats) PerPixel {
    const zero: Floats = @splat(0);
    const kept = @select(f32, v > zero, @min(v, @as(Floats, @splat(1))), zero);
    @setRuntimeSafety(false); // 0 to 255, by the line above
    return @trunc(@round(kept * @as(Floats, @splat(255))));
}

/// `v` in every place.
pub inline fn every(comptime T: type, v: f32) T {
    return if (T == f32) v else @splat(v);
}

/// `a` where `which` is true, otherwise `b`.
pub inline fn pick(comptime T: type, which: anytype, a: T, b: T) T {
    return if (T == f32) (if (which) a else b) else @select(f32, which, a, b);
}

fn Which(comptime T: type) type {
    return if (T == f32) bool else @Vector(@typeInfo(T).vector.len, bool);
}

/// Where both are true.
pub inline fn whichBoth(comptime T: type, a: Which(T), b: Which(T)) Which(T) {
    return if (T == f32) a and b else a & b;
}

/// Where it is false.
pub inline fn whichNot(comptime T: type, a: Which(T)) Which(T) {
    return if (T == f32) !a else ~a;
}

/// Whether it is true anywhere.
pub inline fn whichAny(comptime T: type, a: Which(T)) bool {
    return if (T == f32) a else @reduce(.Or, a);
}

/// `x^e` for `x >= 0`, by multiplying for the common exponents.
pub inline fn powE(comptime T: type, x: T, e: f32) T {
    if (e == 2) return x * x;
    if (e == 4) return (x * x) * (x * x);
    if (e == 5) return (x * x) * (x * x) * x;
    return pick(T, x > every(T, 0), power(T, x, e), every(T, 0));
}

/// `x^e` for `x > 0`: 2 to the power of `e` times the logarithm, each a short sum, many at once. Results are kept
/// within f32's normal numbers. `std.math.pow`, one at a time, was most of the time a corner of RyOS's curve (3.3)
/// took: a button that moves went from 16.3 to 5.2 µs (zui-stress/curves-2027-01-01).
pub inline fn power(comptime T: type, x: T, e: f32) T {
    const Bits = if (T == f32) i32 else @Vector(@typeInfo(T).vector.len, i32);
    const Shift = if (T == f32) u5 else @Vector(@typeInfo(T).vector.len, u5);
    const all = struct {
        inline fn all(v: i32) Bits {
            return if (T == f32) v else @splat(v);
        }
    }.all;
    const by: Shift = if (T == f32) 23 else @splat(23);
    // x is m * 2^k, with m from 0.707 to 1.414.
    const bits: Bits = @bitCast(x);
    const k = (bits -% all(0x3f3504f3)) >> by;
    const m: T = @bitCast(bits -% (k << by));
    const t = (m - every(T, 1)) / (m + every(T, 1));
    const t2 = t * t;
    const log = @as(T, @floatFromInt(k)) + every(T, 2.8853900817779268) * t * (every(T, 1) + t2 * (every(T, 1.0 / 3.0) + t2 * (every(T, 1.0 / 5.0) + t2 * (every(T, 1.0 / 7.0) + t2 * every(T, 1.0 / 9.0)))));
    const y = @min(@max(log * every(T, e), every(T, -126)), every(T, 127));
    // To the nearest whole number. `@round` calls a function for each lane on processors before SSE 4.1.
    const whole = @as(Bits, @trunc(y + every(T, 128.5))) - all(128);
    const f = (y - @as(T, @floatFromInt(whole))) * every(T, 0.6931471805599453);
    const part = every(T, 1) + f * (every(T, 1) + f * (every(T, 1.0 / 2.0) + f * (every(T, 1.0 / 6.0) + f * (every(T, 1.0 / 24.0) + f * (every(T, 1.0 / 120.0) + f * every(T, 1.0 / 720.0))))));
    return part * @as(T, @bitCast((whole + all(127)) << by));
}

/// `x^(1/e)` for `x >= 0`.
pub inline fn rootE(comptime T: type, x: T, e: f32) T {
    if (e == 2) return @sqrt(x);
    if (e == 4) return @sqrt(@sqrt(x));
    if (e == 5) return fifthRoot(T, x);
    return pick(T, x > every(T, 0), power(T, x, 1 / e), every(T, 0));
}

/// Every corner has this curve but a circle's and a window's, and `pow` was most of the time they took. A first
/// guess from the bits of the number (3% off at most), then twice Halley's step, which leaves 1/500 of the last
/// place; what is left is f32's own rounding. Past 1e36, thousands of pixels away, it stays at that one's.
pub inline fn fifthRoot(comptime T: type, v: T) T {
    const x = @min(v, every(T, 1e36));
    const Bits = if (T == f32) i32 else @Vector(@typeInfo(T).vector.len, i32);
    const offset: Bits = if (T == f32) 851972573 else @splat(851972573);
    const bits: Bits = @bitCast(x);
    const guess: Bits = @trunc(@as(T, @floatFromInt(bits)) * every(T, 0.2));
    var y: T = @bitCast(guess + offset);
    inline for (0..2) |_| {
        const y5 = (y * y) * (y * y) * y;
        y += y * ((x - y5) / @max(every(T, 3) * y5 + every(T, 2) * x, every(T, std.math.floatMin(f32))));
    }
    return y;
}

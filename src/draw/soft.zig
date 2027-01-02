//! How wide a blur's boxes are. Three means of boxes, one after the other, are close to a Gaussian, and cost the same
//! however wide. The glow (`dither.blurAlpha`) and the icons' `feGaussianBlur` use them.

const std = @import("std");

/// One of the three boxes that together blur like a Gaussian: the pixels up to `radius` away count
/// whole and the one past them, on each side, for `part` of a pixel, so its width follows sigma
/// without steps (Gwosdek, Grewenig, Bruhn and Weickert: "Theoretical Foundations of Gaussian
/// Convolution by Extended Box Filtering", 2011).
pub const Box = struct {
    /// How many pixels on each side count whole.
    radius: usize,
    /// How much of the next one counts, from 0 to 1.
    part: f32,

    /// The box for a blur of `sigma` pixels, which is more than 0.
    pub fn of(sigma: f32) Box {
        // Past this nothing is left to see of any mask, and sums of bytes stay exact.
        const s: f64 = @min(sigma, 1 << 14);
        const v = s * s / 3;
        const r = @floor((@sqrt(12 * v + 1) - 1) / 2);
        // The box's variance, (r (r + 1) (2 r + 1) / 3 + 2 part (r + 1)²) / (2 r + 1 + 2 part), is v.
        const part = (2 * r + 1) * (3 * v - r * (r + 1)) / (6 * ((r + 1) * (r + 1) - v));
        return .{ .radius = @trunc(r), .part = @floatCast(std.math.clamp(part, 0, 1)) };
    }

    /// What each whole pixel counts.
    pub fn each(b: Box) f32 {
        return 1 / (@as(f32, @floatFromInt(2 * b.radius + 1)) + 2 * b.part);
    }
};

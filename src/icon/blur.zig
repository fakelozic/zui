//! `feGaussianBlur`: makes a picture of four numbers a pixel soft, first along its rows, then along its columns.

const std = @import("std");
const draw = @import("draw");

const Px = @Vector(4, f32);

/// Lines blurred side by side: four pixels lie in one line of the processor's cache, and its widest sums take them at once.
const beside = 4;
/// The same pixel of four lines.
pub const Four = @Vector(4 * beside, f32);

/// Blurs each line of `px`: `n` pixels that lie `step` apart, in `count` lines that start `apart` from each other. `kept` has room for two lines of `n`.
pub fn lines(px: []Px, n: usize, step: usize, count: usize, apart: usize, sigma: f32, kept: []Four) void {
    const a = kept[0..n];
    const b = kept[n..][0..n];
    var first: usize = 0;
    while (first < count) : (first += beside) {
        const many = @min(beside, count - first);
        for (a, 0..) |*o, i| {
            var v: [beside]Px = @splat(@splat(0));
            for (v[0..many], first..) |*one, line| one.* = px[line * apart + i * step];
            o.* = @bitCast(v);
        }
        if (sigma < 2) {
            curved(a, b, sigma);
        } else {
            const box: draw.soft.Box = .of(sigma);
            mean(a, b, box);
            mean(b, a, box);
            mean(a, b, box);
        }
        for (b, 0..) |o, i| {
            const v: [beside]Px = @bitCast(o);
            for (v[0..many], first..) |one, line| px[line * apart + i * step] = one;
        }
    }
}

/// The real curve, for what is so small that it costs no more than three means.
fn curved(from: []const Four, to: []Four, sigma: f32) void {
    var k: [8]f32 = undefined;
    const r: usize = @min(@as(usize, @trunc(@ceil(3 * sigma))), k.len - 1);
    var sum: f32 = 0;
    for (k[0 .. r + 1], 0..) |*v, i| {
        const x = @as(f32, @floatFromInt(i)) / sigma;
        v.* = @exp(-x * x / 2);
        sum += if (i == 0) v.* else 2 * v.*;
    }
    for (k[0 .. r + 1]) |*v| v.* /= sum;
    for (to, 0..) |*o, i| {
        var v = from[i] * @as(Four, @splat(k[0]));
        for (1..r + 1) |j| v += (before(from, i, j) + after(from, i, j)) * @as(Four, @splat(k[j]));
        o.* = v;
    }
}

/// One mean of `box`, as a sum that runs along, so it costs the same however wide.
fn mean(from: []const Four, to: []Four, box: draw.soft.Box) void {
    const each: Four = @splat(box.each());
    const part: Four = @splat(box.part);
    var sum: Four = @splat(0);
    for (from[0..@min(box.radius, from.len)]) |v| sum += v;
    for (to, 0..) |*o, i| {
        sum += after(from, i, box.radius);
        // Taking away what was added leaves a little less than nothing at times.
        o.* = @max((sum + (before(from, i, box.radius + 1) + after(from, i, box.radius + 1)) * part) * each, @as(Four, @splat(0)));
        sum -= before(from, i, box.radius);
    }
}

fn before(line: []const Four, i: usize, by: usize) Four {
    return if (i >= by) line[i - by] else @splat(0);
}

fn after(line: []const Four, i: usize, by: usize) Four {
    return if (i + by < line.len) line[i + by] else @splat(0);
}

test "blur keeps what there is, however wide" {
    for ([_]f32{ 0.8, 1.7, 2, 3, 7.3 }) |sigma| {
        var px: [200]Px = @splat(@splat(0));
        px[100] = @splat(1);
        var kept: [400]Four = undefined;
        lines(&px, 200, 1, 1, 0, sigma, &kept);
        var sum: f32 = 0;
        var wide: f32 = 0;
        for (px, 0..) |v, i| {
            const x = @as(f32, @floatFromInt(i)) - 100;
            sum += v[3];
            wide += v[3] * x * x;
        }
        try std.testing.expectApproxEqAbs(1, sum, 0.001);
        try std.testing.expectApproxEqAbs(sigma, @sqrt(wide), 0.02 * sigma);
    }
}

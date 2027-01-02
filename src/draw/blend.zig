//! Mixing colours into pixels, many at a time: source-over, coverage, and letters in a tone. Rows of pixels in, rows of pixels
//! out; nothing here knows what is drawn.

const std = @import("std");
const builtin = @import("builtin");
const color_mod = @import("color.zig");
const many_mod = @import("many.zig");

const Premul = color_mod.Premul;

const lanes = many_mod.lanes;
const PerPixel = many_mod.PerPixel;
const bytesOf = many_mod.bytesOf;

/// The pixel formats the canvas writes.
pub const Format = enum {
    /// Opaque: the alpha byte is ignored by the compositor and always written as 0xff.
    xrgb8888,
    /// Premultiplied alpha: see-through glass.
    argb8888,
};

/// How edges are mixed: letters, symbols and paths, and the round corners of boxes and pictures.
///
/// A screen's numbers aren't light: 128 gives off a fifth of what 255 does. An edge pixel half covered by white
/// on black that gets 128 is darker than half, so light words on a dark window come out thinner than the font's, and
/// dark words on a light one bolder: by 22 and 17 % (Inter, 12 to 15 px, against the light of a 16 times bigger
/// drawing). `Ink` looks at what is under each pixel and corrects as much of that as `Tone` asks for.
///
/// All of it is right by the light meter, but not what anyone is used to: fonts are made to be read as browsers and
/// editors draw them. So by default it is a little: light words 5 to 11 % bolder than in Chromium, dark ones 3 %
/// lighter.
pub const Tone = struct {
    /// Lighter ink than what is under it. 0 mixes the numbers, 1 the light.
    light: f32 = 0.3,
    /// Darker ink than what is under it. Up from 0 it gets thinner.
    dark: f32 = 0,

    /// Mixes the numbers, as most toolkits do.
    pub const plain: Tone = .{ .light = 0, .dark = 0 };
};

/// A colour ready to be drawn through coverage.
pub const Ink = struct {
    color: Premul,
    /// How far the coverage bends for each step between ink and ground, for each byte of a pixel: where the ink is
    /// the lighter of the two, and where it is the darker. `whole` is as far as a bend goes.
    up: [4]i16,
    down: [4]i16,

    /// What `inkStep`'s sums make 1 of: 16384 * 65536 / 255².
    const whole = 16513;

    /// What a dark and a light window mostly are. The bend is exact there, and near enough elsewhere.
    const dark_ground = 20;
    const light_ground = 242;

    /// `color` in the tone `tone`.
    pub fn init(color: Premul, tone: Tone) Ink {
        var ink: Ink = .{ .color = color, .up = undefined, .down = undefined };
        const own: [4]u8 = @bitCast(color.pixel());
        const keep = 255 - color.a;
        for (&ink.up, &ink.down, own, 0..) |*up, *down, c, i| {
            // The alpha isn't light.
            if (i == 3) {
                up.* = 0;
                down.* = 0;
                continue;
            }
            // Mixing light instead of numbers bends the coverage `a` by about a(1 - a)(ink - ground)/(ink + ground).
            // The ink over its ground is at least as far from 0 as from the ground, so no bend passes `whole`.
            const lit = @as(f32, @floatFromInt(c +| color_mod.mul255(dark_ground, keep)));
            up.* = @trunc(@floor(color_mod.unit(tone.light) * whole / (lit + dark_ground)));
            const unlit = @as(f32, @floatFromInt(c +| color_mod.mul255(light_ground, keep)));
            down.* = @trunc(@floor(color_mod.unit(tone.dark) * whole / @max(unlit + light_ground, 255)));
        }
        return ink;
    }
};

/// Whether it bends only where it is the lighter of the two, as with `Tone`'s own numbers.
pub fn onlyLifts(ink: *const Ink) bool {
    return @reduce(.And, @as(@Vector(4, i16), ink.down) == @as(@Vector(4, i16), @splat(0)));
}

/// `src` at the strength `fade`, then `over` `dst`. A clear pixel leaves the one under it as it was.
pub fn fadedRow(format: Format, dst: []u32, src: []const u32, fade: u8) void {
    std.debug.assert(dst.len == src.len);
    const strength: Wide = @splat(fade);
    var i: usize = 0;
    while (i + lanes <= dst.len) : (i += lanes) {
        var s: Bytes = @bitCast(load(src, i));
        if (fade < 255) s = mul255Bytes(s, strength);
        const d = load(dst, i);
        dst[i..][0..lanes].* = @select(u32, @as(Words, @bitCast(s)) != @as(Words, @splat(0)), overWords(format, d, s), d);
    }
    for (dst[i..], src[i..]) |*d, px| {
        const p: Premul = if (fade < 255) Premul.fromPixel(px).scale(fade) else .fromPixel(px);
        if (p.pixel() != 0) d.* = over(format, d.*, p);
    }
}

/// `ink` as much as each pixel of `src` covers. They may be the same row.
pub fn inOneInk(out: []u32, src: []const u32, ink: Premul) void {
    std.debug.assert(out.len == src.len);
    const all: Bytes = @bitCast(@as(Words, @splat(ink.pixel())));
    var i: usize = 0;
    while (i + lanes <= out.len) : (i += lanes) {
        const cover = @shuffle(u8, @as(Bytes, @bitCast(load(src, i))), undefined, alpha_to_pixel);
        out[i..][0..lanes].* = @bitCast(mul255Bytes(all, cover));
    }
    for (out[i..], src[i..]) |*o, px| o.* = ink.scale(@intCast(px >> 24)).pixel();
}

/// Premultiplied source-over, in either format. Saturating, so a pixel that isn't validly
/// premultiplied can't wrap.
pub fn over(format: Format, dst: u32, src: Premul) u32 {
    if (src.a == 255) return src.pixel() | if (format == .xrgb8888) @as(u32, 0xff000000) else 0;
    const keep: u8 = 255 - src.a;
    const d = Premul.fromPixel(dst);
    const out: Premul = .{
        .r = src.r +| color_mod.mul255(d.r, keep),
        .g = src.g +| color_mod.mul255(d.g, keep),
        .b = src.b +| color_mod.mul255(d.b, keep),
        .a = if (format == .xrgb8888) 255 else src.a +| color_mod.mul255(d.a, keep),
    };
    return out.pixel();
}

const Bytes = @Vector(lanes * 4, u8);

const Wide = @Vector(lanes * 4, u16);

const Words = @Vector(lanes, u32);

// A run of equal pixels can end with an overlapping store, unlike a blend.
// Keep every store within the slice, including on clipped and padded rows.
/// The same pixel on all of `line`.
pub fn fillWords(line: []u32, pixel: u32) void {
    if (line.len < lanes) return @memset(line, pixel);
    const batch: Words = @splat(pixel);
    var i: usize = 0;
    while (i + 4 * lanes <= line.len) : (i += 4 * lanes) {
        // One bounds check for the four stores: in a safe build each slice of `line` checks its
        // own, which cost more than the stores themselves (2.2× fillWords' instructions).
        const chunk = line[i..][0 .. 4 * lanes];
        inline for (0..4) |j| chunk[j * lanes ..][0..lanes].* = batch;
    }
    while (i + lanes <= line.len) : (i += lanes) line[i..][0..lanes].* = batch;
    if (i < line.len) line[line.len - lanes ..][0..lanes].* = batch;
}

/// As `fillWords`, but straight to the memory, past the processor's caches. Writing through them fetches the old pixels first, only to
/// write over them: in a picture that is larger than the caches that is more than half of the time. Where the pixels are still
/// in a cache it is slower. Call `settle` before anybody else may read them. Zig's own compiler, which makes the debug builds, doesn't
/// know these instructions (0.17.1): there it writes the same pixels the usual way.
pub fn fillPast(line: []u32, pixel: u32) void {
    if (!goes_past) return @memset(line, pixel);
    const wide = comptime builtin.cpu.has(.x86, .avx);
    const step = if (wide) 8 else 4;
    const bytes = step * @sizeOf(u32);
    const batch: @Vector(step, u32) = @splat(pixel);
    // These stores take whole steps of memory only.
    const before = @min((bytes - @intFromPtr(line.ptr) % bytes) % bytes / @sizeOf(u32), line.len);
    @memset(line[0..before], pixel);
    var i = before;
    while (i + step <= line.len) : (i += step) {
        const to = line[i..][0..step];
        if (wide) asm volatile ("vmovntdq %[batch], (%[to])"
            :
            : [batch] "x" (batch),
              [to] "r" (to),
            : .{ .memory = true }) else asm volatile ("movntdq %[batch], (%[to])"
            :
            : [batch] "x" (batch),
              [to] "r" (to),
            : .{ .memory = true });
    }
    @memset(line[i..], pixel);
}

const goes_past = builtin.cpu.arch == .x86_64 and builtin.zig_backend == .stage2_llvm;

/// Waits until all that `fillPast` wrote on this thread is where others see it.
pub fn settle() void {
    if (goes_past) asm volatile ("sfence" ::: .{ .memory = true });
}

test "past the caches every pixel of the line is written, and none beside it, wherever it begins and ends" {
    var room: [80]u32 align(64) = undefined;
    for (0..17) |from| for (0..50) |len| {
        @memset(&room, 1);
        fillPast(room[from..][0..len], 0xff112233);
        settle();
        for (room, 0..) |got, i| try std.testing.expectEqual(@as(u32, if (i >= from and i < from + len) 0xff112233 else 1), got);
    };
}

/// Shuffle masks: each pixel's alpha (byte 3 of its little-endian word) to all four of its bytes,
/// and one byte per pixel (a `PerPixel`) to all four bytes of that pixel.
const alpha_places: [lanes * 4]i32 = blk: {
    var m: [lanes * 4]i32 = undefined;
    for (&m, 0..) |*to, b| to.* = @intCast(b / 4 * 4 + 3);
    break :blk m;
};

const byte_places: [lanes * 4]i32 = placesOf(lanes);

/// For each byte of `n` pixels, which pixel it belongs to.
pub fn placesOf(comptime n: comptime_int) [n * 4]i32 {
    var m: [n * 4]i32 = undefined;
    for (&m, 0..) |*to, b| to.* = @intCast(b / 4);
    return m;
}

/// Which of its pixel's four a byte is, and which pixel a byte is of when each pixel has eight.
const channel_places: [lanes * 4]i32 = blk: {
    var m: [lanes * 4]i32 = undefined;
    for (&m, 0..) |*to, b| to.* = @intCast(b % 4);
    break :blk m;
};

const twice_places: [lanes * 8]i32 = blk: {
    var m: [lanes * 8]i32 = undefined;
    for (&m, 0..) |*to, b| to.* = @intCast(b / 8);
    break :blk m;
};

const alpha_to_pixel: @Vector(lanes * 4, i32) = alpha_places;

/// `mul255` on every byte: `d * k / 255`, rounded the same way. Narrowed with `@truncate`, which
/// can't fail here and keeps a safe build from checking each lane.
fn mul255Bytes(d: Bytes, k: Wide) Bytes {
    return mul255Of(lanes * 4, d, k);
}

inline fn mul255Of(comptime n: comptime_int, d: @Vector(n, u8), k: @Vector(n, u16)) @Vector(n, u8) {
    const W = @Vector(n, u16);
    // The most this comes to is 255 * 255 + 128 + 254: it can't wrap.
    const t = @as(W, d) *% k +% @as(W, @splat(128));
    return @truncate((t +% (t >> @splat(8))) >> @splat(8));
}

/// `over` on `lanes` pixels at once: premultiplied `s` over `d`.
fn overWords(format: Format, d: Words, s: Bytes) Words {
    const keep = @as(Wide, @splat(255)) - @as(Wide, @shuffle(u8, s, undefined, alpha_to_pixel));
    const out: Words = @bitCast(s +| mul255Bytes(@bitCast(d), keep));
    return if (format == .xrgb8888) out | @as(Words, @splat(0xff000000)) else out;
}

/// `overWords` on 4 pixels: the four mirrored copies of one edge pixel of a box.
pub const Quad = @Vector(4, u32);

/// `over` for four pixels at once.
pub fn overQuad(format: Format, d: Quad, s: @Vector(16, u8)) Quad {
    return overAny(4, format, d, s);
}

/// `overWords` on `n` pixels, whatever the processor's own width.
pub inline fn overAny(comptime n: comptime_int, format: Format, d: @Vector(n, u32), s: @Vector(n * 4, u8)) @Vector(n, u32) {
    const to_pixel: @Vector(n * 4, i32) = comptime blk: {
        var m: [n * 4]i32 = undefined;
        for (&m, 0..) |*to, b| to.* = @intCast(b / 4 * 4 + 3);
        break :blk m;
    };
    const W = @Vector(n * 4, u16);
    const keep = @as(W, @splat(255)) - @as(W, @shuffle(u8, s, undefined, to_pixel));
    const out: @Vector(n, u32) = @bitCast(s +| mul255Of(n * 4, @bitCast(d), keep));
    return if (format == .xrgb8888) out | @as(@Vector(n, u32), @splat(0xff000000)) else out;
}

/// `color.byte` of each value. Whether any isn't 0.
pub fn coverBytes(out: []u8, values: []const f32) bool {
    std.debug.assert(out.len == values.len);
    var any: PerPixel = @splat(0);
    var i: usize = 0;
    while (i + lanes <= values.len) : (i += lanes) {
        const b = bytesOf(values[i..][0..lanes].*);
        out[i..][0..lanes].* = b;
        any |= b;
    }
    if (i < values.len) {
        var few: [lanes]f32 = @splat(0);
        for (values[i..], few[0 .. values.len - i]) |v, *f| f.* = v;
        const b: [lanes]u8 = bytesOf(few);
        for (out[i..], b[0 .. values.len - i]) |*o, v| o.* = v;
        any |= b;
    }
    return @reduce(.Or, any) != 0;
}

/// Loads `lanes` pixels. As words, then bitcast where bytes are wanted: straight from `[n]u32` to
/// bytes compiles to one byte insert per lane (lesson 2026-12-11 (later)).
fn load(row: []const u32, i: usize) Words {
    return row[i..][0..lanes].*;
}

/// `over` with one colour on a whole span. About 5x faster than the plain loop.
pub fn overSpan(format: Format, line: []u32, src: Premul) void {
    const s: Bytes = @bitCast(@as(Words, @splat(src.pixel())));
    var i: usize = 0;
    while (i + lanes <= line.len) : (i += lanes) line[i..][0..lanes].* = overWords(format, load(line, i), s);
    for (line[i..]) |*px| px.* = over(format, px.*, src);
}

/// `over` for a row of premultiplied pixels onto a row of the same length: each source pixel's
/// own alpha says how much of the destination shows through.
pub fn overRow(format: Format, dst: []u32, src: []const u32) void {
    std.debug.assert(dst.len == src.len);
    var i: usize = 0;
    while (i + lanes <= dst.len) : (i += lanes) {
        const from = load(src, i);
        // A photo lets nothing through, and much of an icon is nothing at all.
        if (@reduce(.And, from) >= 0xff000000) {
            dst[i..][0..lanes].* = from;
        } else if (@reduce(.Or, from) != 0) {
            dst[i..][0..lanes].* = overWords(format, load(dst, i), @bitCast(from));
        } else if (format == .xrgb8888) dst[i..][0..lanes].* = load(dst, i) | @as(Words, @splat(0xff000000)); // as `over` leaves it
    }
    for (dst[i..], src[i..]) |*d, px| d.* = over(format, d.*, .fromPixel(px));
}

/// Half as many pixels: a glyph is often narrower than all lanes.
pub const half_lanes = lanes / 2;

/// `ink` scaled by each of `n` coverage bytes, then `over` each pixel; 0 leaves one as it was.
/// `solid` is an ink whose alpha is 255: scaled, its alpha is the coverage itself.
inline fn maskStep(comptime n: comptime_int, comptime solid: bool, comptime format: Format, dst: *[n]u32, a: @Vector(n, u8), color: *const Premul) void {
    const ink = color.pixel();
    if (@as(@Int(.unsigned, n * 8), @bitCast(a)) == 0) return;
    const W = @Vector(n * 4, u16);
    const spread: W = @shuffle(u8, a, undefined, @as([n * 4]i32, byte_places[0 .. n * 4].*));
    const s = mul255Of(n * 4, @bitCast(@as(@Vector(n, u32), @splat(ink))), spread);
    const d: @Vector(n, u32) = dst.*;
    const alpha: W = if (solid) spread else @shuffle(u8, s, undefined, @as([n * 4]i32, alpha_places[0 .. n * 4].*));
    const blended: @Vector(n, u32) = @bitCast(s +| mul255Of(n * 4, @bitCast(d), @as(W, @splat(255)) - alpha));
    // Where nothing is covered, `blended` is `d` again; only XRGB's alpha byte would change.
    const made: @Vector(n, u32) = if (format == .argb8888) @splat(0) else @select(u32, a != @as(@Vector(n, u8), @splat(0)), @as(@Vector(n, u32), @splat(0xff000000)), @as(@Vector(n, u32), @splat(0)));
    dst.* = blended | made;
}

/// Products of 16-bit numbers, many at once. The processor has instructions for both, but from the plain
/// version the compiler makes 32-bit products as soon as the result is shifted: six times the work.
pub const Products = struct {
    /// How many numbers of 16 bits an instruction takes, 0 when it is left to the compiler.
    const wide = if (builtin.zig_backend != .stage2_llvm or builtin.target.cpu.arch != .x86_64) 0 else if (builtin.target.cpu.has(.x86, .avx2)) 16 else 8;
    const rounds = wide == 16 or (wide == 8 and builtin.target.cpu.has(.x86, .ssse3));

    extern fn @"llvm.x86.avx2.pmulh.w"(@Vector(16, i16), @Vector(16, i16)) @Vector(16, i16);
    extern fn @"llvm.x86.avx2.pmul.hr.sw"(@Vector(16, i16), @Vector(16, i16)) @Vector(16, i16);
    extern fn @"llvm.x86.sse2.pmulh.w"(@Vector(8, i16), @Vector(8, i16)) @Vector(8, i16);
    extern fn @"llvm.x86.ssse3.pmul.hr.sw.128"(@Vector(8, i16), @Vector(8, i16)) @Vector(8, i16);

    /// The upper half of each product.
    inline fn high(comptime n: comptime_int, a: @Vector(n, i16), b: @Vector(n, i16)) @Vector(n, i16) {
        if (wide == 0 or n < 8) return highPlain(n, a, b);
        if (n == 8) return @"llvm.x86.sse2.pmulh.w"(a, b);
        if (n == 16 and wide == 16) return @"llvm.x86.avx2.pmulh.w"(a, b);
        return join(n, high(n / 2, half(n, 0, a), half(n, 0, b)), high(n / 2, half(n, 1, a), half(n, 1, b)));
    }
    inline fn highPlain(comptime n: comptime_int, a: @Vector(n, i16), b: @Vector(n, i16)) @Vector(n, i16) {
        return @truncate((@as(@Vector(n, i32), a) *% @as(@Vector(n, i32), b)) >> @splat(16));
    }

    /// Each product over 32768, rounded, halves up.
    pub inline fn rounded(comptime n: comptime_int, a: @Vector(n, i16), b: @Vector(n, i16)) @Vector(n, i16) {
        if (!rounds or n < 8) return roundedPlain(n, a, b);
        if (n == 8) return @"llvm.x86.ssse3.pmul.hr.sw.128"(a, b);
        if (n == 16 and wide == 16) return @"llvm.x86.avx2.pmul.hr.sw"(a, b);
        return join(n, rounded(n / 2, half(n, 0, a), half(n, 0, b)), rounded(n / 2, half(n, 1, a), half(n, 1, b)));
    }
    inline fn roundedPlain(comptime n: comptime_int, a: @Vector(n, i16), b: @Vector(n, i16)) @Vector(n, i16) {
        const all = @as(@Vector(n, i32), a) *% @as(@Vector(n, i32), b);
        return @truncate((all +% @as(@Vector(n, i32), @splat(1 << 14))) >> @splat(15));
    }

    inline fn half(comptime n: comptime_int, comptime which: comptime_int, v: @Vector(n, i16)) @Vector(n / 2, i16) {
        return @shuffle(i16, v, undefined, Places(n).same[which * n / 2 ..][0 .. n / 2].*);
    }
    inline fn join(comptime n: comptime_int, a: @Vector(n / 2, i16), b: @Vector(n / 2, i16)) @Vector(n, i16) {
        return @shuffle(i16, a, b, Places(n).both);
    }
    fn Places(comptime n: comptime_int) type {
        return struct {
            const same: [n]i32 = blk: {
                var m: [n]i32 = undefined;
                for (&m, 0..) |*to, i| to.* = i;
                break :blk m;
            };
            const both: [n]i32 = blk: {
                var m = same;
                for (m[n / 2 ..], 0..) |*to, i| to.* = ~@as(i32, i);
                break :blk m;
            };
        };
    }
};

/// `ink` on `n` pixels through their coverage; 0 leaves one as it was, 255 gives the ink itself (over the
/// ground, when it is see-through). `solid` is an ink whose alpha is 255, `lifts` one that only bends where it is
/// the lighter of the two (`onlyLifts`).
pub inline fn inkStep(comptime n: comptime_int, comptime solid: bool, comptime lifts: bool, comptime format: Format, dst: *[n]u32, a: @Vector(n, u8), ink: *const Ink) void {
    if (@as(@Int(.unsigned, n * 8), @bitCast(a)) == 0) return;
    const B = @Vector(n * 4, u8);
    const W = @Vector(n * 4, i16);
    const U = @Vector(n * 4, u16);
    const each = @as([lanes * 4]i32, channel_places)[0 .. n * 4].*;
    const both = @as([lanes * 8]i32, twice_places)[0 .. n * 8].*;
    const ground: B = @bitCast(@as(@Vector(n, u32), dst.*));
    const own: B = @bitCast(@as(@Vector(n, u32), @splat(ink.color.pixel())));
    // What the pixel is where the ink covers all of it.
    const full: B = if (solid) own else own +| mul255Of(n * 4, ground, @splat(255 - @as(u16, ink.color.a)));
    const d: W = ground;
    const far = @as(W, full) -% d;
    const up = @as(W, @shuffle(i16, @as(@Vector(4, i16), ink.up), undefined, each));
    const leant = if (lifts) @as(W, @max(far, @as(W, @splat(0)))) *% up else far *% @select(i16, far < @as(W, @splat(0)), @as(W, @shuffle(i16, @as(@Vector(4, i16), ink.down), undefined, each)), up);
    // The coverage in both bytes of a number: 257 times it.
    const twice: U = @bitCast(@as(@Vector(n * 8, u8), @shuffle(u8, a, undefined, both)));
    const cover: W = @bitCast(twice >> @splat(8));
    // The coverage, of 16384, and its bend: more where the ink is lighter, less where it is darker. No more than
    // 16256 times 16513 / 65536, so the sum stays between 0 and 16384, and at both ends there is none.
    var bend = Products.high(n * 4, cover *% (@as(W, @splat(255)) -% cover), leant);
    if (format == .argb8888) {
        // What shows through the ground isn't known, so only as much as the ground is there: at a window's own round
        // corner, not at all.
        const there: W = @shuffle(u8, ground, undefined, @as([n * 4]i32, alpha_places[0 .. n * 4].*));
        bend = Products.high(n * 4, bend << @splat(2), (there +% (there >> @splat(7))) << @splat(6));
    }
    const part = @as(W, @bitCast((twice >> @splat(2)) +% (twice >> @splat(15)))) +% bend;
    // That much of the way, rounded. It ends between the two, so nothing is cut off here.
    const sum = d +% Products.rounded(n * 4, far +% far, part);
    const mixed: B = @min(@max(sum, @as(W, @splat(0))), @as(W, @splat(255)));
    if (format == .argb8888) {
        // No colour above its alpha, whatever the bend and the rounding did.
        const most: B = @shuffle(u8, mixed, undefined, @as([n * 4]i32, alpha_places[0 .. n * 4].*));
        dst.* = @as(@Vector(n, u32), @bitCast(@min(mixed, most)));
        return;
    }
    const made = @select(u32, a != @as(@Vector(n, u8), @splat(0)), @as(@Vector(n, u32), @splat(0xff000000)), @as(@Vector(n, u32), @splat(0)));
    dst.* = @as(@Vector(n, u32), @bitCast(mixed)) | made;
}

/// `maskStep` or `inkStep`, by what the ink is.
inline fn drawStep(comptime n: comptime_int, comptime solid: bool, comptime lifts: bool, comptime format: Format, dst: *[n]u32, a: @Vector(n, u8), ink: anytype) void {
    if (@TypeOf(ink) == *const Ink) inkStep(n, solid, lifts, format, dst, a, ink) else maskStep(n, solid, format, dst, a, ink);
}

/// A row of coverage in `ink`.
pub fn inkRow(format: Format, dst: []u32, cov: []const u8, ink: *const Ink) void {
    std.debug.assert(dst.len == cov.len);
    if (ink.color.a == 0) return;
    switch (format) {
        inline else => |f| {
            var i: usize = 0;
            while (i + lanes <= dst.len) : (i += lanes) inkStep(lanes, false, false, f, dst[i..][0..lanes], cov[i..][0..lanes].*, ink);
            if (i == dst.len) return;
            if (dst.len == 1) return inkStep(1, false, false, f, dst[0..1], cov[0..1].*, ink);
            // The rest in one step too: the row's last pixels once more, those that are done with a coverage of 0.
            const Step = @Int(.unsigned, lanes * 8);
            const done: std.math.Log2Int(Step) = @intCast((i + lanes - dst.len) * 8);
            if (dst.len >= lanes) {
                const last: Step = @bitCast(cov[dst.len - lanes ..][0..lanes].*);
                inkStep(lanes, false, false, f, dst[dst.len - lanes ..][0..lanes], @bitCast(last >> done << done), ink);
                return;
            }
            var few: [lanes]u32 = @splat(0);
            var part: [lanes]u8 = @splat(0);
            for (dst, cov, few[0..dst.len], part[0..dst.len]) |d, v, *to, *a| {
                to.* = d;
                a.* = v;
            }
            inkStep(lanes, false, false, f, &few, part, ink);
            for (dst, few[0..dst.len]) |*d, v| d.* = v;
        },
    }
}

/// The rows of `Canvas.glyph`: `wide` pixels of each, of which the mask has `w`.
pub fn glyphRows(comptime format: Format, pixels: []u32, pitch: usize, rows: usize, cov: []const u8, stride: usize, w: usize, wide: usize, ink_in: anytype, comptime solid: bool, comptime lifts: bool) void {
    // A copy of its own, so that the compiler knows the pixels written can't change it.
    const kept = ink_in.*;
    const ink = &kept;
    // Everything the rows touch is checked here, once.
    std.debug.assert(rows > 0 and w > 0 and w <= stride and wide <= pitch);
    var to = pixels[0 .. (rows - 1) * pitch + wide].ptr;
    var from = cov[0 .. (rows - 1) * stride + w].ptr;
    const last = wide - wide % lanes - if (wide % lanes == 0) @as(usize, lanes) else 0;
    // The last step's coverage: only what belongs to this row.
    const Step = @Int(.unsigned, lanes * 8);
    const others: std.math.Log2Int(Step) = @intCast((lanes - (w - last)) * 8);
    const own = @as(Step, std.math.maxInt(Step)) >> others;
    // The rows where a whole step may be read there.
    const free = if (cov.len >= last + lanes) (cov.len - last - lanes) / stride + 1 else 0;
    for (0..rows) |y| {
        var i: usize = 0;
        while (i < last) : (i += lanes) drawStep(lanes, solid, lifts, format, to[i..][0..lanes], from[i..][0..lanes].*, ink);
        // Read back to front where the mask ends too soon, and at the start of a tiny one byte by byte.
        const bits: Step = if (y < free)
            @as(Step, @bitCast(from[last..][0..lanes].*)) & own
        else if (y * stride + w >= lanes)
            @as(Step, @bitCast((from + w - lanes)[0..lanes].*)) >> others
        else blk: {
            var few: [lanes]u8 = @splat(0);
            for (few[0 .. w - last], from[last..w]) |*f, v| f.* = v;
            break :blk @bitCast(few);
        };
        if (wide - last == lanes) {
            drawStep(lanes, solid, lifts, format, to[last..][0..lanes], @bitCast(bits), ink);
        } else {
            drawStep(half_lanes, solid, lifts, format, to[last..][0..half_lanes], @bitCast(@as(@Int(.unsigned, half_lanes * 8), @truncate(bits))), ink);
        }
        to += pitch;
        from += stride;
    }
}

/// `color` scaled by each coverage byte, then `over` each pixel of `dst`: a glyph's row. The same
/// bytes as `over(dst, color.scale(a))`, with 0 leaving a pixel as it was, alpha byte and all.
pub fn maskRow(format: Format, dst: []u32, cov: []const u8, color: Premul) void {
    std.debug.assert(dst.len == cov.len);
    var i: usize = 0;
    switch (format) {
        inline else => |f| while (i + lanes <= dst.len) : (i += lanes) maskStep(lanes, false, f, dst[i..][0..lanes], cov[i..][0..lanes].*, &color),
    }
    for (dst[i..], cov[i..]) |*d, a| {
        if (a != 0) d.* = over(format, d.*, if (a == 255) color else color.scale(a));
    }
}

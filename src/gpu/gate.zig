//! The painter's gate: nothing an app wrote reaches the card without passing it.
//!
//! The painter paints for every app, so it takes each of them for hostile. An app writes its shapes into memory both
//! can see. The gate copies each one out, once, and looks only at the copy: what the app changes afterwards changes
//! nothing. Then every number has to be one the shader can work with, every clip has to lie inside the app's own window,
//! every mark has to be one the app sent itself, and all of it together has to be little enough work.
//!
//! That last one isn't about crashes. Each of 16,384 shadows can be perfectly sound, and all of them over a 4K window
//! would keep an RTX 3060 from the rest of the desktop for 13 seconds (measured, 2026-12-24).
//!
//! It needs no card, and its tests throw noise at it.

const std = @import("std");
const shape_mod = @import("shape.zig");
const Shape = shape_mod.Shape;
const Kind = shape_mod.Kind;
const Mark = shape_mod.Mark;
const Limits = shape_mod.Limits;

/// Why a frame was refused. The app has a fault or means harm; either way its frame isn't painted.
pub const Fault = error{
    /// Not a number, or one far outside any window.
    BadNumber,
    /// A clip outside the window.
    OutsideWindow,
    UnknownKind,
    /// A letter or picture that was never sent, or one sent as the other.
    UnknownMark,
    /// A number for a mark that is taken, or beyond `Limits.marks`; a depth other than 1 or 4.
    BadMark,
    /// No room in the atlas: the app has to start its marks afresh.
    Full,
    /// More shapes than `Limits.shapes`.
    TooMany,
    /// It would keep the card busy too long.
    TooMuchWork,
};

/// One app's marks, and what it may draw with them. Each app has its own: a number means nothing to another app's gate,
/// and its atlas is another texture.
pub const Gate = struct {
    places: [Limits.marks]Place = @splat(.{}),
    letters: shape_mod.Shelves = .{},
    pictures: [Limits.pages]shape_mod.Shelves = @splat(.{}),

    /// Where a mark lies. A width of 0: no such mark.
    pub const Place = struct { x: u16 = 0, y: u16 = 0, width: u16 = 0, height: u16 = 0, picture: bool = false, page: u8 = 0 };

    /// Drops every mark; the numbers are free again.
    pub fn forget(g: *Gate) void {
        g.* = .{};
    }

    /// Drops every picture in the pages whose bits are set. Their numbers and their room are free again.
    pub fn empty(g: *Gate, pages: u32) Fault!void {
        if (pages >> Limits.pages != 0) return error.BadMark;
        for (&g.places) |*at| if (at.picture and pages >> @intCast(at.page) & 1 != 0) {
            at.* = .{};
        };
        for (&g.pictures, 0..) |*page, i| if (pages >> @intCast(i) & 1 != 0) {
            page.* = .{};
        };
    }

    /// Takes in a new mark and says where its pixels go.
    pub fn admit(g: *Gate, m: Mark) Fault!Place {
        if (m.mark >= Limits.marks or (m.depth != 1 and m.depth != 4)) return error.BadMark;
        if (m.width == 0 or m.height == 0 or m.width > Limits.atlas or m.height > Limits.atlas) return error.BadMark;
        const slot = &g.places[m.mark];
        if (slot.width != 0) return error.BadMark;
        const picture = m.depth == 4;
        if (m.page >= @as(u8, if (picture) Limits.pages else 1)) return error.BadMark;
        const at = (if (picture) &g.pictures[m.page] else &g.letters).place(m.width, m.height) orelse return error.Full;
        slot.* = .{ .x = at[0], .y = at[1], .width = m.width, .height = m.height, .picture = picture, .page = m.page };
        return slot.*;
    }

    /// Copies `from` into `into` and checks the copies, for a window of `width` × `height` device pixels. Returns how
    /// much work they are (`allowed`). `from` may change while this runs. After an error, `into` holds nothing usable.
    pub fn pass(g: *const Gate, from: []const volatile Shape, into: []Shape, width: u32, height: u32) Fault!u64 {
        if (from.len > into.len or from.len > Limits.shapes) return error.TooMany;
        std.debug.assert(width <= Limits.window and height <= Limits.window);
        const most = allowed(width, height);
        var work: u64 = 0;
        for (from, into[0..from.len]) |*theirs, *ours| {
            copy(ours, theirs);
            work += try g.check(ours, width, height);
            if (work > most) return error.TooMuchWork;
        }
        return work;
    }

    /// Reads each byte of `from` once: a volatile read, so the compiler may not go back to their memory for it later.
    inline fn copy(into: *Shape, from: *const volatile Shape) void {
        const theirs: *align(@alignOf(Shape)) const volatile Shape.Halves = @ptrCast(from);
        for (into.halves(), theirs) |*to, *half| to.* = half.*;
    }

    /// Checks one shape, which nobody else can reach any more, and fills in its mark's place.
    fn check(g: *const Gate, s: *Shape, width: u32, height: u32) Fault!u64 {
        const kind = std.enums.fromInt(Kind, s.kind) orelse return error.UnknownKind;
        const Four = @Vector(4, i32);
        const c: Four = @as(@Vector(4, i16), s.clip);
        // Left and top from 0, right and bottom from there, and up to the window's.
        const from: Four = @shuffle(i32, c, @as(Four, @splat(0)), Four{ -1, -1, 0, 1 });
        const to: Four = .{ @intCast(width), @intCast(height), @intCast(width), @intCast(height) };
        if (@reduce(.Or, c < from) or @reduce(.Or, c > to)) return error.OutsideWindow;
        if (!s.sane()) return error.BadNumber;
        if (s.radius < 0 or s.width < 0 or !(s.exponent >= 1 and s.exponent <= 20)) return error.BadNumber;
        var rect: @Vector(4, f32) = s.rect;
        var reach: f32 = 0;
        switch (kind) {
            .box, .shadow, .cut => {
                if (rect[2] < 0 or rect[3] < 0) return error.BadNumber;
                if (kind == .shadow) {
                    reach = @ceil(3 * s.width) + 1;
                    // A larger one is no round box, and would have the shader add up all its strips for every pixel.
                    s.radius = @min(s.radius, rect[2] / 2, rect[3] / 2);
                }
            },
            .letter, .picture => {
                if (s.mark >= Limits.marks) return error.UnknownMark;
                if (s.width >= 1) return error.BadNumber;
                const at = &g.places[s.mark];
                if (at.width == 0 or at.picture != (kind == .picture)) return error.UnknownMark;
                // On whole pixels, so the shader reads this mark and never the one beside it. One that moves reaches a
                // row further, for which the shader reads nothing.
                const lower: f32 = if (s.width > 0) 1 else 0;
                rect = @floor(rect + @as(@Vector(4, f32), @splat(0.5)));
                rect[2] = @floatFromInt(at.width);
                rect[3] = @as(f32, @floatFromInt(at.height)) + lower;
                s.rect = rect;
                s.own = .{ @intCast(at.x), @intCast(at.y), at.page, 0 };
            },
        }
        const Pair = @Vector(2, f32);
        const corner = @shuffle(f32, rect, undefined, @Vector(2, i32){ 0, 1 });
        const size = @shuffle(f32, rect, undefined, @Vector(2, i32){ 2, 3 });
        const limits: @Vector(4, f32) = @floatFromInt(c);
        const low = @shuffle(f32, limits, undefined, @Vector(2, i32){ 0, 1 });
        const high = @shuffle(f32, limits, undefined, @Vector(2, i32){ 2, 3 });
        const more: Pair = @splat(reach);
        // Within the window, so at most 2²⁸ pixels.
        const shown = @max(@min(corner + size + more, high) - @max(corner - more, low), @as(Pair, @splat(0)));
        const pixels: u64 = @as(u32, @trunc(shown[0] * shown[1]));
        return pixels * cost(kind, s) + shape_cost;
    }

    /// What a pixel of it costs at most, against a pixel of a plain box. For a whole 4K window an RTX 3060 takes 0.23 ms
    /// with a plain box, 0.33 with one that is all edge and 0.26 with a picture cut round (2026-12-24).
    fn cost(kind: Kind, s: *const Shape) u64 {
        return switch (kind) {
            .box => if (s.width > 0 or s.radius > 0) 2 else 1,
            // 0.45 ms, and for each strip that has to be added up at most 0.19 more: 5 for the worst there is, in the rows by
            // the edge of a large round box (2027-01-02, zui-stress/shadows-2027-01-02).
            .shadow => 4 + @as(u64, @trunc(strips(s))),
            .cut => 2,
            .letter, .picture => 1,
        };
    }

    /// How often at most the shader's loop runs for a pixel of a shadow (`shadow` in shape.frag): over the strips of a round
    /// corner that the Gaussian reaches from there. They are thinnest at the top, so most are in reach there.
    fn strips(s: *const Shape) f32 {
        if (s.width < 0.25 or s.radius <= 0) return 0;
        const n = std.math.clamp(@ceil(1.2 * s.radius / s.width), 2, 127);
        if (n <= 3) return 0;
        const part = @min(2 * 3.6 * s.width / s.radius, 1);
        return @min(@ceil(n * std.math.pow(f32, part, 1 / (2 - 1 / s.exponent))) + 1, n);
    }

    /// What a shape costs even when none of it shows.
    const shape_cost = 16;
};

/// The most work a frame may be: the window painted over 40 times, counted in pixels of a plain box. An app's page is
/// painted two to six times over. At 4K this is 9 ms of an RTX 3060's time.
pub fn allowed(width: u32, height: u32) u64 {
    return 40 * @max(@as(u64, width) * height, 512 * 512) + Limits.shapes * Gate.shape_cost;
}

const testing = std.testing;

fn plain() Shape {
    return .{ .rect = .{ 10, 10, 50, 20 }, .clip = .{ 0, 0, 200, 100 }, .fill = @splat(255), .kind = 0 };
}

test "sound shapes pass, and each kind of nonsense is refused by name" {
    var g: Gate = .{};
    var into: [2]Shape = undefined;
    _ = try g.pass(&.{ plain(), plain() }, &into, 200, 100);
    try testing.expectEqual(plain(), into[1]);
    try testing.expectError(error.TooMany, g.pass(&.{ plain(), plain(), plain() }, &into, 200, 100));

    const cases = .{
        .{ error.UnknownKind, "kind", @as(u8, 5) },
        .{ error.UnknownKind, "kind", @as(u8, 255) },
        .{ error.OutsideWindow, "clip", [4]i16{ -1, 0, 5, 5 } },
        .{ error.OutsideWindow, "clip", [4]i16{ 0, 0, 201, 5 } },
        .{ error.OutsideWindow, "clip", [4]i16{ 0, 0, 5, 101 } },
        .{ error.OutsideWindow, "clip", [4]i16{ 6, 0, 5, 5 } },
        .{ error.BadNumber, "rect", [4]f32{ std.math.nan(f32), 0, 1, 1 } },
        .{ error.BadNumber, "rect", [4]f32{ 0, -std.math.inf(f32), 1, 1 } },
        .{ error.BadNumber, "rect", [4]f32{ 0, 0, 1e30, 1 } },
        .{ error.BadNumber, "rect", [4]f32{ 0, 0, 1, -1 } },
        .{ error.BadNumber, "radius", @as(f32, -1) },
        .{ error.BadNumber, "exponent", @as(f32, 0) },
        .{ error.BadNumber, "exponent", std.math.nan(f32) },
        .{ error.BadNumber, "width", std.math.inf(f32) },
    };
    inline for (cases) |case| {
        var s = plain();
        @field(s, case[1]) = case[2];
        try testing.expectError(case[0], g.pass(&.{s}, &into, 200, 100));
    }
    // Where from a shadow its box lies may be anything: the shader reads numbers of it, no memory.
    var s = plain();
    s.kind = @backingInt(Kind.shadow);
    for ([_][4]i16{ .{ 5, 5, 4, 9 }, .{ -32768, 5, 32767, -1 } }) |own| {
        s.own = own;
        _ = try g.pass(&.{s}, &into, 200, 100);
    }
}

test "an app reaches only the marks it sent, whatever place it claims" {
    var a: Gate = .{};
    var b: Gate = .{};
    var into: [1]Shape = undefined;
    const at = try a.admit(.{ .mark = 5, .depth = 1, .width = 8, .height = 9 });
    var s = plain();
    s.kind = @backingInt(Kind.letter);
    s.mark = 5;
    // Its own idea of where the letter lies, and how large it is, is dropped.
    s.own = .{ 700, 700, 1, 1 };
    s.rect = .{ 3.4, 4.6, 900, 900 };
    _ = try a.pass(&.{s}, &into, 200, 100);
    try testing.expectEqual([4]i16{ @intCast(at.x), @intCast(at.y), 0, 0 }, into[0].own);
    try testing.expectEqual([4]f32{ 3, 5, 8, 9 }, into[0].rect);
    // One between two rows has a part of one row more, and never more than that.
    s.width = 0.25;
    _ = try a.pass(&.{s}, &into, 200, 100);
    try testing.expectEqual([4]f32{ 3, 5, 8, 10 }, into[0].rect);
    s.width = 1;
    try testing.expectError(error.BadNumber, a.pass(&.{s}, &into, 200, 100));
    s.width = 0;
    // The same number is nothing to another app, and a letter isn't a picture.
    try testing.expectError(error.UnknownMark, b.pass(&.{s}, &into, 200, 100));
    s.kind = @backingInt(Kind.picture);
    try testing.expectError(error.UnknownMark, a.pass(&.{s}, &into, 200, 100));
    s.kind = @backingInt(Kind.letter);
    for ([_]u16{ 6, Limits.marks - 1, Limits.marks, 65535 }) |other| {
        s.mark = other;
        try testing.expectError(error.UnknownMark, a.pass(&.{s}, &into, 200, 100));
    }
    // A mark isn't written over while something may still show it.
    try testing.expectError(error.BadMark, a.admit(.{ .mark = 5, .depth = 1, .width = 8, .height = 9 }));
    for ([_]Mark{
        .{ .mark = Limits.marks, .depth = 1, .width = 1, .height = 1 },
        .{ .mark = 1, .depth = 2, .width = 1, .height = 1 },
        .{ .mark = 1, .depth = 1, .width = 0, .height = 1 },
        .{ .mark = 1, .depth = 1, .width = 1, .height = Limits.atlas + 1 },
        .{ .mark = 1, .depth = 1, .page = 1, .width = 1, .height = 1 },
        .{ .mark = 1, .depth = 4, .page = Limits.pages, .width = 1, .height = 1 },
    }) |m| try testing.expectError(error.BadMark, a.admit(m));
    a.forget();
    s.mark = 5;
    try testing.expectError(error.UnknownMark, a.pass(&.{s}, &into, 200, 100));
}

test "emptying a page takes its pictures, and nothing else" {
    var g: Gate = .{};
    var into: [1]Shape = undefined;
    _ = try g.admit(.{ .mark = 0, .depth = 1, .width = 8, .height = 8 });
    for (1..4) |i| _ = try g.admit(.{ .mark = @intCast(i), .depth = 4, .page = @intCast(i - 1), .width = Limits.atlas, .height = Limits.atlas });
    try testing.expectError(error.Full, g.admit(.{ .mark = 9, .depth = 4, .page = 1, .width = 1, .height = 1 }));
    try g.empty(0b10);
    var s = plain();
    for ([_]Kind{ .letter, .picture, .picture, .picture }, 0..) |kind, i| {
        s.kind = @backingInt(kind);
        s.mark = @intCast(i);
        const got = g.pass(&.{s}, &into, 200, 100);
        if (i == 2) try testing.expectError(error.UnknownMark, got) else {
            _ = try got;
            try testing.expectEqual(@as(i16, @intCast(i -| 1)), into[0].own[2]);
        }
    }
    _ = try g.admit(.{ .mark = 2, .depth = 4, .page = 1, .width = Limits.atlas, .height = Limits.atlas });
    try testing.expectError(error.BadMark, g.empty(1 << Limits.pages));
}

test "a frame that would hold up the card is refused, and a full page isn't" {
    const gpa = testing.allocator;
    const g = try gpa.create(Gate);
    defer gpa.destroy(g);
    g.* = .{};
    const from = try gpa.alloc(Shape, Limits.shapes);
    defer gpa.free(from);
    const into = try gpa.alloc(Shape, Limits.shapes);
    defer gpa.free(into);
    const whole: Shape = .{ .rect = .{ 0, 0, 3840, 2160 }, .clip = .{ 0, 0, 3840, 2160 }, .kind = @backingInt(Kind.shadow), .width = 200, .radius = 40, .own = .{ 9000, 0, 9002, 2 } };
    @memset(from, whole);
    try testing.expectError(error.TooMuchWork, g.pass(from, into, 3840, 2160));
    _ = try g.pass(from[0..8], into, 3840, 2160);
    // As many letters as there can be.
    _ = try g.admit(.{ .mark = 0, .depth = 1, .width = 16, .height = 24 });
    @memset(from, .{ .rect = .{ 5, 5, 0, 0 }, .clip = .{ 0, 0, 1920, 1080 }, .kind = @backingInt(Kind.letter) });
    const work = try g.pass(from, into, 1920, 1080);
    try testing.expect(work < allowed(1920, 1080) / 8);
    // Shapes nobody sees count too, a little.
    @memset(from, .{ .rect = .{ 0, 0, 0, 0 }, .clip = @splat(0), .kind = 0 });
    try testing.expectEqual(Limits.shapes * 16, try g.pass(from, into, 1, 1));
}

test "a shadow is charged for every round of the shader's loop, wherever the pixel is" {
    for ([_]f32{ 1, 1.3, 2, 3.3, 5, 20 }) |e| for ([_]f32{ 3, 18, 52, 200, 1080, 9000, 1 << 19 }) |r| for ([_]f32{ 0.3, 2, 10, 32, 100, 600, 50_000 }) |sigma| for ([_]f32{ 1, 1.01, 1.5, 4 }) |taller| {
        const half = @min(r * taller, 1 << 19);
        const s: Shape = .{ .rect = .{ 0, 0, 2 * half, 2 * half }, .clip = @splat(0), .kind = @backingInt(Kind.shadow), .width = sigma, .radius = r, .exponent = e };
        const n = std.math.clamp(@ceil(1.2 * r / sigma), 2, 127);
        if (n <= 3) {
            try testing.expectEqual(0, Gate.strips(&s));
            continue;
        }
        // As shape.frag has it.
        const bend = 2 - 1 / e;
        const reach = 3.6 * sigma;
        var most: f32 = 0;
        // From the middle to where the shadow ends, and the place where the thinnest strips have just come into reach.
        for (0..802) |i| {
            const at = if (i == 801) @max(half - reach, 0) else (half + 3 * sigma + 1) * @as(f32, @floatFromInt(i)) / 800;
            const near = half - at - reach;
            const far = (if (half + at < r + reach) half + at else half - at) + reach;
            const first = @floor(std.math.pow(f32, std.math.clamp(near / r, 0, 1), 1 / bend) * n);
            const last = @min(@ceil(std.math.pow(f32, std.math.clamp(far / r, 0, 1), 1 / bend) * n), n);
            most = @max(most, last - first);
        }
        try testing.expect(most <= Gate.strips(&s));
        // And not for many more than that, or a sound app would be refused.
        try testing.expect(Gate.strips(&s) <= most + 3);
    };
}

test "a shadow with a corner larger than its box gets the box's" {
    var g: Gate = .{};
    var into: [1]Shape = undefined;
    var s = plain();
    s.kind = @backingInt(Kind.shadow);
    s.width = 2;
    s.radius = shape_mod.far;
    _ = try g.pass(&.{s}, &into, 200, 100);
    try testing.expectEqual(10, into[0].radius);
}

/// What is true of every shape that has passed, whatever it was before: for tests.
pub fn sound(s: *const Shape, w: u32, h: u32) bool {
    if (s.kind > 4) return false;
    for (s.rect ++ [3]f32{ s.radius, s.exponent, s.width }) |v| if (!(@abs(v) <= shape_mod.far)) return false;
    if (s.rect[2] < 0 or s.rect[3] < 0) return false;
    if (s.clip[0] < 0 or s.clip[1] < 0 or s.clip[2] > w or s.clip[3] > h) return false;
    if (!(s.exponent >= 1 and s.exponent <= 20 and s.radius >= 0 and s.width >= 0)) return false;
    if (s.kind < 2 or s.kind == 4) return true;
    const lower: f32 = if (s.width > 0) 1 else 0;
    return s.width < 1 and s.own[0] >= 0 and s.own[1] >= 0 and s.own[2] >= 0 and s.own[2] < @as(i16, if (s.kind == 3) Limits.pages else 1) and @as(f32, @floatFromInt(s.own[0])) + s.rect[2] <= Limits.atlas and
        @as(f32, @floatFromInt(s.own[1])) + s.rect[3] - lower <= Limits.atlas;
}

test "fuzz: the gate" {
    const fuzz = @import("os").fuzz;
    const gpa = testing.allocator;
    var rng: fuzz.Rng = .init(20261224);
    const g = try gpa.create(Gate);
    defer gpa.destroy(g);
    g.* = .{};
    const odd = [_]f32{ std.math.nan(f32), std.math.inf(f32), -std.math.inf(f32), shape_mod.far, -shape_mod.far, shape_mod.far * 1.0001, 1e38, 1e-45, -0.0, 0.5, -1, 20, 20.001 };
    var passed: usize = 0;
    for (0..fuzz.rounds * 20) |_| {
        const w: u32 = @intCast(rng.below(Limits.window + 1));
        const h: u32 = @intCast(rng.below(Limits.window + 1));
        if (rng.chance(30)) {
            var m: Mark = undefined;
            rng.random().bytes(std.mem.asBytes(&m));
            if (rng.chance(80)) m = .{ .mark = @intCast(rng.below(Limits.marks + 3)), .depth = rng.pick(u8, &.{ 0, 1, 2, 4 }), .page = @intCast(rng.below(if (rng.boolean()) 1 else Limits.pages + 2)), .width = @intCast(rng.below(200)), .height = @intCast(rng.below(200)) };
            if (g.admit(m)) |at| {
                try testing.expect(at.x + @as(u32, at.width) <= Limits.atlas and at.y + @as(u32, at.height) <= Limits.atlas);
            } else |err| if (err == error.Full and rng.boolean()) g.forget();
            if (rng.chance(5)) g.empty(@as(u32, 1) << @intCast(rng.below(Limits.pages + 1))) catch {};
        }
        var from: [4]Shape = undefined;
        rng.random().bytes(std.mem.asBytes(&from));
        // Noise alone never gets far: start from something sound and spoil it.
        for (&from) |*s| if (rng.chance(90)) {
            s.* = .{
                .rect = .{ @floatFromInt(rng.below(4000)), @floatFromInt(rng.below(4000)), @floatFromInt(rng.below(4000)), @floatFromInt(rng.below(4000)) },
                .clip = .{ 0, 0, @intCast(@min(w, 32767)), @intCast(@min(h, 32767)) },
                .kind = @intCast(rng.below(5)),
                .mark = @intCast(rng.below(Limits.marks)),
                .radius = 9,
                .width = @floatFromInt(rng.below(40)),
            };
            if (rng.chance(25)) s.rect[rng.below(4)] = rng.pick(f32, &odd);
            if (rng.chance(40)) s.width = rng.random().float(f32);
            if (rng.chance(25)) s.own[rng.below(4)] = rng.edgy(i16);
            if (rng.chance(10)) s.exponent = rng.pick(f32, &odd);
            if (rng.chance(10)) s.radius = rng.pick(f32, &odd);
            if (rng.chance(10)) s.width = rng.pick(f32, &odd);
            if (rng.chance(10)) s.clip[rng.below(4)] = rng.edgy(i16);
        };
        var into: [4]Shape = undefined;
        const work = g.pass(&from, &into, w, h) catch continue;
        try testing.expect(work <= allowed(w, h));
        for (&into) |*s| try testing.expect(sound(s, w, h));
        passed += 1;
    }
    try testing.expect(passed > 0);
}

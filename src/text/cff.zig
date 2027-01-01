//! Outlines of OpenType fonts that keep them the PostScript way: a `CFF ` or `CFF2` table instead of `glyf`. Nearly
//! every Chinese, Japanese and Korean font is one of these, and many others (`.otf`).
//!
//! A glyph is a small program (a "charstring") that moves a pen in lines and cubic curves. Parts that glyphs share
//! are subroutines, for the whole font or for one of its sub-fonts: a font of 65,535 glyphs has several. In a
//! variable font (`CFF2`) numbers are blended from the font's masters while the program runs.
//!
//! Hints are read past and not used: grid.zig fits letters of every kind of font.
//!
//! Like font.zig everything is bounds-checked, and the work for a glyph is bounded: a damaged font loses that glyph.
//! From Adobe's Technical Notes 5176 (CFF) and 5177 (Type 2 charstrings) and the OpenType 1.9.1 chapters `CFF2` and
//! "CFF2 CharString Format". No code is copied from another engine.

const std = @import("std");
const read = @import("bytes.zig");
const variable = @import("variable.zig");

const Error = read.Error;
const byteAt = read.byteAt;
const u16At = read.u16At;
const i16At = read.i16At;
const u32At = read.u32At;

/// The most numbers a program may hold at once: what CFF2 allows. CFF allows 48.
const most_numbers = 513;
/// The most steps of one glyph. The longest in Noto Sans CJK takes some 700.
const most_steps = 20_000;
/// How deep subroutines may call each other, as the specification has it.
const most_calls = 10;
/// The most masters a number is blended from.
const most_masters = 64;

/// Where a glyph's lines and curves go.
pub const Sink = struct {
    to: *anyopaque,
    /// The next contour starts here.
    move: *const fn (*anyopaque, [2]f32) void,
    line: *const fn (*anyopaque, [2]f32) void,
    /// A cubic curve from where the pen is: two control points and its end.
    curve: *const fn (*anyopaque, [2]f32, [2]f32, [2]f32) void,
    close: *const fn (*anyopaque) void,
};

/// A list of byte strings, as CFF keeps glyphs and subroutines.
const Index = struct {
    count: u32 = 0,
    /// Bytes for each offset: 1 to 4.
    size: u8 = 1,
    offsets: usize = 0,

    fn init(d: []const u8, at: usize, two: bool) Error!Index {
        const count: u32 = if (two) try u32At(d, at) else try u16At(d, at);
        const head: usize = if (two) 4 else 2;
        if (count == 0) return .{ .offsets = at + head };
        const size = try byteAt(d, at + head);
        if (size < 1 or size > 4) return error.BadFont;
        const x: Index = .{ .count = count, .size = size, .offsets = at + head + 1 };
        if (x.data() > d.len) return error.BadFont;
        return x;
    }

    /// Where offset 1 points.
    fn data(x: Index) usize {
        return x.offsets + (@as(usize, x.count) + 1) * x.size;
    }

    fn offset(x: Index, d: []const u8, i: u32) Error!usize {
        const at = x.offsets + @as(usize, i) * x.size;
        if (at + x.size > d.len) return error.BadFont;
        const v = std.mem.readVarInt(u32, d[at..][0..x.size], .big);
        if (v == 0) return error.BadFont;
        return x.data() + v - 1;
    }

    /// Where the list ends and the next thing starts.
    fn end(x: Index, d: []const u8) Error!usize {
        return if (x.count == 0) x.offsets else x.offset(d, x.count);
    }

    fn get(x: Index, d: []const u8, i: u32) Error![]const u8 {
        if (i >= x.count) return error.BadFont;
        const from = try x.offset(d, i);
        const to = try x.offset(d, i + 1);
        if (to < from or to > d.len) return error.BadFont;
        return d[from..to];
    }
};

/// The longest "DICT" that is read, in bytes. The longest of 108 real fonts has 86. It is read again for each letter, so a broken font
/// that says it is a hundred megabytes would hold up every one.
const most_said = 1 << 16;

/// Walks a "DICT": numbers, then what they are for.
const Dict = struct {
    d: []const u8,
    at: usize = 0,
    /// The last two whole numbers before the operator: no operator read here takes more.
    a: i32 = 0,
    b: i32 = 0,

    /// The next operator, 12 x as 0x0c00 | x. Null at the end.
    fn next(it: *Dict) Error!?u16 {
        it.a = 0;
        it.b = 0;
        while (it.at < it.d.len) {
            const c = it.d[it.at];
            it.at += 1;
            const v: i32 = switch (c) {
                12 => {
                    it.at += 1;
                    return @as(u16, 0x0c00) | try byteAt(it.d, it.at - 1);
                },
                0...11, 13...24 => return c,
                28 => blk: {
                    it.at += 2;
                    break :blk try i16At(it.d, it.at - 2);
                },
                29 => blk: {
                    it.at += 4;
                    break :blk @bitCast(try u32At(it.d, it.at - 4));
                },
                30 => blk: {
                    // A real number, in half bytes up to 0xf. None that matter here is one.
                    while (true) {
                        const two = try byteAt(it.d, it.at);
                        it.at += 1;
                        if (two & 0xf == 0xf or two >> 4 == 0xf) break;
                    }
                    break :blk 0;
                },
                32...246 => @as(i32, c) - 139,
                247...250 => blk: {
                    it.at += 1;
                    break :blk (@as(i32, c) - 247) * 256 + try byteAt(it.d, it.at - 1) + 108;
                },
                251...254 => blk: {
                    it.at += 1;
                    break :blk -(@as(i32, c) - 251) * 256 - try byteAt(it.d, it.at - 1) - 108;
                },
                else => return error.BadFont,
            };
            it.a = it.b;
            it.b = v;
        }
        return null;
    }
};

/// What the glyphs of a sub-font share.
const Private = struct {
    subrs: Index = .{},
    /// Which masters its numbers are blended from, unless a glyph says otherwise.
    masters: u16 = 0,
};

/// A font's `CFF ` or `CFF2` table: where its parts are.
pub const Cff = struct {
    /// Where the table starts, and offsets in it count from.
    at: usize,
    two: bool,
    glyphs: Index,
    global: Index,
    /// The sub-fonts, and which glyph is in which. A font without has one, `private`.
    fonts: Index = .{},
    select: usize = 0,
    private: Private = .{},
    /// CFF2's item variation store. 0: nothing varies.
    store: usize = 0,

    /// Reads the table that starts at `at`.
    pub fn init(d: []const u8, at: usize, two: bool) Error!Cff {
        if (try byteAt(d, at) != @as(u8, if (two) 2 else 1)) return error.BadFont;
        var c: Cff = .{ .at = at, .two = two, .glyphs = undefined, .global = undefined };
        const head = at + try byteAt(d, at + 2);
        const top = if (two) blk: {
            const len = try u16At(d, at + 3);
            if (head + len > d.len) return error.BadFont;
            c.global = try .init(d, head + len, true);
            break :blk d[head..][0..len];
        } else blk: {
            const names: Index = try .init(d, head, false);
            const tops: Index = try .init(d, try names.end(d), false);
            const strings: Index = try .init(d, try tops.end(d), false);
            c.global = try .init(d, try strings.end(d), false);
            break :blk try tops.get(d, 0);
        };
        var glyphs: ?usize = null;
        if (top.len > most_said) return error.BadFont;
        var own: [2]i32 = .{ 0, 0 };
        var it: Dict = .{ .d = top };
        while (try it.next()) |op| switch (op) {
            17 => glyphs = try c.place(d, it.b),
            18 => own = .{ it.a, it.b },
            24 => c.store = try c.place(d, it.b) + 2,
            0x0c06 => if (it.b != 2) return error.BadFont,
            0x0c24 => c.fonts = try .init(d, try c.place(d, it.b), two),
            0x0c25 => c.select = try c.place(d, it.b),
            else => {},
        };
        c.private = try c.privateAt(d, own[0], own[1]);
        c.glyphs = try .init(d, glyphs orelse return error.BadFont, two);
        return c;
    }

    fn place(c: *const Cff, d: []const u8, offset: i32) Error!usize {
        const at = c.at + (std.math.cast(usize, offset) orelse return error.BadFont);
        return if (offset > 0 and at < d.len) at else error.BadFont;
    }

    fn privateAt(c: *const Cff, d: []const u8, size: i32, offset: i32) Error!Private {
        if (size == 0) return .{};
        const at = try c.place(d, offset);
        const len = std.math.cast(usize, size) orelse return error.BadFont;
        if (len > @min(d.len - at, most_said)) return error.BadFont;
        var p: Private = .{};
        var it: Dict = .{ .d = d[at..][0..len] };
        while (try it.next()) |op| switch (op) {
            // Counted from the sub-font's own numbers.
            19 => p.subrs = try .init(d, at + (std.math.cast(usize, it.b) orelse return error.BadFont), c.two),
            22 => p.masters = std.math.cast(u16, it.b) orelse return error.BadFont,
            else => {},
        };
        return p;
    }

    /// The sub-font of a glyph.
    fn fontOf(c: *const Cff, d: []const u8, glyph: u16) Error!u16 {
        const at = c.select;
        if (at == 0) return 0;
        const format = try byteAt(d, at);
        if (format == 0) return try byteAt(d, at + 1 + glyph);
        // Ranges in order, each with its first glyph and its sub-font.
        const wide = format == 4;
        if (!wide and format != 3) return error.BadFont;
        const count: usize = if (wide) try u32At(d, at + 1) else try u16At(d, at + 1);
        const from = at + 1 + @as(usize, if (wide) 4 else 2);
        const size: usize = if (wide) 6 else 3;
        if (count == 0 or count > (d.len -| from) / size) return error.BadFont;
        var lo: usize = 0;
        var hi = count;
        while (hi - lo > 1) {
            const mid = lo + (hi - lo) / 2;
            const first: u32 = if (wide) try u32At(d, from + mid * size) else try u16At(d, from + mid * size);
            if (first <= glyph) lo = mid else hi = mid;
        }
        const at_font = from + lo * size;
        return if (wide) try u16At(d, at_font + 4) else try byteAt(d, at_font + 2);
    }

    /// Feeds a glyph's outline to `sink`, in font units, as the instance `v` has it.
    pub noinline fn outline(c: *const Cff, d: []const u8, v: ?*const variable.Variation, glyph: u16, sink: Sink) Error!void {
        const private = if (c.fonts.count == 0) c.private else blk: {
            var it: Dict = .{ .d = try c.fonts.get(d, try c.fontOf(d, glyph)) };
            if (it.d.len > most_said) return error.BadFont;
            while (try it.next()) |op| if (op == 18) break :blk try c.privateAt(d, it.a, it.b);
            break :blk Private{};
        };
        var run: Run = .{ .d = d, .c = c, .v = v, .sink = sink, .subrs = private.subrs, .masters = private.masters };
        try run.do(try c.glyphs.get(d, glyph), 0);
        run.close();
    }
};

/// A glyph's program under way.
const Run = struct {
    d: []const u8,
    c: *const Cff,
    v: ?*const variable.Variation,
    sink: Sink,
    subrs: Index,
    masters: u16,
    /// How strongly each master counts here, once a number has been blended.
    scalars: [most_masters]f32 = undefined,
    scalar_count: ?usize = null,
    n: usize = 0,
    numbers: [most_numbers]f32 = undefined,
    pen: [2]f32 = .{ 0, 0 },
    open: bool = false,
    done: bool = false,
    /// The first step that clears the numbers may have the glyph's width before its own.
    width: bool = true,
    hints: usize = 0,
    steps: usize = 0,

    fn put(r: *Run, v: f32) Error!void {
        if (r.n == most_numbers) return error.BadFont;
        r.numbers[r.n] = v;
        r.n += 1;
    }

    fn pop(r: *Run) Error!f32 {
        if (r.n == 0) return error.BadFont;
        r.n -= 1;
        return r.numbers[r.n];
    }

    fn popCount(r: *Run) Error!usize {
        const v = try r.pop();
        if (!(v >= 0 and v <= 65535)) return error.BadFont;
        return @intFromFloat(v);
    }

    /// The numbers of a step that takes `want` of them, or of one that takes any even count: without the width.
    fn args(r: *Run, want: enum { none, one, two, even }) []const f32 {
        const all = r.numbers[0..r.n];
        r.n = 0;
        if (r.c.two or !r.width) return all;
        r.width = false;
        const extra = switch (want) {
            .none => all.len == 1 or all.len == 5,
            .one => all.len > 1,
            .two => all.len > 2,
            .even => all.len & 1 != 0,
        };
        return all[@intFromBool(extra)..];
    }

    fn close(r: *Run) void {
        if (r.open) r.sink.close(r.sink.to);
        r.open = false;
    }

    fn move(r: *Run, dx: f32, dy: f32) void {
        r.close();
        r.pen = .{ r.pen[0] + dx, r.pen[1] + dy };
        r.sink.move(r.sink.to, r.pen);
        r.open = true;
    }

    fn start(r: *Run) void {
        if (!r.open) r.move(0, 0);
    }

    fn line(r: *Run, dx: f32, dy: f32) void {
        r.start();
        r.pen = .{ r.pen[0] + dx, r.pen[1] + dy };
        r.sink.line(r.sink.to, r.pen);
    }

    fn curve(r: *Run, xa: f32, ya: f32, xb: f32, yb: f32, xc: f32, yc: f32) void {
        r.start();
        const a: [2]f32 = .{ r.pen[0] + xa, r.pen[1] + ya };
        const b: [2]f32 = .{ a[0] + xb, a[1] + yb };
        r.pen = .{ b[0] + xc, b[1] + yc };
        r.sink.curve(r.sink.to, a, b, r.pen);
    }

    /// Curves of six numbers each.
    fn curves(r: *Run, v: []const f32) void {
        var i: usize = 0;
        while (i + 6 <= v.len) : (i += 6) r.curve(v[i], v[i + 1], v[i + 2], v[i + 3], v[i + 4], v[i + 5]);
    }

    fn lines(r: *Run, v: []const f32) void {
        var i: usize = 0;
        while (i + 2 <= v.len) : (i += 2) r.line(v[i], v[i + 1]);
    }

    fn do(r: *Run, code: []const u8, depth: u8) Error!void {
        if (depth > most_calls) return error.BadFont;
        var at: usize = 0;
        while (at < code.len and !r.done) {
            r.steps += 1;
            if (r.steps > most_steps) return error.BadFont;
            const op = code[at];
            at += 1;
            switch (op) {
                28 => {
                    try r.put(@floatFromInt(try i16At(code, at)));
                    at += 2;
                },
                32...246 => try r.put(@floatFromInt(@as(i32, op) - 139)),
                247...250 => {
                    try r.put(@floatFromInt((@as(i32, op) - 247) * 256 + try byteAt(code, at) + 108));
                    at += 1;
                },
                251...254 => {
                    try r.put(@floatFromInt(-(@as(i32, op) - 251) * 256 - try byteAt(code, at) - 108));
                    at += 1;
                },
                255 => {
                    try r.put(@floatCast(try read.fixedAt(code, at)));
                    at += 4;
                },
                // Hints: only how many there are matters, for the masks.
                1, 3, 18, 23 => r.hints += r.args(.even).len / 2,
                19, 20 => {
                    r.hints += r.args(.even).len / 2;
                    at += (r.hints + 7) / 8;
                },
                21 => {
                    const v = r.args(.two);
                    if (v.len < 2) return error.BadFont;
                    r.move(v[0], v[1]);
                },
                4, 22 => {
                    const v = r.args(.one);
                    if (v.len < 1) return error.BadFont;
                    if (op == 22) r.move(v[0], 0) else r.move(0, v[0]);
                },
                5 => r.lines(r.args(.none)),
                6, 7 => for (r.args(.none), 0..) |v, i| {
                    if ((i & 1 == 0) == (op == 6)) r.line(v, 0) else r.line(0, v);
                },
                8 => r.curves(r.args(.none)),
                24 => {
                    const v = r.args(.none);
                    if (v.len < 2) return error.BadFont;
                    r.curves(v[0 .. v.len - 2]);
                    r.line(v[v.len - 2], v[v.len - 1]);
                },
                25 => {
                    const v = r.args(.none);
                    if (v.len < 6) return error.BadFont;
                    r.lines(v[0 .. v.len - 6]);
                    r.curves(v[v.len - 6 ..]);
                },
                // Curves that start and end upright, or level.
                26, 27 => {
                    var v = r.args(.none);
                    var side: f32 = 0;
                    if (v.len & 1 != 0) {
                        side = v[0];
                        v = v[1..];
                    }
                    while (v.len >= 4) : (v = v[4..]) {
                        if (op == 26) r.curve(side, v[0], v[1], v[2], 0, v[3]) else r.curve(v[0], side, v[1], v[2], v[3], 0);
                        side = 0;
                    }
                },
                // Curves that start one way and end the other, in turn.
                30, 31 => {
                    var v = r.args(.none);
                    var level = op == 31;
                    while (v.len >= 4) : (v = v[4..]) {
                        const last = if (v.len == 5) v[4] else 0;
                        if (level) r.curve(v[0], 0, v[1], v[2], last, v[3]) else r.curve(0, v[0], v[1], v[2], v[3], last);
                        level = !level;
                    }
                },
                10, 29 => {
                    const x = if (op == 10) r.subrs else r.c.global;
                    const bias: f32 = if (x.count < 1240) 107 else if (x.count < 33900) 1131 else 32768;
                    const i = try r.pop() + bias;
                    if (!(i >= 0 and i < 4_000_000)) return error.BadFont;
                    try r.do(try x.get(r.d, @intFromFloat(i)), depth + 1);
                },
                11 => return,
                14 => {
                    // With four numbers, two other glyphs put together: a way older than CFF, and long deprecated.
                    if (r.args(.none).len >= 4) return error.BadFont;
                    r.done = true;
                },
                15 => {
                    if (!r.c.two) return error.BadFont;
                    r.masters = @intCast(try r.popCount());
                    r.scalar_count = null;
                },
                16 => try r.blend(),
                12 => {
                    const more = try byteAt(code, at);
                    at += 1;
                    try r.flex(more);
                },
                else => return error.BadFont,
            }
        }
    }

    /// Two curves that a renderer without room for them would draw as one line.
    fn flex(r: *Run, op: u8) Error!void {
        const v = r.args(.none);
        const need: usize = switch (op) {
            34 => 7,
            35 => 12,
            36 => 9,
            37 => 11,
            // Arithmetic. No font looked at has any, and CFF2 dropped it.
            else => return error.BadFont,
        };
        if (v.len < need) return error.BadFont;
        switch (op) {
            34 => {
                r.curve(v[0], 0, v[1], v[2], v[3], 0);
                r.curve(v[4], 0, v[5], -v[2], v[6], 0);
            },
            35 => r.curves(v[0..12]),
            36 => {
                r.curve(v[0], v[1], v[2], v[3], v[4], 0);
                r.curve(v[5], 0, v[6], v[7], v[8], -(v[1] + v[3] + v[7]));
            },
            else => {
                const dx = v[0] + v[2] + v[4] + v[6] + v[8];
                const dy = v[1] + v[3] + v[5] + v[7] + v[9];
                r.curves(v[0..6]);
                if (@abs(dx) > @abs(dy)) r.curve(v[6], v[7], v[8], v[9], v[10], -dy) else r.curve(v[6], v[7], v[8], v[9], -dx, v[10]);
            },
        }
    }

    /// `n` numbers, then how far each master moves each of them, then `n`: leaves the `n`, moved.
    fn blend(r: *Run) Error!void {
        if (!r.c.two or r.c.store == 0) return error.BadFont;
        const count = r.scalar_count orelse blk: {
            const k = try variable.masters(r.d, r.c.store, r.masters, r.v, &r.scalars);
            r.scalar_count = k;
            break :blk k;
        };
        const n = try r.popCount();
        if (r.n < n * (count + 1)) return error.BadFont;
        const base = r.n - n * (count + 1);
        const moves = r.numbers[base + n .. r.n];
        for (r.numbers[base..][0..n], 0..) |*v, i| {
            for (moves[i * count ..][0..count], r.scalars[0..count]) |by, s| v.* += by * s;
        }
        r.n = base + n;
    }
};

/// How many quadratic curves draw a cubic one without anyone seeing it, and what they are: `to` gets
/// `quadTo(cx, cy, x, y)` for each. A two-thousandth of an em off at most.
pub fn quads(from: [2]f32, a: [2]f32, b: [2]f32, end: [2]f32, em: f32, to: anytype) void {
    // The one cubic part of it: how far it is from any quadratic curve, but for a factor.
    const x = end[0] - 3 * b[0] + 3 * a[0] - from[0];
    const y = end[1] - 3 * b[1] + 3 * a[1] - from[1];
    const off = @sqrt(x * x + y * y) * (@sqrt(3.0) / 36.0);
    // In n parts it is n³ times nearer.
    var n: usize = 1;
    while (n < 8 and off > em * 0.0005 * @as(f32, @floatFromInt(n * n * n))) n += 1;
    const step = 1 / @as(f32, @floatFromInt(n));
    var p = from;
    var slope: [2]f32 = .{ a[0] - from[0], a[1] - from[1] };
    for (1..n + 1) |i| {
        const t = @as(f32, @floatFromInt(i)) * step;
        const q = if (i == n) end else point(from, a, b, end, t);
        const s = slopeAt(from, a, b, end, t);
        // The part's own control points are a third of its slopes from its ends; the curve's is between theirs.
        const k = step * 0.75;
        to.quadTo((p[0] + q[0]) / 2 + (slope[0] - s[0]) * k, (p[1] + q[1]) / 2 + (slope[1] - s[1]) * k, q[0], q[1]);
        p = q;
        slope = s;
    }
}

fn point(p: [2]f32, a: [2]f32, b: [2]f32, q: [2]f32, t: f32) [2]f32 {
    const u = 1 - t;
    var out: [2]f32 = undefined;
    for (&out, p, a, b, q) |*o, pv, av, bv, qv| o.* = u * u * u * pv + 3 * u * u * t * av + 3 * u * t * t * bv + t * t * t * qv;
    return out;
}

/// A third of the slope at `t`.
fn slopeAt(p: [2]f32, a: [2]f32, b: [2]f32, q: [2]f32, t: f32) [2]f32 {
    const u = 1 - t;
    var out: [2]f32 = undefined;
    for (&out, p, a, b, q) |*o, pv, av, bv, qv| o.* = u * u * (av - pv) + 2 * u * t * (bv - av) + t * t * (qv - bv);
    return out;
}

test "a font that says more about itself than any other does is refused, and isn't read again for each letter" {
    const gpa = std.testing.allocator;
    for ([_]struct { u32, bool }{ .{ 200, true }, .{ most_said, true }, .{ most_said + 1, false }, .{ 1 << 20, false } }) |case| {
        const long, const good = case;
        var d: std.ArrayList(u8) = .empty;
        defer d.deinit(gpa);
        // Nothing but where the glyphs are, none, and what they share: `long` bytes, all of them the number 0.
        const top = 11;
        const head = [_]u8{ 1, 0, 4, 1, 0, 0, 0, 1, 1, 1, 1 + top };
        const shared = head.len + top + 4;
        try d.appendSlice(gpa, &head);
        try d.appendSlice(gpa, &.{ 139 + head.len + top, 17, 29 });
        try d.appendSlice(gpa, &std.mem.toBytes(std.mem.nativeToBig(u32, long)));
        try d.appendSlice(gpa, &.{ 139 + shared, 18, 139, 15 });
        try d.appendSlice(gpa, &@as([4]u8, @splat(0)));
        try d.appendNTimes(gpa, 139, long);
        if (good) _ = try Cff.init(d.items, 0, false) else try std.testing.expectError(error.BadFont, Cff.init(d.items, 0, false));
    }
}

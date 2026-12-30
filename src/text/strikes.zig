//! Colour glyphs kept as small PNG files, all of one size: the `CBLC` table, which says where each is, and
//! `CBDT`, which has them. Arch, Debian and Ubuntu install Noto Color Emoji in this form, 136 pixels wide.
//!
//! Such a font has no outlines, so it is no font for letters. A picture is made smaller by averaging what
//! each pixel covers, and larger by going evenly from one of its pixels to the next: past its own size it
//! gets soft.

const std = @import("std");
const draw = @import("draw");
const read = @import("bytes.zig");
const colr = @import("colr.zig");

const Error = read.Error;
const byteAt = read.byteAt;
const u16At = read.u16At;
const u32At = read.u32At;
const Rgba = @Vector(4, f32);

/// The most pixels a side of a font's picture may have. Noto's have 136.
const most_side = 512;

/// The small pictures of a font, by glyph.
pub const Strikes = struct {
    data: []const u8,
    cblc: usize,
    cbdt: usize,
    /// The list of tables of the largest size there is, and how many.
    list: usize,
    count: u32,
    /// How many of a picture's pixels an em has.
    ppem: f32,

    /// Finds the tables. `error.BadFont` when the font has no colour pictures this can draw.
    pub fn init(data: []const u8) Error!Strikes {
        const cblc = try read.table(data, "CBLC");
        const cbdt = try read.table(data, "CBDT");
        var best: ?Strikes = null;
        for (0..@min(try u32At(data, cblc + 4), 64)) |i| {
            const at = cblc + 8 + i * 48;
            const ppem: f32 = @floatFromInt(try byteAt(data, at + 45));
            // 32: colours.
            if (try byteAt(data, at + 46) != 32 or ppem == 0) continue;
            if (best != null and best.?.ppem >= ppem) continue;
            const list = cblc + try u32At(data, at);
            const count = try u32At(data, at + 8);
            if (count > (data.len -| list) / 8) return error.BadFont;
            best = .{ .data = data, .cblc = cblc, .cbdt = cbdt, .list = list, .count = count, .ppem = ppem };
        }
        return best orelse error.BadFont;
    }

    /// One picture: how large, where from the glyph's origin its top left corner is, right of it and above
    /// it, all in its own pixels, and its PNG.
    const One = struct { w: u8, h: u8, left: i8, up: i8, png: []const u8 };

    fn find(s: *const Strikes, glyph: u16) Error!One {
        const d = s.data;
        // Noto has three, and none has many.
        for (0..@min(s.count, 4096)) |i| {
            const at = s.list + i * 8;
            const first = try u16At(d, at);
            if (glyph < first or glyph > try u16At(d, at + 2)) continue;
            return s.within(s.list + try u32At(d, at + 4), glyph, glyph - first) catch |err| {
                // Tables may overlap, and one of them may leave some out.
                if (i + 1 == s.count) return err;
                continue;
            };
        }
        return error.BadFont;
    }

    /// The picture of `glyph`, the `n`th of the table at `sub`.
    fn within(s: *const Strikes, sub: usize, glyph: u16, n: usize) Error!One {
        const d = s.data;
        const image = try u16At(d, sub + 2);
        const images = std.math.add(usize, s.cbdt, try u32At(d, sub + 4)) catch return error.BadFont;
        const head = sub + 8;
        var measures: ?usize = null;
        const from, const to = switch (try u16At(d, sub)) {
            1 => .{ try u32At(d, head + n * 4), try u32At(d, head + n * 4 + 4) },
            3 => .{ try u16At(d, head + n * 2), try u16At(d, head + n * 2 + 2) },
            // All of one size.
            2, 5 => |format| range: {
                const size = try u32At(d, head);
                measures = head + 4;
                const k = if (format == 2) n else try s.sorted(head + 16, 2, try u32At(d, head + 12), glyph);
                const start = std.math.mul(u32, size, @intCast(k)) catch return error.BadFont;
                break :range .{ start, std.math.add(u32, start, size) catch return error.BadFont };
            },
            4 => pair: {
                const k = head + 4 + 4 * try s.sorted(head + 4, 4, try u32At(d, head), glyph);
                break :pair .{ try u16At(d, k + 2), try u16At(d, k + 6) };
            },
            else => return error.BadFont,
        };
        // Nothing between: it has no picture.
        if (to <= from) return error.BadFont;
        const at = images + from;
        const skip: usize = switch (image) {
            17 => 5,
            18 => 8,
            19 => 0,
            else => return error.BadFont,
        };
        const m = if (skip > 0) at else measures orelse return error.BadFont;
        const len = try u32At(d, at + skip);
        const start = at + skip + 4;
        if (start > d.len or len > d.len - start) return error.BadFont;
        const one: One = .{
            .h = try byteAt(d, m),
            .w = try byteAt(d, m + 1),
            .left = @bitCast(try byteAt(d, m + 2)),
            .up = @bitCast(try byteAt(d, m + 3)),
            .png = d[start..][0..len],
        };
        return if (one.w == 0 or one.h == 0) error.BadFont else one;
    }

    /// Which of `count` records of `size` bytes from `at` on begins with `glyph`. They are sorted by it.
    fn sorted(s: *const Strikes, at: usize, size: usize, count: u32, glyph: u16) Error!usize {
        var lo: usize = 0;
        var hi: usize = @min(count, 65536);
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            const g = try u16At(s.data, at + mid * size);
            if (g == glyph) return mid;
            if (glyph < g) hi = mid else lo = mid + 1;
        }
        return error.BadFont;
    }

    /// Whether the font has a picture for `glyph`.
    pub fn has(s: *const Strikes, glyph: u16) bool {
        _ = s.find(glyph) catch return false;
        return true;
    }

    /// Where the picture is, in units of which an em has `units`.
    pub fn box(s: *const Strikes, glyph: u16, units: f32) ?colr.Box {
        const o = s.find(glyph) catch return null;
        const k = units / s.ppem;
        const left: f32 = @floatFromInt(o.left);
        const up: f32 = @floatFromInt(o.up);
        return .{ .x0 = left * k, .y0 = (up - @as(f32, @floatFromInt(o.h))) * k, .x1 = (left + @as(f32, @floatFromInt(o.w))) * k, .y1 = up * k };
    }

    /// Paints `glyph` as `colr.Colr.paint` does. An em of the job has `units`.
    pub fn paint(s: *const Strikes, gpa: std.mem.Allocator, glyph: u16, units: f32, job: *colr.Colr.Job, out: []u32) (Error || error{OutOfMemory})!void {
        const o = try s.find(glyph);
        std.debug.assert(out.len == @as(usize, job.w) * job.h);
        if (out.len == 0) return;
        var picture = draw.png.decodeUpTo(gpa, o.png, most_side) catch |err| return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            else => error.BadFont,
        };
        defer picture.deinit(gpa);
        const w: usize = picture.width;
        const h: usize = picture.height;
        // How many of its pixels one of ours covers.
        const per = s.ppem / (units * job.scale);
        const across: Axis = .{ .from = @as(f32, @floatFromInt(job.left)) * per - @as(f32, @floatFromInt(o.left)), .per = per, .len = w };
        const down: Axis = .{ .from = @as(f32, @floatFromInt(job.top)) * per + @as(f32, @floatFromInt(o.up)), .per = per, .len = h };

        // First each of its rows as wide as ours are, then those together.
        const rows = try gpa.alloc(Rgba, @as(usize, job.w) * h);
        defer gpa.free(rows);
        for (0..h) |y| for (0..job.w) |x| {
            var sum: Rgba = @splat(0);
            var it = across.over(x);
            while (it.next()) |part| {
                const px: Rgba = @floatFromInt(@as(@Vector(4, u8), picture.rgba[(y * w + part.at) * 4 ..][0..4].*));
                // The clear ones have colours too, and those are not to be seen.
                const a = px[3] / 255;
                sum += px * Rgba{ a, a, a, 1 } * @as(Rgba, @splat(part.much));
            }
            rows[y * job.w + x] = sum;
        };
        for (0..job.h) |y| for (0..job.w) |x| {
            var sum: Rgba = @splat(0);
            var it = down.over(y);
            while (it.next()) |part| sum += rows[part.at * job.w + x] * @as(Rgba, @splat(part.much));
            const v: @Vector(4, u32) = @intFromFloat(@max(@min(sum, @as(Rgba, @splat(255))), @as(Rgba, @splat(0))) + @as(Rgba, @splat(0.5)));
            out[y * job.w + x] = v[3] << 24 | @min(v[0], v[3]) << 16 | @min(v[1], v[3]) << 8 | @min(v[2], v[3]);
        };
    }
};

/// How our pixels lie over a picture's, along one side.
const Axis = struct {
    /// Where our first begins, in the picture's pixels, and how many of them each is wide.
    from: f32,
    per: f32,
    len: usize,

    const Part = struct { at: usize, much: f32 };

    /// The picture's pixels that our `i`th is made of.
    fn over(a: *const Axis, i: usize) Over {
        const middle = a.from + (@as(f32, @floatFromInt(i)) + 0.5) * a.per;
        // Never less than one wide: that is going evenly from one to the next when it is made larger.
        const half = @max(a.per, 1) / 2;
        const start = middle - half;
        const len: f32 = @floatFromInt(a.len);
        return .{
            .start = start,
            .end = middle + half,
            .at = @intFromFloat(std.math.clamp(@floor(start), 0, len)),
            .last = @intFromFloat(std.math.clamp(@ceil(middle + half), 0, len)),
        };
    }

    const Over = struct {
        start: f32,
        end: f32,
        at: usize,
        last: usize,

        fn next(o: *Over) ?Part {
            while (o.at < o.last) {
                const x: f32 = @floatFromInt(o.at);
                const much = (@min(o.end, x + 1) - @max(o.start, x)) / (o.end - o.start);
                defer o.at += 1;
                if (much > 0) return .{ .at = o.at, .much = much };
            }
            return null;
        }
    };
};

test "made smaller or larger, all of a picture counts, and each of its pixels alike" {
    for ([_]f32{ 0.25, 0.8, 1, 1.7, 6.8 }) |per| {
        const a: Axis = .{ .from = 0, .per = per, .len = 136 };
        var got: [136]f32 = @splat(0);
        const ours: usize = @intFromFloat(@ceil(136 / per));
        for (0..ours) |i| {
            var sum: f32 = 0;
            var it = a.over(i);
            while (it.next()) |p| {
                sum += p.much;
                got[p.at] += p.much;
            }
            if (i > 4 and i + 5 < ours) try std.testing.expectApproxEqAbs(1, sum, 1e-3);
        }
        for (got[8..128]) |g| try std.testing.expectApproxEqAbs(1 / per, g, 0.26);
    }
}

test "a glyph with a picture far too large is refused before there is room for it" {
    const gpa = std.testing.allocator;
    const side = most_side * 4;
    const px = try gpa.alloc(u8, side * 4);
    defer gpa.free(px);
    @memset(px, 0);
    const png = try draw.png.encode(gpa, side, 1, px);
    defer gpa.free(png);
    // Glyph 0 alone: the list, its table (format 1, pictures of format 17), and the picture behind its measures.
    var data: std.ArrayList(u8) = .empty;
    defer data.deinit(gpa);
    try data.appendSlice(gpa, &.{ 0, 0, 0, 0, 0, 0, 0, 8, 0, 1, 0, 17, 0, 0, 0, 24, 0, 0, 0, 0, 0, 0, 0, 1, 1, 1, 0, 0, 0 });
    var len: [4]u8 = undefined;
    std.mem.writeInt(u32, &len, @intCast(png.len), .big);
    try data.appendSlice(gpa, &len);
    try data.appendSlice(gpa, png);
    const s: Strikes = .{ .data = data.items, .cblc = 0, .cbdt = 0, .list = 0, .count = 1, .ppem = 136 };
    var out: [4]u32 = undefined;
    var job: colr.Colr.Job = .{ .scale = 1, .left = 0, .top = 0, .w = 2, .h = 2 };
    try std.testing.expect(s.has(0));
    try std.testing.expectError(error.BadFont, s.paint(std.testing.failing_allocator, 0, 1, &job, &out));
}

//! PNG: a small encoder and decoder for 8-bit RGBA pictures, for what the canvas drew: a file to keep or
//! to look at, and the golden pictures of the tests. Not a general PNG reader.
//!
//! Started from tape's `gui/png.zig` (chunks, CRC, IHDR), which wrote stored (uncompressed) deflate
//! blocks. This one compresses with std's flate and filters each row the way libpng's heuristic
//! does, so a golden of a UI is kilobytes, not hundreds of them.

const std = @import("std");
const flate = std.compress.flate;
const canvas_mod = @import("canvas.zig");
const color_mod = @import("color.zig");

/// What can go wrong reading a PNG.
pub const DecodeError = error{ NotPng, Unsupported, Corrupt, OutOfMemory };

const signature = "\x89PNG\r\n\x1a\n";

/// A decoded picture: straight-alpha RGBA bytes, top row first.
pub const Picture = struct {
    width: u32,
    height: u32,
    rgba: []u8,

    /// Frees the pixels.
    pub fn deinit(p: *Picture, gpa: std.mem.Allocator) void {
        gpa.free(p.rgba);
        p.* = undefined;
    }
};

/// What `c` shows, as the bytes of a PNG file. The caller owns them.
pub fn of(gpa: std.mem.Allocator, c: *const canvas_mod.Canvas) error{OutOfMemory}![]u8 {
    const rgba = try toRgba(gpa, c);
    defer gpa.free(rgba);
    return encode(gpa, @intCast(c.width), @intCast(c.height), rgba);
}

/// The canvas's pixels as straight RGBA bytes, top row first. The caller owns the result.
pub fn toRgba(gpa: std.mem.Allocator, c: *const canvas_mod.Canvas) error{OutOfMemory}![]u8 {
    const out = try gpa.alloc(u8, c.width * c.height * 4);
    for (0..c.height) |y| for (0..c.width) |x| {
        const v = c.pixels[y * c.stride + x];
        const o = out[(y * c.width + x) * 4 ..][0..4];
        if (c.format == .xrgb8888) {
            o.* = .{ @truncate(v >> 16), @truncate(v >> 8), @truncate(v), 255 };
            continue;
        }
        const p = color_mod.Premul.fromPixel(v);
        o.* = .{ unpremultiply(p.r, p.a), unpremultiply(p.g, p.a), unpremultiply(p.b, p.a), p.a };
    };
    return out;
}

fn unpremultiply(v: u8, a: u8) u8 {
    if (a == 0) return 0;
    return @intCast(@min(255, (@as(u32, v) * 255 + a / 2) / a));
}

/// Encodes `w` × `h` straight-alpha RGBA bytes (top row first) as a PNG. The caller owns the result.
pub fn encode(gpa: std.mem.Allocator, w: u32, h: u32, rgba: []const u8) error{OutOfMemory}![]u8 {
    std.debug.assert(rgba.len >= @as(usize, w) * h * 4);
    const row_len = @as(usize, w) * 4;

    var z: std.Io.Writer.Allocating = try .initCapacity(gpa, 4096);
    defer z.deinit();
    const window = try gpa.alloc(u8, flate.max_window_len);
    defer gpa.free(window);
    const filtered = try gpa.alloc(u8, (row_len + 1) * 5);
    defer gpa.free(filtered);
    {
        var c = flate.Compress.init(&z.writer, window, .zlib, .best) catch return error.OutOfMemory;
        var prev: []const u8 = &.{};
        for (0..h) |y| {
            const cur = rgba[y * row_len ..][0..row_len];
            c.writer.writeAll(bestFilter(cur, prev, filtered, row_len + 1)) catch return error.OutOfMemory;
            prev = cur;
        }
        c.finish() catch return error.OutOfMemory;
    }

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    try out.appendSlice(gpa, signature);
    var ihdr: [13]u8 = undefined;
    std.mem.writeInt(u32, ihdr[0..4], w, .big);
    std.mem.writeInt(u32, ihdr[4..8], h, .big);
    ihdr[8] = 8; // bits per channel
    ihdr[9] = 6; // RGBA
    ihdr[10] = 0; // deflate
    ihdr[11] = 0; // adaptive filtering
    ihdr[12] = 0; // not interlaced
    try chunk(gpa, &out, "IHDR", &ihdr);
    try chunk(gpa, &out, "IDAT", z.written());
    try chunk(gpa, &out, "IEND", "");
    return out.toOwnedSlice(gpa);
}

/// Filters one row all five ways and returns the one whose bytes, read as signed, sum smallest
/// (libpng's "minimum sum of absolute differences"). `scratch` holds five filtered rows.
fn bestFilter(cur: []const u8, prev: []const u8, scratch: []u8, stride: usize) []const u8 {
    var best: usize = 0;
    var best_sum: u64 = std.math.maxInt(u64);
    for (0..5) |kind| {
        const out = scratch[kind * stride ..][0..stride];
        out[0] = @intCast(kind);
        var sum: u64 = 0;
        for (cur, 0..) |x, i| {
            const a: u8 = if (i >= 4) cur[i - 4] else 0;
            const b: u8 = if (prev.len > 0) prev[i] else 0;
            const c: u8 = if (i >= 4 and prev.len > 0) prev[i - 4] else 0;
            const v = x -% predict(@intCast(kind), a, b, c);
            out[i + 1] = v;
            sum += @abs(@as(i8, @bitCast(v)));
        }
        if (sum < best_sum) {
            best = kind;
            best_sum = sum;
        }
    }
    return scratch[best * stride ..][0..stride];
}

/// Undoes a row's filter where it is. False when there is no such filter.
fn unfilter(kind: u8, cur: []u8, above: []const u8, channels: usize) bool {
    switch (kind) {
        0 => {},
        // The only one that needs nothing from its own row: many bytes at a time.
        2 => {
            const Bytes = @Vector(16, u8);
            var i: usize = 0;
            while (i + 16 <= cur.len) : (i += 16) cur[i..][0..16].* = @as(Bytes, cur[i..][0..16].*) +% @as(Bytes, above[i..][0..16].*);
            for (cur[i..], above[i..]) |*v, b| v.* +%= b;
        },
        inline 1, 3, 4 => |one| for (cur, above, 0..) |*v, b, i| {
            const a: u8 = if (i >= channels) cur[i - channels] else 0;
            const c: u8 = if (i >= channels) above[i - channels] else 0;
            v.* +%= predict(one, a, b, c);
        },
        else => return false,
    }
    return true;
}

fn predict(kind: u8, a: u8, b: u8, c: u8) u8 {
    return switch (kind) {
        0 => 0,
        1 => a,
        2 => b,
        3 => @intCast((@as(u16, a) + b) / 2),
        4 => paeth(a, b, c),
        else => 0,
    };
}

fn paeth(a: u8, b: u8, c: u8) u8 {
    const p = @as(i16, a) + b - c;
    const pa = @abs(p - a);
    const pb = @abs(p - b);
    const pc = @abs(p - c);
    if (pa <= pb and pa <= pc) return a;
    if (pb <= pc) return b;
    return c;
}

fn chunk(gpa: std.mem.Allocator, out: *std.ArrayList(u8), kind: *const [4]u8, data: []const u8) error{OutOfMemory}!void {
    var len: [4]u8 = undefined;
    std.mem.writeInt(u32, &len, @intCast(data.len), .big);
    try out.appendSlice(gpa, &len);
    try out.appendSlice(gpa, kind);
    try out.appendSlice(gpa, data);
    var crc = std.hash.Crc32.init();
    crc.update(kind);
    crc.update(data);
    var sum: [4]u8 = undefined;
    std.mem.writeInt(u32, &sum, crc.final(), .big);
    try out.appendSlice(gpa, &sum);
}

/// Decodes a PNG that isn't interlaced: 8-bit RGBA (what `encode` writes) or RGB, or one with a palette of up to
/// 256 colours. What has no alpha comes back opaque. It takes at most about 4000 times the memory the file has for
/// those of 8 bits, and 32,000 times for a palette of two colours, however big the picture says it is. Where only
/// small ones make sense, `decodeUpTo` holds it to less.
pub fn decode(gpa: std.mem.Allocator, data: []const u8) DecodeError!Picture {
    return decodeUpTo(gpa, data, std.math.maxInt(u32));
}

/// `decode` for pictures of at most `most_side` pixels each way. A larger one is `Unsupported`, and nothing is
/// allocated for it.
pub fn decodeUpTo(gpa: std.mem.Allocator, data: []const u8, most_side: u32) DecodeError!Picture {
    if (data.len < 8 or !std.mem.eql(u8, data[0..8], signature)) return error.NotPng;
    var at: usize = 8;
    var w: u32 = 0;
    var h: u32 = 0;
    var channels: usize = 0;
    // A palette's bits for a pixel. 0: there is none.
    var bits: u4 = 0;
    var palette: [256][4]u8 = @splat(.{ 0, 0, 0, 255 });
    var colors: usize = 0;
    var idat: std.ArrayList(u8) = .empty;
    defer idat.deinit(gpa);
    while (true) {
        if (data.len - at < 12) return error.Corrupt;
        const len = std.mem.readInt(u32, data[at..][0..4], .big);
        const kind = data[at + 4 ..][0..4];
        if (len > data.len - at - 12) return error.Corrupt;
        const body = data[at + 8 ..][0..len];
        const sum = std.mem.readInt(u32, data[at + 8 + len ..][0..4], .big);
        if (std.hash.Crc32.hash(data[at + 4 ..][0 .. 4 + len]) != sum) return error.Corrupt;
        at += 12 + len;
        const first = channels == 0;
        if (first != std.mem.eql(u8, kind, "IHDR")) return error.Corrupt; // first, and only there
        if (first) {
            if (len != 13) return error.Corrupt;
            w = std.mem.readInt(u32, body[0..4], .big);
            h = std.mem.readInt(u32, body[4..8], .big);
            if (body[10] != 0 or body[11] != 0 or body[12] != 0) return error.Unsupported;
            if (body[8] != 8 and body[9] != 3) return error.Unsupported;
            channels = switch (body[9]) {
                6 => 4,
                2 => 3,
                3 => 1,
                else => return error.Unsupported,
            };
            if (body[9] == 3) bits = switch (body[8]) {
                1, 2, 4, 8 => |b| @intCast(b),
                else => return error.Corrupt,
            };
            if (w == 0 or h == 0 or @as(u64, w) * h > 1 << 26) return error.Unsupported;
            if (w > most_side or h > most_side) return error.Unsupported;
        } else if (std.mem.eql(u8, kind, "IDAT")) {
            try idat.appendSlice(gpa, body);
        } else if (std.mem.eql(u8, kind, "IEND")) {
            break;
        } else if (bits > 0 and std.mem.eql(u8, kind, "PLTE")) {
            if (len % 3 != 0 or len == 0 or len > 3 * 256 or colors > 0) return error.Corrupt;
            colors = len / 3;
            for (palette[0..colors], 0..) |*c, i| c[0..3].* = body[i * 3 ..][0..3].*;
        } else if (bits > 0 and std.mem.eql(u8, kind, "tRNS")) {
            // How much each of the first colours is seen.
            if (len > colors) return error.Corrupt;
            for (palette[0..len], body) |*c, a| c[3] = a;
        } else if (kind[0] & 0x20 == 0 and !std.mem.eql(u8, kind, "PLTE")) {
            // Its name says that the picture can't be read without it. A palette is only a hint here.
            return error.Unsupported;
        }
    }
    if (bits > 0 and colors == 0) return error.Corrupt;
    const stride = if (bits > 0) (@as(usize, w) * bits + 7) / 8 else @as(usize, w) * channels;
    // Deflate packs 1032 bytes into one at best: less than that can't be the whole picture, and is seen
    // before room is made for it.
    if ((stride + 1) * h / 1032 > idat.items.len) return error.Corrupt;
    const window = try gpa.alloc(u8, flate.max_window_len);
    defer gpa.free(window);
    var in: std.Io.Reader = .fixed(idat.items);
    var d: flate.Decompress = .init(&in, .zlib, window);

    const rgba = try gpa.alloc(u8, @as(usize, w) * h * 4);
    errdefer gpa.free(rgba);
    // This row and the one above it, each with its filter first.
    const rows = try gpa.alloc(u8, (stride + 1) * 2);
    defer gpa.free(rows);
    var above = rows[0 .. stride + 1];
    var line = rows[stride + 1 ..];
    @memset(above, 0);
    for (0..h) |y| {
        d.reader.readSliceAll(line) catch return error.Corrupt;
        const cur = line[1..];
        if (!unfilter(line[0], cur, above[1..], channels)) return error.Corrupt;
        std.mem.swap([]u8, &above, &line);
        if (channels == 4) {
            @memcpy(rgba[y * stride ..][0..stride], cur);
            continue;
        }
        for (0..w) |x| {
            const out = rgba[(y * w + x) * 4 ..][0..4];
            if (bits > 0) {
                const bit = x * bits;
                const i = cur[bit / 8] >> @intCast(8 - bits - bit % 8) & @as(u8, @intCast((@as(u16, 1) << bits) - 1));
                if (i >= colors) return error.Corrupt;
                out.* = palette[i];
                continue;
            }
            @memcpy(out[0..channels], cur[x * channels ..][0..channels]);
            if (channels == 3) out[3] = 255;
        }
    }
    return .{ .width = w, .height = h, .rgba = rgba };
}

test "a picture survives encoding and decoding" {
    const gpa = std.testing.allocator;
    var px: [7 * 5 * 4]u8 = undefined;
    for (&px, 0..) |*b, i| b.* = @truncate(i * 37 + (i / 28) * 11);
    const bytes = try encode(gpa, 7, 5, &px);
    defer gpa.free(bytes);
    try std.testing.expectEqualSlices(u8, signature, bytes[0..8]);
    try std.testing.expectEqualSlices(u8, "IHDR", bytes[12..16]);
    var pic = try decode(gpa, bytes);
    defer pic.deinit(gpa);
    try std.testing.expectEqual(@as(u32, 7), pic.width);
    try std.testing.expectEqualSlices(u8, &px, pic.rgba);
}

test "a picture with a palette, of every depth" {
    const gpa = std.testing.allocator;
    for ([_]u4{ 1, 2, 4, 8 }) |bits| {
        const w = 11;
        const h = 3;
        const n: usize = @min(@as(usize, 1) << bits, 200);
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(gpa);
        try out.appendSlice(gpa, signature);
        try chunk(gpa, &out, "IHDR", &.{ 0, 0, 0, w, 0, 0, 0, h, bits, 3, 0, 0, 0 });
        var colors: [600]u8 = undefined;
        for (&colors, 0..) |*c, i| c.* = @truncate(i * 7 + 3);
        try chunk(gpa, &out, "PLTE", colors[0 .. n * 3]);
        try chunk(gpa, &out, "tRNS", &.{ 0, 90 });
        // Rows as they are, stored without packing them.
        const stride = (w * @as(usize, bits) + 7) / 8;
        var raw: [(w + 1) * h]u8 = @splat(0);
        for (0..h) |y| for (0..w) |x| {
            const bit = x * bits;
            const v: u8 = @intCast((x * 5 + y) % n);
            raw[y * (stride + 1) + 1 + bit / 8] |= v << @intCast(8 - bits - bit % 8);
        };
        const len: u16 = @intCast((stride + 1) * h);
        var z: [7 + raw.len + 4]u8 = undefined;
        z[0..3].* = .{ 0x78, 0x01, 1 };
        std.mem.writeInt(u16, z[3..5], len, .little);
        std.mem.writeInt(u16, z[5..7], ~len, .little);
        @memcpy(z[7..][0..len], raw[0..len]);
        std.mem.writeInt(u32, z[7 + len ..][0..4], std.hash.Adler32.hash(raw[0..len]), .big);
        const before = out.items.len;
        try chunk(gpa, &out, "IDAT", z[0 .. 11 + len]);
        try chunk(gpa, &out, "IEND", "");
        var p = try decode(gpa, out.items);
        defer p.deinit(gpa);
        for (0..h) |y| for (0..w) |x| {
            const v = (x * 5 + y) % n;
            const a: u8 = if (v == 0) 0 else if (v == 1) 90 else 255;
            try std.testing.expectEqualSlices(u8, &.{ colors[v * 3], colors[v * 3 + 1], colors[v * 3 + 2], a }, p.rgba[(y * w + x) * 4 ..][0..4]);
        };
        // A colour the palette doesn't have.
        if (bits > 1) {
            var few: std.ArrayList(u8) = .empty;
            defer few.deinit(gpa);
            try few.appendSlice(gpa, out.items[0 .. 8 + 25]);
            try chunk(gpa, &few, "PLTE", colors[0..3]);
            try few.appendSlice(gpa, out.items[before..]);
            try std.testing.expectError(error.Corrupt, decode(gpa, few.items));
        }
    }
}

test "rows of every filter, with and without alpha" {
    const gpa = std.testing.allocator;
    var random: std.Random.DefaultPrng = .init(5);
    // Rows shorter and longer than the bytes that are undone at once.
    for ([_]usize{ 3, 4 }) |channels| for ([_]u8{ 1, 5, 23 }) |w| {
        const h = 11;
        const stride = w * channels;
        var px: [23 * 4 * h]u8 = undefined;
        random.random().bytes(&px);
        var raw: [(23 * 4 + 1) * h]u8 = undefined;
        for (0..h) |y| {
            const kind: u8 = @intCast(y % 5);
            const cur = px[y * stride ..][0..stride];
            raw[y * (stride + 1)] = kind;
            for (cur, 0..) |v, i| {
                const a = if (i >= channels) cur[i - channels] else 0;
                const b = if (y > 0) px[(y - 1) * stride + i] else 0;
                const c = if (y > 0 and i >= channels) px[(y - 1) * stride + i - channels] else 0;
                raw[y * (stride + 1) + 1 + i] = v -% predict(kind, a, b, c);
            }
        }
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(gpa);
        var z: [7 + raw.len + 4]u8 = undefined;
        for ([_]u8{ 0, 5 }) |bad| {
            raw[5 * (stride + 1)] = bad;
            const len: u16 = @intCast((stride + 1) * h);
            z[0..3].* = .{ 0x78, 0x01, 1 };
            std.mem.writeInt(u16, z[3..5], len, .little);
            std.mem.writeInt(u16, z[5..7], ~len, .little);
            @memcpy(z[7..][0..len], raw[0..len]);
            std.mem.writeInt(u32, z[7 + len ..][0..4], std.hash.Adler32.hash(raw[0..len]), .big);
            out.clearRetainingCapacity();
            try out.appendSlice(gpa, signature);
            try chunk(gpa, &out, "IHDR", &.{ 0, 0, 0, w, 0, 0, 0, h, 8, if (channels == 4) 6 else 2, 0, 0, 0 });
            try chunk(gpa, &out, "IDAT", z[0 .. 11 + len]);
            try chunk(gpa, &out, "IEND", "");
            // There is no sixth filter.
            if (bad == 5) {
                try std.testing.expectError(error.Corrupt, decode(gpa, out.items));
                continue;
            }
            var p = try decode(gpa, out.items);
            defer p.deinit(gpa);
            for (0..w * h) |i| {
                try std.testing.expectEqualSlices(u8, px[i * channels ..][0..channels], p.rgba[i * 4 ..][0..channels]);
                if (channels == 3) try std.testing.expectEqual(255, p.rgba[i * 4 + 3]);
            }
        }
    };
}

test "a damaged picture, one out of order, and one too big for its bytes are refused" {
    const gpa = std.testing.allocator;
    const px: [6 * 4 * 4]u8 = @splat(0x5a);
    const good = try encode(gpa, 6, 4, &px);
    defer gpa.free(good);
    // Any bit of any chunk (zui review 2026-12-24, D-2: a wrong colour went unseen).
    const bad = try gpa.dupe(u8, good);
    defer gpa.free(bad);
    for (0..bad.len) |i| {
        bad[i] ^= 4;
        if (decode(gpa, bad)) |_| return error.Taken else |_| {}
        bad[i] ^= 4;
    }
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);
    const head = good[8..][0..25];
    const rest = good[8 + 25 ..];
    // No header, two of them, and a chunk that has to be understood.
    for ([_][3][]const u8{ .{ rest, "", "" }, .{ head, head, rest }, .{ rest[0 .. rest.len - 12], head, rest } }) |parts| {
        out.clearRetainingCapacity();
        try out.appendSlice(gpa, signature);
        for (parts) |part| try out.appendSlice(gpa, part);
        try std.testing.expectError(error.Corrupt, decode(gpa, out.items));
    }
    out.clearRetainingCapacity();
    try out.appendSlice(gpa, good[0 .. 8 + 25]);
    try chunk(gpa, &out, "CgBI", "");
    try out.appendSlice(gpa, rest);
    try std.testing.expectError(error.Unsupported, decode(gpa, out.items));
    // 8192 squared in a few bytes: refused without the 256 MiB.
    out.clearRetainingCapacity();
    try out.appendSlice(gpa, signature);
    var big = good[16..29].*;
    std.mem.writeInt(u32, big[0..4], 8192, .big);
    std.mem.writeInt(u32, big[4..8], 8192, .big);
    try chunk(gpa, &out, "IHDR", &big);
    try out.appendSlice(gpa, rest);
    var few: [64 * 1024]u8 = undefined;
    var fixed: std.heap.FixedBufferAllocator = .init(&few);
    try std.testing.expectError(error.Corrupt, decode(fixed.allocator(), out.items));
}

test "a picture larger than there is use for is refused before there is room for it" {
    const gpa = std.testing.allocator;
    const px: [40 * 3 * 4]u8 = @splat(7);
    for ([_][2]u32{ .{ 40, 3 }, .{ 3, 40 } }) |size| {
        const bytes = try encode(gpa, size[0], size[1], &px);
        defer gpa.free(bytes);
        var p = try decodeUpTo(gpa, bytes, 40);
        defer p.deinit(gpa);
        try std.testing.expectEqualSlices(u8, &px, p.rgba);
        try std.testing.expectError(error.Unsupported, decodeUpTo(std.testing.failing_allocator, bytes, 39));
    }
}

test "a flat picture compresses to a few hundred bytes" {
    const gpa = std.testing.allocator;
    const px = try gpa.alloc(u8, 200 * 100 * 4);
    defer gpa.free(px);
    @memset(px, 0x40);
    const bytes = try encode(gpa, 200, 100, px);
    defer gpa.free(bytes);
    try std.testing.expect(bytes.len < 400);
}

test "garbage is refused, not crashed on" {
    const gpa = std.testing.allocator;
    try std.testing.expectError(error.NotPng, decode(gpa, "hello"));
    try std.testing.expectError(error.Corrupt, decode(gpa, signature ++ "\x00\x00\x00\x0dIHDR"));
}

test "un-premultiplying keeps opaque pixels and clears transparent ones" {
    try std.testing.expectEqual(@as(u8, 200), unpremultiply(200, 255));
    try std.testing.expectEqual(@as(u8, 0), unpremultiply(0, 0));
    try std.testing.expectEqual(@as(u8, 255), unpremultiply(128, 128));
}

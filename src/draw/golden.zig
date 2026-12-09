//! Golden-image tests: compare what a canvas drew with a PNG kept in tests/golden/.
//!
//! `zig build test -Dupdate-goldens=true` writes the PNGs from the current output instead of
//! comparing; look at them before committing. When a comparison fails, the picture actually drawn
//! is left in .zig-cache/golden-actual/ beside the expected one's name.
//!
//! Pixels are compared as straight RGBA (ARGB canvases are un-premultiplied first), allowing each
//! channel to differ by `tolerance`, so a rounding change in one channel doesn't fail every test.

const std = @import("std");
const options = @import("draw_options");
const canvas_mod = @import("canvas.zig");
const color_mod = @import("color.zig");
const png = @import("png.zig");

/// How far a channel may differ from the golden.
pub const tolerance: u8 = 2;

/// Whether this run rewrites the goldens instead of comparing.
pub const updating = options.update_goldens;

/// Why a golden comparison failed.
pub const Error = error{ GoldenMissing, GoldenDiffers, GoldenUnreadable } || std.mem.Allocator.Error;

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

/// Compares `c` with tests/golden/`name`.png, or writes it when updating.
pub fn expect(gpa: std.mem.Allocator, name: []const u8, c: *const canvas_mod.Canvas) Error!void {
    const io = std.testing.io;
    const rgba = try toRgba(gpa, c);
    defer gpa.free(rgba);
    const w: u32 = @intCast(c.width);
    const h: u32 = @intCast(c.height);
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const path = std.fmt.bufPrint(&path_buf, "{s}/{s}.png", .{ options.golden_dir, name }) catch return error.GoldenUnreadable;
    const cwd = std.Io.Dir.cwd();
    if (updating) {
        const bytes = try png.encode(gpa, w, h, rgba);
        defer gpa.free(bytes);
        cwd.createDirPath(io, options.golden_dir) catch return error.GoldenUnreadable;
        cwd.writeFile(io, .{ .sub_path = path, .data = bytes }) catch return error.GoldenUnreadable;
        return;
    }
    const data = cwd.readFileAlloc(io, path, gpa, .limited(16 << 20)) catch |err| {
        std.debug.print("golden {s}: can't read {s} ({t}); run `zig build test -Dupdate-goldens=true`\n", .{ name, path, err });
        return error.GoldenMissing;
    };
    defer gpa.free(data);
    var want = png.decode(gpa, data) catch return error.GoldenUnreadable;
    defer want.deinit(gpa);
    var differ: usize = 0;
    var worst: u8 = 0;
    if (want.width == w and want.height == h) {
        for (0..rgba.len / 4) |i| {
            var bad = false;
            for (0..4) |k| {
                const a = rgba[i * 4 + k];
                const b = want.rgba[i * 4 + k];
                const d = if (a > b) a - b else b - a;
                worst = @max(worst, d);
                if (d > tolerance) bad = true;
            }
            differ += @intFromBool(bad);
        }
        if (differ == 0) return;
    }
    keepActual(gpa, name, w, h, rgba);
    std.debug.print("golden {s}: {d}x{d} against {d}x{d}, {d} pixels differ (worst channel {d}); the drawn picture is in {s}/{s}.png\n", .{ name, w, h, want.width, want.height, differ, worst, options.golden_actual_dir, name });
    return error.GoldenDiffers;
}

fn keepActual(gpa: std.mem.Allocator, name: []const u8, w: u32, h: u32, rgba: []const u8) void {
    const io = std.testing.io;
    const bytes = png.encode(gpa, w, h, rgba) catch return;
    defer gpa.free(bytes);
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const path = std.fmt.bufPrint(&path_buf, "{s}/{s}.png", .{ options.golden_actual_dir, name }) catch return;
    const cwd = std.Io.Dir.cwd();
    cwd.createDirPath(io, options.golden_actual_dir) catch return;
    cwd.writeFile(io, .{ .sub_path = path, .data = bytes }) catch return;
}

test "un-premultiplying keeps opaque pixels and clears transparent ones" {
    try std.testing.expectEqual(@as(u8, 200), unpremultiply(200, 255));
    try std.testing.expectEqual(@as(u8, 0), unpremultiply(0, 0));
    try std.testing.expectEqual(@as(u8, 255), unpremultiply(128, 128));
}

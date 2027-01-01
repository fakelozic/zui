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
const png = @import("png.zig");

/// How far a channel may differ from the golden.
pub const tolerance: u8 = 2;

/// Whether this run rewrites the goldens instead of comparing.
pub const updating = options.update_goldens;

/// Why a golden comparison failed.
pub const Error = error{ GoldenMissing, GoldenDiffers, GoldenUnreadable } || std.mem.Allocator.Error;

/// Compares `c` with tests/golden/`name`.png, or writes it when updating.
pub fn expect(gpa: std.mem.Allocator, name: []const u8, c: *const canvas_mod.Canvas) Error!void {
    const io = std.testing.io;
    const rgba = try png.toRgba(gpa, c);
    defer gpa.free(rgba);
    const w: u32 = @intCast(c.width);
    const h: u32 = @intCast(c.height);
    var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const path = std.mem.print(&path_buf, "{s}/{s}.png", .{ options.golden_dir, name }) catch return error.GoldenUnreadable;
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
    var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const path = std.mem.print(&path_buf, "{s}/{s}.png", .{ options.golden_actual_dir, name }) catch return;
    const cwd = std.Io.Dir.cwd();
    cwd.createDirPath(io, options.golden_actual_dir) catch return;
    cwd.writeFile(io, .{ .sub_path = path, .data = bytes }) catch return;
}

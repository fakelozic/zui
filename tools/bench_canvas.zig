//! CPU canvas benchmark. Run with `zig build bench-canvas -Doptimize=ReleaseSafe`.
//! Time the pixels only. Build the list and allocate the buffer once outside the loop.

const std = @import("std");
const builtin = @import("builtin");
const zui = @import("zui");
const draw = zui.draw;
const now = zui.os.sys.monoNs;

const warmup = 12;
const samples = 120;
const Scene = enum { clear, cards, partial, grown };

/// Measures an opaque clear, a whole panel of cards, a dirty rectangle on that panel, and a large
/// box with its soft shadow that has another size each time.
pub fn main(init: std.process.Init) !void {
    var buf: [2048]u8 = undefined;
    var file: std.Io.File.Writer = .init(.stdout(), init.io, &buf);
    const out = &file.interface;
    try out.print("Zig {s} {s} {s} · {d} samples after {d} warm-up frames\n", .{
        builtin.zig_version_string, @tagName(builtin.mode), builtin.target.cpu.model.name, samples, warmup,
    });
    for ([_]draw.Scale{ .one, .{ .per120 = 240 } }) |scale| {
        const size = scale.bufferSize(1920, 1080);
        const pixels = try init.gpa.alloc(u32, size[0] * size[1]);
        defer init.gpa.free(pixels);
        var canvas = draw.Canvas.init(pixels, size[0], size[1], .xrgb8888, scale);
        var list = draw.List.init(init.gpa);
        defer list.deinit();
        try list.box(.{ .w = 1920, .h = 1080 }, .{ .fill = .hex(0x191b22) }, null);
        for (0..20) |i| {
            const x: f32 = @floatFromInt(56 + 365 * (i % 5));
            const y: f32 = @floatFromInt(48 + 252 * (i / 5));
            try list.box(.{ .x = x, .y = y, .w = 348, .h = 232 }, .{
                .fill = .hex(0x2a2e39),
                .radius = 12,
                .border = .{ .width = 1, .color = .hex(0x3b404c) },
            }, .{ .dy = 3, .blur = 10, .color = .hexAlpha(0x101118, 0.35) });
            try list.box(.{ .x = x + 16, .y = y + 16, .w = 145, .h = 34 }, .{
                .fill = .hexAlpha(0x8ab4ff, 0.2),
                .radius = 8,
            }, null);
        }
        inline for (.{ Scene.clear, Scene.cards, Scene.partial }) |scene| try measure(out, &canvas, &list, scene);
        // As a window has it: with what it painted before kept.
        const cache = try init.gpa.create(draw.canvas.PaintCache);
        defer init.gpa.destroy(cache);
        cache.* = .{};
        canvas.cache = cache;
        try measure(out, &canvas, &list, .grown);
    }
    try out.flush();
}

fn measure(out: *std.Io.Writer, c: *draw.Canvas, list: *const draw.List, comptime scene: Scene) !void {
    const dirty = (draw.Rect{ .x = 70, .y = 60, .w = 152, .h = 42 }).snap(c.scale);
    var times: [samples]u64 = undefined;
    for (0..warmup + samples) |i| {
        const before = now();
        switch (scene) {
            .clear => c.clear(c.whole(), .hex(0x1b1e24)),
            .cards => draw.replayAll(c, list, .{}),
            .partial => draw.replay(c, list, &.{dirty}, .{}),
            .grown => c.shadowOf(
                .{ .x = 100, .y = 100, .w = @floatFromInt(500 + i * 3), .h = @floatFromInt(400 + i * 2) },
                .{ .fill = .white, .radius = 14 },
                .{ .dy = 8, .blur = 32, .color = .hexAlpha(0, 0.3) },
            ),
        }
        std.mem.doNotOptimizeAway(c.pixels.ptr);
        const elapsed = now() - before;
        if (i >= warmup) times[i - warmup] = elapsed;
    }
    std.mem.sort(u64, &times, {}, std.sort.asc(u64));
    const hash = std.hash.Wyhash.hash(0, std.mem.sliceAsBytes(c.pixels));
    var late: usize = 0;
    for (times) |t| late += @intFromBool(t > std.time.ns_per_s / 144);
    try out.print("{d}x{d} {s: <7} median {d:.3} ms  p95 {d:.3} ms  over 6.94 ms {d}/{d}  hash {x}\n", .{
        c.width, c.height, @tagName(scene), ms(times[samples / 2]), ms(times[samples * 95 / 100 - 1]), late, samples, hash,
    });
}

fn ms(ns: u64) f64 {
    return @as(f64, @floatFromInt(ns)) / std.time.ns_per_ms;
}

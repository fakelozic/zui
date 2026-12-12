//! Run with `zig build bench-typography -Doptimize=ReleaseSafe`. What variable fonts cost, with
//! no window and no compositor: laying out a line and drawing a glyph for the first time, with a
//! static font and with a variable one, then whole frames of the specimen's real view.
//!
//! A frame here is the app's part: building the view, finding the damage and drawing it into
//! memory with one thread. It leaves out everything a compositor and a display add, so it says
//! what is left of a frame's time, not what rate a window reaches.

const std = @import("std");
const zui = @import("zui");
const specimen = @import("main.zig");

const text = zui.text;
const fonts_of = zui.ui.fonts;
const ns = zui.os.sys.monoNs;

/// Use the same signal stack as the app.
pub const std_options = specimen.std_options;

const samples = 600;

/// Prints every measurement.
pub fn main(init: std.process.Init) !void {
    try lines();
    try glyphs(init.gpa);
    for ([_]zui.draw.Scale{ .one, .{ .per120 = 150 }, .{ .per120 = 180 } }) |scale| try frames(init.gpa, scale);
    const usage = std.posix.getrusage(0);
    std.debug.print("\nmost resident memory of this whole run: {d:.1} MB\n", .{@as(f64, @floatFromInt(usage.maxrss)) / 1024});
}

/// The three kinds of face there are to pay for.
fn faces(fonts: *text.Fonts) ![3]text.FaceId {
    return .{
        try fonts.add(fonts_of.inter_medium),
        try fonts.addVariable(fonts_of.inter_variable, &.{}),
        try fonts.addVariable(fonts_of.inter_variable, &.{ .wght(537), .opsz(19) }),
    };
}

const kinds = [_][]const u8{ "static Inter Medium", "variable, at its default", "variable, wght 537 opsz 19" };

fn lines() !void {
    var fonts: text.Fonts = .{};
    const words = "The quick brown fox jumps over the lazy dog, 1,204 times a day.";
    std.debug.print("measuring a line of {d} characters, median of {d}\n", .{ words.len, samples });
    for (try faces(&fonts), kinds) |face, kind| {
        var times: [samples]u64 = undefined;
        for (&times) |*t| {
            const before = ns();
            std.mem.doNotOptimizeAway(text.measure(&fonts, .{ .face = face, .size = 15 }, words));
            t.* = ns() - before;
        }
        std.debug.print("  {s: <28} {d:.2} us\n", .{ kind, us(middle(&times)) });
    }
}

fn glyphs(gpa: std.mem.Allocator) !void {
    var fonts: text.Fonts = .{};
    const letters = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789";
    std.debug.print("\ndrawing a glyph for the first time, mean of A-Z a-z 0-9, median of 100 rounds\n", .{});
    const ids = try faces(&fonts);
    for ([_]f32{ 15, 108 }) |size| for (ids, kinds) |id, kind| {
        const face = fonts.get(id);
        var cache: text.GlyphCache = try .init(gpa, .{});
        defer cache.deinit();
        var times: [100]u64 = undefined;
        for (&times) |*t| {
            cache.clear();
            const before = ns();
            for (letters) |letter| _ = cache.get(id, face, size, face.font.glyphIndex(letter), 0);
            t.* = (ns() - before) / letters.len;
        }
        std.debug.print("  {d: >3} px  {s: <28} {d:.1} us\n", .{ size, kind, us(middle(&times)) });
    };
}

const Move = enum { still, redraw, click, glide };

fn frames(gpa: std.mem.Allocator, scale: zui.draw.Scale) !void {
    const px = scale.bufferSize(specimen.size[0], specimen.size[1]);
    std.debug.print("\nframes of the specimen, {d} x {d} device pixels, {d} of each (ms)\n", .{ px[0], px[1], samples });
    for ([_]Move{ .still, .redraw, .click, .glide }) |move| {
        var counting: std.testing.FailingAllocator = .init(gpa, .{});
        var state: specimen.State = try .init();
        var h: zui.ui.testing.Harness = undefined;
        try h.init(counting.allocator(), .{
            .size = specimen.size,
            .scale = scale,
            .theme = specimen.themed(.dark),
            .fonts = &state.fonts,
            .check_every_frame = false,
        });
        defer h.deinit();
        _ = try h.settle(specimen.view, &state);

        var times: [samples]u64 = undefined;
        var allocations: usize = 0;
        // The first tenth isn't kept: the lists and the cache find their sizes.
        for (0..samples + samples / 10) |n| {
            if (n == samples / 10) allocations = counting.allocations;
            h.advance(std.time.ns_per_s / 60);
            switch (move) {
                .still => {},
                // As after a theme change: everything again, with every glyph known.
                .redraw => h.ui.invalidate(),
                // One press of "Heavier" or "Lighter", without the buttons' own fades.
                .click => state.weight = 100 + @as(f32, @floatFromInt(n * 23 % 800)),
                // Both axes on the move, never at a place twice: no glyph of the word is known.
                .glide => {
                    const turn = @as(f32, @floatFromInt(n)) * 0.0137;
                    state.weight = 500 + 399 * @sin(turn);
                    state.optical = 23 + 8.9 * @cos(turn * 1.618);
                },
            }
            const before = ns();
            _ = try h.frame(specimen.view, &state);
            if (n >= samples / 10) times[n - samples / 10] = ns() - before;
        }
        allocations = counting.allocations - allocations;
        std.mem.sort(u64, &times, {}, std.sort.asc(u64));
        std.debug.print("  {s: <36} median {d:.3}  p95 {d:.3}  p99 {d:.3}  worst {d:.3}  {d} allocations\n", .{
            switch (move) {
                .still => "nothing changed",
                .redraw => "all of it again, glyphs known",
                .click => "a new weight, glyphs partly known",
                .glide => "both axes moving, glyphs unknown",
            },
            ms(times[samples / 2]),
            ms(times[samples * 95 / 100 - 1]),
            ms(times[samples * 99 / 100 - 1]),
            ms(times[samples - 1]),
            allocations,
        });
    }
}

fn middle(times: []u64) u64 {
    std.mem.sort(u64, times, {}, std.sort.asc(u64));
    return times[times.len / 2];
}

fn us(v: u64) f64 {
    return @as(f64, @floatFromInt(v)) / std.time.ns_per_us;
}

fn ms(v: u64) f64 {
    return @as(f64, @floatFromInt(v)) / std.time.ns_per_ms;
}

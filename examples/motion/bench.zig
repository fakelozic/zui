//! What motion costs, headless: `zig build bench-motion -Doptimize=ReleaseSafe`. Sampling and editing
//! tracks alone, then whole frames of the example with everything moving. Times are this machine's;
//! nothing here opens a window, so it says what the CPU does per frame and not what a display shows
//! (`zig build bench-motion-live` counts a compositor's frame callbacks).

const std = @import("std");
const builtin = @import("builtin");
const zui = @import("zui");
const app = @import("main.zig");

const motion = zui.motion;
const ms = motion.ms;
const ns = zui.os.sys.monoNs;
const Track = motion.Track;

const warmup = 300;
const samples = 3000;
/// A frame at 144 Hz.
const budget = std.time.ns_per_s / 144;

/// Runs everything and prints it.
pub fn main(init: std.process.Init) !void {
    var buf: [4096]u8 = undefined;
    var file: std.Io.File.Writer = .init(.stdout(), init.io, &buf);
    const out = &file.interface;
    defer out.flush() catch {};
    // Its size reads as 0, so it is read as a stream.
    var cpu_buf: [4096]u8 = undefined;
    const cpu = std.Io.Dir.cwd().readFile(init.io, "/proc/cpuinfo", &cpu_buf) catch "";
    const model = if (std.mem.find(u8, cpu, "model name")) |at| blk: {
        const line = std.mem.sliceTo(cpu[at..], '\n');
        break :blk std.mem.trim(u8, line[(std.mem.findScalar(u8, line, ':') orelse 0) + 1 ..], " ");
    } else "unknown CPU";
    try out.print("{s}, {s}, Zig {s}, {s}\n", .{ model, @tagName(builtin.mode), builtin.zig_version_string, @tagName(builtin.target.cpu.arch) });
    try out.print("{d} samples of each after {d} to warm up. A Track is {d} bytes, a Sample {d}.\n\n", .{ samples, warmup, @sizeOf(Track), @sizeOf(motion.Sample) });

    try out.writeAll("Sampling (ns per track, value and velocity)\n");
    for ([_]usize{ 1, 100, 1000 }) |n| {
        inline for (.{ "spring", "fling", "curve", "resting" }) |kind| try sampling(init.gpa, out, kind, n);
    }
    try out.writeAll("\nEdits (ns per edit)\n");
    try edits(out);
    try out.writeAll("\nWhole frames of examples/motion (ms): build, damage, paint; everything moving\n");
    for ([_]zui.draw.Scale{ .one, .{ .per120 = 180 }, .{ .per120 = 240 } }) |scale| try frames(init.gpa, out, scale);
}

/// Prints the spread of `times`, each divided by `per`.
fn spread(out: *std.Io.Writer, name: []const u8, times: []u64, per: f64, comptime digits: []const u8) !void {
    std.mem.sort(u64, times, {}, std.sort.asc(u64));
    const at = struct {
        fn f(t: []const u64, p: usize, d: f64) f64 {
            return @as(f64, @floatFromInt(t[(t.len - 1) * p / 100])) / d;
        }
    }.f;
    try out.print("  {s: <34} median {d: >7." ++ digits ++ "}  p95 {d: >7." ++ digits ++ "}  p99 {d: >7." ++ digits ++ "}\n", .{ name, at(times, 50, per), at(times, 95, per), at(times, 99, per) });
}

fn sampling(gpa: std.mem.Allocator, out: *std.Io.Writer, comptime kind: []const u8, n: usize) !void {
    const tracks = try gpa.alloc(Track, n);
    defer gpa.free(tracks);
    for (tracks, 0..) |*t, i| {
        t.* = .{ .spring = .snappy };
        const far: f64 = 100 + @as(f64, @floatFromInt(i % 17));
        if (comptime std.mem.eql(u8, kind, "spring")) try t.to(far, 0);
        if (comptime std.mem.eql(u8, kind, "fling")) try t.fling(far * 10, .{}, 0);
        if (comptime std.mem.eql(u8, kind, "curve")) try t.tween(far, ms(700), .ease_in_out, 0);
    }
    // One reading of the clock costs about as much as one sample: time a thousand at once.
    const rounds = 1000 / n;
    var times: [samples]u64 = undefined;
    for (0..warmup + samples) |i| {
        const at = ms(1) + (i * 97) % ms(400);
        var sum: f32 = 0;
        var moving: usize = 0;
        const before = ns();
        for (0..rounds) |round| for (tracks) |t| {
            const s = t.sample(at + round);
            sum += s.value + s.velocity;
            moving += @intFromBool(s.moving());
        };
        const took = ns() - before;
        std.mem.doNotOptimizeAway(sum);
        std.mem.doNotOptimizeAway(moving);
        if (i >= warmup) times[i - warmup] = took;
    }
    var name: [40]u8 = undefined;
    try spread(out, try std.fmt.bufPrint(&name, "{d} {s}", .{ n, kind }), &times, 1000, "1");
}

fn edits(out: *std.Io.Writer) !void {
    var times: [samples]u64 = undefined;
    inline for (.{ "a spring turned round", "the target it already has", "a fling let go" }, 0..) |name, which| {
        var t: Track = .{ .spring = .snappy, .tolerance = .pixels };
        var now: u64 = 0;
        for (0..warmup + samples) |i| {
            const before = ns();
            for (0..100) |k| {
                now += ms(16);
                switch (which) {
                    0 => try t.to(if (k % 2 == 0) 240 else 0, now),
                    1 => try t.to(0, now),
                    2 => try t.fling(if (k % 2 == 0) 1200 else -1200, .{}, now),
                    else => comptime unreachable,
                }
            }
            const took = ns() - before;
            std.mem.doNotOptimizeAway(t.length);
            if (i >= warmup) times[i - warmup] = took;
        }
        try spread(out, name, &times, 100, "1");
    }
}

fn frames(gpa: std.mem.Allocator, out: *std.Io.Writer, scale: zui.draw.Scale) !void {
    var counting: std.testing.FailingAllocator = .init(gpa, .{});
    var h: zui.ui.testing.Harness = undefined;
    try h.init(counting.allocator(), .{ .size = app.size, .scale = scale, .check_every_frame = false });
    defer h.deinit();
    var state: app.State = .{};
    _ = try h.settle(app.view, &state);
    var times: [samples]u64 = undefined;
    var over: usize = 0;
    var pixels: u64 = 0;
    var allocations: usize = 0;
    for (0..warmup + samples) |i| {
        if (i == warmup) allocations = counting.allocations;
        // Nothing gets the time to come to rest.
        if (i % 24 == 0) try h.click(app.presets[i / 24 % app.presets.len].label);
        if (i % 60 == 5) try h.click("Throw puck");
        if (i % 110 == 10) try h.click("Play card");
        h.advance(budget);
        h.forget();
        const before = ns();
        // Use the same limit on follow-up builds as the runner.
        for (0..h.ui.buildLimit()) |_| {
            _ = try h.frame(app.view, &state);
            if (!h.ui.needs) break;
        }
        const took = ns() - before;
        if (i < warmup) continue;
        times[i - warmup] = took;
        over += @intFromBool(took > budget);
        pixels += h.damage_total.area();
    }
    var name: [40]u8 = undefined;
    try spread(out, try std.fmt.bufPrint(&name, "{d}x{d}", .{ h.width, h.height }), &times, std.time.ns_per_ms, "3");
    try out.print("  {s: <34} {d} of {d} over 6.94 ms; {d}% of the window redrawn; {d} allocations\n", .{
        "", over, samples, pixels * 100 / (samples * h.width * h.height), counting.allocations - allocations,
    });
}

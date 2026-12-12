//! Run with `zig build bench-counter -Doptimize=ReleaseSafe`. The counter's real view and
//! Wayland runner, paced by a private compositor. A synthetic click every ten callbacks keeps
//! the release fade moving. There is no timer driving the animation and no forced damage.
//! This measures client frame callbacks. A physical display can present at a different rate.

const std = @import("std");
const zui = @import("zui");
const counter = @import("main.zig");
const ns = zui.os.sys.monoNs;

/// Use the same signal stack as the app.
pub const std_options = counter.std_options;

const warmup = 100;
const samples = 1000;
const period = 10;
const target_hz = 144;

/// Open the window, warm up the caches and measure the next thousand callback intervals.
pub fn main(init: std.process.Init) !void {
    var display: zui.surface.Display = undefined;
    try display.init(.of(init.minimal.environ));
    defer display.deinit();
    var state: counter.State = .{};
    var r: zui.runner.Runner(counter.State) = undefined;
    try r.init(init.gpa, &display, &state, .{
        .app_id = "io.github.fakelozic.counter",
        .title = "Counter",
        .size = .{ 320, 220 },
        .view = counter.view,
    }, &zui.ui.Theme.dark);
    defer r.deinit();
    var loop = zui.surface.Loop.init(&display.conn);
    var gaps: [samples]u64 = undefined;
    var work: [samples]u64 = undefined;
    var last: u64 = 0;
    var first: u64 = 0;
    var callbacks: usize = 0;
    var update_ns: u64 = 0;
    while (true) {
        try loop.dispatch(&r);
        if (r.closing) return error.WindowClosed;
        if (r.window.surface.frame_callback == 0 and r.presents > callbacks) {
            const now = ns();
            if (callbacks == warmup) first = now;
            if (callbacks > warmup) {
                const i = callbacks - warmup - 1;
                gaps[i] = now - last;
                work[i] = update_ns;
            }
            last = now;
            update_ns = 0;
            if (callbacks == warmup + samples) break;

            // Press for one frame. Let the runner repaint the count and animate the release.
            if (callbacks % period < 2) {
                const centre = (r.ui.find(.button, "Add one") orelse return error.ButtonMissing).center();
                const p: zui.ui.event.Press = .{ .x = centre[0], .y = centre[1] };
                _ = r.ui.input(.{ .pointer_move = .{ .x = p.x, .y = p.y } });
                _ = r.ui.input(if (callbacks % period == 0) .{ .pointer_press = p } else .{ .pointer_release = p });
            }
            callbacks += 1;
        }
        const before = ns();
        try r.update(&loop);
        // Buffer releases can wake the loop between two callbacks. Count all
        // the work for this interval, including the pass that did the drawing.
        update_ns += ns() - before;
        try loop.wait();
    }
    if (state.count != (warmup + samples) / period) return error.WrongCount;

    var long: usize = 0;
    for (gaps) |dt| {
        if (dt > 3 * std.time.ns_per_s / (2 * target_hz)) long += 1;
    }
    std.mem.sort(u64, &gaps, {}, std.sort.asc(u64));
    std.mem.sort(u64, &work, {}, std.sort.asc(u64));
    const fps = samples * std.time.ns_per_s / @as(f64, @floatFromInt(last - first));
    std.debug.print("{d} clicks, {d} intervals, {d:.2} callbacks/s, {d} gaps over 1.5 refresh periods\n", .{ state.count, samples, fps, long });
    for ([_][]const u8{ "callback interval", "runner update" }, [_]*const [samples]u64{ &gaps, &work }) |name, times| {
        std.debug.print("{s} (ms)  median {d:.3}  p95 {d:.3}  p99 {d:.3}\n", .{
            name, ms(times[samples / 2]), ms(times[samples * 95 / 100 - 1]), ms(times[samples * 99 / 100 - 1]),
        });
    }
}

fn ms(v: u64) f64 {
    return @as(f64, @floatFromInt(v)) / std.time.ns_per_ms;
}

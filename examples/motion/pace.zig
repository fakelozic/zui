//! The motion example in a real window, paced by a real compositor: `zig build bench-motion-live
//! -Doptimize=ReleaseSafe` runs it on a private, invisible KWin, then on a private Mutter at 144 Hz
//! (bench.sh). The example's own view and zui's own runner; a click every 40 callbacks keeps it moving.
//!
//! It counts **frame callbacks**: how often the compositor says it is ready for the next frame, and how
//! long the client takes to make one. Whether and when a panel lit up is something only a display can
//! say; nothing here measures it. Then it lets everything come to rest and counts what an idle window
//! costs.

const std = @import("std");
const zui = @import("zui");
const app = @import("main.zig");

const ns = zui.os.sys.monoNs;

/// Use the same signal stack as the app.
pub const std_options = app.std_options;

const warmup = 100;
const samples = 1000;
const stall_ns = 2 * std.time.ns_per_s;
const idle_ns = 5 * std.time.ns_per_s;

/// Opens the window, measures, and prints.
pub fn main(init: std.process.Init) !void {
    var display: zui.surface.Display = undefined;
    try display.init(.of(init.minimal.environ));
    defer display.deinit();
    var state: app.State = .{};
    var r: zui.runner.Runner(app.State) = undefined;
    try r.init(init.gpa, &display, &state, .{ .app_id = "io.github.fakelozic.motion", .title = "Motion", .size = app.size, .view = app.view }, &zui.ui.Theme.dark);
    defer r.deinit();
    var loop = zui.surface.Loop.init(&display.conn);

    var buf: [1024]u8 = undefined;
    var file: std.Io.File.Writer = .init(.stdout(), init.io, &buf);
    const out = &file.interface;
    defer out.flush() catch {};

    var gaps: [samples]u64 = undefined;
    var work: [samples]u64 = undefined;
    var last: u64 = ns();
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
                gaps[callbacks - warmup - 1] = now - last;
                work[callbacks - warmup - 1] = update_ns;
            }
            last = now;
            update_ns = 0;
            if (callbacks == warmup + samples) break;
            if (callbacks % 40 == 0) try click(&r, app.presets[callbacks / 40 % app.presets.len].label);
            if (callbacks % 120 == 10) try click(&r, "Throw puck");
            if (callbacks % 200 == 20) try click(&r, "Play card");
            callbacks += 1;
        }
        const before = ns();
        try r.update(&loop);
        update_ns += ns() - before;
        // Something always moves, so two seconds without a frame are a fault, or this compositor.
        if (ns() > last + stall_ns) {
            if (callbacks > 0 or r.presents == 0) return error.Stalled;
            return unanswered(&r, &loop, out);
        }
        loop.wakeAt(ns() + stall_ns);
        try loop.wait();
    }

    std.mem.sort(u64, &gaps, {}, std.sort.asc(u64));
    std.mem.sort(u64, &work, {}, std.sort.asc(u64));
    const period = gaps[samples / 2];
    var long: usize = 0;
    for (gaps) |gap| long += @intFromBool(gap > period * 3 / 2);
    var over: usize = 0;
    for (work) |w| over += @intFromBool(w > std.time.ns_per_s / 144);
    try out.print("{d} callback intervals: {d:.2} callbacks/s, {d} longer than 1.5 of the median\n", .{ samples, samples * 1e9 / @as(f64, @floatFromInt(last - first)), long });
    for ([_][]const u8{ "callback interval", "runner update" }, [_]*const [samples]u64{ &gaps, &work }) |name, times| {
        try out.print("  {s: <18} (ms)  median {d:.3}  p95 {d:.3}  p99 {d:.3}\n", .{ name, inMs(times[samples / 2]), inMs(times[samples * 95 / 100 - 1]), inMs(times[samples * 99 / 100 - 1]) });
    }
    try out.print("  {d} of {d} updates over 6.94 ms\n", .{ over, samples });

    // To rest: the last star is a second and more away, and asks for nothing until then.
    // Once there, waiting for the next message would take for ever.
    while (true) {
        try loop.dispatch(&r);
        try r.update(&loop);
        if (!r.ui.needsFrame() and r.ui.deadline() == null and r.window.surface.frame_callback == 0) break;
        try loop.wait();
    }
    loop.deadline = null;
    const spent = try rest(&r, &loop);
    if (spent.late) return error.StillAwake;
    try out.print("idle for {d} s: {d} wake-ups, {d} builds, {d:.3} ms of CPU\n", .{ idle_ns / std.time.ns_per_s, spent.wakes, spent.builds, inMs(spent.cpu) });
}

/// A compositor that draws nothing answers no frame callback (virtual KWin, docs/compositors.md). There
/// is no pacing to measure, but there is this: with things in motion and no display ready for them,
/// nothing may be built, and the loop must sleep.
fn unanswered(r: *zui.runner.Runner(app.State), loop: *zui.surface.Loop, out: *std.Io.Writer) !void {
    try out.writeAll("this compositor answers no frame callback: its pacing can't be measured\n");
    try click(r, app.presets[2].label);
    try click(r, "Throw puck");
    const spent = try rest(r, loop);
    try out.print("in motion for {d} s with no callback: {d} wake-ups, {d} builds, {d:.3} ms of CPU\n", .{ idle_ns / std.time.ns_per_s, spent.wakes, spent.builds, inMs(spent.cpu) });
    if (spent.builds != 0 or spent.wakes > 5) return error.Spinning;
}

/// Runs the loop for `idle_ns` and counts. The wake-up that ends it is this program's, not counted.
fn rest(r: *zui.runner.Runner(app.State), loop: *zui.surface.Loop) !struct { wakes: u64, builds: u64, cpu: u64, late: bool } {
    const builds = r.builds;
    const cpu = cpuNs();
    const until = ns() + idle_ns;
    var wakes: u64 = 0;
    var late = false;
    while (true) {
        try loop.dispatch(r);
        try r.update(loop);
        late = late or loop.deadline != null;
        loop.wakeAt(until);
        try loop.wait();
        if (ns() >= until) break;
        wakes += 1;
    }
    return .{ .wakes = wakes, .builds = r.builds - builds, .cpu = cpuNs() - cpu, .late = late };
}

/// Clicks as a person would, with the time it happens.
fn click(r: *zui.runner.Runner(app.State), label: []const u8) !void {
    const c = (r.ui.find(.button, label) orelse return error.ButtonMissing).center();
    const p: zui.ui.event.Press = .{ .x = c[0], .y = c[1] };
    const now = ns();
    _ = r.ui.inputAt(.{ .pointer_move = .{ .x = p.x, .y = p.y } }, now);
    _ = r.ui.inputAt(.{ .pointer_press = p }, now);
    _ = r.ui.inputAt(.{ .pointer_release = p }, now);
}

/// CPU time this process has used.
fn cpuNs() u64 {
    var t: std.os.linux.timespec = undefined;
    if (std.os.linux.clock_gettime(.PROCESS_CPUTIME_ID, &t) != 0) return 0;
    return @as(u64, @intCast(t.sec)) * std.time.ns_per_s + @as(u64, @intCast(t.nsec));
}

fn inMs(v: u64) f64 {
    return @as(f64, @floatFromInt(v)) / std.time.ns_per_ms;
}

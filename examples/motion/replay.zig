//! motion-replay: the motion example played headless from a script to an exact instant, as a picture
//! and a trace. No window, no clock, no network: the same arguments give the same bytes.
//!
//! ```
//! zig build motion-replay -- --script reversal --at 73 --png .zig-cache/73.png --trace -
//! zig build motion-replay -- --step "0 click Bouncy" --step "40 click Snappy" --at 120.5 --fps 60 --trace -
//! ```
//!
//! `--help` lists everything. What it cost (`--cost`) goes to stderr, apart from the trace: it
//! differs from run to run. docs/concepts/motion.md has the recipe, and says how to write one for
//! your own app: about this much code, around `zui.ui.testing.Replay`.

const std = @import("std");
const zui = @import("zui");
const app = @import("main.zig");

const replay = zui.ui.testing.replay;
const Step = replay.Step;
const Harness = zui.ui.testing.Harness;

/// The scripts it knows by name, in the words of `--step` (`replay.Step.parse`).
pub const scripts = [_]struct { name: []const u8, about: []const u8, steps: []const []const u8 }{
    .{ .name = "reversal", .about = "chooses Bouncy, and changes to Smooth 95 ms later", .steps = &.{ "0 click Bouncy", "95 click Smooth" } },
    .{ .name = "fling", .about = "drags the puck, lets it go at 75 ms, and it turns round at the end", .steps = &.{
        "0 press 50 114", "15 move 70 115", "30 move 100 116", "45 move 135 116", "60 move 175 115", "75 release 215 114",
    } },
    .{ .name = "sequence", .about = "plays the card: it rises, bars grow one by one, a star comes a second later", .steps = &.{"0 click Play card"} },
    .{ .name = "reduced", .about = "starts all three, and reduces motion at 60 ms", .steps = &.{ "0 click Play card", "5 click Throw puck", "10 click Bouncy", "60 motion off" } },
};

const usage =
    \\Plays the motion example headless to an exact instant.
    \\
    \\  --script NAME       a script by name: see below
    \\  --step "MS WHAT"    one step; give as many as needed, in order. WHAT is one of:
    \\                        click LABEL | press X Y | move X Y | release X Y | cancel
    \\                        key tab|enter|space|escape | motion on|off
    \\  --at MS             the instant to stop at, from the script's start (default 73)
    \\  --fps N             frames a second the display can take (default 144)
    \\  --missed A-B        no frames from A to B ms
    \\  --scale S           the window's scale, such as 1.25 (default 1)
    \\  --light             the light theme
    \\  --reduced           reduced motion from the start
    \\  --png FILE          write the picture
    \\  --trace FILE        write the trace, one JSON object; - is stdout
    \\  --cost              say what it cost on stderr: time and allocations, not the same every run
    \\
    \\Scripts:
    \\
;

const max_steps = 64;

const Args = struct {
    steps_buf: [max_steps]Step = undefined,
    steps_len: usize = 0,
    at: u64 = zui.motion.ms(73),
    hz: u32 = 144,
    missed: [8][2]u64 = undefined,
    missed_len: usize = 0,
    scale: zui.draw.Scale = .one,
    light: bool = false,
    reduced: bool = false,
    png: ?[]const u8 = null,
    trace: ?[]const u8 = null,
    cost: bool = false,
    help: bool = false,
    /// Set with `error.Usage`: what was wrong.
    wrong: []const u8 = "",

    fn steps(a: *const Args) []const Step {
        return a.steps_buf[0..a.steps_len];
    }

    fn add(a: *Args, line: []const u8) error{Usage}!void {
        if (a.steps_len == max_steps) return a.bad("too many steps");
        a.steps_buf[a.steps_len] = Step.parse(line) catch return a.bad(line);
        a.steps_len += 1;
    }

    fn bad(a: *Args, what: []const u8) error{Usage} {
        a.wrong = what;
        return error.Usage;
    }

    fn parse(a: *Args, args: []const []const u8) error{Usage}!void {
        const Option = enum { @"--script", @"--step", @"--at", @"--fps", @"--missed", @"--scale", @"--light", @"--reduced", @"--png", @"--trace", @"--cost", @"--help" };
        var i: usize = 0;
        while (i < args.len) : (i += 1) {
            const option = std.meta.stringToEnum(Option, args[i]) orelse return a.bad(args[i]);
            switch (option) {
                .@"--light" => a.light = true,
                .@"--reduced" => a.reduced = true,
                .@"--cost" => a.cost = true,
                .@"--help" => a.help = true,
                else => {
                    i += 1;
                    if (i == args.len) return a.bad(args[i - 1]);
                    const v = args[i];
                    switch (option) {
                        .@"--script" => for (scripts) |s| {
                            if (!std.mem.eql(u8, s.name, v)) continue;
                            for (s.steps) |line| try a.add(line);
                            break;
                        } else return a.bad(v),
                        .@"--step" => try a.add(v),
                        .@"--at" => a.at = replay.parseMs(v) orelse return a.bad(v),
                        .@"--fps" => {
                            a.hz = std.fmt.parseInt(u32, v, 10) catch return a.bad(v);
                            if (a.hz == 0 or a.hz > 10_000) return a.bad(v);
                        },
                        .@"--missed" => {
                            const from, const to = std.mem.cutScalar(u8, v, '-') orelse return a.bad(v);
                            if (a.missed_len == a.missed.len) return a.bad(v);
                            a.missed[a.missed_len] = .{ replay.parseMs(from) orelse return a.bad(v), replay.parseMs(to) orelse return a.bad(v) };
                            a.missed_len += 1;
                        },
                        .@"--scale" => {
                            const scale = std.fmt.parseFloat(f32, v) catch return a.bad(v);
                            if (!(scale >= 0.5 and scale <= 4)) return a.bad(v);
                            a.scale = .{ .per120 = @round(scale * 120) };
                        },
                        .@"--png" => a.png = v,
                        .@"--trace" => a.trace = v,
                        .@"--light", .@"--reduced", .@"--cost", .@"--help" => unreachable, // taken above
                    }
                },
            }
        }
    }
};

/// What a run gives besides its trace.
const Played = struct { png: ?[]u8, frames: usize };

/// Plays `a`. The trace, if wanted, goes to `trace`; the caller frees the PNG. The harness's own
/// check of every partial frame against a whole one stays on unless the cost is asked for.
fn play(gpa: std.mem.Allocator, a: *const Args, trace: ?*std.Io.Writer, err: ?*std.Io.Writer) !Played {
    var h: Harness = undefined;
    try h.init(gpa, .{
        .size = app.size,
        .scale = a.scale,
        .theme = if (a.light) .light else .dark,
        .motion = !a.reduced,
        .check_every_frame = !a.cost,
    });
    defer h.deinit();
    // snippet: replay
    var state: app.State = .{};
    var r: zui.ui.testing.Replay(app.State) = .{
        .harness = &h,
        .state = &state,
        .view = app.view,
        .steps = a.steps(),
        .schedule = .{ .hz = a.hz, .missed = a.missed[0..a.missed_len] },
    };
    // What the trace follows, by name. Without one, nothing is looked at or written.
    const watch = [_]replay.Watch{
        .{ .name = "selection", .what = .{ .track = &state.selection } },
        .{ .name = "puck", .what = .{ .track = &state.puck } },
        .{ .name = "card", .what = .{ .part = .{ .part = app.rise, .started = &state.played } } },
        .{ .name = "star", .what = .{ .part = .{ .part = app.star, .started = &state.played } } },
    };
    var writing: replay.Trace = if (trace) |w| .init(w, &watch) else undefined;
    if (trace != null) r.trace = &writing;
    // end-snippet
    r.run(a.at) catch |e| {
        if (e == error.NotFound) if (err) |w| try missing(w, &h, a, &r);
        return e;
    };
    if (trace != null) try writing.finish(&r);
    return .{ .png = if (a.png != null) try h.png(gpa) else null, .frames = r.frames };
}

/// Names the step that found no button, and the buttons there are.
fn missing(w: *std.Io.Writer, h: *const Harness, a: *const Args, r: anytype) !void {
    const step = a.steps()[r.next_step];
    try w.print("motion-replay: at {d} ms there is no button \"{s}\". There are:", .{ step.at / std.time.ns_per_ms, step.do.click });
    for (app.presets) |p| try w.print(" \"{s}\"", .{p.label});
    for ([_][]const u8{ "Play card", "Throw puck", "Reduce motion", "Allow motion" }) |label| {
        if (h.ui.find(.button, label) != null) try w.print(" \"{s}\"", .{label});
    }
    try w.writeAll("\n");
}

/// Runs it from the command line.
pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const argv = try init.minimal.args.toSlice(init.arena.allocator());
    var err_buf: [1024]u8 = undefined;
    var err_file: std.Io.File.Writer = .init(.stderr(), io, &err_buf);
    const err = &err_file.interface;
    defer err.flush() catch {};

    var a: Args = .{};
    const words = try init.arena.allocator().alloc([]const u8, argv.len - 1);
    for (words, argv[1..]) |*word, arg| word.* = arg;
    a.parse(words) catch {
        try err.print("motion-replay: can't use \"{s}\"; --help says what can be\n", .{a.wrong});
        try err.flush();
        std.process.exit(2);
    };
    if (a.help) {
        var out_buf: [4096]u8 = undefined;
        var out: std.Io.File.Writer = .init(.stdout(), io, &out_buf);
        try out.interface.writeAll(usage);
        for (scripts) |s| try out.interface.print("  {s: <10} {s}\n", .{ s.name, s.about });
        return out.interface.flush();
    }

    var counting: std.testing.FailingAllocator = .init(init.gpa, .{});
    const gpa = counting.allocator();
    const before = zui.os.sys.monoNs();
    var text: std.Io.Writer.Allocating = .init(init.gpa);
    defer text.deinit();
    const played = play(gpa, &a, if (a.trace != null) &text.writer else null, err) catch |e| {
        if (e == error.BadOrder) try err.writeAll("motion-replay: the steps must be in order of time\n");
        if (e == error.BadOrder or e == error.NotFound) {
            try err.flush();
            std.process.exit(1);
        }
        return e;
    };
    const took = zui.os.sys.monoNs() - before;
    defer if (played.png) |bytes| gpa.free(bytes);
    if (a.png) |path| try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = played.png.? });
    if (a.trace) |path| {
        if (std.mem.eql(u8, path, "-")) {
            try std.Io.File.stdout().writeStreamingAll(io, text.written());
        } else try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = text.written() });
    }
    if (a.cost) try err.print("{{\"frames\":{d},\"elapsed_us\":{d},\"allocations\":{d},\"allocated_bytes\":{d}}}\n", .{
        played.frames, took / std.time.ns_per_us, counting.allocations, counting.allocated_bytes,
    });
}

const testing = std.testing;

fn playWords(words: []const []const u8, trace: *std.Io.Writer) !Played {
    var a: Args = .{ .png = "" };
    try a.parse(words);
    return play(testing.allocator, &a, trace, null);
}

test "every named script plays, and the same arguments give the same picture and trace" {
    for (scripts) |s| {
        var traces: [2]std.Io.Writer.Allocating = .{ .init(testing.allocator), .init(testing.allocator) };
        defer for (&traces) |*t| t.deinit();
        var pngs: [2]?[]u8 = .{ null, null };
        defer for (pngs) |p| if (p) |bytes| testing.allocator.free(bytes);
        const words = [_][]const u8{ "--script", s.name, "--at", "73", "--fps", "60", "--scale", "1.25", "--cost" };
        // The second one measures itself, which changes nothing but how long it takes.
        for (&traces, &pngs, 0..) |*t, *p, i| p.* = (try playWords(words[0 .. words.len - 1 + i], &t.writer)).png;
        try testing.expectEqualStrings(traces[0].written(), traces[1].written());
        try testing.expectEqualSlices(u8, pngs[0].?, pngs[1].?);
        const doc = try std.json.parseFromSlice(std.json.Value, testing.allocator, traces[0].written(), .{});
        defer doc.deinit();
        try testing.expectEqual(@as(i64, 73 * std.time.ns_per_ms), doc.value.object.get("ends_ns").?.integer);
    }
}

test "the picture at 168 ms is the same at 60 Hz, at 240 Hz and with frames missed" {
    var first: ?[]u8 = null;
    defer if (first) |bytes| testing.allocator.free(bytes);
    for ([_][]const []const u8{
        &.{ "--script", "reversal", "--at", "168", "--fps", "240" },
        &.{ "--script", "reversal", "--at", "168", "--fps", "60" },
        &.{ "--script", "reversal", "--at", "168", "--missed", "20-160" },
    }) |words| {
        var none: std.Io.Writer.Discarding = .init(&.{});
        const png = (try playWords(words, &none.writer)).png.?;
        if (first) |want| {
            defer testing.allocator.free(png);
            try testing.expectEqualSlices(u8, want, png);
        } else first = png;
    }
}

test "what can't be used is named" {
    for ([_][]const []const u8{ &.{"--fast"}, &.{ "--at", "-1" }, &.{"--at"}, &.{ "--fps", "0" }, &.{ "--step", "5 fly" }, &.{ "--script", "none" }, &.{ "--scale", "nan" }, &.{ "--missed", "5" } }) |words| {
        var a: Args = .{};
        try testing.expectError(error.Usage, a.parse(words));
        try testing.expectEqualStrings(words[words.len - 1], a.wrong);
    }
    var buf: [512]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    var a: Args = .{};
    try a.parse(&.{ "--step", "10 click Slow" });
    try testing.expectError(error.NotFound, play(testing.allocator, &a, null, &w));
    try testing.expect(std.mem.find(u8, w.buffered(), "\"Slow\". There are: \"Smooth\"") != null);
}

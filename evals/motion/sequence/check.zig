//! Checks an answer to PROMPT.md. Exit 0: correct, and stdout says so. 1: wrong, and stderr says what and
//! where to look.

const std = @import("std");
const zui = @import("zui");
const answer = @import("answer");

const ms = zui.motion.ms;
const testing = zui.ui.testing;

fn wrong(comptime fmt: []const u8, args: anytype) noreturn {
    std.debug.print("sequence: wrong: " ++ fmt ++ "\n", args);
    std.process.exit(1);
}

const App = struct {
    h: testing.Harness,
    s: answer.State,
    r: testing.Replay(answer.State),

    fn start(a: *App, gpa: std.mem.Allocator, steps: []const testing.replay.Step, hz: u32) !void {
        try a.h.init(gpa, .{ .size = .{ 260, 140 } });
        a.s = .{};
        a.r = .{ .harness = &a.h, .state = &a.s, .view = answer.view, .steps = steps, .schedule = .{ .hz = hz } };
    }

    fn at(a: *App, t: u64) !f32 {
        try a.r.run(t);
        return answer.shown(&a.s, a.h.now);
    }
};

/// Runs every check in turn.
pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    const click = [_]testing.replay.Step{.{ .at = ms(3), .do = .{ .click = "Save" } }};
    var a: App = undefined;
    try a.start(gpa, &click, 144);
    defer a.h.deinit();
    const in = try a.at(ms(103));
    if (!(in > 0 and in < 1)) wrong("100 ms after the click it shows {d:.2}; it should be coming in", .{in});
    if (!a.h.ui.needsFrame()) wrong("100 ms after the click it moves, but asks for no frame (Ui.show, Ui.progress or Ui.request)", .{});
    if (a.h.damage_total.isEmpty()) wrong("100 ms after the click nothing is drawn", .{});
    if (try a.at(ms(203)) != 1) wrong("200 ms after the click it isn't all there", .{});

    // Time for the button's own fade to end.
    _ = try a.at(ms(600));
    const frames = a.r.frames;
    _ = try a.at(ms(2100));
    const drawn = a.r.frames - frames - 1; // the replay asks for one itself
    if (drawn > 0) wrong("while the notice stays, {d} frames were drawn in 1.5 s and nothing moved: say when to look again instead of asking for every frame (a Sample's next through Ui.show, or Ui.request(.{{ .at = t }}))", .{drawn});
    const due = a.h.ui.deadline() orelse wrong("while the notice stays, nothing wakes the app to take it away (Ui.request(.{{ .at = t }}))", .{});
    const want = a.h.now + ms(103); // 2203 ms: the click plus 2.2 s
    if (due != want) wrong("it wakes {d:.2} ms after the click to go away, not 2200: it starts with a frame, not with the click (Ui.eventTime)", .{2200 + (@as(f64, @floatFromInt(due)) - @as(f64, @floatFromInt(want))) / std.time.ns_per_ms});

    const going = try a.at(ms(2353));
    if (!(going > 0 and going < 1)) wrong("2350 ms after the click it shows {d:.2}; it should be going", .{going});
    if (try a.at(ms(2503)) != 0) wrong("2500 ms after the click it isn't gone", .{});
    _ = try a.at(ms(2600));
    if (a.h.ui.needsFrame() or a.h.ui.deadline() != null) wrong("once it is gone it still asks for frames", .{});

    // Started over half way through.
    var b: App = undefined;
    try b.start(gpa, &.{ click[0], .{ .at = ms(1003), .do = .{ .click = "Save" } } }, 60);
    defer b.h.deinit();
    if (try b.at(ms(2903)) != 1) wrong("clicked again after a second, it is gone 1.9 s after the second click", .{});
    try std.Io.File.stdout().writeStreamingAll(init.io, "sequence: correct\n");
}

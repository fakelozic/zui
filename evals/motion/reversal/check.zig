//! Checks an answer to PROMPT.md. Exit 0: correct, and stdout says so. 1: wrong, and stderr says what and
//! where to look.

const std = @import("std");
const zui = @import("zui");
const answer = @import("answer");

const ms = zui.motion.ms;
const testing = zui.ui.testing;
const Step = testing.replay.Step;
const Schedule = testing.replay.Schedule;

const steps = [_]Step{
    .{ .at = 0, .do = .{ .click = "Three" } },
    .{ .at = ms(95), .do = .{ .click = "One" } },
};

/// One run to `until`; what `look` makes of it.
fn run(gpa: std.mem.Allocator, schedule: Schedule, motion: bool, until: u64) !struct { x: f32, before: f32, idle: bool } {
    var h: testing.Harness = undefined;
    try h.init(gpa, .{ .size = .{ 360, 120 }, .motion = motion });
    defer h.deinit();
    var s: answer.State = .{};
    var r: testing.Replay(answer.State) = .{ .harness = &h, .state = &s, .view = answer.view, .steps = &steps, .schedule = schedule };
    try r.run(until);
    return .{
        .x = answer.marker(&s, h.now),
        .before = answer.marker(&s, h.now -| 1),
        .idle = !h.ui.needsFrame() and h.ui.deadline() == null,
    };
}

fn wrong(comptime fmt: []const u8, args: anytype) noreturn {
    std.debug.print("reversal: wrong: " ++ fmt ++ "\n", args);
    std.process.exit(1);
}

/// Runs every check in turn.
pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    const half = (try run(gpa, .{ .hz = 144 }, true, ms(73))).x;
    if (!(half > 10 and half < 190)) wrong("73 ms after choosing Three the marker is at {d:.1}; it should be on its way from 0 to 200 (Ui.animate)", .{half});

    // Where it is at the click, seen from both sides of it, and how fast.
    const just = [_]f32{ (try run(gpa, .{ .hz = 1000 }, true, ms(94))).x, (try run(gpa, .{ .hz = 1000 }, true, ms(95))).x, (try run(gpa, .{ .hz = 1000 }, true, ms(96))).x };
    const in = just[1] - just[0];
    const out = just[2] - just[1];
    if (@abs(in) > 6 or @abs(out) > 6) wrong("at the second click the marker jumps: {d:.2}, {d:.2}, {d:.2} at 94, 95 and 96 ms", .{ just[0], just[1], just[2] });
    if (@abs(in - out) > 0.5) wrong("at the second click it loses its speed: {d:.2} px in the ms before and {d:.2} in the ms after (Track.to keeps it)", .{ in, out });

    for ([_]u64{ 73, 120, 168, 250 }) |at| {
        const want = (try run(gpa, .{ .hz = 144 }, true, ms(at))).x;
        for ([_]Schedule{ .{ .hz = 60 }, .{ .hz = 144, .missed = &.{.{ ms(1), ms(118) }} } }, [_][]const u8{ "at 60 Hz", "with frames missed" }) |schedule, name| {
            const got = (try run(gpa, schedule, true, ms(at))).x;
            if (@abs(got - want) > 0.01) wrong("at {d} ms the marker is at {d:.2} at 144 Hz but at {d:.2} {s}: the motion starts with a frame, not with the click (Ui.animate, or Ui.eventTime for a track's edits)", .{ at, want, got, name });
        }
    }
    const end = try run(gpa, .{ .hz = 144 }, true, ms(3000));
    if (end.x != 0) wrong("3 s later it is at {d}, not on 0", .{end.x});
    if (!end.idle) wrong("3 s later it still asks for frames", .{});

    const still = try run(gpa, .{ .hz = 144 }, false, ms(20));
    if (still.x != 200) wrong("with reduced motion it is at {d:.1} 20 ms after the click, not on 200", .{still.x});
    if (!still.idle) wrong("with reduced motion it still asks for frames", .{});
    try std.Io.File.stdout().writeStreamingAll(init.io, "reversal: correct\n");
}

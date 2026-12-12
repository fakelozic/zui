//! Checks an answer to PROMPT.md. Exit 0: correct, and stdout says so. 1: wrong, and stderr says what and
//! where to look.

const std = @import("std");
const zui = @import("zui");
const Scroll = @import("answer").Scroll;

const motion = zui.motion;
const ms = motion.ms;

const start = ms(5000);

fn wrong(comptime fmt: []const u8, args: anytype) noreturn {
    std.debug.print("fling: wrong: " ++ fmt ++ "\n", args);
    std.process.exit(1);
}

/// Dragged from `from` at `speed` px/s for 64 ms, held still for `held` ns, let go.
fn thrown(from: f32, speed: f32, held: u64) struct { Scroll, u64 } {
    var s: Scroll = .init(600);
    for (0..9) |i| s.drag(from + speed * 0.008 * @as(f32, @floatFromInt(i)), start + ms(8 * i));
    const let_go = start + ms(64) + held;
    s.release(let_go);
    return .{ s, let_go };
}

/// The sample `after` ns after the release, with a frame every `step` ns before it.
fn at(from: f32, speed: f32, step: u64, after: u64) motion.Sample {
    var s, const let_go = thrown(from, speed, 0);
    var t: u64 = 0;
    while (t < after) : (t += step) _ = s.frame(let_go + t);
    return s.frame(let_go + after);
}

/// Runs every check in turn.
pub fn main(init: std.process.Init) !void {
    // In the middle: on at the drag's speed, slower and slower, to a stop.
    const first = at(0, 500, ms(4), ms(1));
    if (first.value <= 32) wrong("1 ms after it is let go at 500 px/s it hasn't moved on from 32 (Grip.velocity, Track.fling)", .{});
    if (@abs(first.velocity - 500) > 25) wrong("1 ms after it is let go at 500 px/s it goes at {d:.0} px/s", .{first.velocity});
    const later = at(0, 500, ms(4), ms(300));
    if (!(later.velocity > 0 and later.velocity < 400)) wrong("300 ms after it is let go at 500 px/s it goes at {d:.0} px/s; it should have slowed down", .{later.velocity});
    const rest = at(0, 500, ms(16), ms(20_000));
    if (rest.next != .rest) wrong("20 s later it still isn't at rest", .{});
    if (!(rest.value > 100 and rest.value < 600)) wrong("let go at 500 px/s at 32 it stops at {d:.1}", .{rest.value});

    // Held still first.
    var held, const let_go = thrown(0, 500, ms(400));
    const stayed = held.frame(let_go + ms(50));
    if (@abs(stayed.value - 32) > 0.01) wrong("the finger stood still for 400 ms before it let go, and it flew to {d:.1} anyway (Grip.velocity takes the time of the release)", .{stayed.value});

    // Past each end and back.
    for ([_]f32{ 0, 600 }, [_]f32{ 400, 200 }, [_]f32{ -2000, 2000 }) |end, from, speed| {
        var furthest: f32 = 0;
        var t: u64 = 0;
        while (t < ms(1500)) : (t += ms(5)) {
            const v = at(from, speed, ms(5), t).value;
            furthest = @max(furthest, if (end == 0) -v else v - end);
        }
        if (furthest < 5) wrong("thrown at {d} px/s from {d} it gets {d:.1} px past {d}; it should pass it and come back (Track.keepWithin)", .{ speed, from, furthest, end });
        const back = at(from, speed, ms(16), ms(5000));
        if (back.value != end or back.next != .rest) wrong("thrown past {d} it is at {d} 5 s later, {s}", .{ end, back.value, if (back.next == .rest) "at rest" else "still asking for frames" });
        for ([_]u64{ 120, 250, 400 }) |look| {
            const want = at(from, speed, ms(1), ms(look));
            for ([_]u64{ 7, 16, 1000 }) |step| {
                const got = at(from, speed, ms(step), ms(look));
                if (@abs(got.value - want.value) > 0.01) wrong("{d} ms after the release it is at {d:.2} with a frame every ms but at {d:.2} with one every {d} ms: the turn at the end depends on which frame sees it (Track.keepWithin works out when it passed)", .{ look, want.value, got.value, step });
            }
        }
    }
    try std.Io.File.stdout().writeStreamingAll(init.io, "fling: correct\n");
}

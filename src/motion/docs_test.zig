//! The code on docs/concepts/motion.md, compiled and run.

const std = @import("std");
const testing = std.testing;
const motion = @import("root.zig");

const ms = motion.ms;

// shows: Track.to Track.sample Track.init Spring.snappy Tolerance.pixels Sample Next ms
// snippet: reversal
test "a selection that changes its mind" {
    // In logical pixels, so it rests once it is within a twentieth of one.
    var x: motion.Track = try .init(0, .{ .spring = .snappy, .tolerance = .pixels });

    const pressed = ms(1000); // any monotonic time
    try x.to(240, pressed);

    // 95 ms later the user picks another item. The frame that shows it may come later: give the
    // time of the click, not of the frame.
    const changed = pressed + ms(95);
    const before = x.sample(changed);
    try x.to(80, changed);
    const after = x.sample(changed);
    try testing.expectEqual(before.value, after.value); // it doesn't jump
    try testing.expectEqual(before.velocity, after.velocity); // nor does its speed

    // At any later time, in any order, as often as you like:
    switch (x.sample(changed + ms(73)).next) {
        .frame => {}, // moving: draw again at the next frame
        .at => unreachable, // waiting: sleep until then
        .rest => unreachable, // there: sleep until something happens
    }
    const end = x.sample(changed + ms(2000));
    try testing.expectEqual(@as(f32, 80), end.value); // exactly
    try testing.expectEqual(motion.Next.rest, end.next);
}
// end-snippet

// shows: Track.fling Track.keepWithin Track.crossing Decay Decay.distance Grip.add Grip.velocity
// snippet: fling
/// A list's offset after the finger lets go, kept between its ends.
const Scroll = struct {
    offset: motion.Track = .{ .tolerance = .pixels },
    grip: motion.Grip = .{},
    end: f32 = 900,

    fn dragged(s: *Scroll, to: f32, at: u64) !void {
        s.grip.add(at, to);
        try s.offset.jump(to);
    }

    fn released(s: *Scroll, at: u64) !void {
        try s.offset.fling(s.grip.velocity(at), .{}, at);
        s.grip.reset();
    }

    fn frame(s: *Scroll, now: u64) !motion.Sample {
        // Past an end it springs back, from the moment and speed it passed it.
        _ = try s.offset.keepWithin(0, s.end, now);
        return s.offset.sample(now);
    }
};
// end-snippet

// shows: Part Part.overlap Part.stagger Timeline.init Timeline.next Timeline.sample Timeline.done
// snippet: sequence
/// A card that comes in, then its title, then three rows one after the other.
const card: motion.Part = .{ .length = ms(240) };
const title = card.overlap(ms(120), ms(180)); // starts 120 ms before the card is done
const rows = title.after(ms(40), ms(160)); // 40 ms after the title is
const entrance = [_]motion.Part{ card, title, rows, rows.stagger(1, ms(50)), rows.stagger(2, ms(50)) };
// end-snippet

// shows: Keyframes.init Keyframes.sample motion.Key Curve
// snippet: keyframes
/// A notice that drops in, stays for two seconds, and fades: nothing is drawn while it stays.
const notice = [_]motion.Key{
    .{ .at = 0, .value = 0 },
    .{ .at = ms(200), .value = 1, .curve = .ease_out },
    .{ .at = ms(2200), .value = 1 },
    .{ .at = ms(2500), .value = 0, .curve = .ease_in },
};
// end-snippet

// shows: mix Pose Pose.transform Sample.map motion.unit Transform.corners
// snippet: share
/// Everything about a tile, from one progress value.
const Look = struct { opacity: f32, width: f32, pose: motion.Pose };

fn look(progress: motion.Sample) Look {
    const hidden: Look = .{ .opacity = 0, .width = 80, .pose = .{ .y = 24, .angle = -0.2 } };
    const shown: Look = .{ .opacity = 1, .width = 120, .pose = .{} };
    var l = motion.mix(hidden, shown, progress.value);
    l.opacity = motion.unit(l.opacity); // a bouncy spring passes 1
    return l;
}
// end-snippet

// shows: Curve Curve.Custom Track.tween
// snippet: custom-curve
/// Goes a little too far, then comes back.
const back: motion.Curve = .{ .custom = .{ .value = backValue, .slope = backSlope } };

fn backValue(t: f64) f64 {
    const u = t - 1;
    return 1 + 2.7 * u * u * u + 1.7 * u * u;
}

fn backSlope(t: f64) f64 {
    const u = t - 1;
    return 8.1 * u * u + 3.4 * u;
}
// end-snippet

test "docs: a fling past the end comes back to it, whatever frame asks" {
    var want: ?motion.Sample = null;
    for ([_]u64{ 4, 7, 16, 250 }) |step| {
        var s: Scroll = .{};
        for (0..8) |i| try s.dragged(@floatFromInt(700 + i * 10), ms(i * 8));
        try s.released(ms(56));
        var t = ms(56);
        while (t < ms(400)) : (t += ms(step)) _ = try s.frame(t);
        const at400 = try s.frame(ms(400));
        // The same at 400 ms, whether the frame before came 4 ms or 250 ms earlier.
        if (want) |w| try testing.expectEqual(w, at400);
        want = at400;
        try testing.expect(at400.value > 900 and at400.velocity < 0); // out, and on its way back
        try testing.expectEqual(@as(f32, 900), (try s.frame(ms(9000))).value);
    }
}

test "docs: the entrance runs in order, and is asked for nothing once done" {
    const t: motion.Timeline = try .init(&entrance);
    const origin = ms(500);
    try testing.expectEqual(ms(600), t.length);
    try testing.expectEqual(motion.Next.frame, t.next(origin, origin));
    try testing.expectEqual(@as(f32, 0), t.sample(1, origin, origin + ms(120)).value);
    try testing.expect(t.sample(1, origin, origin + ms(121)).value > 0);
    try testing.expect(!t.done(origin, origin + ms(599)));
    try testing.expectEqual(motion.Next.rest, t.next(origin, origin + t.length));
}

test "docs: the notice sleeps while it stays" {
    const k: motion.Keyframes = try .init(&notice);
    try testing.expectEqual(motion.Next{ .at = ms(2200) }, k.sample(0, ms(200)).next);
    try testing.expectEqual(@as(f32, 1), k.sample(0, ms(1000)).value);
    try testing.expectEqual(motion.Next.frame, k.sample(0, ms(2200)).next);
    try testing.expectEqual(@as(f32, 0), k.sample(0, ms(2500)).value);
}

test "docs: one progress drives opacity, width and a pose; a custom curve passes the end" {
    try testing.expectEqual(Look{ .opacity = 1, .width = 120, .pose = .{} }, look(.{ .value = 1 }));
    const far = look(.{ .value = 1.1 });
    try testing.expect(far.opacity == 1 and far.width > 120 and far.pose.angle > 0);
    var t: motion.Track = .{};
    try t.tween(1, ms(300), back, 0);
    try testing.expect(t.sample(ms(220)).value > 1);
    try testing.expectEqual(@as(f32, 1), t.sample(ms(300)).value);
}

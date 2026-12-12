//! curves: `zui.motion` without the rest of zui. No `Ui`, no window, no draw list: the app owns its
//! times, asks for samples, and draws with its own renderer, which here is a terminal's characters.
//!
//! `zig build examples`, then `zig-out/bin/curves`: a spring that turns round at 95 ms, and a fling
//! that meets an end, each as a graph of its value from top to bottom of the time.

const std = @import("std");
const zui = @import("zui");

const motion = zui.motion;
const ms = motion.ms;

// shows: Track Track.sample Sample Next unmix
// snippet: own-renderer
/// Anything that can draw can use a track: this renderer knows characters, not pixels.
const Plot = struct {
    out: *std.Io.Writer,
    from: f32,
    to: f32,

    const width = 56;

    /// One line per `step` of time until the track rests. Samples are only read, so the same track
    /// can be drawn again, at other times, or by someone else at once.
    fn track(p: Plot, t: motion.Track, start: u64, step: u64) !void {
        var now = start;
        while (true) : (now += step) {
            const s = t.sample(now);
            var line: [width]u8 = @splat(' ');
            line[0] = '|';
            line[width - 1] = '|';
            const x = motion.unit(motion.unmix(p.from, p.to, s.value)) * (width - 1);
            line[@round(x)] = 'o';
            try p.out.print("{d: >5} ms  {s}  {d: >7.1}  {d: >8.1}/s\n", .{ (now - start) / std.time.ns_per_ms, &line, s.value, s.velocity });
            if (s.next == .rest) return;
        }
    }
};
// end-snippet

/// Draws both graphs.
pub fn main(init: std.process.Init) !void {
    var buf: [4096]u8 = undefined;
    var out: std.Io.File.Writer = .init(.stdout(), init.io, &buf);
    try graphs(&out.interface);
    try out.interface.flush();
}

fn graphs(out: *std.Io.Writer) !void {
    // Any start will do; a real app has a monotonic clock's.
    const start = ms(1000);
    var choice: motion.Track = try .init(0, .{ .spring = .snappy, .tolerance = .pixels });
    try choice.to(240, start);
    try out.writeAll("To 240, and back to 80 at 95 ms:\n");
    const turned = start + ms(95);
    try choice.to(80, turned);
    try (Plot{ .out = out, .from = 0, .to = 240 }).track(choice, turned, ms(25));

    var ball: motion.Track = try .init(40, .{ .tolerance = .pixels });
    try ball.fling(1400, .{}, start);
    const end = 300;
    // The moment it passes the end is worked out, so no frame has to see it.
    const met = ball.crossing(end) orelse return error.NeverMet;
    _ = try ball.keepWithin(0, end, met);
    try out.print("\nThrown at 1400/s; past {d} after {d} ms, then:\n", .{ end, (met - start) / std.time.ns_per_ms });
    try (Plot{ .out = out, .from = 0, .to = 400 }).track(ball, met, ms(25));
}

test "both graphs end at rest on their targets" {
    var buf: [16 * 1024]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try graphs(&w);
    var lines = std.mem.splitSequence(u8, w.buffered(), "\n\n");
    for ([_][]const u8{ "80.0       0.0/s", "300.0       0.0/s" }) |last| {
        try std.testing.expect(std.mem.endsWith(u8, std.mem.trimEnd(u8, lines.next().?, "\n"), last));
    }
}

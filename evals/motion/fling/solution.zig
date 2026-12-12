//! A working answer.

const zui = @import("zui");
const motion = zui.motion;

pub const Scroll = struct {
    offset: motion.Track = .{ .tolerance = .pixels },
    grip: motion.Grip = .{},
    end: f32,

    pub fn init(end: f32) Scroll {
        return .{ .end = end };
    }

    pub fn drag(s: *Scroll, to: f32, at: u64) void {
        s.grip.add(at, to);
        s.offset.jump(to) catch {}; // not a number: it stays
    }

    pub fn release(s: *Scroll, at: u64) void {
        s.offset.fling(s.grip.velocity(at), .{}, at) catch {};
        s.grip.reset();
    }

    pub fn frame(s: *Scroll, now: u64) motion.Sample {
        _ = s.offset.keepWithin(0, s.end, now) catch unreachable; // both ends are numbers
        return s.offset.sample(now);
    }
};

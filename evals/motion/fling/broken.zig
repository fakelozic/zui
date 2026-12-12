//! Wrong on purpose: it looks for the end in the frames. The spring back starts at the first frame that
//! finds it past the end, so a late frame gives another motion.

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
        s.offset.jump(to) catch {};
    }

    pub fn release(s: *Scroll, at: u64) void {
        s.offset.fling(s.grip.velocity(at), .{}, at) catch {};
        s.grip.reset();
    }

    pub fn frame(s: *Scroll, now: u64) motion.Sample {
        const here = s.offset.sample(now);
        if (here.value > s.end) s.offset.to(s.end, now) catch {};
        if (here.value < 0) s.offset.to(0, now) catch {};
        return s.offset.sample(now);
    }
};

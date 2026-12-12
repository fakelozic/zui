//! Builds, and fails the check: it stops where it is let go. Make it fly.

const zui = @import("zui");

pub const Scroll = struct {
    offset: f32 = 0,
    end: f32,

    pub fn init(end: f32) Scroll {
        return .{ .end = end };
    }

    pub fn drag(s: *Scroll, to: f32, at: u64) void {
        _ = at;
        s.offset = to;
    }

    pub fn release(s: *Scroll, at: u64) void {
        _ = s;
        _ = at;
    }

    pub fn frame(s: *Scroll, now: u64) zui.motion.Sample {
        _ = now;
        return .{ .value = s.offset };
    }
};

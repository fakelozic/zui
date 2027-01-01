//! How much work a file may still ask for.
//!
//! An icon's file is written by somebody else, and it is painted in the thread that draws the window. So whatever goes over something
//! in the file pays for it here first, each time it does: bytes, points, edges, pixels. What isn't paid for is how a small file holds
//! everything up: it is enough to point at one long path a thousand times.

/// A purse. One unit is about what it takes to paint over one pixel, a billionth of a second or so.
pub const Work = struct {
    /// What is still in it.
    left: u64,

    /// Pays for what comes next.
    pub fn spend(w: *Work, n: u64) error{TooMuch}!void {
        if (n > w.left) return error.TooMuch;
        w.left -= n;
    }
};

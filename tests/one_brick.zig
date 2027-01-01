//! An app that takes one layer of zui and no other (scripts/check-consumer.sh builds and runs it).

const std = @import("std");
const motion = @import("motion");

/// A spring comes to where it was sent. That is all there is to see.
pub fn main() !void {
    var x: motion.Track = .{};
    try x.to(1, 0);
    if (@abs(x.value(10 * std.time.ns_per_s) - 1) > 0.001) return error.NeverArrived;
}

//! zui.motion: animation as maths. Values that depend only on their last edit and the time asked
//! for, with nothing drawn, no clock read and no memory allocated.
//!
//! - `Track`: one number the app animates: `to` a target on a spring, `fling` it, `tween` it, `stop`
//!   it. Turning round half way keeps its place and speed (track.zig).
//! - `Tracks`: the same for a colour, a rectangle, a point (tracks.zig).
//! - `Spring`, `Decay`, `Curve`, `Tolerance`: how it moves, and when it is there.
//! - `Timeline`, `Part`, `Keyframes`: motion whose course is known: one after the other, together,
//!   overlapping, staggered, round after round (timeline.zig).
//! - `Clock`: a timeline's own time: pause, seek, rate (clock.zig).
//! - `mix`, `unmix`, `Sample.map`: many properties from one sample. `rubber`, `unrubber`: a drag past an end. `Transform`, `Pose`: 2D
//!   transforms.
//! - `Grip`: how fast a drag was going when it was let go.
//!
//! Every time is an absolute `u64` of ns, every velocity is per second. A `Sample` says whether the
//! thing is at rest, waits for a time, or needs the next frame (`Next`).
//!
//! **Independent.** This layer imports only the standard library: use it with any renderer and any
//! loop. `zui.Ui` joins it to a window (`Ui.animate`, `Ui.follow`, `Ui.progress`).
//!
//! See docs/concepts/motion.md.

const std = @import("std");

/// Units, samples and what they need next.
pub const time = @import("time.zig");
/// Easing curves.
pub const curve = @import("curve.zig");
/// Springs and flings.
pub const spring = @import("spring.zig");
/// The animated number.
pub const track = @import("track.zig");
/// Several animated numbers in one value.
pub const tracks = @import("tracks.zig");
/// A timeline's own time.
pub const clock = @import("clock.zig");
/// Parts, timelines and keyframes.
pub const timeline = @import("timeline.zig");
/// Going between two values.
pub const map = @import("map.zig");
/// 2D transforms.
pub const transform = @import("transform.zig");
/// The speed of a drag.
pub const grip = @import("grip.zig");

/// What a motion call can refuse.
pub const Error = time.Error;
/// What something is at one instant.
pub const Sample = time.Sample;
/// When to look again.
pub const Next = time.Next;
/// A value and its velocity in full precision.
pub const State = time.State;
/// Milliseconds as ns.
pub const ms = time.ms;
/// The largest value taken.
pub const max_magnitude = time.max_magnitude;
/// How something gets from 0 to 1.
pub const Curve = curve.Curve;
/// How a spring moves.
pub const Spring = spring.Spring;
/// How a fling slows down.
pub const Decay = spring.Decay;
/// When a spring or a fling counts as there.
pub const Tolerance = spring.Tolerance;
/// One animated number.
pub const Track = track.Track;
/// An animated value of several numbers: a colour, a rectangle.
pub const Tracks = tracks.Tracks;
/// A timeline's own time.
pub const Clock = clock.Clock;
/// One piece of a timeline.
pub const Part = timeline.Part;
/// Parts that belong together.
pub const Timeline = timeline.Timeline;
/// When the round that runs now began, for what comes round again.
pub const round = timeline.round;
/// A value at a time.
pub const Key = timeline.Key;
/// A value through a row of keys.
pub const Keyframes = timeline.Keyframes;
/// Part of the way between two values of any type made of floats.
pub const mix = map.mix;
/// How far a number is between two others.
pub const unmix = map.unmix;
/// A number cut to 0 to 1.
pub const unit = map.unit;
/// A dragged number held between two ends by a rubber band.
pub const rubber = map.rubber;
/// The drag a rubber band turned into a number.
pub const unrubber = map.unrubber;
/// A 2D affine transform.
pub const Transform = transform.Transform;
/// A transform by its parts.
pub const Pose = transform.Pose;
/// The smallest box around some points.
pub const bounds = transform.bounds;
/// How fast a drag is going.
pub const Grip = grip.Grip;

test {
    std.testing.refAllDecls(@This());
    inline for (.{ Sample, Next, Curve, Spring, spring.Wave, Decay, Tolerance, Track, Clock, Part, Timeline, Keyframes, Transform, Pose, Grip }) |T| std.testing.refAllDecls(T);
    _ = @import("tests.zig");
    _ = @import("docs_test.zig");
}

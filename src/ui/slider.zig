//! The slider's numbers: how an `f32` the app owns maps to a place on a rail, and what a press, a
//! drag, a key or a cancel does to it. No drawing, no layout and no input of its own: the `Ui`
//! that owns the slider finds what was hit, holds the capture and the focus, and calls in here
//! with the rail it drew and the action it got. Only `std` is imported, nothing allocates, and
//! the only state is a 16-byte `Gesture` kept while the pointer holds the thumb.
//!
//! It is private to the UI package (phase 3a, assignment E). `ui.slider("Volume", &s.volume, .{})`
//! is built on it later.
//!
//! ## The rules
//!
//! - **Range.** `min` to `max`, 0 to 1 by default. Values change only through an action here,
//!   and every action but cancel leaves a finite value inside the range (cancel puts back the
//!   app's own value). A value the app puts outside the range is shown at the nearer end and is
//!   left alone until the user acts on the slider; that action starts from the nearer end (so
//!   Right on 5 in 0–1 gives 1).
//! - **Steps.** With no `step` the pointer moves continuously. With a positive `step` the stops
//!   are `min`, `min + step`, `min + 2·step`, … and always `max` as well, even when the range is not
//!   a whole number of steps (0–100 by 30 stops at 0, 30, 60, 90 and 100). Qt and GTK also let a
//!   step end at the maximum; HTML's range input doesn't, and its last stop would be 90, with a
//!   thumb that never reaches the end of its rail. Halfway between two stops goes to the upper one.
//!   A range within one part in a million of a whole number of steps counts as whole, so
//!   0–0.1 by 0.01 (10.0000004 steps in `f32`) has 11 stops. The tolerance is capped at
//!   0.001 of a step so it cannot swallow a sizeable fraction of a step on a long range.
//! - **Keys.** Increase and Decrease go to the next stop up or down, Home to `min`, End to `max`.
//!   A key repeat moves exactly like a press; a release does nothing. With no `step` a key moves
//!   1% of the range: HTML's default step of 1 on its default 0–100, and Qt's single step of 1 on
//!   its default 0–99. Each key works out its result from the stop index, not by adding to the
//!   value, so a hundred presses from 0 land on exactly 1 and 37 on exactly `0.37` (as an `f32`).
//!   A value between stops goes to the neighbouring stop, not one step further.
//! - **Track press.** A press on the rail outside the thumb moves the thumb's centre to the
//!   pointer at once, and the drag goes on from there (GTK 4's default, HTML, egui).
//! - **Thumb press.** A press on the thumb changes nothing. The drag keeps the distance between
//!   the pointer and the thumb's centre, so a thumb grabbed at its edge doesn't jump.
//! - **Drag.** The value follows the pointer along the rail and stays at an end while the pointer
//!   is past it, on either side. Each move uses the rail as it is now, so a rail that moved or
//!   resized under a drag maps the next move by its new place. A move to the position the drag
//!   already handled changes nothing, so a change the app made meanwhile stands until the
//!   pointer really moves. A release is a last move: the position it carries counts, also when
//!   press, moves and release all arrive between two frames.
//! - **Cancel** (Escape while dragging, or capture lost: the compositor took the pointer, the
//!   slider was disabled or disappeared). It undoes the drag and puts back the value from before
//!   the press, like a button that was pressed and then cancelled does nothing. If the app changed
//!   the value since the drag last set it, or the drag never set it, cancel does nothing. A value
//!   that was not finite before a drag that set it comes back as the value the slider showed for
//!   it (NaN and -inf as `min`, +inf as `max`), never as itself. Escape with no drag going on is
//!   not the slider's: let it go on to the scope.
//! - **Changes.** Every function that can write returns true only when the value really changed
//!   (`==`, so 0 and -0 are the same; a NaN before is always a change).
//! - **Disabled.** A press starts nothing, keys and moves change nothing. Cancel still undoes a
//!   drag, so an owner that disables a slider mid-drag calls `cancel`.
//!
//! ## Invalid input
//!
//! | Input | What happens |
//! | --- | --- |
//! | `min` or `max` NaN or infinite | The slider is inert: nothing is ever written, `fraction` is 0, `at` and `bounds` are null. |
//! | `max < min` | As HTML does: the range is just `min`. |
//! | `max == min` | Every action sets `min`. `fraction` is 0. |
//! | `step` null, 0, negative, NaN or infinite | No step: a continuous pointer and 1% keys. |
//! | `step` with more than 2^52 stops in the range | Treated as no step (f64 can no longer count them). |
//! | `step` finer than `f32` can tell apart at the value | A key still moves, by the next `f32` in its direction. |
//! | Value NaN, ±inf, or outside the range | Shown at the nearer end (NaN at `min`); see the range rule above. |
//! | Rail travel zero or negative, or either end non-finite | A press starts nothing, a move changes nothing. |
//! | Pointer position NaN or infinite | Ignored. |
//! | Thumb length negative or not finite | 0: every press is a track press. |
//!
//! Sums are in `f64` and rounded to `f32` once, so a range as wide as all of `f32` (-3.4e38 to
//! 3.4e38) works and an end is always exactly `min` or `max`.
//!
//! Stops closer together than `f32` can show at their value collapse into one.
//!
//! ## For the integration owner
//!
//! The rail is one-dimensional: positions are along it, growing from `min` towards `max`. For a
//! horizontal slider pass x. For a vertical one with `min` at the bottom, or right to left, pass a
//! coordinate that grows the other way (`-y`, `-x`) and a `start` in the same terms. Use the same
//! rectangle for input as for drawing (the last frame's).
//!
//! ```zig
//! // Each frame: where to draw the thumb.
//! const model: slider.Model = .{ .min = o.min, .max = o.max, .step = o.step, .enabled = o.enabled };
//! const rail = slider.Rail.inside(rect.x, rect.w, thumb_w);
//! const thumb_x = rail.centre(model.fraction(value.*));
//!
//! // A primary press on the slider: capture by id only if it returns a gesture. Take the press
//! // either way, as a disabled button does.
//! if (slider.Gesture.press(model, rail, value, x)) |p| { state.gesture = p.gesture; changed = p.changed; }
//! // Motion while captured, inside or outside the rail:
//! changed = state.gesture.move(model, rail, value, x) or changed;
//! // The release (its position is the pointer frame's), then drop the capture:
//! changed = state.gesture.release(model, rail, value, x) or changed;
//! // Escape while captured (consume it), capture lost, disabled or removed:
//! changed = state.gesture.cancel(value) or changed;
//!
//! // Focused and enabled: Left/Down are .decrease, Right/Up .increase (swap for right to left).
//! // Consume these keys even when nothing changed, so they don't move focus or fire a shortcut.
//! changed = slider.key(model, value, .increase, .pressed) or changed; // and .repeated
//! ```
//!
//! For the semantic snapshot, `bounds` and `stepOf` give the range and step the slider really
//! uses. The harness can drag to fraction f by pressing at `rail.centre(model.fraction(v))` (on
//! the thumb, which must be longer than 0) and moving to `rail.centre(f)`; the value then lands on
//! `model.at(f)`, up to how `f32` rounds the pixel position.
//!
//! A key during a drag counts as a change by the app: `cancel` leaves it, until the pointer moves
//! again and the drag takes the value back. The owner may also ignore keys while captured.

const std = @import("std");

/// Key steps when no step is given: 1% of the range.
const key_divisions: f64 = 100;
/// More stops than this and `f64` can't count them: treat as continuous.
const max_stops: f64 = 4503599627370496.0; // 2^52
/// A range this close to a whole number of steps (relative) counts as whole.
const whole_tolerance: f64 = 1e-6;
/// Limit how much of the last step can merge into the upper endpoint.
const max_step_error: f64 = 0.001;

/// What a slider sets: its range and step, and whether it takes input.
pub const Model = struct {
    /// The value at the start of the rail.
    min: f32 = 0,
    /// The value at the end of the rail.
    max: f32 = 1,
    /// The distance between stops; null for a continuous slider.
    step: ?f32 = null,
    /// False: nothing changes the value (cancel still undoes a drag).
    enabled: bool = true,

    /// The range the slider uses: `max` raised to `min` if below it; null when either is not
    /// finite (an inert slider).
    pub fn bounds(m: Model) ?[2]f32 {
        const b = resolve(m) orelse return null;
        return .{ b.min, b.max };
    }

    /// The step the pointer snaps to, or null when the slider is continuous (no step, an unusable
    /// one, or a range of one value).
    pub fn stepOf(m: Model) ?f32 {
        const b = resolve(m) orelse return null;
        _ = pointerGrid(m, b) orelse return null;
        return m.step;
    }

    /// Where `value` sits on the rail, 0 to 1, for drawing. Outside the range: the nearer end.
    /// NaN, an inert slider or a range of one value: 0.
    pub fn fraction(m: Model, value: f32) f32 {
        const b = resolve(m) orelse return 0;
        const span = b.span();
        if (span == 0) return 0;
        const v: f64 = b.clamp(value);
        return @floatCast(std.math.clamp((v - b.lo()) / span, 0, 1));
    }

    /// The value a drag sets at `fraction` of the rail (clamped to 0–1, NaN as 0), on a stop when
    /// there is a step. Null for an inert slider.
    pub fn at(m: Model, f: f32) ?f32 {
        const b = resolve(m) orelse return null;
        return valueAt(m, b, if (std.math.isNan(f)) 0 else f);
    }
};

/// What a key asks a focused slider for. The owner maps physical keys: Left and Down to
/// `decrease`, Right and Up to `increase` (Left and Right swapped right to left).
pub const Key = enum {
    /// The next stop down.
    decrease,
    /// The next stop up.
    increase,
    /// The minimum.
    home,
    /// The maximum.
    end,
};

/// What happened to the key.
pub const Edge = enum {
    /// Went down: moves.
    pressed,
    /// Held and repeating: moves exactly like a press.
    repeated,
    /// Let go: nothing.
    released,
};

/// What a key does to `value`. True only when it changed.
pub fn key(m: Model, value: *f32, k: Key, edge: Edge) bool {
    if (edge == .released or !m.enabled) return false;
    const b = resolve(m) orelse return false;
    const now = b.clamp(value.*);
    const next: f32 = switch (k) {
        .home => b.min,
        .end => b.max,
        .increase => if (keyGrid(m, b)) |g| g.above(now) else b.max,
        .decrease => if (keyGrid(m, b)) |g| g.below(now) else b.min,
    };
    return write(value, next);
}

/// Where the thumb's centre can go, along the rail's axis, in the owner's logical pixels.
pub const Rail = struct {
    /// Where the thumb's centre is at `min`.
    start: f32,
    /// How far the thumb's centre moves from `min` to `max`. Must be positive to take a drag.
    travel: f32,
    /// The thumb's length along the rail. A press within half of it from the centre grabs the
    /// thumb; anywhere else on the rail is a track press.
    thumb: f32 = 0,

    /// The rail of a track from `edge` that is `length` long, with a thumb `thumb` long that
    /// stays inside it: the centre travels `length - thumb`, starting half a thumb in.
    pub fn inside(edge: f32, length: f32, thumb: f32) Rail {
        const t: f32 = if (std.math.isFinite(thumb) and thumb > 0) thumb else 0;
        return .{ .start = edge + t / 2, .travel = length - t, .thumb = t };
    }

    /// Where the thumb's centre is at `f` (clamped to 0–1). An unusable rail: `start` (0 when
    /// that isn't finite).
    pub fn centre(r: Rail, f: f32) f32 {
        if (!r.usable()) return if (std.math.isFinite(r.start)) r.start else 0;
        const ff: f64 = if (std.math.isNan(f)) 0 else std.math.clamp(f, 0, 1);
        return @floatCast(@as(f64, r.start) + ff * r.travel);
    }

    /// The fraction of the rail at a thumb centre `pos`, clamped to 0–1. 0 for an unusable rail
    /// or a position that isn't finite.
    pub fn fractionAt(r: Rail, pos: f32) f32 {
        return @floatCast(r.fractionOf(pos));
    }

    fn usable(r: Rail) bool {
        return std.math.isFinite(r.start) and r.travel > 0 and std.math.isFinite(r.start + r.travel);
    }

    fn half(r: Rail) f64 {
        return if (std.math.isFinite(r.thumb) and r.thumb > 0) @as(f64, r.thumb) / 2 else 0;
    }

    fn fractionOf(r: Rail, pos: f64) f64 {
        if (!r.usable() or !std.math.isFinite(pos)) return 0;
        return std.math.clamp((pos - r.start) / r.travel, 0, 1);
    }
};

/// A pointer holding a slider, from press to release or cancel. The owner keeps it with the
/// capture (by the slider's id) and drops it after `release` or `cancel`.
pub const Gesture = struct {
    /// What `cancel` puts back: the value before the press, made finite.
    back: f32,
    /// The value as the drag last left it, to tell the app's own changes apart.
    wrote: f32,
    /// The pointer's distance from the thumb's centre at the press (0 for a track press).
    grab: f32,
    /// The last position handled.
    last: f32,

    /// What a press did.
    pub const Pressed = struct {
        /// Keep this while captured.
        gesture: Gesture,
        /// A track press moved the value.
        changed: bool,
    };

    /// A primary press at `pos` on the slider. Null when it starts nothing (disabled, inert, an
    /// unusable rail or a position that isn't finite): don't capture, but still take the press.
    pub fn press(m: Model, rail: Rail, value: *f32, pos: f32) ?Pressed {
        if (!m.enabled or !rail.usable() or !std.math.isFinite(pos)) return null;
        const b = resolve(m) orelse return null;
        const before = value.*;
        var g: Gesture = .{
            .back = if (std.math.isFinite(before)) before else b.clamp(before),
            .wrote = before,
            .grab = 0,
            .last = pos,
        };
        const centre: f64 = rail.centre(m.fraction(before));
        const off = @as(f64, pos) - centre;
        const half = rail.half();
        if (half > 0 and @abs(off) <= half) {
            g.grab = @floatCast(off);
            return .{ .gesture = g, .changed = false };
        }
        const changed = g.set(value, valueAt(m, b, rail.fractionOf(pos)));
        return .{ .gesture = g, .changed = changed };
    }

    /// The pointer moved to `pos` (anywhere, inside the rail or not). True when the value changed.
    pub fn move(g: *Gesture, m: Model, rail: Rail, value: *f32, pos: f32) bool {
        if (!m.enabled or !rail.usable() or !std.math.isFinite(pos)) return false;
        const b = resolve(m) orelse return false;
        if (pos == g.last) return false;
        g.last = pos;
        // A thumb that shrank under the drag keeps the pointer on it.
        const h = rail.half();
        const grab = std.math.clamp(@as(f64, g.grab), -h, h);
        return g.set(value, valueAt(m, b, rail.fractionOf(@as(f64, pos) - grab)));
    }

    /// The pointer let go at `pos`: a last move. The owner then drops the gesture and the capture.
    pub fn release(g: *Gesture, m: Model, rail: Rail, value: *f32, pos: f32) bool {
        return g.move(m, rail, value, pos);
    }

    /// Escape, or the capture was lost: undo the drag. Does nothing when the app changed the value
    /// since the drag last set it. The owner then drops the gesture and the capture.
    pub fn cancel(g: Gesture, value: *f32) bool {
        if (!same(value.*, g.wrote)) return false;
        // The drag only writes finite values: a non-finite one is still the app's own.
        if (!std.math.isFinite(g.wrote)) return false;
        return write(value, g.back);
    }

    fn set(g: *Gesture, value: *f32, next: f32) bool {
        // Snapping to a value the app set does not give this drag permission to undo it.
        if (!write(value, next)) return false;
        g.wrote = next;
        return true;
    }
};

/// Writes `next` (always finite) when it differs. True when it did.
fn write(value: *f32, next: f32) bool {
    std.debug.assert(std.math.isFinite(next));
    if (value.* == next) return false;
    value.* = next;
    return true;
}

fn same(a: f32, b: f32) bool {
    return a == b or (std.math.isNan(a) and std.math.isNan(b));
}

/// A usable range: both ends finite, `max >= min`.
const Bounds = struct {
    min: f32,
    max: f32,

    fn lo(b: Bounds) f64 {
        return b.min;
    }

    fn hi(b: Bounds) f64 {
        return b.max;
    }

    fn span(b: Bounds) f64 {
        return b.hi() - b.lo();
    }

    /// Into the range; NaN as `min`.
    fn clamp(b: Bounds, v: f32) f32 {
        if (std.math.isNan(v) or v < b.min) return b.min;
        if (v > b.max) return b.max;
        return v;
    }
};

fn resolve(m: Model) ?Bounds {
    if (!std.math.isFinite(m.min) or !std.math.isFinite(m.max)) return null;
    return .{ .min = m.min, .max = @max(m.min, m.max) };
}

fn pointerGrid(m: Model, b: Bounds) ?Grid {
    const s = m.step orelse return null;
    return Grid.init(b, s);
}

fn keyGrid(m: Model, b: Bounds) ?Grid {
    return pointerGrid(m, b) orelse Grid.init(b, b.span() / key_divisions);
}

/// The value a drag sets at fraction `f` of the rail.
fn valueAt(m: Model, b: Bounds, f: f64) f32 {
    if (b.span() == 0 or f <= 0) return b.min;
    if (f >= 1) return b.max;
    const x = @min(b.lo() + f * b.span(), b.hi());
    if (pointerGrid(m, b)) |g| return g.nearest(x);
    return @floatCast(x);
}

/// The stops of a stepped range: `lo + i·step` for whole i, and `hi`.
const Grid = struct {
    b: Bounds,
    step: f64,
    /// The index of `hi`: the last stop.
    top: f64,

    fn init(b: Bounds, s: f64) ?Grid {
        const span = b.span();
        if (!(span > 0) or !std.math.isFinite(s) or !(s > 0)) return null;
        const count = span / s;
        if (!(count <= max_stops)) return null;
        const r = @round(count);
        if (r >= 1 and @abs(count - r) <= @min(whole_tolerance * r, max_step_error))
            return .{ .b = b, .step = s, .top = r };
        return .{ .b = b, .step = s, .top = @floor(count) + 1 };
    }

    /// Stop `i`, clamped to the range.
    fn stop(g: Grid, i: f64) f64 {
        if (i <= 0) return g.b.lo();
        if (i >= g.top) return g.b.hi();
        return @min(g.b.lo() + i * g.step, g.b.hi());
    }

    fn index(g: Grid, v: f64) f64 {
        return (v - g.b.lo()) / g.step;
    }

    /// The stop nearest `x` (inside the range); halfway goes up.
    fn nearest(g: Grid, x: f64) f32 {
        const k = g.index(x);
        // Even a near-whole final step ends at the exact maximum.
        if (k > g.top - 1) {
            const under = g.stop(g.top - 1);
            return @floatCast(if (g.b.hi() - x <= x - under) g.b.hi() else under);
        }
        return @floatCast(g.stop(@floor(k + 0.5)));
    }

    /// The lowest stop above `v` (in range) as `f32`, or `max` when there is none. Stops `f32`
    /// can't tell apart from `v` are skipped: past two of them it takes the next `f32` up.
    fn above(g: Grid, v: f32) f32 {
        var i = @floor(g.index(v)) + 1;
        for (0..3) |_| {
            const c: f32 = @floatCast(g.stop(i));
            if (c > v or i >= g.top) return c;
            i += 1;
        }
        return @min(std.math.nextAfter(f32, v, std.math.inf(f32)), g.b.max);
    }

    /// The highest stop below `v`, as `above` going down.
    fn below(g: Grid, v: f32) f32 {
        var i = @min(@ceil(g.index(v)) - 1, g.top);
        for (0..3) |_| {
            const c: f32 = @floatCast(g.stop(i));
            if (c < v or i <= 0) return c;
            i -= 1;
        }
        return @max(std.math.nextAfter(f32, v, -std.math.inf(f32)), g.b.min);
    }
};

test {
    _ = @import("slider_test.zig");
}

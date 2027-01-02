//! Scrolling: how far one direction of a page or list is scrolled (`Scroll`), the part of the window
//! that takes the wheel and the touchpad for it (`Ui.scrollArea`), and its bar (`Ui.scrollBar`).
//!
//! ```zig
//! const all = row_height * @as(f32, @floatFromInt(names.len));
//! s.list.limit(all - box.h);
//! ui.scrollArea("list", box, .{ .down = &s.list });
//! const seen = s.list.rows(row_height, names.len, box.h);
//! var y = box.y + seen.top;
//! for (names[seen.first..seen.end]) |name| {
//!     drawRow(ui, name, y);
//!     y += row_height;
//! }
//! ui.scrollBar("list", box, &s.list, all, .{});
//! ```
//!
//! The app keeps the `Scroll` and draws its content `offset` higher, under its own clip. Only what is in
//! sight needs to be built: `rows` says which, exactly also in a list of a million.
//!
//! - **The wheel** glides: `Scroll.notch` for each click of it, more clicks add up, and nothing is lost
//!   when it turns round on the way.
//! - **The touchpad** moves the content with the fingers, at once. Lifted while they move, the content
//!   rolls on from their speed and slows down. Fingers that lay still before throw nothing.
//! - **At an end** it stops. Nothing goes past it.
//! - A press in the area, the bar, or the next swipe stops what rolls.
//! - With reduced motion the wheel jumps and nothing rolls.
//!
//! `offset` is on whole device pixels, so every row moves by the same and what was drawn can be moved
//! instead of drawn again. Once it rests, it asks for no frame.
//!
//! One area takes each turn of the wheel: the topmost under the pointer when the hand began. It keeps what follows, until the
//! hand pauses, presses or moves the pointer elsewhere. A new one goes to the
//! topmost that can still go that way: at the end of a list the page around it moves (`Axes.hands_on`), but never in the middle of a swipe.

const std = @import("std");
const draw = @import("draw");
const motion = @import("motion");
const Ui = @import("ui.zig").Ui;
const id_mod = @import("id.zig");
const model = @import("slider_model.zig");

/// How far one direction of something is scrolled, and how it moves there. `.{}` is at the start.
pub const Scroll = struct {
    /// What the window shows first, logical pixels from the start of the content, on a whole device pixel.
    /// Read it after `Ui.scrollArea`, which works it out; change it with `by`, `to`, `jump`, `show` and `shift`.
    offset: f32 = 0,
    /// The same, exact also where `f32` can't count single pixels any more.
    exact: f64 = 0,
    /// The largest offset: how much of the content doesn't fit. `limit` or `Ui.scrollBar` sets it.
    most: f32 = 0,
    /// How far one click of the wheel goes, logical pixels.
    notch: f32 = 60,
    /// Where it really is, between pixels, and where it is going.
    track: motion.Track = .{ .spring = glide, .tolerance = still },
    /// How the fingers moved, for the speed they let go with.
    grip: motion.Grip = .{},
    /// How far they went since they were put down.
    swiped: f32 = 0,

    /// The wheel's glide: nine tenths of the way in an eighth of a second.
    pub const glide: motion.Spring = .{ .duration = motion.ms(200) };
    /// How a swipe rolls out.
    pub const roll: motion.Decay = .{ .tau = motion.ms(325) };
    /// It rests when no pixel would move any more: a longer tail only keeps the processor awake.
    pub const still: motion.Tolerance = .{ .value = 0.5, .speed = 15 };
    /// Pixels that come more seldom than this are waited for by the clock, ns.
    const seldom = motion.ms(12);
    /// Let go slower than this (logical pixels a second) it doesn't roll, and it never rolls faster than `fastest`.
    pub const slowest: f32 = 50;
    /// See `slowest`.
    pub const fastest: f32 = 12_000;

    /// Glides by `distance` from where it is heading, at `at` (monotonic ns, as `Ui.eventTime`).
    pub fn by(s: *Scroll, distance: f32, at: u64) void {
        const from = if (s.track.segment == .decay) s.track.state(at).value else s.track.target;
        s.to(s.within(from) + distance, at);
    }

    /// Glides to `place`.
    pub fn to(s: *Scroll, place: f64, at: u64) void {
        if (std.math.isNan(place)) return;
        // What rolls loses its speed: it could carry it the wrong way first.
        if (s.track.segment == .decay) s.stop(at);
        s.track.to(s.within(place), at) catch return;
    }

    /// Is at `place` at once.
    pub fn jump(s: *Scroll, place: f64) void {
        if (!std.math.isNan(place)) s.track.jump(s.within(place)) catch return;
    }

    /// Glides as little as it takes to show the part from `top` to `bottom` of the content in a window
    /// `room` high: a row the keyboard went to. If it doesn't fit, its top counts.
    pub fn show(s: *Scroll, top: f64, bottom: f64, room: f64, at: u64) void {
        const now = s.heading();
        if (top < now or bottom - top > room) s.to(top, at) else if (bottom > now + room) s.to(bottom - room, at);
    }

    /// Something `distance` high came in above what is in sight, or less than 0, went away there: what is in sight stays
    /// where it is, also while it glides. At the very start nothing is above, so what came in comes into sight.
    pub fn shift(s: *Scroll, distance: f64) void {
        if (s.exact > 0) s.track.shift(distance) catch return;
    }

    /// Where it will come to rest: the end of a glide, or where it is.
    pub fn heading(s: *const Scroll) f64 {
        return if (s.track.segment == .decay) s.exact else s.within(s.track.target);
    }

    /// Whether it can go back and on from here. While it moves it can both ways: nobody saw it stop yet.
    fn ways(s: *const Scroll) [2]bool {
        if (s.track.segment != .still) return .{ true, true };
        // Less than this nobody sees, and an end may lie between two pixels.
        const least = 0.5;
        const at = s.heading();
        return .{ at > least, at < s.most - least };
    }

    /// The fingers moved the content by `distance`.
    pub fn swipe(s: *Scroll, distance: f32, at: u64) void {
        if (!std.math.isFinite(distance)) return;
        // A source that never says when it lets go: start again before the sum gets coarse.
        if (@abs(s.swiped) > 100_000) s.letGo();
        s.swiped += distance;
        s.grip.add(at, s.swiped);
        s.jump(s.track.state(at).value + distance);
    }

    /// The fingers were lifted: it rolls on.
    pub fn lift(s: *Scroll, at: u64) void {
        const speed = s.grip.velocity(at);
        s.letGo();
        if (@abs(speed) < slowest) return;
        s.track.fling(std.math.clamp(speed, -fastest, fastest), roll, at) catch return;
    }

    /// Stops where it is.
    pub fn stop(s: *Scroll, at: u64) void {
        s.track.stop(at);
    }

    /// The content is `most` longer than its window. Said before `Ui.scrollArea`, this frame keeps to it
    /// already.
    pub fn limit(s: *Scroll, most: f32) void {
        s.most = if (std.math.isFinite(most)) @max(most, 0) else 0;
    }

    /// Works out `offset` for a frame at `now`, and says when the next one is due. `Ui.scrollArea` does it;
    /// for an app without a `Ui`.
    pub fn frame(s: *Scroll, now: u64, scale: draw.Scale) motion.Next {
        const was = s.track.state(now);
        const place = was.value;
        const at = s.within(place);
        // At an end, or the content got shorter: it is there, and rests, unless it was on its way to a place that is still there.
        const on = at != place and s.turned(at, was.velocity, now);
        if (at != place and !on) s.jump(at);
        var next = s.track.sample(now).next;
        const pixels = @as(f64, @floatFromInt(scale.per120)) / 120;
        s.exact = @round(at * pixels) / pixels;
        s.offset = @floatCast(s.exact);
        if (at != place and !on) return .rest;
        // It got there. The track would say for ever that it glides, and the area that it can still go both ways.
        if (next == .rest and s.track.segment != .still) s.jump(at);
        // The slow end of a roll takes a second for a few pixels: nothing to build until the next one is due.
        if (s.track.segment == .decay and next == .frame) {
            const half = std.math.copysign(0.5 / pixels, s.track.velocity);
            const due = s.track.crossing(s.exact + half) orelse s.track.start +| s.track.length;
            if (due > now +| seldom) next = .{ .at = due };
        }
        return next;
    }

    /// Goes on from `at`, the end it was put to, to where it was going. False when that is no place inside.
    fn turned(s: *Scroll, at: f64, speed: f64, now: u64) bool {
        const target = s.track.target;
        if (s.track.held or target == at or s.within(target) != target) return false;
        const rolls = s.track.segment == .decay;
        s.jump(at);
        if (rolls) {
            // The speed a roll to there has when it comes past here. With the one it has now it would end further on.
            const seconds = @as(f64, @floatFromInt(roll.tau)) / std.time.ns_per_s;
            s.track.fling((target - at) / seconds, roll, now) catch return false;
        } else {
            // The speed it has, if that is the way in.
            const in = if ((target > at) == (speed > 0)) speed else 0;
            s.track.throwTo(target, in, now) catch return false;
        }
        return true;
    }

    /// Which of `count` rows, `high` each, are in sight in a window `room` high.
    pub fn rows(s: *const Scroll, high: f32, count: usize, room: f32) Rows {
        if (!(high > 0) or !(room > 0)) return .{};
        const first = @min(std.math.lossyCast(usize, @floor(s.exact / high)), count);
        const end = @min(std.math.lossyCast(usize, @ceil((s.exact + room) / high)), count);
        return .{ .first = first, .end = @max(first, end), .top = @floatCast(@as(f64, @floatFromInt(first)) * high - s.exact) };
    }

    /// The rows in sight, for a slice: `names[seen.first..seen.end]`.
    pub const Rows = struct {
        first: usize = 0,
        /// One past the last.
        end: usize = 0,
        /// Where the first one starts, from the top of the window: 0 or a little above it.
        top: f32 = 0,
    };

    fn within(s: *const Scroll, place: f64) f64 {
        return std.math.clamp(place, 0, s.most);
    }

    fn letGo(s: *Scroll) void {
        s.grip.reset();
        s.swiped = 0;
    }
};

/// What an area scrolls. With only one of them, that one takes the wheel both ways.
pub const Axes = struct {
    /// Up and down.
    down: ?*Scroll = null,
    /// Left and right.
    across: ?*Scroll = null,
    /// False while a menu lies over it: the wheel and a press do nothing here, nor to an area below.
    enabled: bool = true,
    /// At its end a new swipe, or the wheel after a pause, moves the area around it. False: it keeps them, as what lies over a page should.
    hands_on: bool = true,
};

/// How a bar looks and where it lies in its area.
pub const Bar = struct {
    /// It lies along the lower edge and scrolls left and right.
    across: bool = false,
    /// How thick it is.
    width: f32 = 5,
    /// The space between it and the edge of the area.
    gap: f32 = 4,
    /// The space before its first and after its last place.
    ends: [2]f32 = .{ 6, 10 },
    /// How far from the edge it can be taken hold of.
    reach: f32 = 13,
    /// The shortest its thumb gets.
    shortest: f32 = 28,
    /// Its colour; null for the theme's `track.border`.
    color: ?draw.Color = null,
    /// Its colour under the pointer and held; null for the theme's `dim`.
    hot: ?draw.Color = null,
};

/// Ids of areas are the key's id mixed with this, so that a bar may have the same key.
const area_domain: u64 = 0x7363_726f_6c6c_0001;

/// What `Ui.scrollArea` does.
pub fn area(ui: *Ui, key: []const u8, rect: draw.Rect, axes: Axes) void {
    const id = id_mod.of(ui.scopeId(), key) ^ area_domain;
    const main = axes.down orelse axes.across;
    const widget = ui.claim(id, .scroll, key);
    if (widget) |st| {
        st.rect = rect;
        st.enabled = axes.enabled and !st.shared;
        st.focusable = false;
        st.ways = .{ .hands_on = axes.hands_on };
        ui.drawn(st);
        while (ui.nextTurn(st.id)) |turn| {
            const at = turn.at orelse ui.info.now;
            const w = turn.what orelse {
                for ([_]?*Scroll{ axes.across, axes.down }) |one| if (one) |s| if (s.track.segment == .decay) s.stop(at);
                continue;
            };
            if (axes.down != null and axes.across != null) {
                move(ui, axes.across.?, w.dx, w.notches[0], w.lifted[0], at);
                move(ui, axes.down.?, w.dy, w.notches[1], w.lifted[1], at);
            } else if (main) |s| {
                const own: usize = if (axes.down != null) 1 else 0;
                const d = [2]f32{ w.dx, w.dy };
                // A wheel that turns only the other way.
                const other = own == 0 and d[own] == 0 and w.notches[own] == 0 and !w.lifted[own];
                const i = if (other) 1 - own else own;
                move(ui, s, d[i], w.notches[i], w.lifted[i], at);
            }
        }
    }
    for ([_]?*Scroll{ axes.across, axes.down }) |one| if (one) |s| {
        if (!ui.motion and s.track.segment != .still) if (s.track.segment == .decay) s.stop(ui.info.now) else s.track.finish();
        ui.request(s.frame(ui.info.now, ui.info.scale));
        // What still moves is still what the person scrolls: the next swipe is for it, whatever lies under the pointer by now.
        if (s.track.segment != .still) if (ui.scrolling) |*g| if (g.id == id) {
            g.last = @max(g.last, ui.info.now);
        };
        if (widget) |st| if (one == axes.down) {
            st.ways.down = s.ways();
        } else {
            st.ways.across = s.ways();
        };
        if (widget) |st| if (one == main) {
            st.value = s.offset;
            st.fraction = if (s.most > 0) @min(s.offset / s.most, 1) else 0;
        };
    };
}

fn move(ui: *const Ui, s: *Scroll, distance: f32, notches: f32, lifted: bool, at: u64) void {
    if (notches != 0) {
        if (ui.motion) s.by(notches * s.notch, at) else s.jump(s.heading() + notches * s.notch);
    } else if (distance != 0) s.swipe(distance, at);
    if (lifted) if (ui.motion) s.lift(at) else s.letGo();
}

/// What `Ui.scrollBar` does.
pub fn bar(ui: *Ui, key: []const u8, rect: draw.Rect, s: *Scroll, content: f32, look: Bar) void {
    const room = if (look.across) rect.w else rect.h;
    const before = s.most;
    const could = s.ways();
    s.limit(content - room);
    // The content just got shorter, and it was drawn too far up. Or its area, built before, doesn't know yet where it can go.
    if (s.most != before and (s.offset > s.most or !std.meta.eql(could, s.ways()))) ui.refresh();
    const long = room - look.ends[0] - look.ends[1];
    if (s.most <= 0 or long <= 0) return;
    const start = (if (look.across) rect.x else rect.y) + look.ends[0];
    const size = @min(@max(long * (room / content), look.shortest), long);
    const rail: model.Rail = .inside(start, long, size);
    const m: model.Model = .{ .max = s.most };

    const grip = ui.handle(key, if (look.across)
        .{ .x = start, .y = rect.bottom() - look.reach, .w = long, .h = look.reach }
    else
        .{ .x = rect.right() - look.reach, .y = start, .w = look.reach, .h = long });
    var place: f32 = @floatCast(s.within(s.track.state(ui.info.now).value));
    while (ui.dragged(grip)) |d| {
        const at = if (look.across) d.x else d.y;
        const held: ?*model.Gesture = if (ui.sliding) |*g| (if (g.id == grip.id) &g.gesture else null) else null;
        const changed = switch (d.phase) {
            .grab => blk: {
                const p = model.Gesture.press(m, rail, &place, at) orelse continue;
                ui.sliding = .{ .id = grip.id, .gesture = p.gesture };
                // It holds what glides, even when it moves nothing itself.
                break :blk true;
            },
            .move => if (held) |g| g.move(m, rail, &place, at) else false,
            .release => blk: {
                const g = held orelse break :blk false;
                defer ui.sliding = null;
                break :blk g.release(m, rail, &place, at);
            },
            .cancel => blk: {
                const g = held orelse break :blk false;
                defer ui.sliding = null;
                break :blk g.cancel(&place);
            },
        };
        if (changed) {
            s.jump(place);
            // The content is drawn already.
            ui.refresh();
        }
    }

    const at = rail.centre(m.fraction(place)) - size / 2;
    const thumb: draw.Rect = if (look.across)
        .{ .x = at, .y = rect.bottom() - look.gap - look.width, .w = size, .h = look.width }
    else
        .{ .x = rect.right() - look.gap - look.width, .y = at, .w = look.width, .h = size };
    const t = ui.theme;
    const color = if (grip.hovered or grip.held) look.hot orelse t.dim else look.color orelse t.track.border;
    ui.list.element(grip.id ^ area_domain) catch return ui.fail(error.OutOfMemory);
    ui.list.box(thumb, .{ .radius = look.width / 2, .exponent = draw.circle_exponent, .fill = color }, null) catch ui.fail(error.OutOfMemory);
}

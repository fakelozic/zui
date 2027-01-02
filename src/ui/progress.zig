//! The progress bar: how far something is that takes a while.
//!
//! ```zig
//! ui.progressBar("Copying", copied / total, .{}); // 0 to 1
//! ui.progressBar("Looking for updates", null, .{}); // nobody knows yet
//! ```
//!
//! **The value is the app's**, read in every build. The bar goes to a new one in `theme.slide_ns`, so that steps don't jump. A
//! value outside 0 to 1 is held inside, and one that isn't a number counts as not known.
//!
//! **Not known** (null): a piece goes along the bar again and again, and asks for every frame as long as it is there. So
//! don't leave it in a view that waits for nothing. With reduced motion it stands still in the middle.
//!
//! It takes no press, no keyboard and no hover: what is under the pointer there is what lies behind it. Write what is going on
//! and how long it will take beside it: a bar alone says neither.
//!
//! Its name isn't drawn. Queries: `Ui.find(.progress, name)`; `Node.value` is how far it is, or -1.

const std = @import("std");
const draw = @import("draw");
const Ui = @import("ui.zig").Ui;
const types = @import("types.zig");
const id_mod = @import("id.zig");
const flex_mod = @import("flex.zig");
const layout = @import("layout.zig");

/// How a progress bar is made.
pub const Options = struct {
    /// Its id instead of its name, in the current scope.
    key: ?[]const u8 = null,
    /// How wide it is. `.fit`: as wide as the theme has a slider's rail.
    width: types.Size = .grow,
    /// How thick it is, logical pixels.
    height: f32 = 6,
    /// False: drawn faded, for something that was stopped.
    enabled: bool = true,
};

/// How long the piece of a bar that doesn't know takes from one end to the other.
pub const round_ns: u64 = 1600 * std.time.ns_per_ms;

const paint_domain: u64 = 0x7072_6f67_7265_0001;

/// Where the piece of a bar that doesn't know lies when nothing may move: in the middle, touching no end.
const resting = [2]f32{ 0.3, 0.7 };
/// How much later its left end sets off than its right one, as a part of a round.
const behind = 0.3;
/// How much of a track's edge colour the bar has where nothing is done yet.
const rail_ink = 0.4;

/// What `Ui.progressBar` does.
pub fn progressBar(ui: *Ui, name: []const u8, done: ?f32, options: Options) void {
    const t = ui.theme;
    const now = ui.info.now;
    const id = id_mod.of(ui.scopeId(), options.key orelse name);
    const known: ?f32 = if (done) |d| (if (std.math.isNan(d)) null else std.math.clamp(d, 0, 1)) else null;
    var p: flex_mod.Progress = .{ .paint = paintPlaced, .key = ui.placeKey(), .from = 0, .to = known orelse 0, .enabled = options.enabled, .state = null };
    if (ui.claim(id, .progress, name)) |st| {
        p.key = id ^ paint_domain;
        p.state = ui.indexOf(st);
        st.enabled = options.enabled;
        st.focusable = false;
        st.value = known orelse -1;
        if (known) |to| {
            // It comes where it is, and begins again where it begins: only what was done slides.
            const back = to < st.slide.to;
            if (st.fresh or st.pick == null or back) st.slide.jump(to) else st.slide.set(to, now, if (ui.motion) t.slide_ns else 0);
            st.pick = 0;
            p.to = st.slide.value(now);
        } else {
            st.slide.jump(0);
            st.pick = null;
        }
    }
    if (known == null) {
        if (ui.motion and options.enabled) {
            const piece = pieceAt(@as(f32, @floatFromInt(now % round_ns)) / @as(f32, @floatFromInt(round_ns)));
            p.from = piece[0];
            p.to = piece[1];
            ui.request(.frame);
        } else {
            p.from = resting[0];
            p.to = resting[1];
        }
    }

    const high = @max(options.height, 0);
    if (ui.flexible()) {
        const node: layout.Node = .{ .w = options.width, .content = .{ .w = if (options.width.rule == .fit) t.slider_width else 0, .min_w = 0, .h = high } };
        return flex_mod.record(ui, node, .{ .progress = p });
    }
    const room = ui.available();
    const wide = switch (options.width.rule) {
        .fit => @min(t.slider_width, room),
        .grow => room,
        .fixed => |v| v,
        .percent => |f| f * room,
    };
    show(ui, ui.place(@min(@max(wide, options.width.min), options.width.max), high), &p);
}

/// Where the piece of a bar that doesn't know begins and ends, `at` of the way: it grows out of the left end and goes into the right.
pub fn pieceAt(at: f32) [2]f32 {
    return .{ ease((at - behind) / (1 - behind)), ease(at / (1 - behind)) };
}

fn ease(v: f32) f32 {
    const x = std.math.clamp(v, 0, 1);
    return x * x * (3 - 2 * x);
}

fn paintPlaced(ui: *Ui, rect: draw.Rect, p: *const flex_mod.Progress) void {
    ui.raiseState(p.state);
    show(ui, rect, p);
}

fn show(ui: *Ui, rect: draw.Rect, p: *const flex_mod.Progress) void {
    if (p.state) |i| {
        const st = &ui.states.items[i];
        st.rect = rect;
        ui.drawn(st);
    }
    ui.list.element(p.key) catch return ui.fail(error.OutOfMemory);
    paint(ui, rect, p) catch ui.fail(error.OutOfMemory);
}

fn paint(ui: *Ui, rect: draw.Rect, p: *const flex_mod.Progress) error{OutOfMemory}!void {
    const t = ui.theme;
    if (rect.w <= 0 or rect.h <= 0) return;
    const most: f32 = if (p.enabled) 1 else t.disabled_fill;
    const radius = @min(rect.h, rect.w) / 2;
    try ui.list.box(rect, .{ .radius = radius, .exponent = draw.circle_exponent, .fill = t.track.border.fade(rail_ink * most) }, null);
    if (p.to <= p.from) return;
    const accent = if (t.chosen_edge.isClear()) t.primary.fill else t.chosen_edge;
    // Never narrower than it is high, or its ends wouldn't be round: that little stands for "begun".
    const w = @max((p.to - p.from) * rect.w, @min(rect.h, rect.w));
    const x = @min(rect.x + p.from * rect.w, rect.right() - w);
    try ui.list.box(.{ .x = x, .y = rect.y, .w = w, .h = rect.h }, .{ .radius = radius, .exponent = draw.circle_exponent, .fill = accent.fade(most) }, null);
}

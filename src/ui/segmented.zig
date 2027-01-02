//! The segmented control: one of a few choices, side by side in one track, for an index the app
//! keeps (PLAN.md §6.1: corner shape, panel position).
//!
//! ```zig
//! const sides = [_]zui.ui.Choice{ .{ .label = "Left" }, .{ .label = "Bottom" }, .{ .label = "Right", .enabled = false } };
//! if (ui.segmented("Panel position", &s.panel, &sides, .{})) save(s);
//! ```
//!
//! **The value is the app's.** `index.*` is read every build and written only when the person
//! picks another choice; the call returns true in that build and false otherwise. A redraw never
//! writes it, whatever it holds:
//!
//! - **empty** (no choices): an empty, faded track; nothing to pick, no Tab stop.
//! - **out of range** (`index.*` past the last choice, such as `std.math.maxInt(usize)` for "not
//!   set yet", or a list that got shorter): nothing is shown picked until the person picks one.
//! - **disabled choice picked**: it shows picked, faded; it can't be picked again, and the Tab
//!   stop is the first enabled choice.
//! - **removed**: the index is a place in the list, so after a removal it names whatever is there
//!   now (or nothing). Focus and hover follow each choice's id (`Choice.key`, else its label), so
//!   they stay on the same choice when others come and go, and move to the control's stop when
//!   the focused choice goes.
//!
//! **Input.** A choice acts like a button (button.zig): a press and a release over the same choice
//! picks it, as do Enter and Space released on it; a press dragged off, Escape, losing the window's
//! focus or a cancel pick nothing. The control is one Tab stop: the picked choice, or the first
//! enabled one when the picked one can't take focus. Left and Right move focus and selection
//! together to the next choice that can take focus (skipping disabled and wholly clipped ones;
//! they stop at the ends), Home and End to the first and last. Up and Down are left alone.
//!
//! **Looks.** The picked choice is the accent (`theme.primary`) and slides to a new one
//! (`theme.slide_ns`; reduced motion jumps; a new pick while it slides turns it round). Hover and
//! held tint a choice as a button's are; focus is a ring around the focused choice; a disabled
//! choice is faded. Choices are as wide as the widest, so the track doesn't jump. In a narrow
//! place the control's own label is cut with "…" first, then the choices lose padding, and only
//! then are their labels cut; in a flexible region the choices keep their labels whole.
//!
//! Ids: the control's is its label (or `.key`) in the current scope, each choice's its own key or
//! label inside that. Queries: `Ui.findChoice`, `Ui.selectedChoice`.

const std = @import("std");
const draw = @import("draw");
const text = @import("text");
const Ui = @import("ui.zig").Ui;
const id_mod = @import("id.zig");
const theme_mod = @import("theme.zig");
const feel_mod = @import("feel.zig");
const flex_mod = @import("flex.zig");
const button_mod = @import("button.zig");
const toggle_mod = @import("toggle.zig");
const ring_mod = @import("ring.zig");
const layout = @import("layout.zig");

/// One choice of a segmented control.
pub const Choice = struct {
    /// What it shows.
    label: []const u8,
    /// Its id instead of the label, inside the control: for a label that changes (a translation)
    /// or repeats.
    key: ?[]const u8 = null,
    /// False: drawn faded; it can't be picked, takes no focus, and the arrows skip it.
    enabled: bool = true,
};

/// What a segmented control looks like. It is the same control for the keyboard, the pointer and the app.
pub const Look = enum {
    /// A track with the picked choice raised on it: for a setting.
    track,
    /// Words in a row over a thin line, with a thick one under the picked choice: for the pages of a window (`Ui.tabs`).
    /// Each is as wide as its words, the line goes across all the room there is, and its own label isn't drawn.
    tabs,
};

/// How a segmented control is made.
pub const Options = struct {
    /// What it looks like.
    look: Look = .track,
    /// Its id instead of the label, in the current scope.
    key: ?[]const u8 = null,
    /// False: every choice is disabled.
    enabled: bool = true,
    /// Draw its own label before the track. False still names it for queries (a toolbar's
    /// "Day | Week | Month").
    show_label: bool = true,
};

/// How `Ui.tabs` are made.
pub const TabsOptions = struct {
    /// Their id instead of their name, in the current scope.
    key: ?[]const u8 = null,
    /// False: none can be picked.
    enabled: bool = true,
};

/// Ids of segmented elements in the draw list are the control's id mixed with this.
const paint_domain: u64 = 0x7365_676d_656e_0001;

/// The least air between the selection's edge and a label, before the label is cut.
const label_air = 5;
/// The lines between choices: how far they stay from the selection's height, and how much of the edge's colour they have.
const between_air = 6;
const between_ink = 0.6;

/// What `Ui.segmented` does.
pub fn segmented(ui: *Ui, label: []const u8, index: *usize, choices: []const Choice, options: Options) bool {
    const t = ui.theme;
    const r = &ui.region;
    const gid = id_mod.of(ui.scopeId(), options.key orelse label);
    const as_tabs = options.look == .tabs;
    const shown_label: []const u8 = if (options.show_label and !as_tabs) label else "";
    const lstyle = labelStyle(ui);
    const label_w = text.measure(ui.fonts, lstyle, shown_label);
    const label_min = if (shown_label.len == 0) 0 else @min(label_w, text.measure(ui.fonts, lstyle, text.ellipsis));
    const flexible = ui.flexible();
    const place_key = ui.placeKey();

    // The choices are kept in the region's storage, in either layout: placed at once they are
    // drawn below and given back.
    const seg_start = r.segments.items.len;
    const byte_start = r.bytes.items.len;
    defer if (!flexible) {
        r.segments.items.len = seg_start;
        r.bytes.items.len = byte_start;
    };
    r.segments.ensureUnusedCapacity(ui.gpa, choices.len) catch {
        ui.fail(error.OutOfMemory);
        return false;
    };
    const label_span = r.copy(ui.gpa, shown_label) orelse {
        ui.fail(error.OutOfMemory);
        return false;
    };
    var widest: f32 = 0;
    const cstyle = choiceStyle(ui);
    for (choices) |c| {
        const w = text.measure(ui.fonts, cstyle, c.label);
        widest = @max(widest, w);
        const span = r.copy(ui.gpa, c.label) orelse {
            ui.fail(error.OutOfMemory);
            return false;
        };
        r.segments.appendAssumeCapacity(.{ .label = span, .label_w = w, .enabled = options.enabled and c.enabled, .picked = false, .shown = .{}, .ring = false, .state = null });
    }
    const n = choices.len;
    const high = if (as_tabs) t.control_height + tab_foot else t.control_height;
    const rect: draw.Rect = if (flexible) .{} else ui.place(if (as_tabs) ui.available() else @min(natural(t, label_w, widest, n), ui.available()), high);

    // The control first, then its choices: they are on top of it for input.
    var key = place_key;
    var group: ?u32 = null;
    if (ui.claim(gid, .segmented, label)) |st| {
        key = gid ^ paint_domain;
        group = ui.indexOf(st);
        st.enabled = options.enabled;
        st.focusable = false;
        st.tab_stop = false;
    }
    var changed = false;
    for (choices, 0..) |c, i| {
        const seg = &r.segments.items[seg_start + i];
        const sid = id_mod.of(gid, c.key orelse c.label);
        const st = ui.claim(sid, .segment, c.label) orelse continue;
        seg.state = ui.indexOf(st);
        // Taken even when disabled, so a click made before it was disabled doesn't wait forever.
        if (ui.clicked(sid) and seg.enabled and index.* != i) {
            index.* = i;
            changed = true;
        }
    }

    const picked: ?usize = if (index.* < n) index.* else null;
    // The one Tab stop: the picked choice, else the first that can take focus.
    var stop: ?usize = if (picked) |p| (if (r.segments.items[seg_start + p].enabled) p else null) else null;
    if (stop == null) for (r.segments.items[seg_start..][0..n], 0..) |seg, i| if (seg.enabled) {
        stop = i;
        break;
    };
    const now = ui.info.now;
    const timing: feel_mod.Timing = .of(t, ui.motion);
    for (r.segments.items[seg_start..][0..n], choices, 0..) |*seg, c, i| {
        seg.picked = picked == i;
        const si = seg.state orelse continue;
        const st = &ui.states.items[si];
        const sid = id_mod.of(gid, c.key orelse c.label);
        st.enabled = seg.enabled;
        st.focusable = seg.enabled;
        st.tab_stop = stop == i;
        st.checked = seg.picked;
        st.group = gid;
        if (seg.enabled) {
            st.feel.update(ui.holds().on(sid, true), timing, now);
            seg.ring = ui.focus == sid and ui.focus_visible and ui.window_focused;
        } else {
            st.feel = .{};
        }
        seg.shown = st.feel.shown(now);
    }

    // Where the selection is in this frame: it slides from the last pick, and appears at once.
    var pill: ?f32 = if (picked) |p| @floatFromInt(p) else null;
    if (group) |gi| {
        const st = &ui.states.items[gi];
        if (picked) |p| {
            const to: f32 = @floatFromInt(p);
            if (st.fresh or st.pick == null) st.slide.jump(to) else st.slide.set(to, ui.eventTime(), if (ui.motion) t.slide_ns else 0);
            st.pick = @intCast(p);
            pill = st.slide.value(now);
        } else {
            st.pick = null;
            st.slide.jump(0);
        }
    }

    const sg: flex_mod.Segmented = .{
        .paint = paintPlaced,
        .look = options.look,
        .key = key,
        .label = label_span,
        .label_w = label_w,
        .label_min = label_min,
        .choices = .{ .start = @intCast(seg_start), .len = @intCast(n) },
        .widest = widest,
        .pill = pill,
        .enabled = options.enabled,
        .state = group,
    };
    if (flexible) {
        const face = ui.fonts.get(if (shown_label.len > 0) lstyle.face else cstyle.face);
        const size = if (shown_label.len > 0) lstyle.size else cstyle.size;
        const segs = r.segments.items[seg_start..][0..n];
        const node: layout.Node = .{ .w = if (as_tabs) .grow else .fit, .content = .{
            .w = if (as_tabs) tabsWide(segs, t.segment_pad) else natural(t, label_w, widest, n),
            .min_w = if (as_tabs) @min(tabsWide(segs, floorPad(t)), tab_least * @as(f32, @floatFromInt(n))) else least(t, label_min, widest, n),
            .h = high,
            .baseline = (t.control_height - face.lineHeight(size)) / 2 + face.ascent(size),
        } };
        flex_mod.record(ui, node, .{ .segmented = sg });
        return changed;
    }
    mark(ui, rect, &sg, false);
    ui.list.element(key) catch {
        ui.fail(error.OutOfMemory);
        return changed;
    };
    paint(ui, rect, &sg) catch ui.fail(error.OutOfMemory);
    return changed;
}

/// Draws a segmented control of a flexible region in the box it got: from here on input finds
/// it and its choices there.
fn paintPlaced(ui: *Ui, rect: draw.Rect, sg: *const flex_mod.Segmented) void {
    mark(ui, rect, sg, true);
    ui.list.element(sg.key) catch return ui.fail(error.OutOfMemory);
    paint(ui, rect, sg) catch ui.fail(error.OutOfMemory);
}

/// Gives the control and each choice its rectangle in `rect` (and, in a region, its place in
/// drawing order), and marks them drawn here.
fn mark(ui: *Ui, rect: draw.Rect, sg: *const flex_mod.Segmented, reorder: bool) void {
    const a = arrange(ui.theme, rect, sg.label_w, sg.label_min, sg.widest, sg.choices.len);
    if (sg.state) |gi| {
        const st = &ui.states.items[gi];
        st.rect = rect;
        if (reorder) ui.raiseState(gi);
        ui.drawn(st);
    }
    for (ui.region.segments.items[sg.choices.start..][0..sg.choices.len], 0..) |seg, i| {
        const si = seg.state orelse continue;
        const st = &ui.states.items[si];
        st.rect = if (sg.look == .tabs) tabAt(ui.theme, rect, ui.region.segments.items[sg.choices.start..][0..sg.choices.len], i) else a.slice(i);
        if (reorder) ui.raiseState(si);
        ui.drawn(st);
    }
}

fn labelStyle(ui: *const Ui) text.Style {
    return .{ .face = ui.faces.body, .size = ui.theme.body.size };
}

fn choiceStyle(ui: *const Ui) text.Style {
    return .{ .face = ui.faces.button, .size = ui.theme.button.size };
}

/// A choice's width where there is room: its label and padding, never narrower than tall.
fn choiceWidth(t: *const theme_mod.Theme, widest: f32) f32 {
    return @max(widest + 2 * t.segment_pad, t.control_height);
}

/// The least a choice is given before its label is cut: the label with a little padding.
fn choiceFloor(t: *const theme_mod.Theme, widest: f32) f32 {
    return @min(widest + 2 * floorPad(t), choiceWidth(t, widest));
}

fn floorPad(t: *const theme_mod.Theme) f32 {
    return @min(t.segment_pad, t.track_inset + label_air);
}

fn trackWidth(t: *const theme_mod.Theme, widest: f32, n: usize) f32 {
    if (n == 0) return t.control_min_width;
    return @as(f32, @floatFromInt(n)) * choiceWidth(t, widest);
}

/// How wide a segmented control is where there is room.
fn natural(t: *const theme_mod.Theme, label_w: f32, widest: f32, n: usize) f32 {
    const head = if (label_w > 0) label_w + t.label_gap else 0;
    return head + trackWidth(t, widest, n);
}

/// The least a flexible region gives it: its label cut to "…", every choice's label whole.
fn least(t: *const theme_mod.Theme, label_min: f32, widest: f32, n: usize) f32 {
    const head = if (label_min > 0) label_min + t.label_gap else 0;
    if (n == 0) return head + t.control_min_width;
    return head + @as(f32, @floatFromInt(n)) * choiceFloor(t, widest);
}

/// Where a segmented control's parts go in its box.
pub const Arranged = struct {
    /// The room its own label has (0: not drawn).
    label_room: f32,
    /// The track, choices side by side inside.
    track: draw.Rect,
    /// Each choice's width.
    choice_w: f32,

    /// The `i`th choice's rectangle (fractional `i` for the selection between two).
    pub fn at(a: Arranged, i: f32) draw.Rect {
        return .{ .x = a.track.x + i * a.choice_w, .y = a.track.y, .w = a.choice_w, .h = a.track.h };
    }

    /// The `i`th choice's rectangle.
    pub fn slice(a: Arranged, i: usize) draw.Rect {
        return a.at(@floatFromInt(i));
    }
};

/// Shares `rect.w` out: the control's label gives way to "…" first, then the choices lose padding
/// down to their floor, then the label goes, and only then are the choices' labels cut.
pub fn arrange(t: *const theme_mod.Theme, rect: draw.Rect, label_w: f32, label_min: f32, widest: f32, n: usize) Arranged {
    var gap: f32 = if (label_w > 0) t.label_gap else 0;
    var label_room = label_w;
    var track_w = trackWidth(t, widest, n);
    const track_min = if (n == 0) track_w else @as(f32, @floatFromInt(n)) * choiceFloor(t, widest);
    var excess = label_room + gap + track_w - rect.w;
    if (excess > 0) {
        const cut = @min(excess, label_room - label_min);
        label_room -= cut;
        excess -= cut;
    }
    if (excess > 0) {
        const cut = @min(excess, track_w - track_min);
        track_w -= cut;
        excess -= cut;
    }
    if (excess > 0 and label_room > 0) {
        excess -= label_room + gap;
        label_room = 0;
        gap = 0;
    }
    if (excess > 0) track_w = @max(track_w - excess, 0);
    const x = rect.x + if (label_room > 0) label_room + gap else 0;
    return .{
        .label_room = label_room,
        .track = .{ .x = x, .y = rect.y, .w = track_w, .h = rect.h },
        .choice_w = if (n == 0) 0 else track_w / @as(f32, @floatFromInt(n)),
    };
}

fn paint(ui: *Ui, rect: draw.Rect, sg: *const flex_mod.Segmented) error{OutOfMemory}!void {
    const t = ui.theme;
    const r = &ui.region;
    const segs = r.segments.items[sg.choices.start..][0..sg.choices.len];
    const n = segs.len;
    if (sg.look == .tabs) return paintTabs(ui, rect, sg, segs);
    const a = arrange(t, rect, sg.label_w, sg.label_min, sg.widest, n);
    const live = sg.enabled and n > 0;
    const fade: f32 = if (live) 1 else t.disabled_fill;

    // Its own label, cut with "…" when it has less room than it needs.
    if (a.label_room > 0) {
        const style = labelStyle(ui);
        const top = rect.y + (rect.h - ui.fonts.get(style.face).lineHeight(style.size)) / 2;
        _ = try text.render.addMeasured(&ui.list, ui.fonts, style, rect.x, top, if (sg.enabled) t.text else t.disabled_text, r.bytesOf(sg.label), sg.label_w, flex_mod.Region.most(sg.label_w, a.label_room));
    }

    const round = trackRadius(t);
    try ui.list.box(a.track, .{
        .radius = round,
        .exponent = t.exponent,
        .fill = t.track.fill.fade(fade),
        .border = .{ .width = t.border_width, .color = t.track.border.fade(fade) },
    }, null);
    if (n == 0) return;

    const inner = @max(t.radius - t.track_inset, 0);
    const pill: ?f32 = if (sg.pill) |p| std.math.clamp(p, 0, @as(f32, @floatFromInt(n - 1))) else null;
    // Hover and held tints of choices that aren't picked.
    for (segs, 0..) |seg, i| {
        if (seg.picked or !seg.enabled or (seg.shown.hover <= 0 and seg.shown.press <= 0)) continue;
        try ui.list.box(a.slice(i).inset(t.track_inset), .{
            .radius = inner,
            .exponent = t.exponent,
            .fill = button_mod.shade(t.track, seg.shown).fill,
        }, null);
    }
    // Thin lines between choices where neither side is tinted or selected.
    for (1..n) |i| {
        const quiet = 1 - @max(@max(cover(pill, i - 1), cover(pill, i)), @max(tint(segs[i - 1]), tint(segs[i])));
        if (quiet <= 0) continue;
        const s = a.slice(i);
        const margin = t.track_inset + between_air;
        if (s.h <= 2 * margin) continue;
        try ui.list.box(.{ .x = s.x - t.border_width / 2, .y = s.y + margin, .w = t.border_width, .h = s.h - 2 * margin }, .{ .fill = t.track.border.fade(between_ink * quiet * fade) }, null);
    }
    // The selection. On its way it lies over a part of a label, so the letters under it have its ink and the
    // rest the track's, cut along its edge: one colour for a whole word reads on neither side of it.
    const chosen: ?flex_mod.Segment = if (pill) |p| for (segs) |seg| {
        if (seg.picked) break seg;
    } else segs[@trunc(@round(p))] else null;
    const fill = if (chosen) |c| (if (c.enabled) button_mod.shade(t.primary, c.shown).fill else t.primary.fill.fade(t.disabled_fill)) else draw.Color.transparent;
    // Letters can only be hidden by what can't be seen through.
    const hides = fill.a >= 1;
    if (hides) for (segs, 0..) |seg, i| if (cover(pill, i) < 1) try name(ui, a, seg, i, if (seg.enabled) t.track.text else t.disabled_text);
    if (pill) |p| {
        const at = a.at(p).inset(t.track_inset);
        try ui.list.box(at, .{
            .radius = inner,
            .exponent = t.exponent,
            .fill = fill,
            .border = .{ .width = if (t.chosen_edge.isClear()) 0 else 1, .color = t.chosen_edge.fade(if (chosen.?.enabled) 1 else t.disabled_fill) },
        }, null);
        if (hides) {
            const moving = p != @round(p);
            if (moving) try ui.list.pushClip(at);
            for (segs, 0..) |seg, i| if (cover(pill, i) > 0) try name(ui, a, seg, i, if (seg.enabled) t.primary.text else t.primary.text.fade(t.disabled_fill));
            if (moving) try ui.list.popClip();
        }
    }
    if (!hides) for (segs, 0..) |seg, i| {
        const own = if (chosen) |c| c.enabled else false;
        // On the faded accent the grey of disabled words is lost: halfway to the text it is as clear as elsewhere.
        const quiet = if (seg.picked) toggle_mod.blend(t.disabled_text, t.text, 0.5) else t.disabled_text;
        try name(ui, a, seg, i, if (!seg.enabled) quiet else if (own) toggle_mod.blend(t.track.text, t.primary.text, cover(pill, i)) else t.track.text);
    };
    // Focus: a ring just inside the focused choice's edge, and the track between it and the selection.
    for (segs, 0..) |seg, i| if (seg.ring) try ring_mod.within(ui, a.slice(i), round, t.exponent, t.track_inset - t.focus_width, t.track.fill);
}

/// The choices have the corners of a control, a little smaller. The track goes evenly around them.
fn trackRadius(t: *const theme_mod.Theme) f32 {
    const inner = t.radius - t.track_inset;
    return if (inner > 0) draw.corner.around(inner, t.track_inset, t.exponent) else t.radius;
}

/// A choice's label, centred; cut with "…" only below the floor.
fn name(ui: *Ui, a: Arranged, seg: flex_mod.Segment, i: usize, ink: draw.Color) error{OutOfMemory}!void {
    const style = choiceStyle(ui);
    const s = a.slice(i);
    const room = @max(a.choice_w - 2 * floorPad(ui.theme), 0);
    const most = flex_mod.Region.most(seg.label_w, room);
    const w = most orelse seg.label_w;
    const top = s.y + (s.h - ui.fonts.get(style.face).lineHeight(style.size)) / 2;
    _ = try text.render.addMeasured(&ui.list, ui.fonts, style, s.x + (s.w - w) / 2, top, ink, ui.region.bytesOf(seg.label), seg.label_w, most);
}

/// How far the selection at `pill` covers choice `i`, 0 to 1.
fn cover(pill: ?f32, i: usize) f32 {
    const at = pill orelse return 0;
    return std.math.clamp(1 - @abs(at - @as(f32, @floatFromInt(i))), 0, 1);
}

// ── tabs ─────────────────────────────────────────────────────────────────────────────────────────

/// Room under the words of tabs, with the lines at its bottom.
const tab_foot: f32 = 4;
/// How far the line under the picked tab goes past its words.
const tab_past: f32 = 2;
/// The narrowest a tab gets: a letter with "…", and still wide enough to hit (WCAG 2.5.8 asks for 24).
const tab_least = 24;

/// How wide tabs are with so much room beside their words.
fn tabsWide(segs: []const flex_mod.Segment, pad: f32) f32 {
    var w: f32 = 0;
    for (segs) |seg| w += seg.label_w + 2 * pad;
    return w;
}

/// Where tab `i` is in `rect`. In a narrow place they first lose the room beside their words, then each the same part of
/// its width.
fn tabAt(t: *const theme_mod.Theme, rect: draw.Rect, segs: []const flex_mod.Segment, i: usize) draw.Rect {
    const spare = rect.w - tabsWide(segs, 0);
    const both: f32 = @floatFromInt(2 * @max(segs.len, 1));
    const pad = std.math.clamp(spare / both, floorPad(t), @max(t.segment_pad, floorPad(t)));
    const all = tabsWide(segs, pad);
    const k = if (all > rect.w and all > 0) rect.w / all else 1;
    return .{ .x = rect.x + tabsWide(segs[0..i], pad) * k, .y = rect.y, .w = (segs[i].label_w + 2 * pad) * k, .h = rect.h };
}

fn paintTabs(ui: *Ui, rect: draw.Rect, sg: *const flex_mod.Segmented, segs: []const flex_mod.Segment) error{OutOfMemory}!void {
    const t = ui.theme;
    const s = ui.info.scale;
    const f = s.factor();
    const foot = s.onPixel(rect.bottom());
    const thin = s.line(1) / f;
    try ui.list.box(.{ .x = rect.x, .y = foot - thin, .w = rect.w, .h = thin }, .{ .fill = t.rule }, null);
    if (segs.len == 0) return;
    const style = choiceStyle(ui);
    const line_h = ui.fonts.get(style.face).lineHeight(style.size);
    const pill: ?f32 = if (sg.pill) |p| std.math.clamp(p, 0, @as(f32, @floatFromInt(segs.len - 1))) else null;
    for (segs, 0..) |seg, i| {
        const at = tabAt(t, rect, segs, i);
        const body: draw.Rect = .{ .x = at.x, .y = at.y, .w = at.w, .h = rect.h - tab_foot };
        if (seg.enabled and (seg.shown.hover > 0 or seg.shown.press > 0)) {
            try ui.list.box(body.inset(t.track_inset), .{ .radius = @max(t.radius - t.track_inset, 0), .exponent = t.exponent, .fill = button_mod.shade(t.plain, seg.shown).fill }, null);
        }
        const ink = if (seg.enabled) toggle_mod.blend(t.dim, t.text, @max(cover(pill, i), seg.shown.hover)) else t.disabled_text;
        const w = @min(seg.label_w, at.w);
        _ = try text.render.addMeasured(&ui.list, ui.fonts, style, at.x + (at.w - w) / 2, body.y + (body.h - line_h) / 2, ink, ui.region.bytesOf(seg.label), seg.label_w, flex_mod.Region.most(seg.label_w, at.w));
    }
    if (pill) |p| {
        const from: usize = @trunc(@floor(p));
        const a = underTab(t, rect, segs, from);
        const b = underTab(t, rect, segs, @min(from + 1, segs.len - 1));
        const way = p - @floor(p);
        const left = a[0] + (b[0] - a[0]) * way;
        const right = a[1] + (b[1] - a[1]) * way;
        const thick = s.line(t.tab_line) / f;
        const accent = if (t.chosen_edge.isClear()) t.primary.fill else t.chosen_edge;
        const live = sg.enabled and segs[@trunc(@round(p))].enabled;
        try ui.list.box(.{ .x = left, .y = foot - thick, .w = right - left, .h = thick }, .{ .radius = thick / 2, .exponent = draw.circle_exponent, .fill = accent.fade(if (live) 1 else t.disabled_fill) }, null);
    }
    for (segs, 0..) |seg, i| if (seg.ring) {
        const at = tabAt(t, rect, segs, i);
        const body: draw.Rect = .{ .x = at.x, .y = at.y, .w = at.w, .h = rect.h - tab_foot };
        try ring_mod.paint(ui, body.inset(t.track_inset + 1), @max(t.radius - t.track_inset - 1, 0), t.exponent);
    };
}

/// Where the thick line under tab `i` begins and ends: under its words.
fn underTab(t: *const theme_mod.Theme, rect: draw.Rect, segs: []const flex_mod.Segment, i: usize) [2]f32 {
    const at = tabAt(t, rect, segs, i);
    const half = @min(segs[i].label_w / 2 + tab_past, at.w / 2);
    const mid = at.x + at.w / 2;
    return .{ mid - half, mid + half };
}

fn tint(seg: flex_mod.Segment) f32 {
    if (seg.picked or !seg.enabled) return 0;
    return @max(seg.shown.hover, seg.shown.press);
}

test "arrange: the label gives way first, then padding, then the label goes, then choice labels are cut" {
    const t = &theme_mod.Theme.dark;
    const widest: f32 = 40;
    const n = 3;
    const nat = natural(t, 100, widest, n);
    const at: draw.Rect = .{ .x = 10, .w = nat, .h = 36 };
    var a = arrange(t, at, 100, 8, widest, n);
    try std.testing.expectEqual(@as(f32, 100), a.label_room);
    try std.testing.expectEqual(choiceWidth(t, widest), a.choice_w);
    try std.testing.expectEqual(@as(f32, 10 + 100 + 12), a.track.x);
    // 50 narrower: the label is cut by 50, choices keep their width.
    a = arrange(t, .{ .x = 10, .w = nat - 50, .h = 36 }, 100, 8, widest, n);
    try std.testing.expectEqual(@as(f32, 50), a.label_room);
    try std.testing.expectEqual(choiceWidth(t, widest), a.choice_w);
    // Narrower than the label's floor and the choices' natural width: choices shrink to the floor.
    const floor_total = least(t, 8, widest, n);
    a = arrange(t, .{ .w = floor_total, .h = 36 }, 100, 8, widest, n);
    try std.testing.expectEqual(@as(f32, 8), a.label_room);
    try std.testing.expectApproxEqAbs(choiceFloor(t, widest), a.choice_w, 1e-4);
    // Narrower still: the label goes, then the choices shrink below their floor.
    a = arrange(t, .{ .w = floor_total - 10, .h = 36 }, 100, 8, widest, n);
    try std.testing.expectEqual(@as(f32, 0), a.label_room);
    try std.testing.expectEqual(@as(f32, 0), a.track.x);
    try std.testing.expectApproxEqAbs(choiceFloor(t, widest), a.choice_w, 1e-4);
    a = arrange(t, .{ .w = 30, .h = 36 }, 100, 8, widest, n);
    try std.testing.expectApproxEqAbs(@as(f32, 10), a.choice_w, 1e-4);
    a = arrange(t, .{ .w = 0, .h = 36 }, 100, 8, widest, n);
    try std.testing.expectEqual(@as(f32, 0), a.choice_w);
    // No choices: an empty track as wide as the narrowest button.
    a = arrange(t, .{ .w = 300, .h = 36 }, 0, 0, 0, 0);
    try std.testing.expectEqual(t.control_min_width, a.track.w);
}

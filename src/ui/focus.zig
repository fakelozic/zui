//! Where the keyboard is: Tab, the arrows inside a group of choices, and what has it when its widget goes. See `Ui`, "Focus".

const Ui = @import("ui.zig").Ui;
const state_mod = @import("state.zig");
const id_mod = @import("id.zig");
const event_mod = @import("event.zig");
const hands_mod = @import("hands.zig");
const modal_mod = @import("modal.zig");

const Id = id_mod.Id;
const Hit = state_mod.Hit;
const WidgetState = state_mod.WidgetState;

/// Moves focus and selection together from the focused choice of a segmented control to the
/// next (`right`) or previous (`left`) one that can take focus, or the first (`home`) or last
/// (`end`), skipping disabled and wholly clipped ones, without wrapping. The move is a click
/// on the new choice: it is picked in the next build, in order with every other click.
pub fn moveChoice(ui: *Ui, key: event_mod.Key, at: ?u64) void {
    const f = focusedEnabled(ui) orelse return;
    const cur = state_mod.shown(ui, f) orelse return;
    if (cur.role != .segment) return;
    const g = cur.group orelse return;
    var to: ?Id = null;
    var to_order: u32 = 0;
    for (ui.states.items) |*st| {
        const h = st.hit orelse continue;
        if (h.role != .segment or h.group != g or !h.enabled or !h.focusable) continue;
        const better = switch (key) {
            .right => h.order > cur.order and (to == null or h.order < to_order),
            .left => h.order < cur.order and (to == null or h.order > to_order),
            .home => to == null or h.order < to_order,
            .end => to == null or h.order > to_order,
            else => false,
        };
        if (better) {
            to = st.id;
            to_order = h.order;
        }
    }
    // The keyboard is in use, at the end too.
    if (!ui.focus_visible) ui.needs = true;
    ui.focus_visible = true;
    const t = to orelse return;
    if (t == f and cur.checked) return;
    // Space held on the choice it leaves lets go without picking it.
    ui.armed = null;
    ui.focus = t;
    hands_mod.addClick(ui, t, at);
}

/// The text target with focus in the frame on screen.
pub fn focusedText(ui: *const Ui) ?Id {
    const f = focusedEnabled(ui) orelse return null;
    return if (hands_mod.isText(ui, f)) f else null;
}

/// What has the keys and isn't typed into, with focus in the frame on screen.
pub fn focusedKeys(ui: *const Ui) ?Id {
    const f = focusedEnabled(ui) orelse return null;
    const h = state_mod.shown(ui, f) orelse return null;
    return if (h.role == .keys) f else null;
}

/// The slider with focus in the frame on screen.
pub fn focusedSlider(ui: *const Ui) ?Id {
    const f = focusedEnabled(ui) orelse return null;
    const h = state_mod.shown(ui, f) orelse return null;
    return if (h.role == .slider) f else null;
}

/// What has the keyboard, if the frame on screen shows it and it can be used.
pub fn focusedEnabled(ui: *const Ui) ?Id {
    const f = ui.focus orelse return null;
    const st = state_mod.shown(ui, f) orelse return null;
    return if (st.enabled and st.focusable) f else null;
}

/// Moves focus to the next (or previous) focusable widget of the frame on screen, wrapping. A
/// segmented control is one stop: Tab leaves it for the next widget, and enters it at its stop.
pub fn moveFocus(ui: *Ui, forward: bool) void {
    const now: ?Hit = if (ui.focus) |f| state_mod.shown(ui, f) else null;
    const cur: ?u32 = if (now) |st| (if (st.focusable) st.order else null) else null;
    const group: ?Id = if (now) |st| st.group else null;
    var best: ?*const WidgetState = null;
    var wrap: ?*const WidgetState = null;
    const low = modal_mod.floor(ui);
    for (ui.states.items) |*st| {
        const h = st.hit orelse continue;
        if (!h.focusable or !h.tab_stop or h.order < low) continue;
        if (group != null and h.group == group) continue;
        if (forward) {
            if (wrap == null or h.order < wrap.?.hit.?.order) wrap = st;
            if (cur) |c| if (h.order > c and (best == null or h.order < best.?.hit.?.order)) {
                best = st;
            };
        } else {
            if (wrap == null or h.order > wrap.?.hit.?.order) wrap = st;
            if (cur) |c| if (h.order < c and (best == null or h.order > best.?.hit.?.order)) {
                best = st;
            };
        }
    }
    // Nothing else to go to: a segmented control alone keeps focus at its stop.
    const to = best orelse wrap orelse if (group) |g| stopOf(ui, g) else null;
    ui.focus = if (to) |t| t.id else null;
}

/// The Tab stop of the segmented control `group` in the frame on screen.
fn stopOf(ui: *const Ui, group: Id) ?*const WidgetState {
    for (ui.states.items) |*st| if (st.hit) |h| if (h.group == group and h.focusable and h.tab_stop) return st;
    return null;
}

/// Where focus goes when its widget disappears: the stop of the segmented control it was a
/// choice of, else the first focusable widget built after the one that came before it, else the
/// last one, else nowhere. Places are compared with those of the frame shown, before this
/// build's become them: others may go in the same build.
pub fn nextFocus(ui: *const Ui, frame: u64) ?Id {
    const id = ui.focus orelse return null;
    const gone = for (ui.states.items) |*st| {
        if (st.id == id) break st;
    } else return null;
    const low = modal_mod.floor(ui);
    const stood = if (gone.hit) |h| h.order else gone.order;
    if (if (gone.hit) |h| h.group else gone.group) |g| for (ui.states.items) |*st| {
        if (st.seen == frame and st.group == g and st.focusable and st.tab_stop) return st.id;
    };
    // The nearest widget before it that is still there, in this build's order.
    var ahead: ?*const WidgetState = null;
    for (ui.states.items) |*st| {
        const h = st.hit orelse continue;
        if (st.seen != frame or st.id == id or h.order >= stood) continue;
        if (ahead == null or h.order > ahead.?.hit.?.order) ahead = st;
    }
    var after: ?*const WidgetState = null;
    var last: ?*const WidgetState = null;
    for (ui.states.items) |*st| {
        if (st.seen != frame or !st.focusable or !st.tab_stop or st.order < low) continue;
        if (last == null or st.order > last.?.order) last = st;
        if (ahead) |a| if (st.order <= a.order) continue;
        if (after == null or st.order < after.?.order) after = st;
    }
    const to = after orelse last orelse return null;
    return to.id;
}

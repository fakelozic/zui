//! `Ui.modal`: a layer that has the window to itself. What lies under it takes no press and no key, and the keyboard goes back
//! where it was when it is gone.

const Ui = @import("ui.zig").Ui;
const types = @import("types.zig");
const state_mod = @import("state.zig");
const id_mod = @import("id.zig");
const hands_mod = @import("hands.zig");

const Id = id_mod.Id;
const ModalOptions = types.ModalOptions;
const Modal = types.Modal;
const WidgetState = state_mod.WidgetState;

/// A `Ui.modal` of a frame.
pub const Front = struct {
    id: Id,
    /// What had the keyboard before it came, and gets it back.
    back: ?Id,
    since: u64,
    wait: u64,
    /// The order of the first widget in it: those before it can't be used.
    floor: u32,
    /// Escape was pressed on it, and at what time.
    left: bool = false,
    left_at: ?u64 = null,
};

/// The order of the first widget of the frame on screen that can be used: 0, or where the topmost modal begins.
pub fn floor(ui: *const Ui) u32 {
    return if (ui.front_len > 0) ui.fronts[ui.front_len - 1].floor else 0;
}

/// Whether a press at `at` comes too soon after the topmost modal to be meant for it.
pub fn early(ui: *const Ui, at: ?u64) bool {
    if (ui.front_len == 0) return false;
    const top = &ui.fronts[ui.front_len - 1];
    return (at orelse return false) < top.since +| top.wait;
}

/// The modals of this build become those on screen. One that came takes the keyboard and every press; when it goes, the
/// keyboard is back where it was. `focusOn` has the last word.
pub fn changeFronts(ui: *Ui, frame: u64) void {
    const old = ui.fronts[0..ui.front_len];
    const new = ui.coming[0..ui.coming_len];
    const low = if (new.len > 0) new[new.len - 1].floor else 0;
    const had = ui.focus;
    if (new.len < old.len) ui.focus = old[new.len].back;
    const came = for (new) |n| {
        const was = for (old) |o| {
            if (o.id == n.id) break true;
        } else false;
        if (!was) break true;
    } else false;
    if (came) {
        ui.focus = null;
        ui.armed = null;
        if (ui.active) |a| if (builtAt(ui, a, frame)) |st| if (st.order < low) {
            ui.drags.cancel(null);
            ui.active = null;
            ui.needs = true;
        };
    }
    if (ui.wanted) |w| if (builtAt(ui, w, frame)) |st| if (st.focusable and st.order >= low) {
        ui.focus = w;
    };
    if (ui.focus != had) ui.needs = true;
    @memcpy(ui.fronts[0..new.len], new);
    ui.front_len = new.len;
}

/// The state of `id`, if `frame` built it.
fn builtAt(ui: *const Ui, id: Id, frame: u64) ?*const WidgetState {
    for (ui.states.items) |*st| if (st.id == id) return if (st.seen == frame) st else null;
    return null;
}

/// See `Ui.modal`.
pub fn modal(ui: *Ui, key: []const u8, options: ModalOptions) Modal {
    const deep = ui.overflow;
    ui.layer(key);
    if (ui.overflow != deep or ui.container().kind != .layer) return .{};
    if (ui.coming_len == types.max_modals) {
        ui.fail(error.TooDeep);
        return .{};
    }
    const id = ui.scopeId();
    const shown_before: ?*Front = for (ui.fronts[0..ui.front_len]) |*f| {
        if (f.id == id) break f;
    } else null;
    // One that takes the place of another gives the keyboard back to where that one had it from.
    const back = if (ui.front_len > ui.coming_len) ui.fronts[ui.coming_len].back else ui.focus;
    var f: Front = if (shown_before) |b| b.* else .{ .id = id, .back = back, .since = ui.eventTime(), .wait = 0, .floor = 0 };
    f.wait = options.wait_ns;
    f.floor = ui.next_order;
    const said: Modal = .{
        .left = f.left and ui.took == .none and ui.click_len == 0,
        .fresh = shown_before == null,
        .since = f.since,
    };
    if (said.left) {
        hands_mod.caused(ui, .click, f.left_at);
        f.left = false;
        shown_before.?.left = false;
    }
    ui.coming[ui.coming_len] = f;
    ui.coming_len += 1;
    return said;
}

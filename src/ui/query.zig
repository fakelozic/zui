//! What the frame on screen shows, for a test and later a screen reader.

const std = @import("std");
const Ui = @import("ui.zig").Ui;
const types = @import("types.zig");
const state_mod = @import("state.zig");
const id_mod = @import("id.zig");

const Id = id_mod.Id;
const Role = types.Role;
const Node = types.Node;
const Hit = state_mod.Hit;

/// See `Ui.find`.
pub fn find(ui: *const Ui, role: Role, visible_label: []const u8) ?Node {
    const want = std.hash.Wyhash.hash(0, visible_label);
    var found: ?Node = null;
    for (ui.states.items) |*st| {
        const h = st.hit orelse continue;
        if (h.role != role or h.label_hash != want) continue;
        if (found != null) return null;
        found = node(ui, st.id, h);
    }
    return found;
}

/// See `Ui.findChoice`.
pub fn findChoice(ui: *const Ui, group: []const u8, choice: []const u8) ?Node {
    const g = ui.find(.segmented, group) orelse return null;
    const want = std.hash.Wyhash.hash(0, choice);
    var found: ?Node = null;
    for (ui.states.items) |*st| {
        const h = st.hit orelse continue;
        if (h.role != .segment or h.group != g.id or h.label_hash != want) continue;
        if (found != null) return null;
        found = node(ui, st.id, h);
    }
    return found;
}

/// See `Ui.selectedChoice`.
pub fn selectedChoice(ui: *const Ui, group: []const u8) ?Node {
    const g = ui.find(.segmented, group) orelse return null;
    for (ui.states.items) |*st| {
        const h = st.hit orelse continue;
        if (h.role == .segment and h.group == g.id and h.checked) return node(ui, st.id, h);
    }
    return null;
}

/// What `h`, the widget `id` on screen, is to a query.
pub fn node(ui: *const Ui, id: Id, h: Hit) Node {
    const r = ui.holds().on(id, h.enabled);
    return .{
        .id = id,
        .role = h.role,
        .rect = h.rect,
        .enabled = h.enabled,
        .focused = ui.focus == id,
        .hovered = r.hovered,
        // A slider is held wherever the pointer is.
        .pressed = r.held or (h.role == .slider and ui.active == id),
        .checked = h.role == .toggle and h.checked,
        .selected = h.role == .segment and h.checked,
        .group = h.group,
        .tab_stop = h.focusable and h.tab_stop,
        .value = h.value,
        .fraction = h.fraction,
        .visible = state_mod.shownPart(h.rect, h.clip, ui.shown_scale),
    };
}

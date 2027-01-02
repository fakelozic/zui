//! Places of the window an app draws itself and that still are what the person expects: one that is pressed, one that has the
//! arrow keys. `Ui.handle` is the one that is dragged, `Ui.textTarget` the one typed into, `Ui.scrollArea` the one that scrolls.
//!
//! They draw nothing. `zui.parts.grid` is made with them, and shows how they go together.

const draw = @import("draw");
const Ui = @import("ui.zig").Ui;
const id_mod = @import("id.zig");
const typing = @import("typing.zig");
const types = @import("types.zig");
const feel_mod = @import("feel.zig");

/// How an area that is pressed is made.
pub const PressOptions = struct {
    /// False: it takes the press and does nothing.
    enabled: bool = true,
    /// Tab stops at it, and Enter and Space press it. False where something else moves the keyboard, such as a `Ui.keyArea` around it.
    focusable: bool = true,
};

/// An area that is pressed, in this frame.
pub const Pressed = struct {
    /// It was pressed and let go, or Enter or Space was. True once for each.
    clicked: bool = false,
    /// The pointer is over it, and no other control holds the press.
    hovered: bool = false,
    /// It is held down.
    held: bool = false,
    /// How far the looks for both have come, as they fade in and out with every button: for `ui.button.shade`.
    shown: feel_mod.Shown = .{},
    /// The keyboard is on it and was used last: draw `Ui.focusRing`.
    ring: bool = false,
};

/// What `Ui.pressArea` does.
pub fn pressArea(ui: *Ui, key: []const u8, rect: draw.Rect, options: PressOptions) Pressed {
    const st = ui.claim(id_mod.of(ui.scopeId(), key), .button, key) orelse return .{};
    const id = st.id;
    st.rect = rect;
    st.enabled = options.enabled and !st.shared;
    st.focusable = st.enabled and options.focusable;
    ui.drawn(st);
    const took = ui.clicked(id);
    if (!st.enabled) {
        st.feel = .{};
        return .{};
    }
    const on = ui.holds().on(id, true);
    st.feel.update(on, .of(ui.theme, ui.motion), ui.info.now);
    return .{
        .clicked = took,
        .hovered = on.hovered,
        .held = on.held,
        .shown = st.feel.shown(ui.info.now),
        .ring = ui.focus == id and ui.focus_visible and ui.window_focused,
    };
}

/// What `Ui.keyArea` does.
pub fn keyArea(ui: *Ui, key: []const u8, rect: draw.Rect) typing.Target {
    return target(ui, .keys, key, rect);
}

/// Something that takes the keyboard, and that the app draws.
pub fn target(ui: *Ui, role: types.Role, key: []const u8, rect: draw.Rect) typing.Target {
    const st = ui.claim(id_mod.of(ui.scopeId(), key), role, key) orelse return .{ .id = 0, .focused = false, .ring = false, .hovered = false };
    st.rect = rect;
    st.enabled = !st.shared;
    st.focusable = st.enabled;
    ui.drawn(st);
    const on = st.enabled and ui.focus == st.id;
    return .{
        .id = st.id,
        .focused = on,
        .ring = on and ui.focus_visible and ui.window_focused,
        .hovered = ui.holds().on(st.id, st.enabled).hovered,
    };
}

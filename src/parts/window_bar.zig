//! The bar on top of a window: its name, and minimize, maximize and close. For an app that looks the same on every desktop, and has
//! a bar on those that draw none, as GNOME. With `zui.run` it is one line:
//!
//! ```zig
//! try zui.run(init, State, &state, .{ .title = "Notes", .bar = zui.parts.windowBar, .view = view });
//! ```
//!
//! The view begins below it. Dragging the bar moves the window, a double click makes it as large as the screen and back, the right
//! button opens the desktop's own menu for it, and the edges of the window resize it. The buttons are on the side and in the order
//! the person has chosen in KDE or GNOME. There is no bar in full screen, nor where the desktop draws one.
//!
//! **More in the bar**, or a name that changes: call `windowBarWith` yourself, first in the view and outside any `flex`, and give
//! `zui.run` `.frame = .own` in place of `.bar`. For a bar that looks otherwise, copy this file: it is made from `Ui.window`,
//! `Ui.windowGrip`, `Ui.windowButtons` and `Ui.askWindow`.
//!
//! Queries: `Ui.find(.handle, "Close window")`, in the scope `"window bar"`.

const ui_layer = @import("ui");
const text = @import("text");

const Ui = ui_layer.Ui;
const Buttons = ui_layer.WindowButtons;

/// How a window's bar is made.
pub const Options = struct {
    /// The name in it. Null: the window's own.
    title: ?[]const u8 = null,
    /// How large the name is.
    size: f32 = 13,
    /// The least air between the name and the buttons.
    gap: f32 = 8,
};

/// The bar of the window with its name: what `zui.run` takes as `.bar`.
pub fn windowBar(ui: *Ui) void {
    windowBarWith(ui, .{});
}

/// `windowBar` with options: first in the view, outside any `flex`.
pub fn windowBarWith(ui: *Ui, options: Options) void {
    const w = ui.window();
    if (w.framed or w.fullscreen) return;
    const t = ui.theme;
    const wide = ui.available();
    const bar = ui.place(wide, Buttons.bar);
    ui.scope("window bar");
    defer ui.end();
    ui.windowGrip("grip", bar);
    const where: Buttons = .{ .width = wide, .can_grow = w.can_maximize, .can_hide = w.can_minimize, .layout = w.buttons };
    name(ui, options.title orelse w.title, where, options);
    const look: ui_layer.window_buttons.Style = .{ .ink = t.dim, .lit = t.text, .plate = t.plain.hover, .active = w.active, .maximized = w.maximized };
    if (ui.windowButtons(where, look)) |which| ui.askWindow(switch (which) {
        .minimize => .minimize,
        .maximize => .maximize,
        .close => .close,
    });
    ui.keepUsable();
}

/// In the middle of the window, or as near to it as the buttons leave room for; cut with "…" where there is too little.
fn name(ui: *Ui, words: []const u8, where: Buttons, options: Options) void {
    if (words.len == 0) return;
    const gap = options.gap;
    const style: text.Style = .{ .face = ui.faces.button, .size = options.size };
    const from = where.roomLeft() + gap;
    const room = where.width - where.room() - gap - from;
    if (!(room > 0)) return;
    const full = text.measure(ui.fonts, style, words);
    const w = @min(full, room);
    const x = @min(@max((where.width - w) / 2, from), from + room - w);
    const color = if (ui.window().active) ui.theme.text else ui.theme.text.fade(ui_layer.window_buttons.quiet);
    ui.list.element(ui_layer.id.of(ui.scopeId(), "name")) catch return ui.fail(error.OutOfMemory);
    const top = @round((where.high - ui.fonts.get(style.face).lineHeight(style.size)) / 2);
    _ = text.render.addMeasured(&ui.list, ui.fonts, style, x, top, color, words, full, room) catch return ui.fail(error.OutOfMemory);
}

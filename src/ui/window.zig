//! The window as its own content sees it, for an app that draws the bar of its window itself: what it is called and how it is
//! (`Ui.window`), what it is asked to do (`Ui.askWindow`), and the area one takes hold of it by (`Ui.windowGrip`). The platform keeps
//! the first up to date and does the second: `zui.run` with `Options.bar` or `Options.frame`. `zui.parts.windowBar` is a ready bar made
//! from these.

const std = @import("std");
const Ui = @import("ui.zig").Ui;
const Rect = @import("draw").Rect;
const buttons = @import("window_buttons.zig");
const text_field = @import("text_field.zig");

/// How a window is now.
pub const Window = struct {
    /// What it is called. Borrowed from whoever gave it.
    title: []const u8 = "",
    /// It is the one in use. Otherwise the bar is paler.
    active: bool = true,
    maximized: bool = false,
    fullscreen: bool = false,
    /// The desktop draws the window's bar: one more isn't needed.
    framed: bool = false,
    /// What the desktop can do with it.
    can_maximize: bool = true,
    /// See `can_maximize`.
    can_minimize: bool = true,
    /// Where the person has the buttons of windows.
    buttons: buttons.Layout = .{},

    fn eql(a: *const Window, b: *const Window) bool {
        if (!std.mem.eql(u8, a.title, b.title)) return false;
        var c = b.*;
        c.title = a.title;
        return std.meta.eql(a.*, c);
    }
};

/// What a window is asked to do.
pub const Ask = union(enum) {
    /// To go along with the pointer, which has it by the left button.
    move,
    /// To show its menu, the desktop's, there.
    menu: [2]f32,
    minimize,
    /// To be as large as the screen, or as before if it is.
    maximize,
    close,
};

/// How far the pointer goes with the button down before the window comes along: less is a click.
const slack: f32 = 4;

/// What a `Ui` keeps for its window.
pub const Hold = struct {
    now: Window = .{},
    ask: ?Ask = null,
    /// The grip: where and when it was pressed, and whether it still is.
    held: bool = false,
    clicked: bool = false,
    at: u64 = 0,
    from: [2]f32 = .{ 0, 0 },

    /// See `Ui.setWindow`.
    pub fn set(h: *Hold, now: Window) bool {
        const same = h.now.eql(&now);
        h.now = now;
        return !same;
    }
};

/// See `Ui.windowGrip`.
pub fn grip(ui: *Ui, key: []const u8, rect: Rect) void {
    const g = &ui.holding;
    const h = ui.handle(key, rect);
    while (ui.dragged(h)) |d| {
        const off = @max(@abs(d.x - g.from[0]), @abs(d.y - g.from[1]));
        switch (d.phase) {
            .grab => {
                const again = g.clicked and d.timed and d.at -| g.at <= text_field.double_ns and off <= text_field.double_px;
                g.* = .{ .now = g.now, .ask = g.ask, .held = !again, .clicked = !again, .at = d.at, .from = .{ d.x, d.y } };
                if (again) ui.askWindow(.maximize);
            },
            .move => if (g.held and off > slack) {
                g.held = false;
                g.clicked = false;
                ui.askWindow(.move);
            },
            .release, .cancel => g.held = false,
        }
    }
    if (ui.menuArea(key, rect)) |p| ui.askWindow(.{ .menu = p });
}

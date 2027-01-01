//! A dropdown: one of several, chosen from a menu that shows them all. For a list too long for a segmented control.
//!
//! ```zig
//! const fonts = [_]zui.ui.Choice{ .{ .label = "Inter" }, .{ .label = "Noto Sans" }, .{ .label = "Cantarell" } };
//! if (ui.dropdown("System font", &s.font, &fonts, .{})) save(s);
//! ```
//!
//! **The value is the app's**, as with a segmented control: `index.*` is read every build and written only when the
//! person picks another choice. Past the end, nothing is chosen, and it shows `Options.none`.
//!
//! **Input.** It is a button that opens its menu when it is pressed, or with Enter or Space. In the menu the chosen row is lit and
//! in sight, also in a long list; the arrows, Home, End and first letters go from there.
//!
//! **Its width** is that of its widest choice, so that it doesn't change with what is chosen. For that all are measured in each
//! build. With hundreds of them give it a width: `.width = .fixed(232)`.
//!
//! Its name isn't drawn. Queries: `Ui.find(.dropdown, name)`; `Node.value` is the chosen place.

const std = @import("std");
const text = @import("text");
const ui_mod = @import("ui.zig");
const id_mod = @import("id.zig");
const menu_mod = @import("menu.zig");
const button_mod = @import("button.zig");
const segmented_mod = @import("segmented.zig");

const Ui = ui_mod.Ui;

/// How a dropdown is made.
pub const Options = struct {
    /// Its id instead of its name, in the current scope.
    key: ?[]const u8 = null,
    /// False: drawn faded, and it doesn't open.
    enabled: bool = true,
    /// Its width. `.fit` is its widest choice's.
    width: ui_mod.Size = .fit,
    /// What it shows while nothing is chosen.
    none: []const u8 = "",
};

/// What `Ui.dropdown` does.
pub fn dropdown(ui: *Ui, name: []const u8, index: *usize, choices: []const segmented_mod.Choice, options: Options) bool {
    const id = id_mod.of(ui.scopeId(), options.key orelse name);
    const now: ?usize = if (index.* < choices.len) index.* else null;
    var widest: ?f32 = null;
    if (options.width.rule == .fit) {
        const style: text.Style = .{ .face = ui.faces.button, .size = ui.theme.button.size };
        var w = text.measure(ui.fonts, style, options.none);
        for (choices) |c| w = @max(w, text.measure(ui.fonts, style, c.label));
        widest = w;
    }
    const pressed = button_mod.make(ui, name, .{
        .key = options.key,
        .enabled = options.enabled and choices.len > 0,
        .at_press = true,
        .held = ui.menus.open == id,
        .arrow = true,
    }, .{
        .role = .dropdown,
        .words = if (now) |i| choices[i].label else options.none,
        .widest = widest,
        .width = options.width,
        .value = @floatFromInt(now orelse choices.len),
    });
    if (pressed) if (ui.shownAt(id)) |rect| {
        const items = ui.gpa.alloc(menu_mod.Item, choices.len) catch {
            ui.fail(error.OutOfMemory);
            return false;
        };
        defer ui.gpa.free(items);
        for (items, choices, 0..) |*it, c, i| it.* = .{ .words = c.label, .id = @intCast(i), .enabled = c.enabled, .chosen = now == i };
        if (menu_mod.open(ui, id, .{ .below = rect }, items, ui.focus_visible)) |o| o.chooses(rect.w, now);
    };
    const picked = ui.takePicked(id) orelse return false;
    if (picked >= choices.len or picked == index.*) return false;
    index.* = picked;
    return true;
}

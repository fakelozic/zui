//! A dropdown: one of several, chosen from a menu that shows them all. For a list too long for a segmented control.
//!
//! ```zig
//! const fonts = [_]zui.ui.Choice{ .{ .label = "Inter" }, .{ .label = "Noto Sans" }, .{ .label = "Cantarell" } };
//! if (zui.parts.dropdown(ui, "System font", &s.font, &fonts, .{})) save(s);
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

const ui_layer = @import("ui");
const text = @import("text");

const Ui = ui_layer.Ui;

/// How a dropdown is made.
pub const Options = struct {
    /// Its id instead of its name, in the current scope.
    key: ?[]const u8 = null,
    /// False: drawn faded, and it doesn't open.
    enabled: bool = true,
    /// Its width. `.fit` is its widest choice's.
    width: ui_layer.Size = .fit,
    /// What it shows while nothing is chosen.
    none: []const u8 = "",
};

/// One of several, chosen from a menu: it shows the one that is chosen now, `choices[index.*]`. True in the build in which
/// the person picked another. `name` isn't drawn: put it in front, or in a `setting` row.
pub fn dropdown(ui: *Ui, name: []const u8, index: *usize, choices: []const ui_layer.Choice, options: Options) bool {
    const key = options.key orelse name;
    const now: ?usize = if (index.* < choices.len) index.* else null;
    const pressed = ui.button(name, .{
        .key = options.key,
        .enabled = options.enabled and choices.len > 0,
        .at_press = true,
        .held = ui.menuOpen(key),
        .arrow = true,
        .shows = if (now) |i| choices[i].label else options.none,
        .room = if (options.width.rule == .fit) widest(ui, choices, options.none) else null,
        .width = options.width,
        .role = .dropdown,
        .value = @floatFromInt(now orelse choices.len),
    });
    if (pressed) if (ui.shownAt(ui_layer.id.of(ui.scopeId(), key))) |rect| {
        const items = ui.gpa.alloc(ui_layer.MenuItem, choices.len) catch {
            ui.fail(error.OutOfMemory);
            return false;
        };
        defer ui.gpa.free(items);
        for (items, choices, 0..) |*it, c, i| it.* = .{ .words = c.label, .id = @intCast(i), .enabled = c.enabled, .chosen = now == i };
        ui.openMenu(key, .{ .choice = rect }, items);
    };
    const picked = ui.pickedIn(key) orelse return false;
    if (picked >= choices.len or picked == index.*) return false;
    index.* = picked;
    return true;
}

fn widest(ui: *Ui, choices: []const ui_layer.Choice, none: []const u8) f32 {
    const style: text.Style = .{ .face = ui.faces.button, .size = ui.theme.button.size };
    var w = text.measure(ui.fonts, style, none);
    for (choices) |c| w = @max(w, text.measure(ui.fonts, style, c.label));
    return w;
}

//! A row of a settings page: what it is called and a note under that, and on the right what sets it.
//!
//! ```zig
//! {
//!     ui.setting("Dark mode", .{ .note = "Also for web pages that have one." });
//!     defer ui.end();
//!     if (ui.toggleWith("Dark mode", &s.dark, .{ .show_label = false })) save(s);
//! }
//! ```
//!
//! Rows that follow each other in one container are parted by a thin line (`Theme.rule`). Anything between two of them, a
//! heading for instance, begins a new group without one.
//!
//! Where the page is narrower than `Options.narrow`, a row puts its control under the words: all rows at the same width. The
//! width counts that the region has (`Ui.available`), not the row's own box. A switch is small and can stay: `.narrow = 0`.
//!
//! It is a box of a flexible region (docs/concepts/layout.md), or begins one.

const ui_mod = @import("ui.zig");

const Ui = ui_mod.Ui;

/// How a row of a settings page is made.
pub const Options = struct {
    /// What it does, in quiet words under the name. It wraps.
    note: []const u8 = "",
    /// False: its name is as pale as a control that can't be used. The note stays clear: it may say why.
    enabled: bool = true,
    /// Narrower than this, what sets it goes under the words. Logical pixels. 0 for a small control that stays beside them.
    narrow: f32 = 420,
};

/// Between the words and the control; above and below the row.
const gap: f32 = 20;
const air: f32 = 9;
/// As high as a row with one line is at least.
const least: f32 = 54;

/// What `Ui.setting` does.
pub fn setting(ui: *Ui, name: []const u8, options: Options) void {
    const narrow = ui.available() < options.narrow;
    const parent = ui.container();
    const follows = ui.after_setting.key == parent.key and ui.after_setting.count == parent.count and parent.count > 0;
    ui.after_setting = .{ .key = parent.key, .count = parent.count + 1 };
    ui.openBox(.{
        .dir = if (narrow) .column else .row,
        .w = .grow,
        .h = .{ .min = if (narrow) 0 else least },
        .pad = .{ .top = air, .bottom = air },
        .gap = if (narrow) 8 else gap,
        .align_y = if (narrow) .start else .center,
    }, false, follows);

    ui.flex(.{ .w = .grow, .gap = 2 });
    defer ui.end();
    const t = ui.theme;
    ui.line(t.body, ui.faces.body, if (options.enabled) t.text else t.disabled_text, name);
    if (options.note.len > 0) ui.note("{s}", .{options.note});
}

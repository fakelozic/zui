//! A row of a settings page: what it is called and a note under that, and on the right what sets it.
//!
//! ```zig
//! ui.flex(.{ .w = .grow, .lines = true }); // the rows, with a thin line between them
//! defer ui.end();
//! {
//!     zui.parts.setting(ui, "Dark mode", .{ .note = "Also for web pages that have one." });
//!     defer ui.end();
//!     if (ui.toggleWith("Dark mode", &s.dark, .{ .show_label = false })) save(s);
//! }
//! ```
//!
//! Where the page is narrower than `Options.narrow`, a row puts its control under the words: all rows at the same width. The
//! width counts that the region has (`Ui.available`), not the row's own box. A switch is small and can stay: `.narrow = 0`.
//!
//! It is a box of a flexible region (docs/concepts/layout.md), or begins one.

const Ui = @import("ui").Ui;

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

/// Opens a row of a settings page; close it with `Ui.end`. What it is called, and a note under that, are on the left; what
/// you put in, one control as a rule, is on the right, or under them where the page is narrow.
///
/// ```zig
/// zui.parts.setting(ui, "Text size", .{ .note = "Of menus and windows." });
/// defer ui.end();
/// _ = ui.segmented("Text size", &s.size, &sizes, .{ .show_label = false });
/// ```
pub fn setting(ui: *Ui, name: []const u8, options: Options) void {
    const narrow = ui.available() < options.narrow;
    ui.flex(.{
        .dir = if (narrow) .column else .row,
        .w = .grow,
        .h = .{ .min = if (narrow) 0 else least },
        .pad_y = air,
        .gap = if (narrow) 8 else gap,
        .align_y = if (narrow) .start else .center,
    });

    ui.flex(.{ .w = .grow, .gap = 2 });
    defer ui.end();
    const t = ui.theme;
    ui.line(t.body, ui.faces.body, if (options.enabled) t.text else t.disabled_text, name);
    if (options.note.len > 0) ui.note("{s}", .{options.note});
}

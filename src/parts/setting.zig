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
    /// Between the words and what sets it: side by side, and one above the other.
    gap: f32 = 20,
    /// See `gap`.
    gap_y: f32 = 8,
    /// Above and below all of it.
    pad_y: f32 = 9,
    /// How high the row is at least, where both are side by side: so one without a note is as high as one with a line of it.
    least: f32 = 54,
};

/// Between the name and the note under it.
const under_name = 2;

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
        .h = .{ .min = if (narrow) 0 else options.least },
        .pad_y = options.pad_y,
        .gap = if (narrow) options.gap_y else options.gap,
        .align_y = if (narrow) .start else .center,
    });

    ui.flex(.{ .w = .grow, .gap = under_name });
    defer ui.end();
    const t = ui.theme;
    ui.line(t.body, ui.faces.body, if (options.enabled) t.text else t.disabled_text, name);
    if (options.note.len > 0) ui.note("{s}", .{options.note});
}

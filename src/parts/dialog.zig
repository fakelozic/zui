//! A dialog: a question that must be answered before the window goes on.
//!
//! ```zig
//! if (s.asking) switch (zui.parts.dialog(ui, "Delete 3 files?", .{
//!     .words = "They can't be brought back.",
//!     .yes = "Delete",
//!     .loses = true,
//! })) {
//!     .none => {},
//!     .yes => { delete(s); s.asking = false; },
//!     .no => s.asking = false,
//! };
//! ```
//!
//! **The app keeps whether it is asked.** The dialog is there in every build that calls it, and says once what was answered.
//! Call it at the end of the view, after the last `end`: it lies over what was built before it.
//!
//! **Input.** Nothing behind it can be used (`Ui.modal`). Enter presses the button that has the accent: `yes`, or Cancel when
//! something would be lost (`Options.loses`). Escape is Cancel. Tab goes between the buttons, and when the dialog goes, the keyboard is back
//! where it was. A press beside it does nothing. For a third of a second presses and Enter don't count: the second half of a double click
//! isn't an answer.
//!
//! **Words.** The title is the whole question and says what will happen. The button says what it does: "Delete", not "OK" or "Yes".
//! `words` is for what can't be seen from that, such as that it can't be undone. Where it can be undone, don't ask: do it, and
//! offer to undo it (toast.zig).

const ui_layer = @import("ui");
const text = @import("text");

const Ui = ui_layer.Ui;
const ms = 1_000_000;

/// How a dialog is made.
pub const Options = struct {
    /// Its id instead of its title, in the current scope: for a title that changes while it is open.
    key: ?[]const u8 = null,
    /// What is worth knowing before answering, in quieter words under the title. It wraps.
    words: []const u8 = "",
    /// The button that does it, named after what it does.
    yes: []const u8 = "OK",
    /// The button that leaves everything as it is. Empty: there is only `yes`, for something the person has to know.
    no: []const u8 = "Cancel",
    /// Something would be lost for good: Enter is Cancel then.
    loses: bool = false,
    /// How wide it is where the window has room, logical pixels.
    width: f32 = 360,
    /// How it looks, where that isn't said by the theme.
    look: Look = .{},
};

/// How a question looks. Its colours are the menus' (`Theme.menu`), and its words the theme's `heading` and `body`.
pub const Look = struct {
    /// Between it and the window's edges, at least.
    margin: f32 = 16,
    /// Between its edge and what is in it.
    pad: f32 = 20,
    /// Between two buttons side by side, and between what stands one above the other.
    gap: f32 = 10,
    /// See `gap`.
    gap_y: f32 = 8,
    /// How much more air there is over the buttons than `gap_y`.
    before_buttons: f32 = 12,
    /// Its corners. Null: a little rounder than a menu's, as it is larger.
    radius: ?f32 = null,
    /// The title. Null: the theme's `heading`, at most 17 large.
    title: ?ui_layer.theme.TextStyle = null,
    /// How far the shadow is moved down, and how soft it is.
    shadow_dy: f32 = 10,
    /// See `shadow_dy`.
    shadow_blur: f32 = 32,
    /// How long the shade over the window takes to come.
    shade_ns: u64 = 120 * ms,
};

/// For so long after it came a press doesn't count: it was meant for what was there before.
const wait_ns = 300 * ms;
/// How much rounder than a menu it is, and the largest its title gets by itself.
const rounder = 3;
const title_most = 17;

/// What was answered in this build.
pub const Answer = enum {
    /// Nothing yet.
    none,
    /// `Options.yes` was pressed.
    yes,
    /// `Options.no` was pressed, or Escape.
    no,
};

/// Asks `title` over the whole window, and says once what was answered. Stop calling it then.
pub fn dialog(ui: *Ui, title: []const u8, options: Options) Answer {
    const t = ui.theme;
    const look = options.look;
    const said = ui.modal(options.key orelse title, .{ .wait_ns = wait_ns });
    defer ui.end();
    var answer: Answer = if (said.left) .no else .none;
    const both = options.no.len > 0;
    const first: Answer = if (both and options.loses) .no else .yes;
    if (said.fresh) ui.focusOn(if (first == .yes) options.yes else options.no);

    ui.flex(.{
        .w = .grow,
        .h = .grow,
        .pad = look.margin,
        .align_x = .center,
        .align_y = .center,
        .surface = .{ .style = .{ .fill = t.shade.fade(ui.progress(.{ .length = look.shade_ns }, said.since)) } },
    });
    defer ui.end();
    const width = @min(options.width, @max(ui.available() - 2 * look.margin, 0));
    const inks = t.menu.colors;
    ui.flex(.{
        .w = .fixed(width),
        .pad = look.pad,
        .gap = look.gap_y,
        .surface = .{
            .style = .{ .radius = look.radius orelse t.menu.radius + rounder, .exponent = t.exponent, .fill = inks.fill.on(t.background.withAlpha(1)), .border = .{ .width = t.border_width, .color = inks.border } },
            .shadow = .{ .dy = look.shadow_dy, .blur = look.shadow_blur, .color = inks.shadow },
        },
    });
    defer ui.end();
    const style = look.title orelse ui_layer.theme.TextStyle{ .size = @min(t.heading.size, title_most), .weight = t.heading.weight };
    ui.lines(style, if (look.title == null) ui.faces.heading else ui.fonts.byWeight(style.weight), inks.text, title);
    if (options.words.len > 0) ui.lines(t.body, ui.faces.note, t.dim, options.words);

    // Side by side and equally wide, or where a name is too long for that, one above the other.
    const half = (width - 2 * look.pad - look.gap) / 2;
    const beside = both and @max(wide(ui, options.yes), wide(ui, options.no)) <= half;
    ui.flex(.{ .h = .fixed(@max(look.before_buttons - look.gap_y, 0)) });
    ui.end();
    ui.flex(.{ .dir = if (beside) .row else .column, .w = .grow, .gap = if (beside) look.gap else look.gap_y });
    defer ui.end();
    const size: ui_layer.Size = .fixed(if (beside) half else width - 2 * look.pad);
    for ([_]Answer{ if (beside) .no else .yes, if (beside) .yes else .no }) |which| {
        if (which == .no and !both) continue;
        const name = if (which == .yes) options.yes else options.no;
        if (ui.button(name, .{ .kind = if (which == first) .primary else .normal, .width = size })) answer = which;
    }
    return answer;
}

/// How wide a button with these words is.
fn wide(ui: *Ui, words: []const u8) f32 {
    return text.measure(ui.fonts, .{ .face = ui.faces.button, .size = ui.theme.button.size }, words) + 2 * ui.theme.control_pad;
}

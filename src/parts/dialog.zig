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
};

/// What was answered in this build.
pub const Answer = enum {
    /// Nothing yet.
    none,
    /// `Options.yes` was pressed.
    yes,
    /// `Options.no` was pressed, or Escape.
    no,
};

const margin: f32 = 16;
const pad: f32 = 20;
const gap: f32 = 10;

/// Asks `title` over the whole window, and says once what was answered. Stop calling it then.
pub fn dialog(ui: *Ui, title: []const u8, options: Options) Answer {
    const t = ui.theme;
    const said = ui.modal(options.key orelse title, .{ .wait_ns = 300 * ms });
    defer ui.end();
    var answer: Answer = if (said.left) .no else .none;
    const both = options.no.len > 0;
    const first: Answer = if (both and options.loses) .no else .yes;
    if (said.fresh) ui.focusOn(if (first == .yes) options.yes else options.no);

    ui.flex(.{
        .w = .grow,
        .h = .grow,
        .pad = margin,
        .align_x = .center,
        .align_y = .center,
        .surface = .{ .style = .{ .fill = t.shade.fade(ui.progress(.{ .length = 120 * ms }, said.since)) } },
    });
    defer ui.end();
    const width = @min(options.width, @max(ui.available() - 2 * margin, 0));
    const look = t.menu.colors;
    ui.flex(.{
        .w = .fixed(width),
        .pad = pad,
        .gap = 8,
        .surface = .{
            .style = .{ .radius = t.menu.radius + 3, .exponent = t.exponent, .fill = look.fill.on(t.background.withAlpha(1)), .border = .{ .width = 1, .color = look.border } },
            .shadow = .{ .dy = 10, .blur = 32, .color = look.shadow },
        },
    });
    defer ui.end();
    ui.lines(.{ .size = @min(t.heading.size, 17), .weight = t.heading.weight }, ui.faces.heading, look.text, title);
    if (options.words.len > 0) ui.lines(t.body, ui.faces.note, t.dim, options.words);

    // Side by side and equally wide, or where a name is too long for that, one above the other.
    const half = (width - 2 * pad - gap) / 2;
    const beside = both and @max(wide(ui, options.yes), wide(ui, options.no)) <= half;
    ui.flex(.{ .h = .fixed(4) });
    ui.end();
    ui.flex(.{ .dir = if (beside) .row else .column, .w = .grow, .gap = if (beside) gap else 8 });
    defer ui.end();
    const size: ui_layer.Size = .fixed(if (beside) half else width - 2 * pad);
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

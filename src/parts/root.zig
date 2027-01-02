//! zui.parts: ready parts for an app's window, each made from zui's bricks: a dropdown, a row of a settings
//! page, a dialog, a short message, the bar of a window.
//!
//! **Parts stand on bricks, and nothing stands on them.** This is a module of its own that is given `ui`, `text` and `draw`
//! and nothing else, so that a part can only do what an app can do too. No brick knows that a part exists. An app that names
//! none of them has none of them in its program.
//!
//! So a part is also an example: where one doesn't fit, copy its file into your app and change it. If a part needs something
//! that isn't public, the brick is what is missing: make that first, for everyone.
//!
//! - `dropdown`: one of several, chosen from a menu (dropdown.zig).
//! - `setting`: a name, a note and a control in one row (setting.zig).
//! - `dialog`: a question over the whole window (dialog.zig).
//! - `toast`: a short message that goes by itself, with a button to undo (toast.zig).
//! - `grid` and `card`: cards side by side, as many in a row as fit (grid.zig).
//! - `windowBar`: the bar on top of the window, with its name and its buttons (window_bar.zig).
//!
//! What is a brick, what is a part, and what is neither: docs/what-zui-is.md.

const dialog_file = @import("dialog.zig");
const dropdown_file = @import("dropdown.zig");
const grid_file = @import("grid.zig");
const setting_file = @import("setting.zig");
const toast_file = @import("toast.zig");
const window_bar_file = @import("window_bar.zig");

/// One of several, chosen from a menu that shows them all.
pub const dropdown = dropdown_file.dropdown;
/// How a dropdown is made.
pub const DropdownOptions = dropdown_file.Options;
/// Opens a grid of cards; close it with `Ui.end`.
pub const grid = grid_file.grid;
/// A grid of cards, as the app keeps it.
pub const Grid = grid_file.Grid;
/// How a grid is made.
pub const GridOptions = grid_file.Options;
/// Opens a card of a grid; close it with `Ui.end`.
pub const card = grid_file.card;
/// How a card is made.
pub const CardOptions = grid_file.CardOptions;
/// A card in this frame.
pub const Card = grid_file.Card;
/// Opens a row of a settings page; close it with `Ui.end`.
pub const setting = setting_file.setting;
/// How a row of a settings page is made.
pub const SettingOptions = setting_file.Options;
/// Asks something over the whole window.
pub const dialog = dialog_file.dialog;
/// How a dialog is made.
pub const DialogOptions = dialog_file.Options;
/// See `DialogOptions.look`.
pub const DialogLook = dialog_file.Look;
/// What was answered in a dialog.
pub const Answer = dialog_file.Answer;
/// Shows a short message at the bottom of the window.
pub const toast = toast_file.toast;
/// The short message of a window, as the app keeps it.
pub const Toast = toast_file.Toast;
/// How a short message is shown.
pub const ToastOptions = toast_file.Options;
/// `toast` with another look.
pub const toastWith = toast_file.toastWith;
/// See `toastWith`.
pub const ToastLook = toast_file.Look;
/// The bar on top of the window: `zui.run`'s `.bar`.
pub const windowBar = window_bar_file.windowBar;
/// The same with options, for the app's own view.
pub const windowBarWith = window_bar_file.windowBarWith;
/// How a window's bar is made.
pub const WindowBarOptions = window_bar_file.Options;

test {
    @import("std").testing.refAllDecls(@This());
    _ = @import("tests.zig");
    _ = @import("grid_test.zig");
    _ = @import("monkey_test.zig");
    _ = @import("theme_test.zig");
}

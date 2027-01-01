//! zui.parts: ready parts for an app's window, each made from zui's bricks: a dropdown, a row of a settings page.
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
//!
//! What is a brick, what is a part, and what is neither: docs/what-zui-is.md.

const dropdown_file = @import("dropdown.zig");
const setting_file = @import("setting.zig");

/// One of several, chosen from a menu that shows them all.
pub const dropdown = dropdown_file.dropdown;
/// How a dropdown is made.
pub const DropdownOptions = dropdown_file.Options;
/// Opens a row of a settings page; close it with `Ui.end`.
pub const setting = setting_file.setting;
/// How a row of a settings page is made.
pub const SettingOptions = setting_file.Options;

test {
    @import("std").testing.refAllDecls(@This());
    _ = @import("tests.zig");
}

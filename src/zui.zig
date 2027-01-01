//! zui: a small Wayland UI library for Zig 0.17.1. See PLAN.md for the design and docs/ for the guides.
//!
//! Each layer is its own build module and can import only the layers below it (PLAN.md §4.1).

/// The version of this copy of zui, from its package manifest.
pub const version = @import("build_options").version;

/// The operating-system layer: system calls, signals, spawning, private files, a lock and a
/// waking queue, error words, the `dlopen` loader and the logger.
pub const os = @import("os");
/// D-Bus without libdbus: the wire format, a connection that never blocks the app's loop,
/// and a fake bus for tests.
pub const dbus = @import("dbus");
/// Our own Wayland wire client: `Conn`, interface descriptors, zui's generated protocols
/// (`wl.protocol`), the registry's globals and a fake compositor for tests.
pub const wl = @import("wl");
/// Colours, logical and device rectangles, the draw list, damage tracking and the CPU canvas
/// (XRGB and premultiplied ARGB), with the coverage rasteriser and the golden-image helper.
pub const draw = @import("draw");
/// TrueType fonts, the glyph cache, measuring, wrapping, the "…" cut and drawing text runs.
pub const text = @import("text");
/// Painting on the graphics card, by one painter for every app. Being built: nothing in zui uses it.
pub const gpu = @import("gpu");
/// Search by name: does "wifi" find "Wi-Fi", and what comes first? `find.Question` compares names with what
/// was typed, forgiving accents, signs, word order and, when asked, small mistakes.
pub const find = text.find;
/// Undo that forgets nothing: what was undone stays as a branch beside what came after. See
/// docs/concepts/undo.md.
pub const UndoTree = text.UndoTree;
/// One line of text being typed, for a search box or a name: words, caret, selection, paste and undo.
/// The app draws it; `runner.fieldKey` gives it keys.
pub const Field = text.Field;
/// Icons from files: the desktop's themes, SVG and PNG, painted for the pixels they land on. An app that names none of it has
/// none of it.
pub const icon = @import("icon");
/// Putting pixels on screen: the display and its outputs, toplevel windows, shared-memory
/// buffers with buffer age, scale, frame pacing, blur, and `Loop`.
pub const surface = @import("surface");
/// Input: the seat, pointer frames, keys by position or through libxkbcommon (`dlopen`), key
/// repeat and cursor shapes.
pub const input = @import("input");
/// Animation as maths: springs, flings, curves, timelines, keyframes, a clock and 2D transforms.
/// Values depend only on their last edit and the time asked for. It imports nothing, so it works
/// with any renderer and any loop; `Ui.animate` joins it to a window.
pub const motion = @import("motion");
/// The immediate-mode widget layer: `Ui`, the theme, focus, fades, damage, the first widgets
/// and a headless test harness. Portable: it imports only `draw`, `text`
/// and `motion`.
pub const ui = @import("ui");
/// Ready parts made from those bricks: a dropdown, a row of a settings page. No brick needs them.
pub const parts = @import("parts");
/// One window's immediate-mode UI (`ui.Ui`): what an app's view draws into.
pub const Ui = ui.Ui;
/// The easy path's pieces: `Options`, `Runner`, and `translate` (seat events to UI events).
pub const runner = @import("run");
/// Opens a window, runs the loop, and calls the app's view whenever the screen must change:
/// `try zui.run(init, State, &state, .{ .title = "Counter", .view = view });`.
pub const run = runner.run;

test {
    @import("std").testing.refAllDecls(@This());
}

test "the library reports a semantic version" {
    _ = try @import("std").SemanticVersion.parse(version);
}

//! zui: a small Wayland UI library for Zig 0.17.1. See PLAN.md for the design and docs/ for the guides.
//!
//! Each layer is its own build module and can import only the layers below it (PLAN.md §4.1).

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
/// Putting pixels on screen: the display and its outputs, toplevel windows, shared-memory
/// buffers with buffer age, scale, frame pacing, blur, and `Loop`.
pub const surface = @import("surface");
/// Input: the seat, pointer frames, keys by position or through libxkbcommon (`dlopen`), key
/// repeat and cursor shapes.
pub const input = @import("input");

test {
    @import("std").testing.refAllDecls(@This());
}

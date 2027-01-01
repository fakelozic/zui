//! Icons: app icons and small symbols, from the SVG and PNG files of an icon theme or of the app, painted sharp at the size they
//! are shown at. docs/concepts/icons.md says how to use it. It stands on `os` and `draw`, and knows nothing of windows.

/// The icons an app shows, each found and painted once. Most apps need only this.
pub const Icons = @import("icons.zig").Icons;
/// The small symbols most apps need: close, search, settings and so on.
pub const Symbol = @import("symbol.zig").Symbol;
/// Where icons lie: the themes on this computer, and the file for a name and a size.
pub const theme = @import("theme.zig");
/// Paints an SVG into pixels.
pub const paint = @import("paint.zig");
/// Reads an SVG file.
pub const svg = @import("svg.zig");
/// Turns outlines into how much of each pixel they cover.
pub const shape = @import("shape.zig");
/// Moves long straight edges onto the lines between pixels.
pub const fit = @import("fit.zig");
/// Reads XML, as far as SVG needs it.
pub const xml = @import("xml.zig");

test {
    @import("std").testing.refAllDecls(@This());
    _ = @import("symbol.zig");
    _ = @import("names.zig");
}

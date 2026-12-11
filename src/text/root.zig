//! zui.text: TrueType fonts, the glyph cache, measuring, wrapping, the "…" cut, and drawing text.
//!
//! The default text tier is our own: `glyf` outlines, `cmap` 4 and 12, advances, GPOS pair kerning
//! and the font-rs rasteriser (in `zui.draw`). It does Latin, Greek, Cyrillic and other scripts
//! whose characters map one to one onto glyphs. It does **not** do complex scripts (Arabic, Indic),
//! emoji or font fallback; those wait for the optional HarfBuzz tier (phase 7).
//! docs/concepts/text.md says what that means for an app.

const std = @import("std");

/// TrueType parsing: `Font`, `Kerning`.
pub const font = @import("font.zig");
/// Faces, styles, measuring, the "…" cut and wrapping.
pub const layout = @import("layout.zig");
/// The glyph cache.
pub const cache = @import("cache.zig");
/// Putting text into a draw list and drawing it.
pub const render = @import("render.zig");
/// Fonts from the system: a font file mapped read-only, shared with every program that maps it.
pub const system = @import("system.zig");

/// A parsed TrueType font.
pub const Font = font.Font;
/// GPOS pair kerning.
pub const Kerning = font.Kerning;
/// One font at one weight.
pub const Face = layout.Face;
/// Which face in `Fonts`.
pub const FaceId = layout.FaceId;
/// An app's faces.
pub const Fonts = layout.Fonts;
/// Face, size, spacing and tabular digits.
pub const Style = layout.Style;
/// Text cut to fit, and whether "…" follows.
pub const Fit = layout.Fit;
/// Walks a string glyph by glyph.
pub const Pen = layout.Pen;
/// Rasterised glyphs, kept.
pub const GlyphCache = cache.GlyphCache;
/// Draws text runs during a replay.
pub const Renderer = render.Renderer;
/// How wide a string is.
pub const measure = layout.measure;
/// Cuts a string to fit, for a following "…".
pub const fit = layout.fit;
/// Breaks a string into lines.
pub const wrap = layout.wrap;
/// Adds a line of text to a draw list.
pub const addText = render.addText;
/// The "…" character.
pub const ellipsis = layout.ellipsis;

test {
    std.testing.refAllDecls(@This());
    std.testing.refAllDecls(system);
    _ = @import("tests.zig");
}

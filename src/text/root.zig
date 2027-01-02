//! zui.text: TrueType fonts, the glyph cache, measuring, wrapping, the "…" cut, and drawing text.
//!
//! The default text tier is our own: `glyf` outlines, `cmap` 4 and 12, advances, GPOS pair kerning
//! and the font-rs rasteriser (in `zui.draw`). It keeps grapheme clusters together when cutting
//! text and combines common accents when the font has the corresponding letter. Emoji are drawn from a
//! colour font (`Fonts.emoji`), and letters the app's font lacks from other fonts (`Fonts.others`). Words of
//! Arabic, Hindi and the like are joined by the system's HarfBuzz (shape.zig), and lines may run from the right (line.zig).
//! docs/concepts/text.md says what that means for an app.

const std = @import("std");

/// TrueType parsing: `Font`, `Kerning`.
pub const font = @import("font.zig");
/// Variable fonts: axes, coordinates and instances.
pub const variable = @import("variable.zig");
/// One font at one weight, and how a run of text looks.
pub const face = @import("face.zig");
/// An app's faces.
pub const fonts = @import("fonts.zig");
/// The characters of a text, one after the other.
pub const chars = @import("chars.zig");
/// Lays a text out glyph by glyph.
pub const pen = @import("pen.zig");
/// The letters of a line where they are seen.
pub const line = @import("line.zig");
/// Measuring, the "…" cut and wrapping.
pub const layout = @import("layout.zig");
/// One text in several styles: how it breaks into lines, and what is drawn of each.
pub const runs = @import("runs.zig");
/// Which way the letters of a line run: Arabic and Hebrew from the right.
pub const bidi = @import("bidi.zig");
/// Words whose letters change with their neighbours, as in Arabic and Hindi.
pub const shape = @import("shape.zig");
/// The glyph cache.
pub const cache = @import("cache.zig");
/// Fitting letters to the pixel grid.
pub const grid = @import("grid.zig");
/// Putting text into a draw list and drawing it.
pub const render = @import("render.zig");
/// Fonts from the system: a font file mapped read-only, shared with every program that maps it.
pub const system = @import("system.zig");
/// The desktop's own fonts: KDE's settings, found through fontconfig.
pub const desktop = @import("desktop.zig");
/// Emoji: which characters are one, and a colour font's pictures for them.
pub const emoji = @import("emoji.zig");
/// The colour glyphs of a font: reading and painting them.
pub const colr = @import("colr.zig");
/// Colour glyphs that a font keeps as small PNG files.
pub const strikes = @import("strikes.zig");
/// The cache of painted emoji, part of the glyph cache.
pub const pictures = @import("pictures.zig");
/// A font's family name from its own file.
pub const name = @import("name.zig");
/// Search by name: `find.Question`.
pub const find = @import("find.zig");
/// One line of text being typed.
pub const field = @import("field.zig");
/// Where the caret can stand in a line, and which letter is at a point.
pub const caret = @import("caret.zig");
/// Undo that forgets nothing: `undo.UndoTree`.
pub const undo = @import("undo.zig");

/// A parsed TrueType font.
pub const Font = font.Font;
/// GPOS pair kerning.
pub const Kerning = font.Kerning;
/// What a variable font can vary: its axes' tags, ranges and defaults.
pub const axes = variable.axes;
/// One axis of a variable font.
pub const Axis = variable.Axis;
/// Where to put an axis: `.wght(430)`, `.opsz(15)`, `.of("GRAD", 60)`.
pub const Coordinate = variable.Coordinate;
/// One font at one weight.
pub const Face = face.Face;
/// Which face in `Fonts`.
pub const FaceId = face.FaceId;
/// An app's faces.
pub const Fonts = fonts.Fonts;
/// A colour font for emoji: see `Fonts.emoji`.
pub const EmojiFont = emoji.EmojiFont;
/// Fonts for the letters an app's own lacks.
pub const others = @import("others.zig");
/// Fonts for the letters an app's own lacks: see `Fonts.others`.
pub const Others = others.Others;
/// Face, size, spacing and tabular digits.
pub const Style = face.Style;
/// Text cut to fit, and whether "…" follows.
pub const Fit = layout.Fit;
/// Walks a string glyph by glyph.
pub const Pen = pen.Pen;
/// A line as it is seen: its glyphs where they are drawn, also those that run from the right.
pub const Line = line.Line;
/// Which way a text runs as a whole.
pub const direction = layout.direction;
/// Rasterised glyphs, kept.
pub const GlyphCache = cache.GlyphCache;
/// How letters are fitted to the pixel grid.
pub const Grid = grid.Grid;
/// Draws text runs during a replay.
pub const Renderer = render.Renderer;
/// One line of text being typed: words, caret, selection, undo.
pub const Field = field.Field;
/// A tree of undo steps.
pub const UndoTree = undo.UndoTree;
/// How wide a string is.
pub const measure = layout.measure;
/// See `layout.ink`.
pub const ink = layout.ink;
/// See `layout.Ink`.
pub const Ink = layout.Ink;
/// Cuts a string to fit, for a following "…".
pub const fit = layout.fit;
/// Breaks a string into lines.
pub const wrap = layout.wrap;
/// How wide the widest word is: in less room `wrap` has to break inside one.
pub const widestWord = layout.widestWord;
/// The same breaks with every byte kept, for text that is being written.
pub const Breaks = layout.Breaks;
/// Adds a line of text to a draw list.
pub const addText = render.addText;
/// The "…" character.
pub const ellipsis = layout.ellipsis;

/// The longest prefix of `words` within `max_bytes` that ends between grapheme clusters.
/// For a bounded formatter, include up to four extra bytes so the next code point is available
/// to decide the break. A letter and a following accent, for instance, must stay together.
pub fn graphemePrefix(words: []const u8, max_bytes: usize) []const u8 {
    if (words.len <= max_bytes) return words;
    var it: chars.Chars = .{ .bytes = words };
    var breaker: @import("unicode.zig").Breaker = .{};
    var end: usize = 0;
    while (it.next()) |c| {
        if (c.start > max_bytes) break;
        if (breaker.next(c.code)) end = c.start;
    }
    return words[0..end];
}

test {
    std.testing.refAllDecls(@This());
    std.testing.refAllDecls(system);
    std.testing.refAllDecls(desktop);
    _ = @import("kept.zig");
    _ = @import("memo.zig");
    _ = bidi;
    std.testing.refAllDecls(shape);
    std.testing.refAllDecls(name);
    _ = find;
    _ = undo;
    _ = caret;
    std.testing.refAllDecls(Field);
    std.testing.refAllDecls(emoji.EmojiFont);
    std.testing.refAllDecls(Others);
    std.testing.refAllDecls(@import("cff.zig"));
    _ = @import("others_tests.zig");
    _ = @import("shape_tests.zig");
    std.testing.refAllDecls(colr.Colr);
    std.testing.refAllDecls(pictures.Pictures);
    std.testing.refAllDecls(grid);
    _ = @import("tests.zig");
    _ = @import("emoji_tests.zig");
    _ = @import("variable_tests.zig");
    _ = @import("collection_tests.zig");
    _ = @import("docs_test.zig");
}

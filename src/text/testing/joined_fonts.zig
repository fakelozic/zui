//! What HarfBuzz's `hb-shape` makes of some words in the fonts of joined_fonts.py, which wrote this file.

/// A glyph, from the left: its number, the byte of the word it starts at, where it goes and how far it moves.
pub const Glyph = struct { id: u16, at: u16, x: f32, y: f32, advance: f32 };
/// A word and its glyphs.
pub const Word = struct { text: []const u8, glyphs: []const Glyph };

/// NotoArabic-subset.ttf.
pub const arabic = [_]Word{
    .{ .text = "السلام", .glyphs = &.{ .{ .id = 29, .at = 10, .x = 0, .y = 0, .advance = 484 }, .{ .id = 4, .at = 8, .x = 0, .y = 0, .advance = 379 }, .{ .id = 26, .at = 6, .x = 0, .y = 0, .advance = 220 }, .{ .id = 13, .at = 4, .x = 0, .y = 0, .advance = 850 }, .{ .id = 27, .at = 2, .x = 0, .y = 0, .advance = 260 }, .{ .id = 1, .at = 0, .x = 0, .y = 0, .advance = 238 } } },
    .{ .text = "عليكم", .glyphs = &.{ .{ .id = 32, .at = 8, .x = 0, .y = 0, .advance = 562 }, .{ .id = 21, .at = 6, .x = 0, .y = 0, .advance = 508 }, .{ .id = 45, .at = 4, .x = 39, .y = -5, .advance = 0 }, .{ .id = 8, .at = 4, .x = 0, .y = 0, .advance = 373 }, .{ .id = 25, .at = 2, .x = 0, .y = 0, .advance = 300 }, .{ .id = 18, .at = 0, .x = 0, .y = 0, .advance = 503 } } },
    .{ .text = "لا", .glyphs = &.{ .{ .id = 3, .at = 2, .x = 0, .y = 0, .advance = 363 }, .{ .id = 28, .at = 0, .x = 0, .y = 0, .advance = 219 } } },
    .{ .text = "بِسْمِ", .glyphs = &.{ .{ .id = 49, .at = 8, .x = 139, .y = 0, .advance = 0 }, .{ .id = 32, .at = 8, .x = 0, .y = 0, .advance = 562 }, .{ .id = 48, .at = 4, .x = 301, .y = -126, .advance = 0 }, .{ .id = 13, .at = 4, .x = 0, .y = 0, .advance = 850 }, .{ .id = 49, .at = 0, .x = -35, .y = -191, .advance = 0 }, .{ .id = 44, .at = 0, .x = 31, .y = -3, .advance = 0 }, .{ .id = 9, .at = 0, .x = 0, .y = 0, .advance = 269 } } },
    .{ .text = "٢٠٢٧", .glyphs = &.{ .{ .id = 38, .at = 0, .x = 0, .y = 0, .advance = 572 }, .{ .id = 37, .at = 2, .x = 0, .y = 0, .advance = 572 }, .{ .id = 38, .at = 4, .x = 0, .y = 0, .advance = 572 }, .{ .id = 39, .at = 6, .x = 0, .y = 0, .advance = 572 } } },
    .{ .text = "،", .glyphs = &.{.{ .id = 42, .at = 0, .x = 0, .y = 0, .advance = 328 }} },
};

/// NotoArabic-subset.ttf at weight 700.
pub const arabic_bold = [_]Word{
    .{ .text = "السلام", .glyphs = &.{ .{ .id = 29, .at = 10, .x = 0, .y = 0, .advance = 548 }, .{ .id = 4, .at = 8, .x = 0, .y = 0, .advance = 417 }, .{ .id = 26, .at = 6, .x = 0, .y = 0, .advance = 264 }, .{ .id = 13, .at = 4, .x = 0, .y = 0, .advance = 1019 }, .{ .id = 27, .at = 2, .x = 0, .y = 0, .advance = 297 }, .{ .id = 1, .at = 0, .x = 0, .y = 0, .advance = 273 } } },
    .{ .text = "عليكم", .glyphs = &.{ .{ .id = 32, .at = 8, .x = 0, .y = 0, .advance = 661 }, .{ .id = 21, .at = 6, .x = 0, .y = 0, .advance = 508 }, .{ .id = 45, .at = 4, .x = 48, .y = -5, .advance = 0 }, .{ .id = 8, .at = 4, .x = 0, .y = 0, .advance = 409 }, .{ .id = 25, .at = 2, .x = 0, .y = 0, .advance = 344 }, .{ .id = 18, .at = 0, .x = 0, .y = 0, .advance = 557 } } },
    .{ .text = "لا", .glyphs = &.{ .{ .id = 3, .at = 2, .x = 0, .y = 0, .advance = 376 }, .{ .id = 28, .at = 0, .x = 0, .y = 0, .advance = 256 } } },
    .{ .text = "بِسْمِ", .glyphs = &.{ .{ .id = 49, .at = 8, .x = 196, .y = -2, .advance = 0 }, .{ .id = 32, .at = 8, .x = 0, .y = 0, .advance = 661 }, .{ .id = 48, .at = 4, .x = 366, .y = -69, .advance = 0 }, .{ .id = 13, .at = 4, .x = 0, .y = 0, .advance = 1019 }, .{ .id = 49, .at = 0, .x = -19, .y = -235, .advance = 0 }, .{ .id = 44, .at = 0, .x = 27, .y = -2, .advance = 0 }, .{ .id = 9, .at = 0, .x = 0, .y = 0, .advance = 317 } } },
    .{ .text = "٢٠٢٧", .glyphs = &.{ .{ .id = 38, .at = 0, .x = 0, .y = 0, .advance = 572 }, .{ .id = 37, .at = 2, .x = 0, .y = 0, .advance = 572 }, .{ .id = 38, .at = 4, .x = 0, .y = 0, .advance = 572 }, .{ .id = 39, .at = 6, .x = 0, .y = 0, .advance = 572 } } },
    .{ .text = "،", .glyphs = &.{.{ .id = 42, .at = 0, .x = 0, .y = 0, .advance = 323 }} },
};

/// NotoHebrew-subset.ttf.
pub const hebrew = [_]Word{
    .{ .text = "שלום", .glyphs = &.{ .{ .id = 5, .at = 6, .x = 0, .y = 0, .advance = 684 }, .{ .id = 14, .at = 4, .x = -10, .y = 0, .advance = 291 }, .{ .id = 7, .at = 2, .x = 0, .y = 0, .advance = 522 }, .{ .id = 10, .at = 0, .x = 0, .y = 0, .advance = 730 } } },
    .{ .text = "עולם", .glyphs = &.{ .{ .id = 5, .at = 6, .x = 0, .y = 0, .advance = 684 }, .{ .id = 7, .at = 4, .x = 0, .y = 0, .advance = 522 }, .{ .id = 14, .at = 2, .x = 0, .y = 0, .advance = 301 }, .{ .id = 2, .at = 0, .x = 0, .y = 0, .advance = 593 } } },
    .{ .text = "בְּרֵאשִׁית", .glyphs = &.{ .{ .id = 12, .at = 20, .x = 0, .y = 0, .advance = 685 }, .{ .id = 15, .at = 18, .x = -20, .y = 0, .advance = 275 }, .{ .id = 6, .at = 12, .x = 284, .y = 0, .advance = 0 }, .{ .id = 11, .at = 12, .x = 539, .y = 0, .advance = 0 }, .{ .id = 10, .at = 12, .x = 0, .y = 0, .advance = 730 }, .{ .id = 1, .at = 10, .x = -20, .y = 0, .advance = 612 }, .{ .id = 13, .at = 6, .x = 268, .y = 0, .advance = 0 }, .{ .id = 8, .at = 6, .x = 0, .y = 0, .advance = 523 }, .{ .id = 9, .at = 0, .x = 167, .y = 0, .advance = 0 }, .{ .id = 4, .at = 0, .x = 101, .y = 0, .advance = 0 }, .{ .id = 3, .at = 0, .x = -25, .y = 0, .advance = 547 } } },
};

/// NotoDevanagari-subset.ttf.
pub const hindi = [_]Word{
    .{ .text = "नमस्ते", .glyphs = &.{ .{ .id = 7, .at = 0, .x = 0, .y = 0, .advance = 555 }, .{ .id = 8, .at = 3, .x = 0, .y = 0, .advance = 598 }, .{ .id = 24, .at = 6, .x = 0, .y = 0, .advance = 389 }, .{ .id = 5, .at = 12, .x = 0, .y = 0, .advance = 570 }, .{ .id = 3, .at = 12, .x = 0, .y = 0, .advance = 0 } } },
    .{ .text = "हिन्दी", .glyphs = &.{ .{ .id = 72, .at = 0, .x = 0, .y = 0, .advance = 259 }, .{ .id = 14, .at = 0, .x = 0, .y = 0, .advance = 531 }, .{ .id = 19, .at = 6, .x = 0, .y = 0, .advance = 309 }, .{ .id = 6, .at = 12, .x = 0, .y = 0, .advance = 531 }, .{ .id = 2, .at = 12, .x = 0, .y = 0, .advance = 259 } } },
    .{ .text = "कि", .glyphs = &.{ .{ .id = 73, .at = 0, .x = 0, .y = 0, .advance = 259 }, .{ .id = 4, .at = 0, .x = 0, .y = 0, .advance = 768 } } },
    .{ .text = "क्षत्रिय", .glyphs = &.{ .{ .id = 15, .at = 0, .x = 0, .y = 0, .advance = 717 }, .{ .id = 73, .at = 9, .x = 0, .y = 0, .advance = 259 }, .{ .id = 28, .at = 9, .x = 0, .y = 0, .advance = 552 }, .{ .id = 9, .at = 21, .x = 0, .y = 0, .advance = 580 } } },
    .{ .text = "वर्क", .glyphs = &.{ .{ .id = 11, .at = 0, .x = 0, .y = 0, .advance = 556 }, .{ .id = 4, .at = 3, .x = 0, .y = 0, .advance = 768 }, .{ .id = 67, .at = 3, .x = -221, .y = 0, .advance = 0 } } },
};

//! The faces zui ships: Inter Medium and Inter Bold (SIL OFL 1.1, assets/fonts/OFL-Inter.txt),
//! for apps that want text with no font set-up (`zui.run` uses them when given no fonts) and
//! for the test harness. Each face is about 0.4 MB of the program; only the parts that glyphs
//! are read from become resident.
//!
//! `inter_variable` is the whole family in one file, for apps that want their own weights and
//! optical sizes. Naming it is what embeds it: an app that doesn't pays nothing for it.

const std = @import("std");
const text = @import("text");

/// Inter Medium (weight 500).
pub const inter_medium = @embedFile("inter_medium");
/// Inter Bold (weight 700).
pub const inter_bold = @embedFile("inter_bold");
/// Inter Variable: every weight from 100 to 900 (`wght`) and optical size from 14 to 32 (`opsz`),
/// for `text.Fonts.addVariable`. It is 0.86 MB of the program, once, however many instances.
pub const inter_variable = @embedFile("inter_variable");

/// Inter Medium (face 0) and Inter Bold (face 1).
pub fn inter() text.Fonts {
    var fonts: text.Fonts = .{};
    // The embedded faces are known good: a failure here is a broken build.
    _ = fonts.add(inter_medium) catch unreachable;
    _ = fonts.add(inter_bold) catch unreachable;
    return fonts;
}

test "the bundled faces load, medium first" {
    const fonts = inter();
    try std.testing.expectEqual(@as(u8, 2), fonts.count);
    try std.testing.expectEqual(@as(text.FaceId, 0), fonts.byWeight(500));
    try std.testing.expectEqual(@as(text.FaceId, 1), fonts.byWeight(700));
}

//! The code shown in docs/concepts/text.md that no example holds, compiled and run here
//! (`zig build docsnip` copies it).

const std = @import("std");
const os = @import("os");
const text = @import("root.zig");

// snippet: axes
/// Adds a font at its heaviest: a variable one at the end of its weight axis, a static one as is.
fn addHeaviest(fonts: *text.Fonts, bytes: []const u8) !text.FaceId {
    const axes = text.axes(bytes) catch |err| switch (err) {
        error.NotVariable => return fonts.add(bytes),
        else => |e| return e,
    };
    const weight = axes.find("wght") orelse return fonts.addVariable(bytes, &.{});
    return fonts.addVariable(bytes, &.{.wght(weight.max)});
}
// end-snippet

test "docs: a font at its heaviest, whichever kind it is" {
    var fonts: text.Fonts = .{};
    const variable = try addHeaviest(&fonts, @embedFile("inter_variable"));
    const static = try addHeaviest(&fonts, @embedFile("inter_bold"));
    try std.testing.expectEqual(@as(u16, 900), fonts.get(variable).font.weight);
    try std.testing.expectEqual(@as(u16, 700), fonts.get(static).font.weight);
}

// snippet: desktop
/// The desktop's text font at two weights, and its monospace font.
fn desktopFonts(fonts: *text.Fonts, environ: os.Environ) !text.desktop.Loaded {
    return text.desktop.load(fonts, environ, &.{
        .{ .kind = .sans }, // face 0, at the desktop's weight
        .{ .kind = .sans, .weight = 700 }, // face 1
        .{ .kind = .mono }, // face 2
    }, text.desktop.limit_ns);
}
// end-snippet

comptime {
    // Compiled, never run: it would ask this machine's fontconfig.
    _ = &desktopFonts;
}

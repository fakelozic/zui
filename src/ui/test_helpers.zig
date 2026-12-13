//! Helpers shared by the UI package's own test files (`controls_test.zig`, `flex_test.zig` and
//! `layout_compat.zig`). Not part of `ui.testing`, which is public. Everything here works with the
//! v0.1.0 harness too, so `layout_compat.zig` can still be run against that release.

const std = @import("std");
const draw = @import("draw");
const text = @import("text");
const root = @import("root.zig");
const Harness = root.testing.Harness;

/// The window is resized: as a configure does in `zui.run`, a new buffer (cleared) and a build at
/// the new size, then whatever follows. The harness has no resize of its own.
pub fn resize(h: *Harness, size: [2]u32, view: anytype, state: anytype) !void {
    const buffer = h.scale.bufferSize(size[0], size[1]);
    const pixels = try h.gpa.alloc(u32, @as(usize, buffer[0]) * buffer[1]);
    @memset(pixels, 0);
    h.gpa.free(h.pixels);
    h.pixels = pixels;
    h.width = buffer[0];
    h.height = buffer[1];
    h.size = size;
    _ = try h.frame(view, state);
    _ = try h.settle(view, state);
}

/// A move, press and release at `p` (logical pixels), with no frame between them.
pub fn clickAt(h: *Harness, p: [2]f32) void {
    h.move(p[0], p[1]);
    h.press(p[0], p[1]);
    h.release(p[0], p[1]);
}

/// The id of the widget with focus in the frame on screen.
pub fn focusedId(h: *const Harness) ?root.Id {
    return if (h.ui.focused()) |n| n.id else null;
}

/// The text command that shows exactly `words` in the frame on screen, if any.
pub fn textCommand(h: *const Harness, words: []const u8) ?draw.list.Text {
    for (h.ui.list.commands.items) |*cmd| switch (cmd.*) {
        .text => |*t| if (std.mem.eql(u8, h.ui.list.textOf(t), words)) return t.*,
        else => {},
    };
    return null;
}

/// Where a text command's line box starts (its bounds have a quarter em of room for overhangs).
pub fn lineTop(t: draw.list.Text) f32 {
    return t.bounds.y + t.size * 0.25;
}

/// The height of a line of body text in the theme.
pub fn bodyLine(h: *const Harness) f32 {
    return h.ui.fonts.get(h.ui.faces.body).lineHeight(h.ui.theme.body.size);
}

/// The width of `words` set as body text in the theme.
pub fn bodyWidth(h: *const Harness, words: []const u8) f32 {
    return text.measure(h.ui.fonts, .{ .face = h.ui.faces.body, .size = h.ui.theme.body.size }, words);
}

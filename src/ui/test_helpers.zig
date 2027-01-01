//! Helpers shared by the UI package's own test files (`controls_test.zig`, `flex_test.zig` and
//! `layout_compat.zig`). Not part of `ui.testing`, which is public.

const std = @import("std");
const draw = @import("draw");
const text = @import("text");
const root = @import("root.zig");
const Harness = root.testing.Harness;

/// The window is resized: as a configure does in `zui.run`, a new buffer (cleared) and a build at
/// the new size, then whatever follows.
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

/// The last box drawn at exactly `rect` in the frame on screen.
pub fn boxAt(h: *const Harness, rect: draw.Rect) ?draw.list.Box {
    var out: ?draw.list.Box = null;
    for (h.ui.list.commands.items) |*cmd| switch (cmd.*) {
        .box => |b| if (@abs(b.rect.x - rect.x) + @abs(b.rect.y - rect.y) + @abs(b.rect.w - rect.w) + @abs(b.rect.h - rect.h) < 0.01) {
            out = b;
        },
        else => {},
    };
    return out;
}

/// Fails unless the space between `outer` and `inner`, drawn in its top left corner, is as wide round the corner as along the
/// sides, and `inner` isn't sharp.
pub fn expectEven(outer: draw.list.Box, inner: draw.list.Box) !void {
    const of = struct {
        fn f(b: draw.list.Box) draw.canvas.Shape {
            const fine: draw.Scale = .whole(4);
            return .init(b.rect.snap(fine), fine.px(b.style.radius), b.style.exponent);
        }
    }.f;
    const band = draw.corner.band(of(outer), of(inner), .top_left);
    errdefer std.debug.print("the gap is {d} by {d}, and {d} across the corner (radii {d} and {d})\n", .{ band.side_x / 4, band.side_y / 4, band.diagonal / 4, outer.style.radius, inner.style.radius });
    try std.testing.expect(@abs(band.diagonal - (band.side_x + band.side_y) / 2) / 4 < 0.15);
    try std.testing.expect(inner.style.radius >= 2);
}

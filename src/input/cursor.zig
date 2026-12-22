//! Cursor shapes by name (`wp_cursor_shape_v1`): the compositor draws them from the person's own
//! cursor theme, so the app needs no image and no theme lookup. `.hidden` hides the cursor
//! (`wl_pointer.set_cursor` with no surface), and a later shape shows it again.
//!
//! From tape's `Cursor` (the protocol's values, and `.hidden` as 0) and lull's `setCursor` (a
//! shape is sent only when it changes). Without the protocol zui leaves the compositor's cursor
//! alone, and doesn't hide it either: only a cursor surface with an image could show it again.
//! Drawing cursors from an xcursor theme is a later job.

const std = @import("std");
const Edge = @import("wl").protocol.xdg_toplevel.ResizeEdge;

/// A cursor shape. The values are the protocol's (`wp_cursor_shape_device_v1.shape`), plus
/// `.hidden`, which isn't a shape.
pub const Shape = enum(u32) {
    /// No cursor at all.
    hidden = 0,
    /// The usual arrow.
    default = 1,
    /// A context menu is available.
    context_menu = 2,
    /// Help is available.
    help = 3,
    /// A link or another thing to click (a hand).
    pointer = 4,
    /// Busy, but the app still takes input.
    progress = 5,
    /// Busy: wait.
    wait = 6,
    /// A cell or cells can be selected.
    cell = 7,
    /// A crosshair.
    crosshair = 8,
    /// Text can be selected (an I-beam).
    text = 9,
    /// Vertical text can be selected.
    vertical_text = 10,
    /// Drag and drop: a shortcut will be made.
    alias = 11,
    /// Drag and drop: a copy will be made.
    copy = 12,
    /// Something will be moved.
    move = 13,
    /// Drag and drop: can't be dropped here.
    no_drop = 14,
    /// Not allowed.
    not_allowed = 15,
    /// Something can be grabbed.
    grab = 16,
    /// Something is being grabbed.
    grabbing = 17,
    /// Resizing from an edge or corner.
    e_resize = 18,
    /// See `e_resize`.
    n_resize = 19,
    /// See `e_resize`.
    ne_resize = 20,
    /// See `e_resize`.
    nw_resize = 21,
    /// See `e_resize`.
    s_resize = 22,
    /// See `e_resize`.
    se_resize = 23,
    /// See `e_resize`.
    sw_resize = 24,
    /// See `e_resize`.
    w_resize = 25,
    /// Resizing both ways along an axis or a diagonal.
    ew_resize = 26,
    /// See `ew_resize`.
    ns_resize = 27,
    /// See `ew_resize`.
    nesw_resize = 28,
    /// See `ew_resize`.
    nwse_resize = 29,
    /// A column can be resized.
    col_resize = 30,
    /// A row can be resized.
    row_resize = 31,
    /// Something can be scrolled any way.
    all_scroll = 32,
    /// Zoom in.
    zoom_in = 33,
    /// Zoom out.
    zoom_out = 34,
    /// Drag and drop: the person will choose the action (protocol v2).
    dnd_ask = 35,
    /// Move or resize any way (protocol v2).
    all_resize = 36,

    /// The shape over a window edge that resizes it (an `xdg_toplevel.ResizeEdge`, from
    /// `surface.Chrome.edgeAt`), or null for 0, no edge: then the app's own shape.
    pub fn forEdge(edge: u32) ?Shape {
        return switch (edge) {
            Edge.top => .n_resize,
            Edge.bottom => .s_resize,
            Edge.left => .w_resize,
            Edge.right => .e_resize,
            Edge.top_left => .nw_resize,
            Edge.top_right => .ne_resize,
            Edge.bottom_left => .sw_resize,
            Edge.bottom_right => .se_resize,
            else => null,
        };
    }

    /// The protocol version that has this shape.
    pub fn since(s: Shape) u32 {
        return switch (s) {
            .dnd_ask, .all_resize => 2,
            else => 1,
        };
    }

    /// The shape to send to a device of `version`: one it knows, or `.default` (an unknown one
    /// is a protocol error, `invalid_shape`).
    pub fn forVersion(s: Shape, version: u32) Shape {
        return if (s.since() <= version) s else .default;
    }
};

test "shapes newer than the device fall back to the default" {
    try std.testing.expectEqual(@as(u32, 4), @backingInt(Shape.pointer));
    try std.testing.expectEqual(Shape.default, Shape.all_resize.forVersion(1));
    try std.testing.expectEqual(Shape.all_resize, Shape.all_resize.forVersion(2));
    try std.testing.expectEqual(Shape.text, Shape.text.forVersion(1));
    try std.testing.expectEqual(@as(u32, 2), Shape.dnd_ask.since());
}

test "each window edge has its own cursor" {
    try std.testing.expectEqual(null, Shape.forEdge(Edge.none));
    try std.testing.expectEqual(Shape.nw_resize, Shape.forEdge(Edge.top_left).?);
    try std.testing.expectEqual(Shape.s_resize, Shape.forEdge(Edge.bottom).?);
    var seen: std.EnumSet(Shape) = .empty;
    for (1..16) |e| if (Shape.forEdge(@intCast(e))) |s| seen.insert(s);
    try std.testing.expectEqual(8, seen.count());
}

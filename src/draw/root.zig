//! zui.draw: colours, rectangles, the draw list, damage and the CPU canvas.
//!
//! - `Color`, `Rect`, `DeviceRect`, `Scale`: the shared types (color.zig, geom.zig). Logical pixels
//!   in, device pixels out; box edges and 1 px borders snap to whole device pixels.
//! - `List`: one frame's drawing commands as plain data (list.zig).
//! - `List.svg`, `Pen`: shapes with curves, cut to the size they are drawn at (pen.zig).
//! - `Damage`, `Region`, `BufferAge`: what changed and what each buffer must redraw (damage.zig).
//! - `Change`, `Todo`, `Move`: a scrolled list's pixels are moved, not drawn again (shift.zig).
//! - `Glide`: what moved since the last frame, to be drawn between pixels (glide.zig).
//! - `Canvas`, `replay`: the CPU canvas and the replay of a list into dirty rectangles, in XRGB8888
//!   or premultiplied ARGB8888 (canvas.zig, replay.zig).
//! - `Raster`: the coverage rasteriser shared with `zui.text` (raster.zig, from font-rs).
//! - `png`, `golden`: a PNG encoder and decoder, and the golden-image test helper.
//! - `dither`: light drawn as dots in a 4×4 Bayer order: a press's burst, a glow round a label's
//!   strokes, a clearing wipe (dither.zig).
//!
//! docs/concepts/pixels.md and docs/concepts/drawing.md explain the ideas.

const std = @import("std");

/// Colours: straight `Color`, premultiplied `Premul`.
pub const color = @import("color.zig");
/// Logical `Rect`, device `DeviceRect`, and `Scale` in 120ths.
pub const geom = @import("geom.zig");
/// The coverage rasteriser (from font-rs).
pub const raster = @import("raster.zig");
/// The CPU canvas and its drawing styles.
pub const canvas = @import("canvas.zig");
/// The draw list and its commands.
pub const list = @import("list.zig");
/// Shapes with curves, from code or from an SVG's path data.
pub const pen = @import("pen.zig");
/// Damage tracking: regions, fingerprints, buffer age.
pub const damage = @import("damage.zig");
/// Scrolling: moving the pixels that only went up or down.
pub const shift = @import("shift.zig");
/// Text and boxes that move, drawn between pixels.
pub const glide = @import("glide.zig");
/// Replaying a draw list into dirty rectangles.
pub const replay_mod = @import("replay.zig");
/// A small PNG encoder and decoder.
pub const png = @import("png.zig");
/// Golden-image comparison for tests.
pub const golden = @import("golden.zig");
/// How a round box sits in a round window's corner: the band between them, the clearance.
pub const corner = @import("corner.zig");
/// Ordered-dither light: a press's burst, a glow round a label, a clearing wipe.
pub const dither = @import("dither.zig");
/// How wide the means of a blur are.
pub const soft = @import("soft.zig");
/// Pictures made smaller or bigger, sharply, and kept at that size.
pub const resize = @import("resize.zig");
/// Big pictures drawn small, made once.
pub const smaller = @import("smaller.zig");

/// A colour with straight alpha.
pub const Color = color.Color;
/// A premultiplied 8-bit colour.
pub const Premul = color.Premul;
/// A rectangle in logical pixels.
pub const Rect = geom.Rect;
/// A rectangle of whole device pixels.
pub const DeviceRect = geom.DeviceRect;
/// The display scale in 120ths.
pub const Scale = geom.Scale;
/// The coverage rasteriser.
pub const Raster = raster.Raster;
/// The CPU canvas.
pub const Canvas = canvas.Canvas;
/// How edges are mixed with what is under them (`Canvas.tone`).
pub const Tone = canvas.Tone;
/// XRGB8888 or ARGB8888.
pub const Format = canvas.Format;
/// Fill, border, radius and corner exponent of a box.
pub const BoxStyle = canvas.BoxStyle;
/// A border inside a box's edge.
pub const Border = canvas.Border;
/// A soft outer shadow.
pub const Shadow = canvas.Shadow;
/// A linear gradient in a box shape.
pub const Gradient = canvas.Gradient;
/// A premultiplied picture.
pub const Image = canvas.Image;
/// Pictures kept at the size they are shown in.
pub const Fitted = resize.Fitted;
/// Big pictures kept at the small size they are drawn at, for `ReplayOptions.smaller`.
pub const Smaller = smaller.Smaller;
/// The default corner exponent (5, G2).
pub const g2_exponent = canvas.g2_exponent;
/// The exponent of a circular corner (2).
pub const circle_exponent = canvas.circle_exponent;
/// A frame's drawing commands.
pub const List = list.List;
/// Draws a shape with curves into a list (`List.pen`).
pub const Pen = pen.Pen;
/// Whether an SVG's path data has no mistake, found while compiling.
pub const svgOk = pen.svgOk;
/// One drawing command.
pub const Command = list.Command;
/// A set of dirty rectangles.
pub const Region = @import("region.zig").Region;
/// The damage tracker.
pub const Damage = damage.Damage;
/// What a frame changed, and the cheapest way to draw it.
pub const Change = damage.Change;
/// What a buffer needs: a move, then a redraw.
pub const Todo = shift.Todo;
/// Pixels that go up or down.
pub const Move = shift.Move;
/// What a window's frame paints over its edges.
pub const Edges = shift.Edges;
/// Moves the pixels of a buffer.
pub const movePixels = shift.movePixels;
/// Finds what moves from frame to frame, to draw it between pixels.
pub const Glide = glide.Glide;
/// Per-buffer catch-up damage.
pub const BufferAge = damage.BufferAge;
/// What draws text runs during a replay (provided by `zui.text`).
pub const TextRenderer = replay_mod.TextRenderer;
/// Threads that help with a large repaint.
pub const Helpers = replay_mod.Helpers;
/// Whether nothing before a command shows in an area.
pub const covers = replay_mod.covers;
/// Options for `replay`.
pub const ReplayOptions = replay_mod.Options;
/// Redraws dirty rectangles from a list.
pub const replay = replay_mod.replay;
/// Gives back what drawing keeps between pictures, for a window nobody sees.
pub const rest = replay_mod.rest;
/// Redraws a whole buffer from a list.
pub const replayAll = replay_mod.replayAll;

test {
    std.testing.refAllDecls(@This());
    _ = @import("tests.zig");
    _ = @import("canvas_test.zig");
}

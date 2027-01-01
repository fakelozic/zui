//! Painting on the graphics card, for every app by one painter: `zui.gpu`. `zui.run` uses it for an app that asks for it, and one that
//! doesn't carries none of it (docs/concepts/gpu.md says why it is built this way, and how far it is).
//!
//! - `Shape`, `Mark`, `Limits`: what an app hands over (shape.zig).
//! - `Maker`: the app's half, from a draw list to shapes (maker.zig).
//! - `Gate`: the painter's check on all of it (gate.zig).
//! - `Card`: the painter's half, from checked shapes to pixels (card.zig).
//! - `Painter`: the process that has the card and paints for everyone (painter.zig, tools/painter.zig).
//! - `Link`: an app's line to it (link.zig, talk.zig).

/// The format that crosses from an app to the painter.
pub const shape = @import("shape.zig");
/// What an app wrote, checked.
pub const gate = @import("gate.zig");
/// From a draw list to shapes.
pub const maker = @import("maker.zig");
/// From checked shapes to pixels.
pub const card = @import("card.zig");
/// What an app and the painter say to each other.
pub const talk = @import("talk.zig");
/// The process that paints for every app.
pub const painter = @import("painter.zig");
/// An app's line to the painter.
pub const link = @import("link.zig");
/// The driver's libraries.
pub const gl = @import("gl.zig");

/// A stand-in for the card, for tests.
pub const testing = @import("testing.zig");

/// One rectangle to fill.
pub const Shape = shape.Shape;
/// How a shape is filled.
pub const Kind = shape.Kind;
/// A letter or small picture.
pub const Mark = shape.Mark;
/// What one app may ask for.
pub const Limits = shape.Limits;
/// One app's marks, and the check on its shapes.
pub const Gate = gate.Gate;
/// Why a frame was refused.
pub const Fault = gate.Fault;
/// Makes shapes from draw lists.
pub const Maker = maker.Maker;
/// Where a frame is written.
pub const Room = maker.Room;
/// The GPU context.
pub const Card = card.Card;
/// One window's picture on the card.
pub const Sheet = Card.Sheet;
/// Where a window's picture lies, for the compositor.
pub const Handed = card.Handed;
/// One app's marks on the card.
pub const Guest = Card.Guest;
/// Paints for every app that connects.
pub const Painter = painter.Painter;
/// An app's line to the painter.
pub const Link = link.Link;

test {
    _ = @import("painter_tests.zig");
    _ = @import("maker_tests.zig");
    @import("std").testing.refAllDecls(@This());
}

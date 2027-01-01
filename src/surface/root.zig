//! zui.surface: putting pixels on screen. Toplevel windows, layer surfaces (panels, overlays and
//! lull's invisible input "catcher"), the session lock, blur behind glass, shared-memory buffers,
//! scale, frame pacing, and `Loop`, the poll loop that ties them to an app's own descriptors and
//! timers.
//!
//! - `Display`: the connection plus the globals every surface needs, and the outputs (monitors).
//! - `Toplevel`: a window.
//! - `Popup`: a small window that belongs to another one: a menu, a tip.
//! - `Chrome`: the frame of a window without a title bar: round corners, blur, resizing edges.
//! - `LayerSurface`, `layer.Set` (one per output, following hot-plug) and `Catcher`.
//! - `Lock`: the session lock, with a `LockSurface` on every output.
//! - `Surface`: what every role shares: buffers, scale, damage, frame callbacks, the unseen rule.
//! - `shm.Pool`: a few buffers in one `wl_shm` pool, with release tracking and buffer age.
//! - `dmabuf`: pictures in the graphics card's memory, shown without a copy.
//! - `Loop`: polls the Wayland socket, the app's descriptors and the next deadline.
//!
//! Each surface's `handle(m)` takes every Wayland message and ignores what isn't its own, so an
//! app passes each message to each of its surfaces (and to `Display.handle`). Input (seat,
//! pointer, keyboard) is a separate layer.
//!
//! See docs/concepts/surfaces.md and docs/concepts/loop.md.

const std = @import("std");

/// Shared-memory buffers: `shm.Pool`.
pub const shm = @import("shm.zig");
/// The connection, the globals and the outputs.
pub const display = @import("display.zig");
/// What every role shares: `Surface`, `Frame`, `Event`, `Options`.
pub const surface = @import("surface.zig");
/// For which time a picture of something that moves is made.
pub const pace = @import("pace.zig");
/// Toplevel windows.
pub const toplevel = @import("toplevel.zig");
/// Small windows that belong to another one: menus and tips.
pub const popup = @import("popup.zig");
/// A window's own frame: round corners, blur, resizing from the edges.
pub const chrome = @import("chrome.zig");
/// Layer surfaces: panels, overlays, one per output, the catcher.
pub const layer = @import("layer.zig");
/// Lock surfaces: the session lock, one surface per output.
pub const lock = @import("lock.zig");
/// Pictures in the graphics card's memory, as the compositor takes them.
pub const dmabuf = @import("dmabuf.zig");
/// The poll loop.
pub const loop = @import("loop.zig");
/// A scripted compositor for tests (on `wl.testing.Fake`).
pub const testing = @import("testing.zig");

/// One connection and the globals every surface needs.
pub const Display = display.Display;
/// One output (monitor).
pub const Output = display.Output;
/// What every role shares: one `wl_surface` with buffers, scale, damage and frame pacing.
pub const Surface = surface.Surface;
/// Rectangles from `zui.draw` as `Surface.setBlur` and the other regions take them.
pub const rectsOf = surface.rectsOf;
/// A buffer ready to draw into.
pub const Frame = surface.Frame;
/// A frame somebody else paints.
pub const Loan = surface.Loan;
/// What a surface's `handle` tells the app.
pub const Event = surface.Event;
/// How a surface draws.
pub const Options = surface.Options;
/// A toplevel window.
pub const Toplevel = toplevel.Toplevel;
/// Room around a toplevel window for its shadow.
pub const Margin = toplevel.Margin;
/// A small window that belongs to another one: a menu, a tip.
pub const Popup = popup.Popup;
/// The frame of a window without a title bar.
pub const Chrome = chrome.Chrome;
/// A layer surface (`wlr-layer-shell`).
pub const LayerSurface = layer.LayerSurface;
/// An invisible layer surface over a whole output that takes input only where told.
pub const Catcher = layer.Catcher;
/// The session lock and its surfaces (`ext-session-lock`).
pub const Lock = lock.Lock;
/// One output's lock surface.
pub const LockSurface = lock.LockSurface;
/// The poll loop.
pub const Loop = loop.Loop;

test {
    std.testing.refAllDecls(@This());
    // Every method too, so the paths only a real compositor takes (`Display.init`) compile.
    std.testing.refAllDecls(Display);
    std.testing.refAllDecls(Surface);
    std.testing.refAllDecls(Toplevel);
    std.testing.refAllDecls(Popup);
    std.testing.refAllDecls(Chrome);
    std.testing.refAllDecls(LayerSurface);
    std.testing.refAllDecls(layer.Set);
    std.testing.refAllDecls(Catcher);
    std.testing.refAllDecls(Lock);
    std.testing.refAllDecls(LockSurface);
    std.testing.refAllDecls(Loop);
    std.testing.refAllDecls(shm.Pool);
    _ = @import("tests.zig");
    _ = @import("docs_test.zig");
}

//! zui.dbus: D-Bus without libdbus. The wire format, a connection that never blocks the app's
//! loop, and the pieces desktop apps need on the session bus.
//!
//! - `wire`: writing and reading messages (`Writer`, `Reader`, `parse`).
//! - `Conn`: one connection: the address from an `os.Environ`, the EXTERNAL sign-in, `Hello`,
//!   buffered sends, whole messages out of `next`. Its `fd` goes in the app's own `poll`.
//! - `bus`: the bus's own methods (names, match rules), replies matched to their calls, and a
//!   `Server` that dispatches calls to the app's objects, with Properties and Introspectable.
//! - `portal`: the desktop's colour scheme, accent colour and contrast, followed as they change.
//! - `look`: dark or light, less motion and more contrast on any desktop, with one descriptor for the app's loop.
//! - `tray`: a tray icon with a menu (StatusNotifierItem and dbusmenu), with clicks, scrolls and
//!   menu choices coming back as events.
//! - `files`: files for apps in a sandbox, which can't open their paths (the FileTransfer portal).
//! - `choose`: the desktop's own window for opening and saving files.
//! - `testing`: a fake bus on a socket pair, for tests that must never touch the real bus.
//!
//! See docs/concepts/dbus.md.

const std = @import("std");

/// Writing and reading the D-Bus wire format.
pub const wire = @import("wire.zig");
/// The connection: address, sign-in, buffers, sending and receiving.
pub const conn = @import("conn.zig");
/// The bus's own methods, match rules, replies matched to calls, and serving objects.
pub const bus = @import("bus.zig");
/// The desktop's colour scheme, accent colour and contrast, from the freedesktop portal.
pub const portal = @import("portal.zig");
/// What the desktop looks like: dark or light, moving or still, followed as it changes.
pub const look = @import("look.zig");
/// A tray icon with a menu: StatusNotifierItem and com.canonical.dbusmenu, from lull.
pub const tray = @import("tray.zig");
/// Files for apps in a sandbox: a key in place of their paths.
pub const files = @import("files.zig");
/// The desktop's own window for opening and saving files.
pub const choose = @import("choose.zig");
/// A fake bus for tests, on a socket pair.
pub const testing = @import("testing.zig");

/// One connection to a bus (see `conn.Conn`).
pub const Conn = conn.Conn;
/// One message read off the wire (see `wire.Message`).
pub const Message = wire.Message;
/// Builds a message in a fixed buffer (see `wire.Writer`).
pub const Writer = wire.Writer;
/// Reads values from a message body (see `wire.Reader`).
pub const Reader = wire.Reader;
/// An object the app serves (see `bus.Object`).
pub const Object = bus.Object;
/// An interface of a served object (see `bus.Interface`).
pub const Interface = bus.Interface;
/// Dispatches method calls to the app's objects (see `bus.Server`).
pub const Server = bus.Server;

test {
    std.testing.refAllDecls(@This());
    std.testing.refAllDecls(wire);
    std.testing.refAllDecls(conn);
    std.testing.refAllDecls(bus);
    std.testing.refAllDecls(portal);
    std.testing.refAllDecls(look);
    std.testing.refAllDecls(tray);
    std.testing.refAllDecls(files);
    std.testing.refAllDecls(choose);
    std.testing.refAllDecls(testing);
    _ = @import("tests/wire_test.zig");
    _ = @import("tests/conn_test.zig");
    _ = @import("tests/bus_test.zig");
    _ = @import("tests/portal_test.zig");
    _ = @import("tests/docs_test.zig");
    _ = @import("tests/tray_test.zig");
}

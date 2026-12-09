//! zui.wl: our own Wayland wire client, interface descriptors and the generated protocol code.
//!
//! - `Conn`: one connection. `Conn.open(environ)` connects; generated request functions send;
//!   `Conn.next` hands out events, buffered ones first.
//! - `protocol`: zui's 11 protocols, generated at build time from protocols/*.xml. An app's own
//!   protocols come from the build helper `zui.protocols(b, ...)` and share the same `Conn`.
//! - `Interface`: the descriptor each generated interface carries, like libwayland's
//!   `wl_interface`.
//! - `Globals`: the registry's globals, and binding at the right version.
//! - `testing.Fake`: an in-process fake compositor for tests.
//!
//! See docs/concepts/protocols.md.

const std = @import("std");
const wire = @import("wire.zig");
const types = @import("types.zig");
const globals = @import("globals.zig");

/// zui's protocols, generated from protocols/*.xml: `wl.protocol.wl_surface.attach(...)`.
pub const protocol = @import("protocol");

/// One Wayland connection.
pub const Conn = wire.Conn;
/// One event (on a server, one request) as it came off the wire.
pub const Message = wire.Message;
/// Everything the wire client can fail with.
pub const Error = wire.Error;
/// An interface descriptor; every generated interface has one (`p.wl_surface.interface`).
pub const Interface = types.Interface;
/// Which end of the socket a `Conn` is.
pub const Side = types.Side;
/// A 24.8 fixed-point number.
pub const Fixed = types.Fixed;
/// A file descriptor sent along with a message.
pub const Fd = types.Fd;
/// Raw bytes of an `array` argument.
pub const Array = types.Array;
/// One argument decoded by signature alone (`Message.args`).
pub const Arg = types.Arg;
/// The kind of an argument, from its signature letter.
pub const Kind = types.Kind;
/// The globals the compositor announces.
pub const Globals = globals.Globals;
/// One announced global.
pub const Global = globals.Global;
/// Objects the server creates get ids from here up.
pub const server_start = wire.server_start;

/// Test helpers: an in-process fake compositor.
pub const testing = struct {
    /// The fake compositor.
    pub const Fake = @import("testing/fake.zig").Fake;
    /// A global the fake advertises.
    pub const Offer = @import("testing/fake.zig").Offer;
    /// An object a client bound on the fake.
    pub const Bound = @import("testing/fake.zig").Bound;
};

test {
    _ = @import("sys.zig");
    _ = @import("types.zig");
    _ = @import("wire.zig");
    _ = @import("globals.zig");
    _ = @import("tests.zig");
    _ = @import("fuzz.zig");
    std.testing.refAllDecls(@This());
}

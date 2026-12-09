//! The compositor's globals, as `wl_registry` announces them, and binding to them at the right
//! version.

const std = @import("std");
const wire = @import("wire.zig");
const protocol = @import("protocol");

/// One global the compositor offers.
pub const Global = struct {
    /// The registry's name for it (a number), which `bind` takes.
    name: u32,
    /// The newest version the compositor offers.
    version: u32,
    interface_buf: [64]u8 = undefined,
    interface_len: u8 = 0,

    /// The interface's name, such as "wl_compositor".
    pub fn interface(g: *const Global) []const u8 {
        return g.interface_buf[0..g.interface_len];
    }
};

/// The globals announced so far, up to 96 (KWin offers about 60). Fixed size: no allocations.
pub const Globals = struct {
    /// The registry object, once `listen` has asked for it.
    registry: u32 = 0,
    list: [96]Global = undefined,
    count: usize = 0,

    /// Asks for the registry. Its globals arrive as events: pass each message to `handle`,
    /// usually during a `Conn.roundtrip`.
    pub fn listen(g: *Globals, c: *wire.Conn) wire.Error!void {
        g.registry = try protocol.wl_display.get_registry(c, 1);
    }

    /// Takes a registry event. True when it was one (a global came or went); false for any other
    /// message, which the caller handles.
    pub fn handle(g: *Globals, m: wire.Message) wire.Error!bool {
        if (m.id != g.registry) return false;
        switch (try m.decode(protocol.wl_registry)) {
            .global => |e| {
                // A name too long for any real interface, or a full list: not something we bind.
                if (e.interface.len > 64 or g.count == g.list.len) return true;
                var one: Global = .{ .name = e.name, .version = e.version, .interface_len = @intCast(e.interface.len) };
                @memcpy(one.interface_buf[0..e.interface.len], e.interface);
                g.list[g.count] = one;
                g.count += 1;
            },
            .global_remove => |e| for (g.list[0..g.count], 0..) |one, i| {
                if (one.name != e.name) continue;
                g.list[i] = g.list[g.count - 1];
                g.count -= 1;
                break;
            },
        }
        return true;
    }

    /// The first global of interface `I` (a generated struct, such as `p.wl_compositor`).
    pub fn find(g: *const Globals, comptime I: type) ?Global {
        for (g.list[0..g.count]) |one| {
            if (std.mem.eql(u8, one.interface(), I.name)) return one;
        }
        return null;
    }

    /// Binds the first global of interface `I` at the newest version both sides know, capped
    /// at `max_version`. Null when the compositor doesn't offer it, or when that version would
    /// be 0 (`max_version` 0, or a global announced at 0), which a compositor answers with an error.
    pub fn bind(g: *const Globals, c: *wire.Conn, comptime I: type, max_version: u32) wire.Error!?u32 {
        const one = g.find(I) orelse return null;
        const version = @min(one.version, I.version, max_version);
        if (version == 0) return null;
        return try protocol.wl_registry.bind(c, g.registry, I, version, one.name);
    }
};

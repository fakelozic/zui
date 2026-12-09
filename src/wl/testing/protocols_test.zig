//! The build helper's proof: ryos's three shell-only protocols, generated in a run of their own
//! (`zui.protocols`), share one `wl.Conn` with zui's protocols. Run by `zig build test-wl`.

const std = @import("std");
const wl = @import("wl");
const shell = @import("shell");
const p = wl.protocol;

const Fake = wl.testing.Fake;
const manager = shell.zwlr_foreign_toplevel_manager_v1;
const handle_i = shell.zwlr_foreign_toplevel_handle_v1;

const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

/// The fake's side: on a manager bind, announce one window the server creates.
fn onBind(f: *Fake, bound: wl.testing.Bound) anyerror!void {
    if (bound.interface != &manager.interface) return;
    const handle = try f.conn.create(&handle_i.interface, bound.version);
    try f.post(manager, bound.id, .{ .toplevel = .{ .toplevel = handle } });
    try f.post(handle_i, handle, .{ .app_id = .{ .app_id = "foot" } });
    var state: [4]u8 = undefined;
    std.mem.writeInt(u32, &state, handle_i.State.activated, .little);
    try f.post(handle_i, handle, .{ .state = .{ .state = .{ .bytes = &state } } });
    try f.post(handle_i, handle, .{ .done = .{} });
}

/// What the fake saw of the virtual keyboard and pointer.
const Seen = struct {
    keymap: [16]u8 = undefined,
    keymap_len: usize = 0,
    motion_dx: f64 = 0,
    pointer_seat: u32 = 0,
};

fn onRequest(f: *Fake, m: wl.Message) anyerror!bool {
    const seen: *Seen = @ptrCast(@alignCast(f.context.?));
    var buf: [8]wl.Arg = undefined;
    if (m.is(shell.zwp_virtual_keyboard_v1) and std.mem.eql(u8, m.info().?.name, "keymap")) {
        const args = try m.args(&buf);
        const fd: std.os.linux.fd_t = @backingInt(args[1].fd);
        defer _ = std.os.linux.close(fd);
        const n = std.os.linux.pread(fd, &seen.keymap, seen.keymap.len, 0);
        seen.keymap_len = n;
        return true;
    }
    if (m.is(shell.zwlr_virtual_pointer_manager_v1) and std.mem.eql(u8, m.info().?.name, "create_virtual_pointer")) {
        const args = try m.args(&buf);
        seen.pointer_seat = args[0].object;
        return false; // The default still counts it; the new id was taken on by `next`.
    }
    if (m.is(shell.zwlr_virtual_pointer_v1) and std.mem.eql(u8, m.info().?.name, "motion")) {
        const args = try m.args(&buf);
        seen.motion_dx = args[1].fixed.toFloat();
        return true;
    }
    return false;
}

/// The app's side: zui's registry helper, and the shell protocol's events.
const App = struct {
    globals: wl.Globals = .{},
    window: u32 = 0,
    app_id: [16]u8 = undefined,
    app_id_len: usize = 0,
    activated: bool = false,
    done: bool = false,

    pub const HandleError = wl.Error;

    // snippet: handle
    pub fn handle(a: *App, m: wl.Message) wl.Error!void {
        if (try a.globals.handle(m)) return;
        if (try m.as(manager)) |event| switch (event) {
            .toplevel => |e| a.window = e.toplevel,
            .finished => {},
        } else if (try m.as(handle_i)) |event| switch (event) {
            .app_id => |e| {
                @memcpy(a.app_id[0..e.app_id.len], e.app_id);
                a.app_id_len = e.app_id.len;
            },
            .state => |e| a.activated = std.mem.readInt(u32, e.state.bytes[0..4], .little) == handle_i.State.activated,
            .done => a.done = true,
            else => {},
        } else return error.BadMessage;
    }
    // end-snippet
};

test "an app's own protocols share one Conn with zui's, server-created objects included" {
    var seen: Seen = .{};
    var server: Fake = .{
        .globals = &.{
            .{ .interface = &p.wl_compositor.interface, .version = 6 },
            .{ .interface = &p.wl_seat.interface, .version = 9 },
            .{ .interface = &manager.interface, .version = 3 },
            .{ .interface = &shell.zwlr_virtual_pointer_manager_v1.interface, .version = 2 },
            .{ .interface = &shell.zwp_virtual_keyboard_manager_v1.interface, .version = 1 },
        },
        .on_bind = onBind,
        .on_request = onRequest,
        .context = &seen,
    };
    var c = try server.start();
    var app: App = .{};
    {
        defer c.deinit();
        try app.globals.listen(&c);
        try c.roundtrip(&app);
        const compositor = (try app.globals.bind(&c, p.wl_compositor, 6)).?;
        const seat = (try app.globals.bind(&c, p.wl_seat, 9)).?;
        _ = (try app.globals.bind(&c, manager, 3)).?;
        try c.roundtrip(&app);
        _ = try p.wl_compositor.create_surface(&c, compositor);

        // The server made the window's handle; `next` took it on, with the manager's version.
        try expect(app.window >= wl.server_start);
        try expect(c.interfaceOf(app.window) == &handle_i.interface);
        try expectEqual(@as(u32, 3), c.version(app.window));
        try expectEqualStrings("foot", app.app_id[0..app.app_id_len]);
        try expect(app.activated and app.done);

        // An app request taking one of zui's objects (wl_seat), and a fixed-point argument.
        const pointers = (try app.globals.bind(&c, shell.zwlr_virtual_pointer_manager_v1, 2)).?;
        const pointer = try shell.zwlr_virtual_pointer_manager_v1.create_virtual_pointer(&c, pointers, seat);
        try expect(c.interfaceOf(pointer) == &shell.zwlr_virtual_pointer_v1.interface);
        try shell.zwlr_virtual_pointer_v1.motion(&c, pointer, 1, wl.Fixed.fromFloat(2.5), wl.Fixed.fromInt(0));
        // An fd in an app request.
        const keyboards = (try app.globals.bind(&c, shell.zwp_virtual_keyboard_manager_v1, 1)).?;
        const keyboard = try shell.zwp_virtual_keyboard_manager_v1.create_virtual_keyboard(&c, keyboards, seat);
        const keymap = try std.posix.memfd_create("keymap", 0);
        _ = std.os.linux.pwrite(keymap, "xkb_keymap {}", 13, 0);
        try shell.zwp_virtual_keyboard_v1.keymap(&c, keyboard, 1, @fromBackingInt(keymap), 13);

        // Destroying a server-created object frees its id at once: no delete_id comes for it.
        try handle_i.destroy(&c, app.window);
        try expect(c.interfaceOf(app.window) == null);
        try c.roundtrip(&app);
    }
    try server.join();
    try expectEqual(@as(u32, seat_of(&server)), seen.pointer_seat);
    try expectEqual(@as(f64, 2.5), seen.motion_dx);
    try expectEqualStrings("xkb_keymap {}", seen.keymap[0..seen.keymap_len]);
}

fn seat_of(f: *const Fake) u32 {
    return f.boundOf(p.wl_seat).?.id;
}

test "generated descriptors point across modules" {
    // set_rectangle takes a wl_surface: zui's descriptor, not a copy.
    const set_rectangle = for (handle_i.interface.requests) |r| {
        if (std.mem.eql(u8, r.name, "set_rectangle")) break r;
    } else return error.NotFound;
    try expectEqualStrings("set_rectangle", set_rectangle.name);
    try expect(set_rectangle.types[0] == &p.wl_surface.interface);
    // The toplevel event creates a handle: this module's own descriptor.
    try expect(manager.interface.events[0].types[0] == &handle_i.interface);
    try expectEqual(@as(u8, 1), manager.interface.events[0].new_ids);
    try expectEqual(@as(u8, 1), shell.zwp_virtual_keyboard_v1.interface.requests[0].fds);
}

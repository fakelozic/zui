//! Tests of the wire client as a whole: encoding and decoding every argument type, fds over a
//! socketpair, object bookkeeping, connecting from the environment, and the fake compositor.

const std = @import("std");
const wire = @import("wire.zig");
const types = @import("types.zig");
const sys = @import("sys.zig");
const globals = @import("globals.zig");
const fake = @import("testing/fake.zig");
const p = @import("protocol");
const linux = std.os.linux;

const Conn = wire.Conn;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

/// Two ends of a socketpair: a client and a server, in this thread.
const Pair = struct {
    client: Conn,
    server: Conn,

    fn init(pair: *Pair) !void {
        const fds = try sys.socketPair();
        pair.client = try Conn.fromFd(fds[0], .client);
        pair.server = try Conn.fromFd(fds[1], .server);
    }

    fn deinit(pair: *Pair) void {
        pair.client.deinit();
        pair.server.deinit();
    }
};

/// A hand-made interface with one request and one event that use every argument type.
const Every = struct {
    pub const name = "zui_every";
    pub const version: u32 = 1;
    pub const interface: types.Interface = .{
        .name = name,
        .version = version,
        .requests = &.{.{ .name = "all", .signature = "iufs?sonah", .types = &.{ null, null, null, null, null, null, null, null, null }, .fds = 1 }},
        .events = &.{.{ .name = "all", .signature = "iufs?sonah", .types = &.{ null, null, null, null, null, null, null, null, null }, .fds = 1 }},
    };
    pub const Event = union(enum) {
        all: struct { i: i32, u: u32, f: types.Fixed, s: []const u8, maybe: []const u8, o: u32, n: u32, a: types.Array, h: types.Fd },
    };
};

/// A memfd holding `text`, to send.
fn memfdWith(text: []const u8) !types.Fd {
    const fd = try sys.sharedMemory("zui-test", text.len);
    _ = linux.pwrite(fd, text.ptr, text.len, 0);
    return @fromBackingInt(fd);
}

fn expectFdHolds(fd: types.Fd, text: []const u8) !void {
    defer sys.close(@backingInt(fd));
    var buf: [64]u8 = undefined;
    const n = try sys.check(linux.pread(@backingInt(fd), &buf, buf.len, 0));
    try expectEqualStrings(text, buf[0..n]);
}

/// Reads until a message comes, or fails after a while.
fn nextWaiting(c: *Conn) !wire.Message {
    for (0..200) |_| {
        if (try c.next()) |m| return m;
        try c.wait(10 * std.time.ns_per_ms);
    }
    return error.Timeout;
}

test "every argument type survives a round trip, both ways" {
    var pair: Pair = undefined;
    try pair.init();
    defer pair.deinit();
    const id = try pair.client.create(&Every.interface, 1);
    try pair.server.adopt(id, &Every.interface, 1);

    // Client to server: a request, decoded by signature alone. Edges: a negative int, the
    // largest uint, a string that needs no padding byte beyond its NUL, a null string, an
    // array of 5 bytes (3 of padding).
    try pair.client.send(id, 0, .{
        @as(i32, -7),           @as(u32, 0xffffffff),            types.Fixed.fromFloat(-1.25),
        @as([]const u8, "abc"), @as(?[]const u8, null),          @as(u32, 0),
        @as(u32, 33),           types.Array{ .bytes = "12345" }, try memfdWith("request fd"),
    });
    try pair.client.flush();
    const request = try nextWaiting(&pair.server);
    var buf: [9]types.Arg = undefined;
    const args = try request.args(&buf);
    try expectEqual(@as(usize, 9), args.len);
    try expectEqual(@as(i32, -7), args[0].int);
    try expectEqual(@as(u32, 0xffffffff), args[1].uint);
    try expectEqual(@as(f64, -1.25), args[2].fixed.toFloat());
    try expectEqualStrings("abc", args[3].string.?);
    try expect(args[4].string == null);
    try expectEqual(@as(u32, 0), args[5].object);
    try expectEqual(@as(u32, 33), args[6].new_id);
    try expectEqualStrings("12345", args[7].array);
    try expectFdHolds(args[8].fd, "request fd");

    // Server to client: an event, sent from a typed payload and decoded into the same type.
    const sent: Every.Event = .{ .all = .{
        .i = std.math.minInt(i32),
        .u = 1,
        .f = types.Fixed.fromInt(3),
        .s = "",
        .maybe = "four",
        .o = id,
        .n = 0,
        .a = .{ .bytes = "" },
        .h = try memfdWith("event fd"),
    } };
    try pair.server.send(id, 0, sent.all);
    try pair.server.flush();
    const event = (try (try nextWaiting(&pair.client)).decode(Every)).all;
    try expectEqual(@as(i32, std.math.minInt(i32)), event.i);
    try expectEqual(@as(u32, 1), event.u);
    try expectEqual(@as(f64, 3), event.f.toFloat());
    try expectEqualStrings("", event.s);
    try expectEqualStrings("four", event.maybe);
    try expectEqual(id, event.o);
    try expectEqual(@as(usize, 0), event.a.bytes.len);
    try expectFdHolds(event.h, "event fd");
}

test "requests are encoded as the protocol says" {
    var c: Conn = .{ .fd = -1 };
    c.objects[1] = .{ .interface = &p.wl_display.interface, .version = 1 };
    const compositor = try c.create(&p.wl_compositor.interface, 6);
    const surface = try p.wl_compositor.create_surface(&c, compositor);
    try expectEqual(@as(u32, 3), surface);
    try expectEqual(@as(u32, 6), c.version(surface));
    c.out_len = 0;
    try p.wl_surface.damage_buffer(&c, surface, 1, 2, 3, -1);
    try std.testing.expectEqualSlices(u32, &.{ 3, (24 << 16) | 9, 1, 2, 3, 0xffffffff }, std.mem.bytesAsSlice(u32, @as([]align(4) u8, @alignCast(c.out[0..24]))));
    c.out_len = 0;
    const wm = try c.create(&p.xdg_wm_base.interface, 6);
    const xdg = try p.xdg_wm_base.get_xdg_surface(&c, wm, surface);
    const toplevel = try p.xdg_surface.get_toplevel(&c, xdg);
    try p.xdg_toplevel.set_title(&c, toplevel, "lull");
    // header, new id, surface; header, new id; header, then "lull\0" with its length, padded to 8.
    try expectEqual(@as(usize, 16 + 12 + 8 + 4 + 8), c.out_len);
    try expectEqualStrings("lull\x00\x00\x00\x00", c.out[40..48]);
    try expect(c.interfaceOf(toplevel) == &p.xdg_toplevel.interface);
}

test "a string ends at its first NUL, as the compositor reads it" {
    var c: Conn = .{ .fd = -1 };
    const toplevel = try c.create(&p.xdg_toplevel.interface, 6);
    // libwayland refuses a message whose string holds a NUL before its end, and disconnects.
    try p.xdg_toplevel.set_title(&c, toplevel, "ab\x00cdefgh");
    try std.testing.expectEqualSlices(u32, &.{ toplevel, (16 << 16) | 2, 3, 0x6261 }, std.mem.bytesAsSlice(u32, @as([]align(4) u8, @alignCast(c.out[0..c.out_len]))));
}

test "a request newer than the object fails before it is sent" {
    var c: Conn = .{ .fd = -1 };
    const surface = try c.create(&p.wl_surface.interface, 3);
    try std.testing.expectError(error.Unsupported, p.wl_surface.damage_buffer(&c, surface, 0, 0, 1, 1));
    try expectEqual(@as(usize, 0), c.out_len);
    try p.wl_surface.set_buffer_scale(&c, surface, 2);
}

test "bind creates an object of the interface asked for, at the version asked for" {
    var c: Conn = .{ .fd = -1 };
    const registry = try c.create(&p.wl_registry.interface, 1);
    const seat = try p.wl_registry.bind(&c, registry, p.wl_seat, 5, 9);
    try expect(c.interfaceOf(seat) == &p.wl_seat.interface);
    try expectEqual(@as(u32, 5), c.version(seat));
    // name 9, "wl_seat" (8 bytes with its NUL), version 5, the new id.
    const words = std.mem.bytesAsSlice(u32, @as([]align(4) u8, @alignCast(c.out[0..c.out_len])));
    try std.testing.expectEqualSlices(u32, &.{ registry, (32 << 16) | 0, 9, 8, 0x735f6c77, 0x00746165, 5, seat }, words);
    // A pointer made from the seat inherits its version.
    const pointer = try p.wl_seat.get_pointer(&c, seat);
    try expectEqual(@as(u32, 5), c.version(pointer));
}

test "events are decoded by opcode, strings without their NUL" {
    var c: Conn = .{ .fd = -1 };
    const registry = try c.create(&p.wl_registry.interface, 1);
    // global(name 7, "wl_output", version 4)
    const words = [_]u32{ registry, (32 << 16) | 0, 7, 10, 0x6f5f6c77, 0x75707475, 0x74, 4 };
    @memcpy(c.in[0..32], std.mem.sliceAsBytes(&words));
    c.in_end = 32;
    const message = (try c.next()).?;
    try expect(message.is(p.wl_registry));
    try expect((try message.as(p.wl_output)) == null);
    const event = try message.decode(p.wl_registry);
    try expectEqual(@as(u32, 7), event.global.name);
    try expectEqualStrings("wl_output", event.global.interface);
    try expectEqual(@as(u32, 4), event.global.version);
    var text: [64]u8 = undefined;
    try expectEqualStrings("wl_registry#2.global(7, \"wl_output\", 4)", try std.mem.print(&text, "{f}", .{message}));
    // Decoding as the wrong interface is refused rather than read as garbage.
    try std.testing.expectError(error.BadMessage, message.decode(p.wl_output));
    // The buffer is empty and the fd is not a socket: the read fails, so the connection is closed.
    try std.testing.expectError(error.Closed, c.next());
}

test "objects the server creates are taken on when announced, and free again once forgotten" {
    var c: Conn = .{ .fd = -1 };
    const device = try c.create(&p.wl_data_device.interface, 3);
    const offer: u32 = wire.server_start + 3;
    // wl_data_device.data_offer(new wl_data_offer), then wl_data_offer.offer("a/b") on it.
    const words = [_]u32{ device, (12 << 16) | 0, offer, offer, (16 << 16) | 0, 4, 0x622f61 };
    @memcpy(c.in[0..28], std.mem.sliceAsBytes(&words));
    c.in_end = 28;
    const announce = (try c.next()).?;
    try expectEqual(offer, (try announce.decode(p.wl_data_device)).data_offer.id);
    // Taken on by `next` itself, at the device's version: ryos had to call `adopt` by hand.
    try expect(c.interfaceOf(offer) == &p.wl_data_offer.interface);
    try expectEqual(@as(u32, 3), c.version(offer));
    const mime = (try c.next()).?;
    try expectEqualStrings("a/b", (try mime.decode(p.wl_data_offer)).offer.mime_type);
    // No delete_id comes for server ids: forgetting frees the slot at once.
    c.forget(offer);
    try expect(c.interfaceOf(offer) == null);
    // An id outside the other end's range is refused.
    try std.testing.expectError(error.BadMessage, c.adopt(5, &p.wl_output.interface, 1));
    try std.testing.expectError(error.TooManyObjects, c.adopt(wire.server_start + wire.max_server_objects, &p.wl_output.interface, 1));
}

test "a destroyed object's events are dropped until delete_id frees its id" {
    var c: Conn = .{ .fd = -1 };
    c.objects[1] = .{ .interface = &p.wl_display.interface, .version = 1 };
    const output = try c.create(&p.wl_output.interface, 4);
    try p.wl_output.release(&c, output);
    try expect(c.interfaceOf(output) != null);
    // wl_output.done, then wl_display.delete_id(output), then done again (a new object by then).
    const words = [_]u32{ output, (8 << 16) | 2, 1, (12 << 16) | 1, output };
    @memcpy(c.in[0..20], std.mem.sliceAsBytes(&words));
    c.in_end = 20;
    try std.testing.expectError(error.Closed, c.next());
    try expect(c.interfaceOf(output) == null);
    try expectEqual(output, try c.create(&p.wl_output.interface, 4));
}

/// A client Conn with no socket and the display at id 1: messages are put in `in` by hand.
fn bare() Conn {
    var c: Conn = .{ .fd = -1 };
    c.objects[1] = .{ .interface = &p.wl_display.interface, .version = 1 };
    return c;
}

fn put(c: *Conn, words: []const u32) void {
    @memcpy(c.in[c.in_end..][0 .. words.len * 4], std.mem.sliceAsBytes(words));
    c.in_end += words.len * 4;
}

test "nextBuffered hands out only what is buffered, and takes the display's own messages itself" {
    const pair = try sys.socketPair();
    var c = bare();
    c.fd = pair[0];
    defer c.deinit();
    defer sys.close(pair[1]);
    const first = try c.create(&p.wl_callback.interface, 1);
    const second = try c.create(&p.wl_callback.interface, 1);
    // A delete_id the connection takes itself (the id is still live, so it stays), then a done.
    put(&c, &.{ 1, (12 << 16) | 1, first, first, (12 << 16) | 0, 7 });
    // Bytes on the socket that only `next` or `fill` would read.
    const later = [_]u32{ second, (12 << 16) | 0, 8 };
    try @import("os").sys.writeAll(pair[1], std.mem.sliceAsBytes(&later));
    const m = (try c.nextBuffered()) orelse return error.NoMessage;
    try expect(m.id == first);
    try expect(try c.nextBuffered() == null);
    try expect(c.in_end == c.in_start); // the socket wasn't read
    try expect(try c.fill());
    try expect(((try c.nextBuffered()) orelse return error.NoMessage).id == second);
}

test "a whole message whose fd never came fails the connection instead of stalling it" {
    var c = bare();
    const keyboard = try c.create(&p.wl_keyboard.interface, 9);
    // keymap(format 1, fd, size 6): the fd has no bytes, and none arrived with the message.
    put(&c, &.{ keyboard, (16 << 16) | 0, 1, 6 });
    try expect(c.pending());
    try std.testing.expectError(error.BadMessage, c.next());
}

test "a message larger than the protocol allows fails at once, not when the buffer fills" {
    var c = bare();
    const output = try c.create(&p.wl_output.interface, 4);
    put(&c, &.{ output, (4100 << 16) | 2 });
    try std.testing.expectError(error.BadMessage, c.next());
}

test "an opcode the interface doesn't have fails the connection" {
    var c = bare();
    const output = try c.create(&p.wl_output.interface, 4);
    put(&c, &.{ output, (8 << 16) | 9 });
    try std.testing.expectError(error.BadMessage, c.next());
}

test "delete_id of an object we didn't destroy leaves its id taken" {
    var c = bare();
    const output = try c.create(&p.wl_output.interface, 4);
    put(&c, &.{ 1, (12 << 16) | 1, output });
    try std.testing.expectError(error.Closed, c.next());
    try expect(c.interfaceOf(output) == &p.wl_output.interface);
    try expect(try c.create(&p.wl_output.interface, 4) != output);
}

test "a request that fails before it is sent still takes its fd" {
    var c = bare();
    const shm = try c.create(&p.wl_shm.interface, 1);
    // No free ids left, so create_pool fails in `create`, before `send`.
    while (true) _ = c.create(&p.wl_output.interface, 4) catch break;
    const memfd = try memfdWith("pixels");
    try std.testing.expectError(error.TooManyObjects, p.wl_shm.create_pool(&c, shm, memfd, 6));
    try expectEqual(linux.E.BADF, linux.errno(linux.fcntl(@backingInt(memfd), linux.F.GETFD, 0)));
}

test "bind refuses version 0 instead of asking for a protocol error" {
    var c = bare();
    var g: globals.Globals = .{ .registry = try c.create(&p.wl_registry.interface, 1) };
    g.list[0] = .{ .name = 7, .version = 0, .interface_len = @intCast(p.wl_output.name.len) };
    @memcpy(g.list[0].interface_buf[0..p.wl_output.name.len], p.wl_output.name);
    g.count = 1;
    try expectEqual(@as(?u32, null), try g.bind(&c, p.wl_output, 4));
    g.list[0].version = 4;
    try expectEqual(@as(?u32, null), try g.bind(&c, p.wl_output, 0));
}

test "what every app uses and is older than zui works with is named, and never bound" {
    inline for (.{ p.wl_compositor, p.xdg_wm_base, p.wl_seat, p.wl_output, p.wl_data_device_manager }) |I| {
        const least = globals.oldestOf(I);
        try expect(least > 1);
        var c = bare();
        var g: globals.Globals = .{ .registry = try c.create(&p.wl_registry.interface, 1), .count = 2 };
        for (g.list[0..2], [_][]const u8{ p.wl_shm.name, I.name }) |*one, name| {
            one.* = .{ .name = 7, .version = 1, .interface_len = @intCast(name.len) };
            @memcpy(one.interface_buf[0..name.len], name);
        }
        g.list[1].version = least - 1;
        const sent = c.out_len;
        try std.testing.expectError(error.TooOld, g.bind(&c, I, I.version));
        try expectEqual(sent, c.out_len);
        const old, const needs = g.tooOld().?;
        try expectEqualStrings(I.name, old.interface());
        try expectEqual(least - 1, old.version);
        try expectEqual(least, needs);
        g.list[1].version = least;
        try expectEqual(null, g.tooOld());
        try expectEqual(least, c.version((try g.bind(&c, I, I.version)).?));
        // What isn't on the list is bound at any version.
        try expectEqual(1, c.version((try g.bind(&c, p.wl_shm, 1)).?));
    }
}

test "fixed-point numbers clamp instead of overflowing" {
    try expectEqual(@as(f64, @floatFromInt(types.Fixed.max_int)), types.Fixed.fromInt(std.math.maxInt(i32)).toFloat());
    try expectEqual(-@as(f64, @floatFromInt(types.Fixed.max_int)), types.Fixed.fromInt(std.math.minInt(i32)).toFloat());
    try expect(types.Fixed.fromFloat(std.math.inf(f64)).toFloat() > 8_388_607);
    try expectEqual(@as(f64, 0), types.Fixed.fromFloat(std.math.nan(f64)).toFloat());
    try expectEqual(@as(f64, 1.5), types.Fixed.fromFloat(1.5).toFloat());
}

test "a protocol error ends the connection and names the object" {
    var c: Conn = .{ .fd = -1 };
    c.objects[1] = .{ .interface = &p.wl_display.interface, .version = 1 };
    const surface = try c.create(&p.xdg_surface.interface, 6);
    // error(object, code 3, "bad")
    const words = [_]u32{ 1, (24 << 16) | 0, surface, 3, 4, 0x00646162 };
    @memcpy(c.in[0..24], std.mem.sliceAsBytes(&words));
    c.in_end = 24;
    try std.testing.expectError(error.Protocol, c.next());
    try expectEqualStrings("xdg_surface#2: error 3: bad", c.problemText());
}

test "an error too long to keep is cut, not dropped" {
    var c: Conn = .{ .fd = -1 };
    c.objects[1] = .{ .interface = &p.wl_display.interface, .version = 1 };
    const surface = try c.create(&p.xdg_surface.interface, 6);
    var words: [5 + 101]u32 = @splat(0x61616161);
    words[0..5].* = .{ 1, @as(u32, @sizeOf(@TypeOf(words))) << 16, surface, 3, 404 };
    words[words.len - 1] = 0x00616161;
    @memcpy(c.in[0..@sizeOf(@TypeOf(words))], std.mem.sliceAsBytes(&words));
    c.in_end = @sizeOf(@TypeOf(words));
    try std.testing.expectError(error.Protocol, c.next());
    try expect(std.mem.startsWith(u8, c.problemText(), "xdg_surface#2: error 3: aaaa"));
    try expectEqual(@as(usize, 256), c.problemText().len);
}

test "an app that sends after the compositor hung up still learns why" {
    var pair: Pair = undefined;
    try pair.init();
    defer pair.deinit();
    const surface = try pair.client.create(&p.wl_surface.interface, 6);
    // An ordinary event first, half of it read already.
    try pair.server.send(surface, 0, .{@as(u32, 5)});
    try pair.server.send(1, 0, .{ surface, @as(u32, 2), @as([]const u8, "bad size") });
    try pair.server.flush();
    pair.client.in_end = std.os.linux.read(pair.client.fd, &pair.client.in, 6);
    sys.close(pair.server.fd);
    pair.server.fd = -1;
    try p.wl_surface.commit(&pair.client, surface);
    try std.testing.expectError(error.Protocol, pair.client.flush());
    try expectEqualStrings("wl_surface#2: error 2: bad size", pair.client.problemText());
}

test "fds pass over a socketpair, and a message nobody decodes doesn't hand its fd on" {
    var pair: Pair = undefined;
    try pair.init();
    defer pair.deinit();
    const keyboard = try pair.client.create(&p.wl_keyboard.interface, 9);
    // Two keymap events, each with its own fd. The app skips the first one.
    for ([_][]const u8{ "first", "second" }) |text| {
        try pair.server.send(keyboard, 0, .{ @as(u32, 1), try memfdWith(text), @as(u32, @intCast(text.len)) });
        try pair.server.flush();
    }
    const skipped = try nextWaiting(&pair.client);
    try expectEqual(@as(u16, 0), skipped.opcode);
    const second = try nextWaiting(&pair.client);
    const keymap = (try second.decode(p.wl_keyboard)).keymap;
    try expectFdHolds(keymap.fd, "second");
    try expectEqual(@as(u32, 6), keymap.size);
    // A second decode can't take a later message's fd.
    try std.testing.expectError(error.BadMessage, second.decode(p.wl_keyboard));
    try expectEqual(@as(usize, 0), pair.client.in_fd_len);

    // And the other way: wl_shm.create_pool carries its memfd to the server.
    const shm = try pair.client.create(&p.wl_shm.interface, 1);
    try pair.server.adopt(shm, &p.wl_shm.interface, 1);
    const pool = try p.wl_shm.create_pool(&pair.client, shm, try memfdWith("pixels"), 6);
    try pair.client.flush();
    const request = try nextWaiting(&pair.server);
    var buf: [3]types.Arg = undefined;
    const args = try request.args(&buf);
    try expectEqual(pool, args[0].new_id);
    try expectFdHolds(args[1].fd, "pixels");
    try expect(pair.server.interfaceOf(pool) == &p.wl_shm_pool.interface);
}

/// Hands registry events to `Globals`, answers pings, and counts the rest.
const Handler = struct {
    conn: *Conn,
    globals: *globals.Globals,
    pings: u32 = 0,
    other: u32 = 0,

    pub const HandleError = wire.Error;

    pub fn handle(h: *Handler, m: wire.Message) wire.Error!void {
        if (try h.globals.handle(m)) return;
        if (try m.as(p.xdg_wm_base)) |event| {
            try p.xdg_wm_base.pong(h.conn, m.id, event.ping.serial);
            h.pings += 1;
            return;
        }
        h.other += 1;
    }
};

test "against the fake compositor: roundtrip, registry, binding, ping and pong" {
    var server: fake.Fake = .{};
    var c = try server.start();
    var g: globals.Globals = .{};
    var h: Handler = .{ .conn = &c, .globals = &g };
    {
        defer c.deinit();
        try g.listen(&c);
        try c.roundtrip(&h);
        try expectEqual(fake.desktop.len, g.count);
        try expectEqual(@as(u32, 6), g.find(p.xdg_wm_base).?.version);
        try expect(g.find(p.zwlr_layer_shell_v1) == null);

        const compositor = (try g.bind(&c, p.wl_compositor, 4)).?;
        try expectEqual(@as(u32, 4), c.version(compositor));
        const wm = (try g.bind(&c, p.xdg_wm_base, 99)).?;
        try expectEqual(@as(u32, 6), c.version(wm));
        try expect((try g.bind(&c, p.zwlr_layer_shell_v1, 4)) == null);
        _ = try p.wl_compositor.create_surface(&c, compositor);
        // The ping comes in this roundtrip; the pong goes out with the next one.
        try c.roundtrip(&h);
        try expectEqual(@as(u32, 1), h.pings);
        try p.xdg_wm_base.destroy(&c, wm);
        try c.roundtrip(&h);
        // delete_id came back for the destroyed object and both callbacks: every id is free.
        try expect(c.interfaceOf(wm) == null);
        try expectEqual(@as(u32, 0), h.other);
    }
    try server.join();
    try expectEqual(@as(usize, 2), server.bound_count);
    try expect(server.boundOf(p.xdg_wm_base).?.version == 6);
    try expectEqual(@as(u32, 1), server.pongs);
    try expectEqual(@as(u32, 3), server.syncs);
}

/// The server end of a socketpair that sends `wl_registry.global` without end and never
/// answers a sync, until told to stop.
const Flood = struct {
    server: *Conn,
    registry: u32,
    stop: std.atomic.Value(bool) = .init(false),
    sent: u64 = 0,

    fn run(f: *Flood) void {
        while (!f.stop.load(.acquire)) {
            f.server.send(f.registry, 0, .{ .name = @as(u32, 7), .interface = @as([]const u8, "wl_output"), .version = @as(u32, 4) }) catch {}; // global
            f.server.flush() catch |err| switch (err) {
                error.WouldBlock => {
                    var fds = [_]linux.pollfd{.{ .fd = f.server.fd, .events = linux.POLL.OUT, .revents = 0 }};
                    sys.poll(&fds, 10 * std.time.ns_per_ms) catch {};
                },
                else => return,
            };
            f.sent += 1;
        }
    }
};

const Counting = struct {
    pub const HandleError = error{};
    seen: u64 = 0,
    pub fn handle(h: *Counting, _: wire.Message) HandleError!void {
        h.seen += 1;
    }
};

test "a roundtrip runs out of time even while the server never stops sending" {
    var pair: Pair = undefined;
    try pair.init();
    defer pair.deinit();
    const registry = try p.wl_display.get_registry(&pair.client, 1);
    try pair.server.adopt(registry, &p.wl_registry.interface, 1);
    var flood: Flood = .{ .server = &pair.server, .registry = registry };
    const thread = try std.Thread.spawn(.{ .stack_size = 512 * 1024 }, Flood.run, .{&flood});
    defer thread.join();
    defer flood.stop.store(true, .release);
    // zui review 2026-12-11, ZUI-16: the deadline was only read once the socket ran dry.
    pair.client.roundtrip_limit_ns = 100 * std.time.ns_per_ms;
    var h: Counting = .{};
    const began = sys.monoNs();
    try std.testing.expectError(error.Timeout, pair.client.roundtrip(&h));
    const took = sys.monoNs() - began;
    try expect(h.seen > 1000);
    try expect(took < 2 * std.time.ns_per_s);
    // The sync's id is forgotten: a late answer would be dropped, and delete_id frees it.
    const sync_id = registry + 1;
    try expect(pair.client.objects[sync_id].gone);
}

/// A handler that fails on the first message.
const Failing = struct {
    pub const HandleError = error{Broken};
    pub fn handle(_: *Failing, _: wire.Message) HandleError!void {
        return error.Broken;
    }
};

test "a roundtrip that ends early forgets its sync" {
    var pair: Pair = undefined;
    try pair.init();
    defer pair.deinit();
    const registry = try p.wl_display.get_registry(&pair.client, 1);
    try pair.server.adopt(registry, &p.wl_registry.interface, 1);
    try pair.server.send(registry, 0, .{ .name = @as(u32, 7), .interface = @as([]const u8, "wl_output"), .version = @as(u32, 4) }); // global
    try pair.server.flush();
    var h: Failing = .{};
    try std.testing.expectError(error.Broken, pair.client.roundtrip(&h));
    // zui review 2026-12-24, OW-7: it stayed in use for as long as the connection lived.
    try expect(pair.client.objects[registry + 1].gone);
    // A limit of "for ever" is no overflow.
    pair.client.roundtrip_limit_ns = std.math.maxInt(u64);
    try pair.server.send(registry, 0, .{ .name = @as(u32, 8), .interface = @as([]const u8, "wl_output"), .version = @as(u32, 4) });
    try pair.server.flush();
    try std.testing.expectError(error.Broken, pair.client.roundtrip(&h));
}

test "an id in use can't be given to a second object" {
    var pair: Pair = undefined;
    try pair.init();
    defer pair.deinit();
    const c = &pair.client;
    const offer = wire.server_start;
    try c.adopt(offer, &p.wl_data_offer.interface, 3);
    // As libwayland does (zui review 2026-12-24, OW-6).
    try std.testing.expectError(error.BadMessage, c.adopt(offer, &p.wl_output.interface, 1));
    try expect(c.interfaceOf(offer) == &p.wl_data_offer.interface);
    c.forget(offer);
    try c.adopt(offer, &p.wl_output.interface, 1);
    // A server's: the client uses an id again once it was told of the delete.
    try pair.server.adopt(9, &p.wl_callback.interface, 1);
    try std.testing.expectError(error.BadMessage, pair.server.adopt(9, &p.wl_callback.interface, 1));
    pair.server.forget(9);
    try pair.server.adopt(9, &p.wl_callback.interface, 1);
}

test "events left in the buffer after a roundtrip come out before the next update" {
    const Trail = struct {
        fn afterSync(f: *fake.Fake) anyerror!void {
            // Right behind the done, in the same write: like a layer surface's first configure.
            const wm = f.boundOf(p.xdg_wm_base) orelse return;
            try f.ping(wm.id);
        }
    };
    var server: fake.Fake = .{ .after_sync = Trail.afterSync };
    var c = try server.start();
    var g: globals.Globals = .{};
    var h: Handler = .{ .conn = &c, .globals = &g };
    {
        defer c.deinit();
        try g.listen(&c);
        try c.roundtrip(&h);
        _ = (try g.bind(&c, p.xdg_wm_base, 6)).?;
        try c.roundtrip(&h);
        // That roundtrip saw the bind's own ping; the trailing one is still buffered.
        try expectEqual(@as(u32, 1), h.pings);
        // The socket has nothing to read, so a loop that dispatches only when the fd is
        // readable would never see it (lesson 2026-12-08)...
        var fds = [_]linux.pollfd{.{ .fd = c.fd, .events = linux.POLL.IN, .revents = 0 }};
        try sys.poll(&fds, 0);
        try expectEqual(@as(i16, 0), fds[0].revents);
        // ...but `pending` says not to sleep, `wait` returns at once, and `dispatch` finds it.
        try expect(c.pending());
        // snippet: loop
        try c.wait(null); // flushes; returns at once while a message is buffered
        try c.dispatch(&h); // everything buffered or on the socket, without waiting
        // end-snippet
        try expectEqual(@as(u32, 2), h.pings);
        try c.roundtrip(&h);
    }
    try server.join();
    try expectEqual(@as(u32, 2), server.pongs);
    try expectEqual(@as(u32, 0), server.bad_pongs);
}

test "open finds the compositor from the environment" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    // A relative runtime dir keeps the socket path short and out of /run/user.
    var dir_buf: [64]u8 = undefined;
    const dir = try std.mem.print(&dir_buf, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    const listener: sys.fd_t = @intCast(try sys.check(linux.socket(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.CLOEXEC, 0)));
    defer sys.close(listener);
    const addr = try sys.unixAddress(dir, "wl-test");
    const bound = linux.bind(listener, @ptrCast(&addr), @sizeOf(linux.sockaddr.un));
    // Android's SELinux refuses socket files to the adb shell, where these tests also run
    // (scripts/android-tests.sh; logcat shows the avc denial).
    if (@import("builtin").target.abi.isAndroid() and linux.errno(bound) == .ACCES) return error.SkipZigTest;
    _ = try sys.check(bound);
    _ = try sys.check(linux.listen(listener, 4));

    // WAYLAND_SOCKET first: it is good for one connection per process.
    const pair = try sys.socketPair();
    defer sys.close(pair[1]);
    var fd_text: [32:0]u8 = undefined;
    const socket_var = try std.mem.printSentinel(&fd_text, "WAYLAND_SOCKET={d}", .{pair[0]}, 0);
    var inherited = try Conn.open(environ(&.{socket_var.ptr}));
    try expectEqual(pair[0], inherited.fd);
    inherited.deinit();

    var runtime_buf: [96:0]u8 = undefined;
    const runtime = try std.mem.printSentinel(&runtime_buf, "XDG_RUNTIME_DIR={s}", .{dir}, 0);
    var by_name = try Conn.open(environ(&.{ runtime.ptr, "WAYLAND_DISPLAY=wl-test" }));
    by_name.deinit();

    try std.testing.expectError(error.NoDisplay, Conn.open(environ(&.{"WAYLAND_DISPLAY=wl-test"})));
    try std.testing.expectError(error.NoDisplay, Conn.open(environ(&.{ runtime.ptr, "WAYLAND_DISPLAY=nothing-here" })));
}

/// An environment of just these variables.
fn environ(block: [:null]const ?[*:0]const u8) @import("os").Environ {
    return .{ .block = block };
}

test "a Conn is about 33 KB, all inline (docs/concepts/protocols.md)" {
    try expect(@sizeOf(Conn) > 32 * 1024 and @sizeOf(Conn) < 34 * 1024);
}

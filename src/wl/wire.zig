//! A small Wayland client: the wire format over a Unix socket, with no libwayland.
//!
//! Requests are typed functions generated from the protocol XML (tools/scanner.zig), which call
//! `Conn.send`. Events come out of `Conn.next` one at a time and are decoded by the caller with
//! `Message.decode(p.some_interface)` or `Message.as`, so handling an event is an ordinary `switch`.
//!
//! Every object has a descriptor (`Interface`), not a closed enum, so an app's own protocols,
//! generated in a separate run, share this connection with zui's.
//!
//! The same code is the server end of zui's fake compositor (`Side.server`): there it reads
//! requests and sends events.
//!
//! Reading never waits, and always returns what is already buffered first. A roundtrip returns at
//! its own `wl_callback.done` and can leave later events (a surface's first `configure`) in the
//! read buffer with nothing left on the socket; so call `next` until it returns null before every
//! update, not only when the fd is readable (lesson 2026-12-08).

const std = @import("std");
const sys = @import("sys.zig");
const os = @import("os");
const types = @import("types.zig");
const protocol = @import("protocol");

/// ThreadSanitizer's key for every Wayland socket (`sys.order`). One key for all of them: the two
/// ends of a socket are two `Conn`s, and only the fake compositor's tests have both in one process.
var wire_order: u8 = 0;
const linux = std.os.linux;

const Interface = types.Interface;
const Fixed = types.Fixed;
const Fd = types.Fd;
const Array = types.Array;
const Arg = types.Arg;
const Side = types.Side;

/// Client ids run from 1 (the display) to this, minus one.
pub const max_objects = 512;
/// Objects the server creates (a new_id in an event) get ids from here up (wayland.xml).
pub const server_start: u32 = 0xff000000;
/// Server-created objects alive at once.
pub const max_server_objects = 512;
/// The protocol's own cap on file descriptors in one message batch.
const max_fds = 28;
/// The longest message the protocol allows.
pub const max_message = 4096;

/// Everything the wire client can fail with.
pub const Error = sys.Error || error{
    /// The other end hung up, or the socket failed.
    Closed,
    /// The compositor sent a protocol error: `Conn.problemText` says which.
    Protocol,
    /// Every object id is in use.
    TooManyObjects,
    /// The desktop offers something every app uses in a version from before zui's time: `Globals.tooOld` says what.
    TooOld,
    /// A message that doesn't fit its signature, or one too long to send.
    BadMessage,
    /// The compositor didn't answer in time.
    Timeout,
    /// No compositor to connect to.
    NoDisplay,
    /// The socket path is too long for a Unix address.
    NameTooLong,
    /// A request newer than the object's version (its `since`).
    Unsupported,
};

/// One event (or, on a server, one request) as it came off the wire.
///
/// Valid until the next call to `Conn.next`: decode it before that. Decode it once; the fds it
/// carries go to the first decode.
pub const Message = struct {
    /// The object it was sent to.
    id: u32,
    /// That object's interface.
    interface: *const Interface,
    /// Its index in the interface's events (requests, on a server).
    opcode: u16,
    /// The arguments as raw bytes, after the 8-byte header.
    body: []align(4) const u8,
    /// The connection it came from.
    conn: *Conn,

    /// True when the object is of interface `I` (a generated struct, such as `p.wl_registry`).
    pub fn is(m: Message, comptime I: type) bool {
        return m.interface == &I.interface;
    }

    /// The event as `I.Event`, or null when the object isn't an `I`.
    pub fn as(m: Message, comptime I: type) Error!?I.Event {
        if (!m.is(I)) return null;
        return try m.decode(I);
    }

    /// The event as `I.Event`. Strings and arrays point into the receive buffer. A null string
    /// comes out empty.
    pub fn decode(m: Message, comptime I: type) Error!I.Event {
        if (!m.is(I)) return error.BadMessage;
        const fields = @typeInfo(I.Event).@"union";
        inline for (fields.field_names, fields.field_types, 0..) |field_name, Field, opcode| {
            if (opcode == m.opcode) {
                var reader: Reader = .{ .body = m.body, .conn = m.conn };
                // Fds already taken by a decode that then fails would leak: close them.
                errdefer for (reader.taken[0..reader.taken_len]) |fd| sys.close(fd);
                const value = try reader.args(Field);
                if (reader.at != m.body.len) return error.BadMessage;
                return @unionInit(I.Event, field_name, value);
            }
        }
        return error.BadMessage;
    }

    /// The message's descriptor entry, or null for an opcode the interface doesn't have.
    pub fn info(m: Message) ?*const Interface.Message {
        const list = m.interface.incoming(m.conn.side);
        return if (m.opcode < list.len) &list[m.opcode] else null;
    }

    /// Decodes by the signature alone, into `buf` (no generated types needed: the fake
    /// compositor reads requests this way). Fds go to the caller.
    pub fn args(m: Message, buf: []Arg) Error![]Arg {
        const message = m.info() orelse return error.BadMessage;
        var walk = message.walk(m.body);
        var n: usize = 0;
        // Fds already taken by a decode that then fails would leak: close them.
        errdefer for (buf[0..n]) |a| if (a == .fd) sys.close(@backingInt(a.fd));
        while (try walk.next()) |item| : (n += 1) {
            if (n == buf.len) return error.BadMessage;
            buf[n] = if (item.kind == .fd) .{ .fd = try m.conn.takeFd() } else item.value;
        }
        if (!walk.done()) return error.BadMessage;
        return buf[0..n];
    }

    /// Like WAYLAND_DEBUG: `wl_registry#2.global(7, "wl_output", 4)`. Takes no fds.
    pub fn format(m: Message, w: *std.Io.Writer) std.Io.Writer.Error!void {
        try w.print("{s}#{d}.", .{ m.interface.name, m.id });
        const message = m.info() orelse return w.print("{d}(?)", .{m.opcode});
        try w.print("{s}(", .{message.name});
        var walk = message.walk(m.body);
        var first = true;
        while (walk.next() catch return w.writeAll("<bad>)")) |item| {
            if (!first) try w.writeAll(", ");
            first = false;
            switch (item.value) {
                .int => |v| try w.print("{d}", .{v}),
                .uint => |v| try w.print("{d}", .{v}),
                .fixed => |v| try w.print("{d}", .{v.toFloat()}),
                .string => |v| if (v) |text| try w.print("\"{s}\"", .{text}) else try w.writeAll("nil"),
                .object => |v| try w.print("#{d}", .{v}),
                .new_id => |v| try w.print("new #{d}", .{v}),
                .array => |v| try w.print("array[{d}]", .{v.len}),
                .fd => try w.writeAll("fd"),
            }
        }
        try w.writeByte(')');
    }
};

const Reader = struct {
    body: []align(4) const u8,
    at: usize = 0,
    conn: *Conn,
    taken: [max_fds]sys.fd_t = undefined,
    taken_len: usize = 0,

    fn word(r: *Reader) Error!u32 {
        if (r.body.len - r.at < 4) return error.BadMessage;
        const value = std.mem.readInt(u32, r.body[r.at..][0..4], .little);
        r.at += 4;
        return value;
    }

    fn bytes(r: *Reader) Error![]const u8 {
        const len = try r.word();
        // Checked before any arithmetic, so a hostile length can't overflow.
        if (len > r.body.len - r.at) return error.BadMessage;
        const padded = (@as(usize, len) + 3) & ~@as(usize, 3);
        if (padded > r.body.len - r.at) return error.BadMessage;
        const out = r.body[r.at..][0..len];
        r.at += padded;
        return out;
    }

    fn args(r: *Reader, comptime T: type) Error!T {
        var value: T = undefined;
        const info = @typeInfo(T).@"struct";
        inline for (info.field_names, info.field_types) |field_name, Field| {
            @field(value, field_name) = switch (Field) {
                u32 => try r.word(),
                i32 => @bitCast(try r.word()),
                Fixed => @fromBackingInt(@as(i32, @bitCast(try r.word()))),
                // A string's length counts its NUL; a null string has length 0.
                []const u8 => blk: {
                    const raw = try r.bytes();
                    if (raw.len == 0) break :blk raw;
                    if (raw[raw.len - 1] != 0) return error.BadMessage;
                    break :blk raw[0 .. raw.len - 1];
                },
                Array => .{ .bytes = try r.bytes() },
                Fd => blk: {
                    const fd = try r.conn.takeFd();
                    r.taken[r.taken_len] = @backingInt(fd);
                    r.taken_len += 1;
                    break :blk fd;
                },
                else => @compileError("no wire type for " ++ @typeName(Field)),
            };
        }
        return value;
    }
};

const Slot = struct {
    /// Null: the id is free.
    interface: ?*const Interface = null,
    version: u32 = 0,
    /// Destroyed: its events until the server's delete_id are dropped.
    gone: bool = false,
};

/// `WAYLAND_SOCKET` is good for one connection per process: the first `Conn.open` claims it.
/// Atomic, so two threads opening at once can't both take it (zui review 2026-12-11, ZUI-05).
var socket_taken: std.atomic.Value(bool) = .init(false);

/// One Wayland connection: object ids, the send and receive buffers, and the fds in flight.
/// About 33 KB, all inline: no allocations. Don't move it while a `Message` from it is alive.
pub const Conn = struct {
    /// The socket. Put it in your own `poll` with `pollEvents()`.
    fd: sys.fd_t,
    /// Which end this is.
    side: Side = .client,
    out: [max_message * 2]u8 align(4) = undefined,
    out_len: usize = 0,
    out_fds: [max_fds]sys.fd_t = undefined,
    out_fd_len: usize = 0,
    in: [max_message * 2]u8 align(4) = undefined,
    in_start: usize = 0,
    in_end: usize = 0,
    in_fds: [max_fds * 2]sys.fd_t = undefined,
    in_fd_len: usize = 0,
    /// Fds of the message `next` returned last that no decode has taken yet. The next call to
    /// `next` closes them, so a message nobody decodes can't hand its fds to a later one.
    unclaimed: usize = 0,
    objects: [max_objects]Slot = @splat(.{}),
    server_objects: [max_server_objects]Slot = @splat(.{}),
    /// The protocol error the server sent last, for the log.
    problem: [256]u8 = undefined,
    problem_len: usize = 0,
    /// How long `roundtrip` waits for its answer before `error.Timeout`.
    roundtrip_limit_ns: u64 = 5 * std.time.ns_per_s,

    /// Connects to the compositor named by the environment, as libwayland does:
    /// `WAYLAND_SOCKET` (an inherited fd, once per process), else `WAYLAND_DISPLAY` (a name in
    /// `XDG_RUNTIME_DIR`, or an absolute path), else "wayland-0". Takes the environment as every
    /// zui call does (`os.Environ.of(init.environ)` in `main`).
    pub fn open(environ: os.Environ) Error!Conn {
        // An inherited socket is good for one connection: a reconnect must not adopt whatever
        // descriptor has that number by then. Don't pass the variable on to children.
        const first = !socket_taken.swap(true, .acq_rel);
        const inherited = if (first) environ.get("WAYLAND_SOCKET") else null;
        if (inherited) |text| {
            const fd = std.fmt.parseInt(i32, text, 10) catch return error.NoDisplay;
            _ = sys.check(linux.fcntl(fd, linux.F.SETFD, linux.FD_CLOEXEC)) catch return error.NoDisplay;
            return fromFd(fd, .client);
        }
        const name = environ.get("WAYLAND_DISPLAY") orelse "wayland-0";
        const absolute = name.len > 0 and name[0] == '/';
        const dir = if (absolute) null else environ.get("XDG_RUNTIME_DIR") orelse return error.NoDisplay;
        const addr = try sys.unixAddress(dir, name);
        const fd: sys.fd_t = @intCast(try sys.check(linux.socket(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.CLOEXEC, 0)));
        // Closed here only on this failure: `fromFd` takes the fd and closes it on its own
        // errors, and an `errdefer` over it closed it twice, perhaps another thread's new fd by
        // then (zui review 2026-12-09).
        _ = sys.check(linux.connect(fd, &addr, @sizeOf(linux.sockaddr.un))) catch {
            sys.close(fd);
            return error.NoDisplay;
        };
        return fromFd(fd, .client);
    }

    /// A connection over a socket you already have (a socketpair in tests). Takes the fd.
    pub fn fromFd(fd: sys.fd_t, side: Side) Error!Conn {
        errdefer sys.close(fd);
        try sys.setNonblocking(fd, true);
        var c: Conn = .{ .fd = fd, .side = side };
        c.objects[1] = .{ .interface = &protocol.wl_display.interface, .version = 1 };
        return c;
    }

    /// Closes the socket and any fds still held.
    pub fn deinit(self: *Conn) void {
        for (self.in_fds[0..self.in_fd_len]) |fd| sys.close(fd);
        self.in_fd_len = 0;
        self.unclaimed = 0;
        // Descriptors queued but never sent are still ours.
        for (self.out_fds[0..self.out_fd_len]) |fd| sys.close(fd);
        self.out_fd_len = 0;
        self.out_len = 0;
        if (self.fd >= 0) sys.close(self.fd);
        self.fd = -1;
    }

    /// A new object id for `interface`, at `version`: a client id on a client, a server id on a
    /// server. Generated request functions call this; an app rarely needs to.
    pub fn create(self: *Conn, interface: *const Interface, object_version: u32) Error!u32 {
        if (self.side == .server) {
            for (&self.server_objects, 0..) |*slot, i| if (slot.interface == null) {
                slot.* = .{ .interface = interface, .version = object_version };
                return server_start + @as(u32, @intCast(i));
            };
            return error.TooManyObjects;
        }
        for (self.objects[2..], 2..) |*slot, id| if (slot.interface == null) {
            slot.* = .{ .interface = interface, .version = object_version };
            return @intCast(id);
        };
        return error.TooManyObjects;
    }

    /// Takes on an object the other end created. A new_id the protocol gives a type is taken on
    /// by `next` already; this is for the rest, and for a server's bind.
    pub fn adopt(self: *Conn, id: u32, interface: *const Interface, object_version: u32) Error!void {
        const slot = self.slotPtr(id) orelse return error.TooManyObjects;
        // The other end creates ids in its own range only.
        if ((self.side == .client) != (id >= server_start)) return error.BadMessage;
        // One in use can't be given away, as in libwayland. On a server the client has ids again
        // that were deleted.
        if (slot.interface != null and !slot.gone) return error.BadMessage;
        slot.* = .{ .interface = interface, .version = object_version };
    }

    /// We destroyed it. A client id waits for the server's delete_id, dropping its events till
    /// then; a server-created id is free at once (no delete_id comes for those).
    pub fn forget(self: *Conn, id: u32) void {
        const slot = self.slotPtr(id) orelse return;
        if (id >= server_start) slot.* = .{} else slot.gone = true;
    }

    /// Frees an id now, as if it was never used (a request that failed to go out).
    pub fn release(self: *Conn, id: u32) void {
        if (self.slotPtr(id)) |slot| slot.* = .{};
    }

    /// The object's interface, or null for an id not in use.
    pub fn interfaceOf(self: *const Conn, id: u32) ?*const Interface {
        return self.slotOf(id).interface;
    }

    /// The object's version (0 for an id not in use). New objects get their parent's version,
    /// as in libwayland; bound globals get the version they were bound at.
    pub fn version(self: *const Conn, id: u32) u32 {
        return self.slotOf(id).version;
    }

    /// `error.Unsupported` unless the object is at least version `since`. Generated request
    /// functions call this, so a too-new request fails here and not as a protocol error.
    pub fn need(self: *const Conn, id: u32, since: u32) Error!void {
        if (self.version(id) < since) return error.Unsupported;
    }

    fn slotPtr(self: *Conn, id: u32) ?*Slot {
        if (id > 0 and id < max_objects) return &self.objects[id];
        if (id >= server_start and id - server_start < max_server_objects) return &self.server_objects[id - server_start];
        return null;
    }

    fn slotOf(self: *const Conn, id: u32) Slot {
        if (id > 0 and id < max_objects) return self.objects[id];
        if (id >= server_start and id - server_start < max_server_objects) return self.server_objects[id - server_start];
        return .{};
    }

    /// Queues a message: a request on a client, an event on a server. Generated functions call
    /// this. `message_args` is a tuple or a struct (an `Event` payload), its fields in wire
    /// order. Flushes first if the buffer is full, waiting up to two seconds for room.
    pub fn send(self: *Conn, id: u32, opcode: u16, message_args: anytype) Error!void {
        const names = @typeInfo(@TypeOf(message_args)).@"struct".field_names;
        var size: usize = 8;
        var fds: usize = 0;
        inline for (names) |n| {
            size += argSize(@field(message_args, n));
            if (@TypeOf(@field(message_args, n)) == Fd) fds += 1;
        }
        if (size > max_message) {
            closeFds(message_args);
            return error.BadMessage;
        }
        if (self.out_len + size > self.out.len or self.out_fd_len + fds > self.out_fds.len) {
            self.flushBlocking() catch |err| {
                // The message never went out, so the descriptors it carried would leak.
                closeFds(message_args);
                return err;
            };
        }

        self.put(id);
        self.put(@as(u32, @intCast(size)) << 16 | opcode);
        inline for (names) |n| {
            const arg = @field(message_args, n);
            switch (@TypeOf(arg)) {
                u32 => self.put(arg),
                i32 => self.put(@bitCast(arg)),
                Fixed => self.put(@bitCast(@backingInt(arg))),
                []const u8 => self.putBytes(untilNul(arg), true),
                ?[]const u8 => if (arg) |text| self.putBytes(untilNul(text), true) else self.put(0),
                Array => self.putBytes(arg.bytes, false),
                Fd => {
                    self.out_fds[self.out_fd_len] = @backingInt(arg);
                    self.out_fd_len += 1;
                },
                else => @compileError("no wire type for " ++ @typeName(@TypeOf(arg))),
            }
        }
    }

    /// Closes the fds among `message_args`. A request owns the fds it is given on every path:
    /// `send` closes them when the message can't go out, and generated request functions call
    /// this when they fail before `send` (an old object, no free id), so a caller never closes
    /// them after an error (zui review, 2026-12-09).
    pub fn closeFds(message_args: anytype) void {
        inline for (@typeInfo(@TypeOf(message_args)).@"struct".field_names) |n| {
            if (@TypeOf(@field(message_args, n)) == Fd) sys.close(@backingInt(@field(message_args, n)));
        }
    }

    /// What of `text` goes out: a string on the wire ends at its first NUL, and the compositor ends the
    /// connection of whoever sends more. A window's title may come from anywhere, a song's tag say.
    fn untilNul(text: []const u8) []const u8 {
        return text[0 .. std.mem.findScalar(u8, text, 0) orelse text.len];
    }

    fn argSize(arg: anytype) usize {
        return switch (@TypeOf(arg)) {
            u32, i32, Fixed => 4,
            []const u8 => 4 + ((untilNul(arg).len + 1 + 3) & ~@as(usize, 3)),
            ?[]const u8 => if (arg) |text| 4 + ((untilNul(text).len + 1 + 3) & ~@as(usize, 3)) else 4,
            Array => 4 + ((arg.bytes.len + 3) & ~@as(usize, 3)),
            Fd => 0,
            else => @compileError("no wire type for " ++ @typeName(@TypeOf(arg))),
        };
    }

    fn put(self: *Conn, value: u32) void {
        std.mem.writeInt(u32, self.out[self.out_len..][0..4], value, .little);
        self.out_len += 4;
    }

    fn putBytes(self: *Conn, bytes: []const u8, nul: bool) void {
        const len = bytes.len + @intFromBool(nul);
        self.put(@intCast(len));
        @memcpy(self.out[self.out_len..][0..bytes.len], bytes);
        const padded = (len + 3) & ~@as(usize, 3);
        @memset(self.out[self.out_len + bytes.len ..][0 .. padded - bytes.len], 0);
        self.out_len += padded;
    }

    /// Sends what is queued. `error.WouldBlock` means the socket is full: poll for POLLOUT
    /// (`pollEvents` asks for it) and call again.
    pub fn flush(self: *Conn) Error!void {
        while (self.out_len > 0) {
            var iov = [_]std.posix.iovec_const{.{ .base = &self.out, .len = self.out_len }};
            var control: [cmsgSpace(max_fds * @sizeOf(sys.fd_t))]u8 align(@alignOf(linux.cmsghdr)) = undefined;
            var msg: linux.msghdr_const = .{ .name = null, .namelen = 0, .iov = &iov, .iovlen = 1, .control = null, .controllen = 0, .flags = 0 };
            if (self.out_fd_len > 0) {
                const data_len = self.out_fd_len * @sizeOf(sys.fd_t);
                const header: linux.cmsghdr = .{ .len = cmsgLen(data_len), .level = linux.SOL.SOCKET, .type = linux.SCM.RIGHTS };
                @memcpy(control[0..@sizeOf(linux.cmsghdr)], std.mem.asBytes(&header));
                @memcpy(control[@sizeOf(linux.cmsghdr)..][0..data_len], std.mem.sliceAsBytes(self.out_fds[0..self.out_fd_len]));
                msg.control = &control;
                msg.controllen = cmsgSpace(data_len);
            }
            sys.order.released(&wire_order);
            const sent = sys.check(linux.sendmsg(self.fd, &msg, linux.MSG.NOSIGNAL | linux.MSG.DONTWAIT)) catch |err| switch (err) {
                error.Interrupted => continue,
                error.WouldBlock => return error.WouldBlock,
                else => return self.lastWords(),
            };
            // The descriptors went with the first byte; ours can close now.
            for (self.out_fds[0..self.out_fd_len]) |fd| sys.close(fd);
            self.out_fd_len = 0;
            @memmove(self.out[0 .. self.out_len - sent], self.out[sent..self.out_len]);
            self.out_len -= sent;
        }
    }

    /// The compositor has hung up while we were sending. If it said why, that lies unread in the socket:
    /// `error.Protocol` then, with `problemText`. Read into a buffer of its own, since a handler may still
    /// hold a message that points into `in`.
    fn lastWords(self: *Conn) Error {
        var buf: [16 * 1024]u8 align(4) = undefined;
        const unread = self.in[self.in_start..self.in_end];
        if (unread.len > buf.len) return error.Closed;
        @memcpy(buf[0..unread.len], unread);
        var end = unread.len;
        while (true) {
            var at: usize = 0;
            while (end - at >= 8) {
                const id = std.mem.readInt(u32, buf[at..][0..4], .little);
                const word = std.mem.readInt(u32, buf[at + 4 ..][0..4], .little);
                const size = word >> 16;
                if (size < 8 or size % 4 != 0) return error.Closed;
                if (end - at < size) break;
                // wl_display is object 1, and its error event 0.
                if (id == 1 and word & 0xffff == 0) {
                    const e = readError(buf[at + 8 .. at + size]) orelse return error.Closed;
                    self.keepProblem(e[0], e[1], e[2]);
                    return error.Protocol;
                }
                at += size;
            }
            @memmove(buf[0 .. end - at], buf[at..end]);
            end -= at;
            // Files that come along are closed by the kernel, as none are asked for.
            const got = sys.check(linux.recvfrom(self.fd, buf[end..].ptr, buf.len - end, linux.MSG.DONTWAIT, null, null)) catch |err| switch (err) {
                error.Interrupted => continue,
                else => return error.Closed,
            };
            if (got == 0) return error.Closed;
            end += got;
        }
    }

    /// Flushes, waiting up to two seconds for room.
    pub fn flushBlocking(self: *Conn) Error!void {
        const deadline = sys.monoNs() + 2 * std.time.ns_per_s;
        while (true) {
            self.flush() catch |err| switch (err) {
                error.WouldBlock => {
                    const now = sys.monoNs();
                    if (now >= deadline) return error.Timeout;
                    var fds = [_]linux.pollfd{.{ .fd = self.fd, .events = linux.POLL.OUT, .revents = 0 }};
                    try sys.poll(&fds, deadline - now);
                    continue;
                },
                else => return err,
            };
            return;
        }
    }

    /// Reads what the other end sent, without waiting. False if nothing was there. `next` calls
    /// this itself; call it directly only to measure or test.
    pub fn fill(self: *Conn) Error!bool {
        // Keep the unread part of a message at the front.
        if (self.in_start > 0) {
            @memmove(self.in[0 .. self.in_end - self.in_start], self.in[self.in_start..self.in_end]);
            self.in_end -= self.in_start;
            self.in_start = 0;
        }
        if (self.in_end == self.in.len) return error.BadMessage;
        var iov = [_]std.posix.iovec{.{ .base = self.in[self.in_end..].ptr, .len = self.in.len - self.in_end }};
        var control: [cmsgSpace(max_fds * @sizeOf(sys.fd_t))]u8 align(@alignOf(linux.cmsghdr)) = undefined;
        var msg: linux.msghdr = .{ .name = null, .namelen = 0, .iov = &iov, .iovlen = 1, .control = &control, .controllen = control.len, .flags = 0 };
        const got = while (true) {
            break sys.check(linux.recvmsg(self.fd, &msg, linux.MSG.DONTWAIT | linux.MSG.CMSG_CLOEXEC)) catch |err| switch (err) {
                error.Interrupted => continue,
                error.WouldBlock => return false,
                else => return error.Closed,
            };
        };
        if (got == 0) return error.Closed;
        sys.order.acquired(&wire_order);
        self.in_end += got;
        // Any descriptors that came along, in order. Descriptors lost on the way (more than the
        // control buffer holds, or more than `in_fds` keeps) would leave a message waiting for an
        // fd forever, so the connection fails instead, as libwayland's does (zui review, 2026-12-09).
        var lost = msg.flags & linux.MSG.CTRUNC != 0;
        var at: usize = 0;
        while (msg.controllen - at >= @sizeOf(linux.cmsghdr)) {
            const header = std.mem.bytesToValue(linux.cmsghdr, control[at..][0..@sizeOf(linux.cmsghdr)]);
            if (header.len < @sizeOf(linux.cmsghdr) or header.len > msg.controllen - at) break;
            if (header.level == linux.SOL.SOCKET and header.type == linux.SCM.RIGHTS) {
                const count = (header.len - @sizeOf(linux.cmsghdr)) / @sizeOf(sys.fd_t);
                for (0..count) |i| {
                    const fd = std.mem.bytesToValue(sys.fd_t, control[at + @sizeOf(linux.cmsghdr) + i * 4 ..][0..4]);
                    if (self.in_fd_len < self.in_fds.len) {
                        self.in_fds[self.in_fd_len] = fd;
                        self.in_fd_len += 1;
                    } else {
                        sys.close(fd);
                        lost = true;
                    }
                }
            }
            at += @min(cmsgAlign(header.len), msg.controllen - at);
        }
        if (lost) return error.BadMessage;
        return true;
    }

    fn takeFd(self: *Conn) Error!Fd {
        // Only the current message's own fds: a second decode must not take the next one's.
        if (self.unclaimed == 0 or self.in_fd_len == 0) return error.BadMessage;
        const fd = self.in_fds[0];
        @memmove(self.in_fds[0 .. self.in_fd_len - 1], self.in_fds[1..self.in_fd_len]);
        self.in_fd_len -= 1;
        self.unclaimed -= 1;
        return @fromBackingInt(fd);
    }

    fn dropUnclaimed(self: *Conn) void {
        while (self.unclaimed > 0) {
            const fd = self.takeFd() catch break;
            sys.close(@backingInt(fd));
        }
        self.unclaimed = 0;
    }

    /// True when a whole message is already in the read buffer. Then don't sleep in `poll`:
    /// the socket may stay quiet while it waits there.
    pub fn pending(self: *const Conn) bool {
        const waiting = self.in_end - self.in_start;
        if (waiting < 8) return false;
        const size = std.mem.readInt(u32, self.in[self.in_start + 4 ..][0..4], .little) >> 16;
        return waiting >= size;
    }

    /// The `poll` events to ask for on `fd`: POLLIN, plus POLLOUT while a flush is waiting for room.
    pub fn pollEvents(self: *const Conn) i16 {
        const out: u32 = if (self.out_len > 0) linux.POLL.OUT else 0;
        return @intCast(linux.POLL.IN | out);
    }

    /// Waits until there may be something to read, for up to `timeout_ns` (null: no limit).
    /// Flushes first; returns at once when a whole message is already buffered.
    pub fn wait(self: *Conn, timeout_ns: ?u64) Error!void {
        self.flush() catch |err| switch (err) {
            error.WouldBlock => {},
            else => return err,
        };
        if (self.pending()) return;
        var fds = [_]linux.pollfd{.{ .fd = self.fd, .events = self.pollEvents(), .revents = 0 }};
        try sys.poll(&fds, timeout_ns);
    }

    /// The next whole message, or null. Never waits: it returns what is already buffered
    /// first, then reads the socket once, without blocking. Bookkeeping of the display itself
    /// (delete_id, error) is done here, and objects a message creates are taken on.
    pub fn next(self: *Conn) Error!?Message {
        self.dropUnclaimed();
        var read = false;
        while (true) {
            if (try self.take()) |message| return message;
            if (read or !try self.fill()) return null;
            read = true;
        }
    }

    /// The next whole message already in the read buffer, or null; never reads the socket. With
    /// `fill`, a loop can count its reads exactly: `pending` can be true for a message that
    /// `next` then consumes itself (a `delete_id`), after which `next` reads again.
    pub fn nextBuffered(self: *Conn) Error!?Message {
        self.dropUnclaimed();
        return self.take();
    }

    /// The next whole message from the buffer, without reading the socket. Null when the
    /// buffer holds none, or the head message's fds haven't arrived yet.
    fn take(self: *Conn) Error!?Message {
        while (true) {
            const waiting = self.in_end - self.in_start;
            if (waiting < 8) return null;
            const head = self.in[self.in_start..];
            const id = std.mem.readInt(u32, head[0..4], .little);
            const word = std.mem.readInt(u32, head[4..8], .little);
            const size = word >> 16;
            const opcode: u16 = @intCast(word & 0xffff);
            // Nothing larger is valid: waiting for more would only stall until the buffer fills.
            if (size < 8 or size % 4 != 0 or size > max_message) return error.BadMessage;
            if (waiting < size) return null;
            const slot = self.slotOf(id);
            const list = if (slot.interface) |i| i.incoming(self.side) else &.{};
            const info: ?*const Interface.Message = if (opcode < list.len) &list[opcode] else null;
            const fds = if (info) |i| i.fds else 0;
            // A sender's descriptors travel with the first byte of the sendmsg that carries them,
            // so by the time a whole message is here its fds are too (lost ones fail in `fill`).
            // A whole message without them never gets them: waiting would stall the connection
            // with `pending` true, and `wait` would spin (zui review, 2026-12-09).
            if (fds > self.in_fd_len) return error.BadMessage;
            const body: []align(4) const u8 = @alignCast(self.in[self.in_start + 8 .. self.in_start + size]);
            self.in_start += size;
            self.unclaimed = fds;
            const interface = slot.interface orelse continue; // An id we never had: no fds to drop.
            const message: Message = .{ .id = id, .interface = interface, .opcode = opcode, .body = body, .conn = self };
            if (self.side == .client and id == 1) {
                try self.onDisplay(message);
                continue;
            }
            if (slot.gone) {
                // Events can carry descriptors; take them even for objects we no longer want.
                self.dropUnclaimed();
                continue;
            }
            // An opcode the interface doesn't have: its fds can't be known, so they would be
            // handed to the next message. libwayland treats this as fatal too.
            if (info == null) return error.BadMessage;
            if (info.?.new_ids > 0) try self.adoptNew(message, info.?, slot.version);
            if (self.side == .client and info.?.destructor) self.forget(id);
            return message;
        }
    }

    /// The display's own events: delete_id frees an id; error ends the connection.
    fn onDisplay(self: *Conn, message: Message) Error!void {
        switch (try message.decode(protocol.wl_display)) {
            // Only an id we destroyed is freed: freeing a live one would hand it out again while
            // the app still uses it (a broken or hostile compositor; zui review, 2026-12-09).
            .delete_id => |e| if (e.id < max_objects and e.id > 1 and self.objects[e.id].gone) {
                self.objects[e.id] = .{};
            },
            .@"error" => |e| {
                self.keepProblem(e.object_id, e.code, e.message);
                return error.Protocol;
            },
        }
    }

    /// For `problemText`, cut short if it doesn't fit.
    fn keepProblem(self: *Conn, id: u32, code: u32, message: []const u8) void {
        const name = if (self.interfaceOf(id)) |i| i.name else "?";
        var w: std.Io.Writer = .fixed(&self.problem);
        w.print("{s}#{d}: error {d}: {s}", .{ name, id, code, message }) catch {};
        self.problem_len = w.end;
    }

    /// Takes on the objects a message creates, when the protocol says what they are. ryos's
    /// `adopt` had to be called by hand while handling the event; now it can't be forgotten.
    fn adoptNew(self: *Conn, message: Message, info: *const Interface.Message, parent_version: u32) Error!void {
        var walk = info.walk(message.body);
        while (try walk.next()) |item| {
            if (item.kind != .new_id) continue;
            const interface = item.interface orelse continue;
            try self.adopt(item.value.new_id, interface, parent_version);
        }
    }

    /// What the server said in its last protocol error.
    pub fn problemText(self: *const Conn) []const u8 {
        return self.problem[0..self.problem_len];
    }

    /// Hands every message already buffered or waiting on the socket to `handler.handle(m)`,
    /// without waiting. Call it before every update.
    pub fn dispatch(self: *Conn, handler: anytype) (Error || HandleError(@TypeOf(handler)))!void {
        while (try self.next()) |message| try handler.handle(message);
    }

    /// Sends everything and handles events until the server has answered all of it (a
    /// `wl_display.sync`), for up to `roundtrip_limit_ns` (five seconds). `handler.handle(m)`
    /// sees each event on the way. Events after the answer stay buffered: `dispatch` or `next`
    /// them before the update. On an error the sync is forgotten, so a late answer is dropped.
    pub fn roundtrip(self: *Conn, handler: anytype) (Error || HandleError(@TypeOf(handler)))!void {
        const callback = try protocol.wl_display.sync(self, 1);
        // However it ends without the answer: a late one is dropped, and its delete_id frees the id.
        errdefer self.forget(callback);
        try self.flushBlocking();
        const deadline = sys.monoNs() +| self.roundtrip_limit_ns;
        var handled: u32 = 0;
        while (true) {
            while (try self.next()) |message| {
                // wl_callback has one event, done (0).
                if (message.id == callback and message.opcode == 0) return;
                try handler.handle(message);
                // A server that never stops sending still runs out of time; v0.0.1 only looked
                // once the socket was empty (zui review 2026-12-11, ZUI-16). The clock is read
                // every 64 events, so a flood isn't slowed by it.
                handled +%= 1;
                if (handled % 64 == 0 and sys.monoNs() >= deadline) return error.Timeout;
            }
            const now = sys.monoNs();
            if (now >= deadline) return error.Timeout;
            var fds = [_]linux.pollfd{.{ .fd = self.fd, .events = linux.POLL.IN, .revents = 0 }};
            try sys.poll(&fds, deadline - now);
        }
    }
};

/// The error set of `handler.handle`, for a handler passed by pointer.
fn HandleError(comptime Handler: type) type {
    const Child = @typeInfo(Handler).pointer.child;
    return Child.HandleError;
}

/// The object, the code and the text in the body of a `wl_display.error`.
fn readError(body: []const u8) ?struct { u32, u32, []const u8 } {
    if (body.len < 12) return null;
    const len = std.mem.readInt(u32, body[8..12], .little);
    if (len == 0 or len > body.len - 12) return null;
    return .{ std.mem.readInt(u32, body[0..4], .little), std.mem.readInt(u32, body[4..8], .little), body[12..][0 .. len - 1] };
}

fn cmsgAlign(len: usize) usize {
    return (len + @sizeOf(usize) - 1) & ~@as(usize, @sizeOf(usize) - 1);
}

fn cmsgLen(data: usize) usize {
    return cmsgAlign(@sizeOf(linux.cmsghdr)) + data;
}

fn cmsgSpace(data: usize) usize {
    return cmsgAlign(@sizeOf(linux.cmsghdr)) + cmsgAlign(data);
}

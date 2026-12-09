//! The interface descriptors the scanner fills in, and the wire's argument types.
//!
//! A descriptor is plain constant data, like libwayland's `wl_interface`: each request and event
//! with its signature. `Conn` keeps a pointer to one for every object, which is how bindings
//! generated in separate runs (zui's protocols and an app's own) share one connection.

const std = @import("std");

/// One interface: its name, newest known version, and its messages in opcode order.
pub const Interface = struct {
    /// The protocol name, such as "wl_surface".
    name: []const u8,
    /// The newest version the bindings know.
    version: u32,
    /// Requests (client to server), in opcode order.
    requests: []const Message,
    /// Events (server to client), in opcode order.
    events: []const Message,

    /// One request or event.
    pub const Message = struct {
        /// The protocol name, such as "attach".
        name: []const u8,
        /// libwayland's signature: an optional version it appeared in, then one letter per argument
        /// on the wire (`i` int, `u` uint, `f` fixed, `s` string, `o` object, `n` new_id, `a` array,
        /// `h` fd), with `?` before a nullable one. An untyped new_id (`wl_registry.bind`) is "sun".
        signature: []const u8,
        /// For each letter of the signature, the interface of an object or new_id, or null.
        types: []const ?*const Interface,
        /// The version it appeared in.
        since: u32 = 1,
        /// Destroys the object it is sent on.
        destructor: bool = false,
        /// How many file descriptors it carries (letters `h`). They travel beside the bytes.
        fds: u8 = 0,
        /// How many objects it creates (letters `n`).
        new_ids: u8 = 0,

        /// Walks a body of this message, argument by argument. Fds aren't in the body; their
        /// arguments come out with no value.
        pub fn walk(m: *const Message, body: []const u8) Walk {
            const start = std.mem.findNone(u8, m.signature, "0123456789") orelse m.signature.len;
            return .{ .message = m, .at_sig = start, .body = body };
        }
    };

    /// The messages that arrive on an object of this interface for `side`: events on a
    /// client, requests on a server.
    pub fn incoming(i: *const Interface, side: Side) []const Message {
        return if (side == .client) i.events else i.requests;
    }
};

/// Which end of the socket a `Conn` is.
pub const Side = enum {
    /// An app: sends requests, receives events.
    client,
    /// A compositor (zui's fake one in tests): sends events, receives requests.
    server,
};

/// A Wayland fixed-point number: 24.8 bits, signed.
pub const Fixed = enum(i32) {
    _,

    /// The number as a float.
    pub fn toFloat(f: Fixed) f64 {
        return @as(f64, @floatFromInt(@backingInt(f))) / 256.0;
    }

    /// The largest whole number a `Fixed` holds; larger ones are clamped to it.
    pub const max_int: i32 = std.math.maxInt(i32) >> 8;

    /// A whole number, clamped to ±`max_int` (8,388,607) instead of overflowing.
    pub fn fromInt(n: i32) Fixed {
        return @fromBackingInt(std.math.clamp(n, -max_int, max_int) * 256);
    }

    /// The nearest fixed-point number to `x`, clamped to the range; NaN gives 0.
    pub fn fromFloat(x: f64) Fixed {
        if (!(x == x)) return @fromBackingInt(0);
        const scaled = std.math.clamp(@round(x * 256.0), @as(f64, std.math.minInt(i32)), @as(f64, std.math.maxInt(i32)));
        return @fromBackingInt(@as(i32, @intFromFloat(scaled)));
    }
};

/// A file descriptor sent along with a message. Whoever decodes one owns it.
pub const Fd = enum(i32) { _ };

/// Raw bytes of an `array` argument. They are not aligned: read words with `std.mem.readInt`.
pub const Array = struct {
    /// The bytes, without padding.
    bytes: []const u8,
};

/// The kind of an argument, from its signature letter.
pub const Kind = enum {
    int,
    uint,
    fixed,
    string,
    object,
    new_id,
    array,
    fd,

    /// The kind for a signature letter, or null for a letter that isn't one.
    pub fn fromLetter(letter: u8) ?Kind {
        return switch (letter) {
            'i' => .int,
            'u' => .uint,
            'f' => .fixed,
            's' => .string,
            'o' => .object,
            'n' => .new_id,
            'a' => .array,
            'h' => .fd,
            else => null,
        };
    }
};

/// One argument decoded by its signature, without generated types (`Message.args`).
pub const Arg = union(Kind) {
    /// `i`
    int: i32,
    /// `u`
    uint: u32,
    /// `f`
    fixed: Fixed,
    /// `s`: null for a null string. Points into the receive buffer.
    string: ?[]const u8,
    /// `o`: 0 for a null object.
    object: u32,
    /// `n`
    new_id: u32,
    /// `a`: points into the receive buffer.
    array: []const u8,
    /// `h`: the caller owns it.
    fd: Fd,
};

/// One argument met by `Walk`.
pub const Item = struct {
    /// What it is.
    kind: Kind,
    /// Marked `?` in the signature.
    nullable: bool,
    /// The interface of an object or new_id, when the protocol names one.
    interface: ?*const Interface,
    /// Its value, except for an fd (`.fd` carries a placeholder of -1).
    value: Arg,
};

/// Walks the arguments of a message body by its signature, checking every length.
pub const Walk = struct {
    message: *const Interface.Message,
    at_sig: usize,
    at_type: usize = 0,
    body: []const u8,
    at: usize = 0,

    /// The next argument, or null after the last. `error.BadMessage` if the body doesn't fit.
    pub fn next(w: *Walk) error{BadMessage}!?Item {
        const sig = w.message.signature;
        var nullable = false;
        while (w.at_sig < sig.len and sig[w.at_sig] == '?') : (w.at_sig += 1) nullable = true;
        if (w.at_sig == sig.len) return null;
        const kind = Kind.fromLetter(sig[w.at_sig]) orelse return error.BadMessage;
        w.at_sig += 1;
        const interface = if (w.at_type < w.message.types.len) w.message.types[w.at_type] else null;
        w.at_type += 1;
        const value: Arg = switch (kind) {
            .int => .{ .int = @bitCast(try w.word()) },
            .uint => .{ .uint = try w.word() },
            .fixed => .{ .fixed = @fromBackingInt(@as(i32, @bitCast(try w.word()))) },
            .object => .{ .object = try w.word() },
            .new_id => .{ .new_id = try w.word() },
            .string => .{ .string = try w.string() },
            .array => .{ .array = try w.bytes() },
            .fd => .{ .fd = @fromBackingInt(-1) },
        };
        return .{ .kind = kind, .nullable = nullable, .interface = interface, .value = value };
    }

    /// True once every argument was read and nothing is left over.
    pub fn done(w: *const Walk) bool {
        return w.at_sig == w.message.signature.len and w.at == w.body.len;
    }

    fn word(w: *Walk) error{BadMessage}!u32 {
        if (w.body.len - w.at < 4) return error.BadMessage;
        const value = std.mem.readInt(u32, w.body[w.at..][0..4], .little);
        w.at += 4;
        return value;
    }

    fn bytes(w: *Walk) error{BadMessage}![]const u8 {
        const len = try w.word();
        // Checked before any arithmetic, so a hostile length can't overflow.
        if (len > w.body.len - w.at) return error.BadMessage;
        const padded = (@as(usize, len) + 3) & ~@as(usize, 3);
        if (padded > w.body.len - w.at) return error.BadMessage;
        const out = w.body[w.at..][0..len];
        w.at += padded;
        return out;
    }

    /// A string's length counts its NUL; a null string has length 0.
    fn string(w: *Walk) error{BadMessage}!?[]const u8 {
        const raw = try w.bytes();
        if (raw.len == 0) return null;
        if (raw[raw.len - 1] != 0) return error.BadMessage;
        return raw[0 .. raw.len - 1];
    }
};

test "fixed numbers convert both ways" {
    try std.testing.expectEqual(@as(f64, 1.5), Fixed.fromFloat(1.5).toFloat());
    try std.testing.expectEqual(@as(f64, -2.0), Fixed.fromInt(-2).toFloat());
    try std.testing.expectEqual(@as(i32, 256), @backingInt(Fixed.fromInt(1)));
}

test "a walk reads each argument by its signature and refuses a short body" {
    const message: Interface.Message = .{ .name = "m", .signature = "2?sihu", .types = &.{ null, null, null, null } };
    // "ab\0" padded to 4, then -1, then (the fd is not in the body) 7.
    const body = [_]u8{ 3, 0, 0, 0, 'a', 'b', 0, 0, 0xff, 0xff, 0xff, 0xff, 7, 0, 0, 0 };
    var w = message.walk(&body);
    const s = (try w.next()).?;
    try std.testing.expect(s.nullable);
    try std.testing.expectEqualStrings("ab", s.value.string.?);
    try std.testing.expectEqual(@as(i32, -1), (try w.next()).?.value.int);
    try std.testing.expectEqual(Kind.fd, (try w.next()).?.kind);
    try std.testing.expectEqual(@as(u32, 7), (try w.next()).?.value.uint);
    try std.testing.expect((try w.next()) == null);
    try std.testing.expect(w.done());

    var short = message.walk(body[0..14]);
    _ = try short.next();
    _ = try short.next();
    _ = try short.next();
    try std.testing.expectError(error.BadMessage, short.next());
}

test "a string without its NUL is refused" {
    const message: Interface.Message = .{ .name = "m", .signature = "s", .types = &.{null} };
    const body = [_]u8{ 2, 0, 0, 0, 'a', 'b', 0, 0 };
    var w = message.walk(&body);
    try std.testing.expectError(error.BadMessage, w.next());
}

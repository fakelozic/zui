//! D-Bus messages: writing and reading the wire format. Alignment counts from the start of the
//! message, and each message is built in its own buffer, so offsets in the buffer are offsets in
//! the message. Nothing here allocates.
//!
//! From lull's `dbus/wire.zig` (byte-identical to ryos's copy). Kept: the whole body is checked
//! against its signature before anyone reads it, dict entries only inside arrays and keyed by a
//! basic type, no empty structs (an array of them would never end), header fields checked like
//! variants, both byte orders on read. Added here: a big-endian writer (for tests and fakes),
//! 16-bit integers, the `sender` header field, arrays of any simple type in `Writer.value`,
//! checks the spec asks for that the apps' copies left out (object paths, signatures inside
//! messages, nesting depth, a zero serial, the header fields each kind of message must have,
//! the 128 MiB message limit), and `Writer.raw` for byte arrays.

const std = @import("std");

/// What a message is.
pub const Kind = enum(u8) {
    /// A method call.
    call = 1,
    /// A method's answer.
    reply = 2,
    /// A method's error.
    failure = 3,
    /// A signal.
    signal = 4,
    /// The spec says to ignore messages of a kind it doesn't know.
    _,
};

/// The flag that says no reply is wanted.
pub const no_reply: u8 = 1;
/// The spec's limit on a whole message: 128 MiB. A connection keeps far less (see `conn.Sizes`).
pub const max_message: usize = 1 << 27;
/// The spec's limit on one array's contents: 64 MiB.
pub const max_array: usize = 1 << 26;
/// The spec's limit on nested arrays, and separately on nested structs, in a signature.
pub const max_depth = 32;
/// The spec's limit on a signature, in bytes.
pub const max_signature = 255;

/// Something in a message is wrong (`BadMessage`), or a message is bigger than allowed (`TooBig`).
pub const Error = error{ BadMessage, TooBig };

// ---- writing ----

/// Builds one message (or a piece of one) in a fixed buffer. Nothing is written past the end:
/// once something doesn't fit, `overflow` is set and the message must not be sent.
pub const Writer = struct {
    /// Where the message is built. Offset 0 is the message's first byte.
    buf: []u8,
    /// Bytes written so far.
    len: usize = 0,
    /// Something didn't fit. The message must not be sent.
    overflow: bool = false,
    /// Little-endian everywhere on Linux. Big-endian exists to test readers.
    order: std.lang.Endian = .little,

    /// Pads with zeros to a multiple of `alignment`.
    pub fn pad(w: *Writer, alignment: usize) void {
        const next = std.mem.alignForward(usize, w.len, alignment);
        if (next > w.buf.len) {
            w.overflow = true;
            return;
        }
        @memset(w.buf[w.len..next], 0);
        w.len = next;
    }

    /// Copies bytes as they are, unaligned: the contents of an `ay` array, for example.
    pub fn raw(w: *Writer, bytes: []const u8) void {
        if (bytes.len > w.buf.len - w.len) {
            w.overflow = true;
            return;
        }
        @memcpy(w.buf[w.len..][0..bytes.len], bytes);
        w.len += bytes.len;
    }

    fn int(w: *Writer, comptime T: type, v: T) void {
        w.pad(@sizeOf(T));
        var bytes: [@sizeOf(T)]u8 = undefined;
        std.mem.writeInt(T, &bytes, v, w.order);
        w.raw(&bytes);
    }

    /// `y`: one byte.
    pub fn byte(w: *Writer, v: u8) void {
        w.raw(&.{v});
    }
    /// `b`: a boolean, as a 32-bit 0 or 1.
    pub fn boolean(w: *Writer, v: bool) void {
        w.int(u32, @intFromBool(v));
    }
    /// `n`: a signed 16-bit integer.
    pub fn int16(w: *Writer, v: i16) void {
        w.int(i16, v);
    }
    /// `q`: an unsigned 16-bit integer.
    pub fn uint16(w: *Writer, v: u16) void {
        w.int(u16, v);
    }
    /// `i`: a signed 32-bit integer.
    pub fn int32(w: *Writer, v: i32) void {
        w.int(i32, v);
    }
    /// `u`: an unsigned 32-bit integer.
    pub fn uint32(w: *Writer, v: u32) void {
        w.int(u32, v);
    }
    /// `x`: a signed 64-bit integer.
    pub fn int64(w: *Writer, v: i64) void {
        w.int(i64, v);
    }
    /// `t`: an unsigned 64-bit integer.
    pub fn uint64(w: *Writer, v: u64) void {
        w.int(u64, v);
    }
    /// `d`: an IEEE 754 double.
    pub fn double(w: *Writer, v: f64) void {
        w.int(u64, @bitCast(v));
    }
    /// `s`: a string. The caller makes sure it is UTF-8 without NULs; readers refuse others.
    pub fn string(w: *Writer, s: []const u8) void {
        if (s.len > std.math.maxInt(u32)) {
            w.overflow = true;
            return;
        }
        w.uint32(@intCast(s.len));
        w.raw(s);
        w.byte(0);
    }
    /// `o`: an object path, written like a string. Readers check its syntax (`validPath`).
    pub const path = string;
    /// `g`: a signature, at most 255 bytes.
    pub fn signature(w: *Writer, s: []const u8) void {
        if (s.len > max_signature) {
            w.overflow = true;
            return;
        }
        w.byte(@intCast(s.len));
        w.raw(s);
        w.byte(0);
    }

    /// Where an array's length goes, and where its elements start.
    pub const Array = struct {
        /// The offset of the length word.
        length_at: usize,
        /// The offset of the first element (after the padding to its alignment).
        start: usize,
    };

    /// Starts an array whose elements align to `alignment` (`alignOf` of the element type).
    pub fn beginArray(w: *Writer, alignment: usize) Array {
        w.uint32(0);
        const length_at = w.len -| 4;
        w.pad(alignment);
        return .{ .length_at = length_at, .start = w.len };
    }

    /// Fills in the length of an array started with `beginArray`.
    pub fn endArray(w: *Writer, a: Array) void {
        if (w.overflow) return;
        const len = w.len - a.start;
        if (len > max_array) {
            w.overflow = true;
            return;
        }
        std.mem.writeInt(u32, w.buf[a.length_at..][0..4], @intCast(len), w.order);
    }

    /// Structs and dict entries start on 8. Their fields follow; there is no end marker.
    pub fn beginStruct(w: *Writer) void {
        w.pad(8);
    }

    /// A variant: its type, then the caller writes one value of that type.
    pub fn variant(w: *Writer, sig: []const u8) void {
        w.signature(sig);
    }

    /// One `{sv}` entry with a simple value (see `value`). Call inside an array started with
    /// `beginArray(8)`.
    pub fn entry(w: *Writer, key: []const u8, comptime sig: []const u8, v: anytype) void {
        w.beginStruct();
        w.string(key);
        w.variant(sig);
        w.value(sig, v);
    }

    /// A simple value by its type: one basic type, or an array of one (`as`, `ai`, `ao`...),
    /// whose value is a slice.
    pub fn value(w: *Writer, comptime sig: []const u8, v: anytype) void {
        comptime std.debug.assert(sig.len > 0);
        switch (sig[0]) {
            'y' => w.byte(v),
            'b' => w.boolean(v),
            'n' => w.int16(v),
            'q' => w.uint16(v),
            'i' => w.int32(v),
            'u' => w.uint32(v),
            'x' => w.int64(v),
            't' => w.uint64(v),
            'd' => w.double(v),
            's', 'o' => w.string(v),
            'g' => w.signature(v),
            'a' => {
                comptime std.debug.assert(sig.len == 2 and isBasic(sig[1]));
                const a = w.beginArray(comptime alignOf(sig[1..]));
                for (v) |item| w.value(sig[1..], item);
                w.endArray(a);
            },
            else => @compileError("not a simple type: " ++ sig),
        }
    }
};

/// The header fields a message may carry.
pub const Fields = struct {
    /// The object a call is for, or a signal is from. Calls and signals must have one.
    path: ?[]const u8 = null,
    /// The interface. Signals must have one; calls may leave it out.
    interface: ?[]const u8 = null,
    /// The method or signal. Calls and signals must have one.
    member: ?[]const u8 = null,
    /// The error's name. Errors must have one.
    error_name: ?[]const u8 = null,
    /// The call a reply or error answers. Replies and errors must have one.
    reply_serial: ?u32 = null,
    /// Who the message is for. Signals without one go to every matching listener.
    destination: ?[]const u8 = null,
    /// Who sent it. The bus fills this in on real connections; fakes set it themselves.
    sender: ?[]const u8 = null,
    /// The body's signature. Empty or null: no body.
    signature: ?[]const u8 = null,
    /// How many open files go with it (`Conn.sendFiles`); the body's `h` values count into them.
    files: u32 = 0,
};

/// Writes a header. The body follows, then `finish`.
pub fn begin(w: *Writer, kind: Kind, flags: u8, serial: u32, fields: Fields) void {
    w.byte(if (w.order == .little) 'l' else 'B');
    w.byte(@backingInt(kind));
    w.byte(flags);
    w.byte(1);
    w.uint32(0); // body length, filled in by finish
    w.uint32(serial);
    const a = w.beginArray(8);
    const strings = [_]struct { code: u8, sig: []const u8, text: ?[]const u8 }{
        .{ .code = 1, .sig = "o", .text = fields.path },
        .{ .code = 2, .sig = "s", .text = fields.interface },
        .{ .code = 3, .sig = "s", .text = fields.member },
        .{ .code = 4, .sig = "s", .text = fields.error_name },
        .{ .code = 6, .sig = "s", .text = fields.destination },
        .{ .code = 7, .sig = "s", .text = fields.sender },
    };
    for (strings) |f| if (f.text) |text| {
        w.beginStruct();
        w.byte(f.code);
        w.variant(f.sig);
        w.string(text);
    };
    if (fields.reply_serial) |s| {
        w.beginStruct();
        w.byte(5);
        w.variant("u");
        w.uint32(s);
    }
    if (fields.signature) |sig| if (sig.len > 0) {
        w.beginStruct();
        w.byte(8);
        w.variant("g");
        w.signature(sig);
    };
    if (fields.files > 0) {
        w.beginStruct();
        w.byte(9);
        w.variant("u");
        w.uint32(fields.files);
    }
    w.endArray(a);
    w.pad(8);
}

/// Fills in the body length. The message is `w.buf[0..w.len]`.
pub fn finish(w: *Writer) void {
    if (w.overflow or w.len < 16) return;
    const fields_len = std.mem.readInt(u32, w.buf[12..16], w.order);
    const body_start = std.mem.alignForward(usize, 16 + fields_len, 8);
    if (w.len - body_start > max_message) {
        w.overflow = true;
        return;
    }
    std.mem.writeInt(u32, w.buf[4..8], @intCast(w.len - body_start), w.order);
}

// ---- reading ----

/// The whole message's length, from its first 16 bytes, in either byte order. Fails on a
/// header that can't start a message, or on one longer than the spec allows.
pub fn messageLength(head: *const [16]u8) Error!usize {
    const order: std.lang.Endian = switch (head[0]) {
        'l' => .little,
        'B' => .big,
        else => return error.BadMessage,
    };
    if (head[3] != 1) return error.BadMessage;
    const body: usize = std.mem.readInt(u32, head[4..8], order);
    const fields: usize = std.mem.readInt(u32, head[12..16], order);
    if (body > max_message or fields > max_array) return error.BadMessage;
    const total = std.mem.alignForward(usize, 16 + fields, 8) + body;
    if (total > max_message) return error.BadMessage;
    return total;
}

/// How long the message's header is, up to where its body starts, from its first 16 bytes. Only for one
/// `messageLength` accepts.
pub fn headLength(head: *const [16]u8) usize {
    const order: std.lang.Endian = if (head[0] == 'B') .big else .little;
    return std.mem.alignForward(usize, 16 + @as(usize, std.mem.readInt(u32, head[12..16], order)), 8);
}

/// One message, read by `parse`. Strings point into the bytes it was read from.
pub const Message = struct {
    /// Call, reply, error or signal.
    kind: Kind,
    /// `no_reply` and the spec's other flags.
    flags: u8,
    /// The sender's number for this message, never 0.
    serial: u32,
    /// The object path; "" if absent.
    path: []const u8 = "",
    /// The interface; "" if absent.
    interface: []const u8 = "",
    /// The method or signal name; "" if absent.
    member: []const u8 = "",
    /// The error name of an error; "" otherwise.
    error_name: []const u8 = "",
    /// The call a reply or error answers; 0 otherwise.
    reply_serial: u32 = 0,
    /// Who it is for; "" if absent.
    destination: []const u8 = "",
    /// Who sent it, as the bus stamped it; "" if absent.
    sender: []const u8 = "",
    /// The body's signature; "" for no body.
    signature: []const u8 = "",
    /// The whole message.
    data: []const u8,
    /// Where the body starts in `data`.
    body_start: usize,
    /// Each message says its own byte order. zui writes little-endian, and reads both.
    order: std.lang.Endian = .little,

    /// A reader on the body. The body was checked against `signature` already, so a read that
    /// follows the signature can't fail on a short or broken body.
    pub fn body(m: *const Message) Reader {
        return .{ .data = m.data, .pos = m.body_start, .order = m.order };
    }

    /// True for a call whose sender waits for an answer.
    pub fn wantsReply(m: *const Message) bool {
        return m.kind == .call and m.flags & no_reply == 0;
    }

    /// True if the message is about `interface`'s `member`.
    pub fn is(m: *const Message, interface: []const u8, member: []const u8) bool {
        return std.mem.eql(u8, m.interface, interface) and std.mem.eql(u8, m.member, member);
    }
};

/// Reads one whole message: `data` must be exactly one message. Strings point into `data`.
/// The whole body is checked against its signature before this returns.
pub fn parse(data: []const u8) Error!Message {
    if (data.len < 16) return error.BadMessage;
    if (try messageLength(data[0..16]) != data.len) return error.BadMessage;
    const m = try parseHead(data);
    // The whole body, checked against its signature before anyone acts on it: a handler can then
    // read it without running past an end, and never acts on half of a broken message.
    var body = m.body();
    var rest = m.signature;
    while (rest.len > 0) {
        const one = singleLength(rest);
        if (one == 0) return error.BadMessage;
        try body.skip(rest[0..one]);
        rest = rest[one..];
    }
    if (body.pos != data.len) return error.BadMessage;
    return m;
}

/// Reads only a message's header: `data` is the message, or as much of its start as `headLength` says.
/// The body isn't looked at, and may be missing.
pub fn parseHead(data: []const u8) Error!Message {
    if (data.len < 16) return error.BadMessage;
    _ = try messageLength(data[0..16]);
    const order: std.lang.Endian = if (data[0] == 'B') .big else .little;
    var m: Message = .{
        .kind = @fromBackingInt(@intCast(data[1])),
        .flags = data[2],
        .serial = std.mem.readInt(u32, data[8..12], order),
        .data = data,
        .body_start = 0,
        .order = order,
    };
    if (m.serial == 0) return error.BadMessage;
    var r: Reader = .{ .data = data, .pos = 12, .order = order };
    const end = try r.arrayEnd(8);
    var reply_serial_seen = false;
    while (r.pos < end) {
        try r.alignTo(8);
        const code = try r.byte();
        // A header field is a variant, so its type is checked like one.
        const sig = try r.variant();
        switch (code) {
            1 => {
                if (!std.mem.eql(u8, sig, "o")) return error.BadMessage;
                m.path = try r.objectPath();
            },
            2, 3, 4, 6, 7 => {
                if (!std.mem.eql(u8, sig, "s")) return error.BadMessage;
                const text = try r.string();
                switch (code) {
                    2 => m.interface = text,
                    3 => m.member = text,
                    4 => m.error_name = text,
                    6 => m.destination = text,
                    else => m.sender = text,
                }
            },
            5 => {
                if (!std.mem.eql(u8, sig, "u")) return error.BadMessage;
                m.reply_serial = try r.uint32();
                reply_serial_seen = true;
            },
            8 => {
                if (!std.mem.eql(u8, sig, "g")) return error.BadMessage;
                m.signature = try r.signatureValue();
            },
            else => try r.skip(sig),
        }
    }
    if (r.pos != end) return error.BadMessage;
    // The fields each kind must have (the spec's "Message Types" table).
    switch (m.kind) {
        .call => if (m.path.len == 0 or m.member.len == 0) return error.BadMessage,
        .signal => if (m.path.len == 0 or m.interface.len == 0 or m.member.len == 0) return error.BadMessage,
        .reply => if (!reply_serial_seen) return error.BadMessage,
        .failure => if (!reply_serial_seen or m.error_name.len == 0) return error.BadMessage,
        _ => {},
    }
    try r.alignTo(8);
    m.body_start = r.pos;
    return m;
}

/// Reads values from a message, in its byte order. Every read checks the bounds.
pub const Reader = struct {
    /// The whole message (alignment counts from its start).
    data: []const u8,
    /// The next byte to read.
    pos: usize,
    /// The message's byte order.
    order: std.lang.Endian = .little,

    /// Moves to the next multiple of `alignment`.
    pub fn alignTo(r: *Reader, alignment: usize) Error!void {
        const next = std.mem.alignForward(usize, r.pos, alignment);
        if (next > r.data.len) return error.BadMessage;
        r.pos = next;
    }

    fn take(r: *Reader, n: usize) Error![]const u8 {
        if (n > r.data.len - r.pos) return error.BadMessage;
        const out = r.data[r.pos..][0..n];
        r.pos += n;
        return out;
    }

    fn int(r: *Reader, comptime T: type) Error!T {
        try r.alignTo(@sizeOf(T));
        return std.mem.readInt(T, (try r.take(@sizeOf(T)))[0..@sizeOf(T)], r.order);
    }

    /// `y`.
    pub fn byte(r: *Reader) Error!u8 {
        return (try r.take(1))[0];
    }
    /// `b`: only 0 and 1 are booleans.
    pub fn boolean(r: *Reader) Error!bool {
        return switch (try r.int(u32)) {
            0 => false,
            1 => true,
            else => error.BadMessage,
        };
    }
    /// `n`.
    pub fn int16(r: *Reader) Error!i16 {
        return r.int(i16);
    }
    /// `q`.
    pub fn uint16(r: *Reader) Error!u16 {
        return r.int(u16);
    }
    /// `i`.
    pub fn int32(r: *Reader) Error!i32 {
        return r.int(i32);
    }
    /// `u`.
    pub fn uint32(r: *Reader) Error!u32 {
        return r.int(u32);
    }
    /// `x`.
    pub fn int64(r: *Reader) Error!i64 {
        return r.int(i64);
    }
    /// `t`.
    pub fn uint64(r: *Reader) Error!u64 {
        return r.int(u64);
    }
    /// `d`.
    pub fn double(r: *Reader) Error!f64 {
        return @bitCast(try r.int(u64));
    }
    /// `s`: valid UTF-8 with no NUL inside, as the spec requires.
    pub fn string(r: *Reader) Error![]const u8 {
        const len = try r.uint32();
        const text = try r.take(len);
        if ((try r.byte()) != 0) return error.BadMessage;
        if (std.mem.findScalar(u8, text, 0) != null or !std.unicode.utf8ValidateSlice(text)) return error.BadMessage;
        return text;
    }
    /// `o`: a string that is a valid object path.
    pub fn objectPath(r: *Reader) Error![]const u8 {
        const text = try r.string();
        if (!validPath(text)) return error.BadMessage;
        return text;
    }
    /// `g` as a value: a signature of zero or more complete types.
    pub fn signatureValue(r: *Reader) Error![]const u8 {
        const text = try r.signature();
        if (!validSignature(text)) return error.BadMessage;
        return text;
    }
    /// The bytes of a `g`, unchecked. Most callers want `signatureValue` or `variant`.
    pub fn signature(r: *Reader) Error![]const u8 {
        const len = try r.byte();
        const text = try r.take(len);
        if ((try r.byte()) != 0) return error.BadMessage;
        return text;
    }

    /// Reads an array's length and moves to its first element. Returns where it ends.
    pub fn arrayEnd(r: *Reader, alignment: usize) Error!usize {
        const len = try r.uint32();
        if (len > max_array) return error.BadMessage;
        try r.alignTo(alignment);
        if (len > r.data.len - r.pos) return error.BadMessage;
        return r.pos + len;
    }

    /// Reads a variant's type, which must be one complete type; the value follows.
    pub fn variant(r: *Reader) Error![]const u8 {
        const sig = try r.signature();
        if (!wellFormed(sig, false)) return error.BadMessage;
        return sig;
    }

    /// Skips one complete value of type `sig`. The type is checked here, whoever called: it comes
    /// from the peer one way or another.
    pub fn skip(r: *Reader, sig: []const u8) Error!void {
        if (!wellFormed(sig, false)) return error.BadMessage;
        try r.skipType(sig, 0);
    }

    /// `sig` is one well-formed type. Where each of its parts ends is measured once, here: done
    /// again for each element of an array, a 36 KB message took 142 ms (zui review 2026-12-23,
    /// DBUS-1).
    fn skipType(r: *Reader, sig: []const u8, depth: u8) Error!void {
        var ends: [max_signature]u8 = undefined;
        if (sig.len > ends.len) return error.BadMessage;
        _ = measure(sig, &ends, 0);
        try r.skipAt(sig, &ends, 0, depth);
    }

    /// Skips a value of the type at `at` in `sig`. `depth` counts arrays, structs and variants
    /// together, so a message of variants inside variants ends too.
    fn skipAt(r: *Reader, sig: []const u8, ends: *const [max_signature]u8, at: usize, depth: u8) Error!void {
        if (depth > 2 * max_depth) return error.BadMessage;
        switch (sig[at]) {
            'y' => _ = try r.byte(),
            'b' => _ = try r.boolean(),
            'n', 'q' => _ = try r.int(u16),
            'i', 'u', 'h' => _ = try r.uint32(),
            'x', 't', 'd' => _ = try r.uint64(),
            's' => _ = try r.string(),
            'o' => _ = try r.objectPath(),
            'g' => _ = try r.signatureValue(),
            'v' => {
                const inner = try r.variant();
                try r.skipType(inner, depth + 1);
            },
            'a' => {
                const end = try r.arrayEnd(alignOf(sig[at + 1 ..]));
                while (r.pos < end) {
                    // Every element takes at least a byte, so this always moves on.
                    const before = r.pos;
                    try r.skipAt(sig, ends, at + 1, depth + 1);
                    if (r.pos == before) return error.BadMessage;
                }
                if (r.pos != end) return error.BadMessage;
            },
            '(', '{' => {
                try r.alignTo(8);
                var field = at + 1;
                while (field < ends[at] - 1) : (field = ends[field]) try r.skipAt(sig, ends, field, depth + 1);
            },
            else => return error.BadMessage,
        }
    }
};

/// Notes in `ends` where each type in the well-formed type at `at` ends, and returns where it does.
fn measure(sig: []const u8, ends: *[max_signature]u8, at: usize) u8 {
    ends[at] = switch (sig[at]) {
        'a' => measure(sig, ends, at + 1),
        '(', '{' => fields: {
            var field = at + 1;
            while (sig[field] != ')' and sig[field] != '}') field = measure(sig, ends, field);
            break :fields @intCast(field + 1);
        },
        else => @intCast(at + 1),
    };
    return ends[at];
}

/// True if `sig` is exactly one complete type by all the spec's rules: what `singleLength` measures,
/// and besides, a dict entry only as an array's element, keyed by a basic type, and no more than
/// `max_depth` arrays or structs inside each other.
pub fn wellFormed(sig: []const u8, array_element: bool) bool {
    return wellFormedDepth(sig, array_element, 0, 0);
}

fn wellFormedDepth(sig: []const u8, array_element: bool, arrays: usize, structs: usize) bool {
    if (sig.len == 0 or singleLength(sig) != sig.len) return false;
    switch (sig[0]) {
        'a' => return arrays < max_depth and wellFormedDepth(sig[1..], true, arrays + 1, structs),
        '(', '{' => {
            if (structs >= max_depth) return false;
            if (sig[0] == '{' and (!array_element or !isBasic(sig[1]))) return false;
            var rest = sig[1 .. sig.len - 1];
            while (rest.len > 0) {
                const one = singleLength(rest);
                if (!wellFormedDepth(rest[0..one], false, arrays, structs + 1)) return false;
                rest = rest[one..];
            }
            return true;
        },
        else => return true,
    }
}

/// True if `sig` is zero or more complete, well formed types: a message body's signature, or a
/// `g` value.
pub fn validSignature(sig: []const u8) bool {
    var rest = sig;
    while (rest.len > 0) {
        const one = singleLength(rest);
        if (one == 0 or !wellFormed(rest[0..one], false)) return false;
        rest = rest[one..];
    }
    return true;
}

/// True if `text` is an object path: "/", or "/" followed by elements of `[A-Za-z0-9_]`
/// joined by "/", with no empty element and no "/" at the end.
pub fn validPath(text: []const u8) bool {
    if (text.len == 0 or text[0] != '/') return false;
    if (text.len == 1) return true;
    if (text[text.len - 1] == '/') return false;
    var previous: u8 = '/';
    for (text[1..]) |c| {
        if (c == '/') {
            if (previous == '/') return false;
        } else if (!std.ascii.isAlphanumeric(c) and c != '_') return false;
        previous = c;
    }
    return true;
}

/// True for the types that can key a dict entry.
pub fn isBasic(c: u8) bool {
    return std.mem.findScalar(u8, "ybnqiuxtdsogh", c) != null;
}

/// How many characters of `sig` make its first complete type. 0 if it is malformed.
pub fn singleLength(sig: []const u8) usize {
    if (sig.len == 0) return 0;
    switch (sig[0]) {
        'a' => {
            const inner = singleLength(sig[1..]);
            return if (inner == 0) 0 else 1 + inner;
        },
        '(', '{' => {
            const close: u8 = if (sig[0] == '(') ')' else '}';
            var at: usize = 1;
            var fields: usize = 0;
            while (at < sig.len and sig[at] != close) {
                const one = singleLength(sig[at..]);
                if (one == 0) return 0;
                at += one;
                fields += 1;
            }
            // The spec: a struct has at least one field, a dict entry exactly two. "()" and "{}"
            // would be elements of no size, and an array of them would never end.
            if (fields == 0 or (close == '}' and fields != 2)) return 0;
            return if (at < sig.len) at + 1 else 0;
        },
        'y', 'b', 'n', 'q', 'i', 'u', 'x', 't', 'd', 's', 'o', 'g', 'v', 'h' => return 1,
        else => return 0,
    }
}

/// The alignment of the type `sig` starts with.
pub fn alignOf(sig: []const u8) usize {
    return switch (sig[0]) {
        'y', 'g', 'v' => 1,
        'n', 'q' => 2,
        'b', 'i', 'u', 's', 'o', 'a', 'h' => 4,
        else => 8,
    };
}

//! The bus's own methods, match rules, replies matched to their calls, and serving objects:
//! method calls dispatched by path and interface, errors, `org.freedesktop.DBus.Properties`
//! (Get, GetAll, Set, PropertiesChanged), `Introspectable` (generated from the same tables) and
//! `Peer`.
//!
//! The app describes its objects as plain data: an `Object` has a path, a context pointer and
//! its `Interface`s; an interface lists its methods (each with a small handler), its signals and
//! its properties (one `get` and one `set` callback for all of them). `Server.handle` does the
//! rest. Nothing allocates; replies are built in the connection's scratch buffer.
//!
//! Pulled out of lull's `remote/bus.zig`, which wrote all of this by hand for its own objects
//! (MPRIS, the tray item, its menu, `local.lull.Control1`), with lull's app logic left behind.
//! Kept from it: the error names, "no interface named: find the method by name", the
//! argument checks before any handler runs (a wrong signature is `InvalidArgs`), answers to
//! the bus's calls believed only from the bus itself, `Caller` for a call answered later, and
//! the introspection header. New: the tables, and introspection generated from them.

const std = @import("std");
const os = @import("os");
const wire = @import("wire.zig");
const conn_file = @import("conn.zig");
const Conn = conn_file.Conn;

/// The bus's well-known name.
pub const bus_name = conn_file.bus_name;
/// The bus's object path.
pub const bus_path = conn_file.bus_path;
/// `org.freedesktop.DBus.Properties`.
pub const properties_interface = "org.freedesktop.DBus.Properties";
/// `org.freedesktop.DBus.Introspectable`.
pub const introspectable_interface = "org.freedesktop.DBus.Introspectable";
/// `org.freedesktop.DBus.Peer`.
pub const peer_interface = "org.freedesktop.DBus.Peer";

/// The standard error names.
pub const errors = struct {
    /// No method of that name (and signature) on that object.
    pub const unknown_method = "org.freedesktop.DBus.Error.UnknownMethod";
    /// No object at that path.
    pub const unknown_object = "org.freedesktop.DBus.Error.UnknownObject";
    /// The object has no such interface.
    pub const unknown_interface = "org.freedesktop.DBus.Error.UnknownInterface";
    /// The interface has no such property.
    pub const unknown_property = "org.freedesktop.DBus.Error.UnknownProperty";
    /// The property can't be set.
    pub const property_read_only = "org.freedesktop.DBus.Error.PropertyReadOnly";
    /// The arguments are of the wrong type or out of range.
    pub const invalid_args = "org.freedesktop.DBus.Error.InvalidArgs";
    /// The caller may not do that.
    pub const access_denied = "org.freedesktop.DBus.Error.AccessDenied";
    /// It failed; the text says why.
    pub const failed = "org.freedesktop.DBus.Error.Failed";
    /// Not supported here.
    pub const not_supported = "org.freedesktop.DBus.Error.NotSupported";
    /// `GetNameOwner` on a name nobody owns.
    pub const name_has_no_owner = "org.freedesktop.DBus.Error.NameHasNoOwner";
    /// A peer that was called isn't on the bus (any more).
    pub const service_unknown = "org.freedesktop.DBus.Error.ServiceUnknown";
};

/// True if the bus itself sent `m`. Only the bus can say who owns a name; anyone can send a
/// signal that looks like the bus's, but not with the bus's name as sender.
pub fn fromBus(m: *const wire.Message) bool {
    return std.mem.eql(u8, m.sender, bus_name);
}

// ---- names ----

/// `RequestName` flags.
pub const name_flags = struct {
    /// Let another program that asks with `replace_existing` take the name.
    pub const allow_replacement: u32 = 1;
    /// Take the name from its owner, if the owner allows it.
    pub const replace_existing: u32 = 2;
    /// Fail instead of waiting in line for the name.
    pub const do_not_queue: u32 = 4;
};

/// What `RequestName` answered.
pub const RequestNameReply = enum(u32) {
    /// The name is ours.
    primary_owner = 1,
    /// We wait in line; `NameAcquired` comes when it is ours.
    in_queue = 2,
    /// Someone else has it, and we asked not to queue.
    exists = 3,
    /// It was ours already.
    already_owner = 4,
    _,

    /// True when the name is ours now.
    pub fn owned(r: RequestNameReply) bool {
        return r == .primary_owner or r == .already_owner;
    }
};

/// Asks the bus for a well-known name. Returns the call's serial, or null if it couldn't be
/// queued; read the answer with `requestNameReply`.
pub fn requestName(c: *Conn, name: []const u8, flags: u32) ?u32 {
    return c.call(bus_name, bus_path, bus_name, "RequestName", "su", .{ name, flags });
}

/// Gives a well-known name back. Returns the call's serial, or null.
pub fn releaseName(c: *Conn, name: []const u8) ?u32 {
    return c.call(bus_name, bus_path, bus_name, "ReleaseName", "s", .{name});
}

/// The answer to `RequestName`, if `m` is it: a reply from the bus itself, of type `u`. A
/// failure (or a reply from anyone else) is null.
pub fn requestNameReply(m: *const wire.Message) ?RequestNameReply {
    if (m.kind != .reply or !fromBus(m) or !std.mem.eql(u8, m.signature, "u")) return null;
    var r = m.body();
    const value: RequestNameReply = @fromBackingInt(r.uint32() catch return null);
    return value;
}

/// Asks who owns a well-known name. Returns the call's serial, or null; the answer is a
/// unique name (`s`), or the error `name_has_no_owner`.
pub fn getNameOwner(c: *Conn, name: []const u8) ?u32 {
    return c.call(bus_name, bus_path, bus_name, "GetNameOwner", "s", .{name});
}

/// The bus's `NameOwnerChanged` signal: `old` and `new` are unique names, "" for none.
pub const NameOwnerChanged = struct {
    /// The name whose owner changed.
    name: []const u8,
    /// Who had it ("" if nobody).
    old: []const u8,
    /// Who has it now ("" if nobody).
    new: []const u8,
};

/// Reads `NameOwnerChanged`, if `m` is that signal and the bus sent it.
pub fn nameOwnerChanged(m: *const wire.Message) ?NameOwnerChanged {
    if (m.kind != .signal or !fromBus(m) or !m.is(bus_name, "NameOwnerChanged") or !std.mem.eql(u8, m.signature, "sss")) return null;
    var r = m.body();
    return .{ .name = r.string() catch return null, .old = r.string() catch return null, .new = r.string() catch return null };
}

// ---- match rules ----

/// What a match rule matches. Unset fields match anything.
pub const Match = struct {
    /// "signal" for signals (the usual), or "method_call", "method_return", "error".
    type: ?[]const u8 = "signal",
    /// A unique or well-known name. The bus resolves a well-known one to its owner.
    sender: ?[]const u8 = null,
    /// The interface.
    interface: ?[]const u8 = null,
    /// The member.
    member: ?[]const u8 = null,
    /// The object path, exactly.
    path: ?[]const u8 = null,
    /// The object path or anything below it.
    path_namespace: ?[]const u8 = null,
    /// The destination's unique name.
    destination: ?[]const u8 = null,
    /// The first argument, which must be a string, exactly.
    arg0: ?[]const u8 = null,
    /// The first argument as a dotted name, or anything below it.
    arg0namespace: ?[]const u8 = null,
};

/// Writes a match rule for `AddMatch` into `buf`. Values are quoted as the spec says (a `'`
/// inside a value becomes `'\''`).
pub fn matchRule(buf: []u8, match: Match) error{NoSpaceLeft}![]const u8 {
    var w: std.Io.Writer = .fixed(buf);
    var first = true;
    inline for (.{ "type", "sender", "interface", "member", "path", "path_namespace", "destination", "arg0", "arg0namespace" }) |key| {
        if (@field(match, key)) |value| {
            if (!first) w.writeByte(',') catch return error.NoSpaceLeft;
            first = false;
            w.writeAll(key ++ "='") catch return error.NoSpaceLeft;
            for (value) |ch| {
                if (ch == '\'') {
                    w.writeAll("'\\''") catch return error.NoSpaceLeft;
                } else w.writeByte(ch) catch return error.NoSpaceLeft;
            }
            w.writeByte('\'') catch return error.NoSpaceLeft;
        }
    }
    return w.buffered();
}

/// Asks the bus to send us messages matching `match`. Returns the call's serial, or null if
/// the rule is too long (512 bytes here) or the call couldn't be queued.
pub fn addMatch(c: *Conn, match: Match) ?u32 {
    var buf: [512]u8 = undefined;
    const rule = matchRule(&buf, match) catch return null;
    return c.call(bus_name, bus_path, bus_name, "AddMatch", "s", .{rule});
}

/// Takes back a rule `addMatch` added. Returns the call's serial, or null.
pub fn removeMatch(c: *Conn, match: Match) ?u32 {
    var buf: [512]u8 = undefined;
    const rule = matchRule(&buf, match) catch return null;
    return c.call(bus_name, bus_path, bus_name, "RemoveMatch", "s", .{rule});
}

// ---- replies matched to calls ----

/// A small table of calls waiting for their answers, each with the app's `Tag` saying what it
/// was. Fixed size: when it is full, `expect` refuses, and that call's answer is ignored.
pub fn Pending(comptime Tag: type, comptime capacity: usize) type {
    return struct {
        const Self = @This();

        /// One call waiting.
        pub const Entry = struct {
            /// The call's serial.
            serial: u32,
            /// What it was.
            tag: Tag,
            /// Only an answer from the bus counts (for calls to the bus itself).
            from_bus: bool,
        };

        entries: [capacity]Entry = undefined,
        count: usize = 0,

        /// Remembers a call. `serial` is what `Conn.call` returned (null: not sent, nothing to
        /// wait for). False if the table is full.
        pub fn expect(p: *Self, serial: ?u32, tag: Tag) bool {
            return p.add(serial, tag, false);
        }

        /// Like `expect`, for a call to the bus itself: an answer counts only if the bus sent it.
        pub fn expectFromBus(p: *Self, serial: ?u32, tag: Tag) bool {
            return p.add(serial, tag, true);
        }

        fn add(p: *Self, serial: ?u32, tag: Tag, from_bus: bool) bool {
            const s = serial orelse return false;
            if (p.count == capacity) return false;
            p.entries[p.count] = .{ .serial = s, .tag = tag, .from_bus = from_bus };
            p.count += 1;
            return true;
        }

        /// If `m` answers a call in the table (a reply or an error), forgets the call and
        /// returns its tag.
        pub fn take(p: *Self, m: *const wire.Message) ?Tag {
            return p.takeFrom(m, null);
        }

        /// `take`, believing only `sender` (the unique name of the program that was called) and
        /// the bus, which answers for a program that has gone. Null: not known yet, so anyone is
        /// believed. Serials count from 1 and any program may send an answer, which dbus-daemon
        /// passes on (dbus-broker doesn't): a forged one would be taken, and the real one, coming
        /// later, ignored.
        pub fn takeFrom(p: *Self, m: *const wire.Message, sender: ?[]const u8) ?Tag {
            if (m.kind != .reply and m.kind != .failure) return null;
            for (p.entries[0..p.count], 0..) |e, i| {
                if (e.serial != m.reply_serial) continue;
                if (!fromBus(m)) {
                    if (e.from_bus) return null;
                    if (sender) |known| if (!std.mem.eql(u8, m.sender, known)) return null;
                }
                p.entries[i] = p.entries[p.count - 1];
                p.count -= 1;
                return e.tag;
            }
            return null;
        }

        /// Forgets every call with this tag (their answers will be ignored).
        pub fn forget(p: *Self, tag: Tag) void {
            var i: usize = 0;
            while (i < p.count) {
                if (std.meta.eql(p.entries[i].tag, tag)) {
                    p.entries[i] = p.entries[p.count - 1];
                    p.count -= 1;
                } else i += 1;
            }
        }

        /// Forgets every call (their answers will be ignored).
        pub fn clear(p: *Self) void {
            p.count = 0;
        }

        /// How many calls wait.
        pub fn len(p: *const Self) usize {
            return p.count;
        }
    };
}

/// A caller kept to answer later: its unique name and its call's serial. From lull.
pub const Caller = struct {
    /// The call's serial.
    serial: u32 = 0,
    name: [255]u8 = undefined,
    /// 0: nobody is waiting (no reply wanted, or the name didn't fit).
    len: u8 = 0,

    /// Keeps `m`'s sender and serial, if it wants a reply.
    pub fn of(m: *const wire.Message) Caller {
        var c: Caller = .{ .serial = m.serial };
        if (!m.wantsReply() or m.sender.len == 0 or m.sender.len > c.name.len) return c;
        @memcpy(c.name[0..m.sender.len], m.sender);
        c.len = @intCast(m.sender.len);
        return c;
    }

    /// The caller's unique name; "" if nobody waits.
    pub fn sender(c: *const Caller) []const u8 {
        return c.name[0..c.len];
    }

    /// True if an answer is wanted.
    pub fn waiting(c: *const Caller) bool {
        return c.len > 0;
    }

    /// Answers with an empty reply.
    pub fn ok(c: *const Caller, connection: *Conn) void {
        if (c.waiting()) connection.replyEmptyTo(c.sender(), c.serial);
    }

    /// Answers with an error.
    pub fn fail(c: *const Caller, connection: *Conn, name: []const u8, text: []const u8) void {
        if (c.waiting()) connection.failTo(c.sender(), c.serial, name, text);
    }

    /// Starts a reply with a body. Write it, then `connection.send`, which sends nothing when nobody
    /// waits (`waiting`).
    pub fn reply(c: *const Caller, connection: *Conn, signature: []const u8) wire.Writer {
        var w = connection.writer();
        wire.begin(&w, .reply, wire.no_reply, connection.nextSerial(), .{ .reply_serial = c.serial, .destination = if (c.len > 0) c.sender() else null, .signature = signature });
        if (!c.waiting()) w.overflow = true;
        return w;
    }
};

// ---- serving objects ----

/// What a handler may fail with. `BadMessage` (an argument out of range, say) becomes the
/// `InvalidArgs` error for the caller; for anything else, the handler answers itself.
pub const HandlerError = wire.Error;

/// One method of an interface.
pub const Method = struct {
    /// Its name.
    name: []const u8,
    /// The arguments' signature. A call with any other signature gets `InvalidArgs` and never
    /// reaches the handler, so the handler may read the arguments without checking types.
    in: []const u8 = "",
    /// The reply's signature (for introspection; the handler writes the reply).
    out: []const u8 = "",
    /// Runs the call. If it neither answers (`Call.reply`, `ok`, `fail`) nor keeps the caller
    /// for later (`Call.later`), an empty reply is sent for it.
    handler: *const fn (ctx: *anyopaque, call: *Call) HandlerError!void,
};

/// One signal of an interface (for introspection; send it with `Conn.signal`).
pub const Signal = struct {
    /// Its name.
    name: []const u8,
    /// Its arguments' signature.
    args: []const u8 = "",
};

/// Who may do what with a property.
pub const Access = enum {
    /// Get only.
    read,
    /// Get and Set.
    readwrite,
};

/// One property of an interface.
pub const Property = struct {
    /// Its name.
    name: []const u8,
    /// Its type: one complete type.
    signature: []const u8,
    /// Read only, or writable too.
    access: Access = .read,
};

/// What `Interface.set` may fail with: `BadMessage` (a value out of range) becomes
/// `InvalidArgs`; `ReadOnly` becomes `PropertyReadOnly`.
pub const SetError = wire.Error || error{ReadOnly};

/// One interface: its methods, signals and properties.
pub const Interface = struct {
    /// Its name, like `org.mpris.MediaPlayer2.Player`.
    name: []const u8,
    /// Its methods.
    methods: []const Method = &.{},
    /// Its signals.
    signals: []const Signal = &.{},
    /// Its properties.
    properties: []const Property = &.{},
    /// Writes property number `index`'s value (only the value: the variant's type is written
    /// before this is called). Must write exactly one value of the property's type.
    get: ?*const fn (ctx: *anyopaque, index: usize, w: *wire.Writer) void = null,
    /// Sets property number `index` from `r`, which holds one value of the property's type
    /// (already checked against it).
    set: ?*const fn (ctx: *anyopaque, index: usize, r: *wire.Reader) SetError!void = null,

    /// The index of the property called `name`.
    pub fn property(i: *const Interface, name: []const u8) ?usize {
        for (i.properties, 0..) |p, at| if (std.mem.eql(u8, p.name, name)) return at;
        return null;
    }

    /// The method called `name`.
    pub fn method(i: *const Interface, name: []const u8) ?*const Method {
        for (i.methods) |*m| if (std.mem.eql(u8, m.name, name)) return m;
        return null;
    }
};

/// One object the app serves.
pub const Object = struct {
    /// Its path, like `/org/mpris/MediaPlayer2`.
    path: []const u8,
    /// Its interfaces (the standard Properties, Introspectable and Peer come on top).
    interfaces: []const *const Interface,
    /// What every handler and property callback of this object gets as `ctx`.
    ctx: *anyopaque,

    /// The interface called `name`.
    pub fn interface(o: *const Object, name: []const u8) ?*const Interface {
        for (o.interfaces) |i| if (std.mem.eql(u8, i.name, name)) return i;
        return null;
    }
};

/// A method call being handled. Answer it once: `reply` and `send`, `ok`, `fail`, or `later`.
pub const Call = struct {
    /// The connection to answer on.
    conn: *Conn,
    /// The call.
    message: *const wire.Message,
    /// The object it is for.
    object: *const Object,
    /// The arguments, already checked against the method's signature.
    args: wire.Reader,
    /// True once answered (or kept for later).
    answered: bool = false,
    /// A reply was started with `reply` and hasn't been sent: a handler that ends now still owes an answer.
    unsent: bool = false,
    /// `send` couldn't send it. Without another answer from the handler the caller gets an error.
    lost: bool = false,

    /// Starts the reply. Write the body, then `send`.
    pub fn reply(call: *Call, signature: []const u8) wire.Writer {
        call.unsent = call.settle();
        return call.conn.reply(call.message, signature);
    }

    /// Sends a reply started with `reply`. Nothing is sent if the caller wanted no reply.
    /// False if it didn't fit: answer with `fail`, or leave it, and the caller gets an error. False
    /// too, and nothing is sent, when the call already had its answer.
    pub fn send(call: *Call, w: *wire.Writer) bool {
        if (!call.unsent) return false;
        const sent = !call.message.wantsReply() or call.conn.send(w);
        call.unsent = !sent;
        call.lost = !sent;
        return sent;
    }

    /// Answers with an empty reply. Nothing happens once the call has its answer.
    pub fn ok(call: *Call) void {
        if (call.settle()) call.conn.replyEmpty(call.message);
    }

    /// Answers with an error, also in place of a reply that was started and not sent. Nothing
    /// happens once the call has its answer.
    pub fn fail(call: *Call, name: []const u8, text: []const u8) void {
        if (call.settle()) call.conn.fail(call.message, name, text);
    }

    /// Keeps the caller to answer later (see `Caller`); no reply is sent now.
    pub fn later(call: *Call) Caller {
        _ = call.settle();
        return .of(call.message);
    }

    /// The call gets its answer now. False if it had one: a caller must never get two.
    fn settle(call: *Call) bool {
        const owed = !call.answered or call.unsent;
        call.answered = true;
        call.unsent = false;
        call.lost = false;
        return owed;
    }
};

/// Dispatches method calls to a set of objects.
pub const Server = struct {
    /// The objects served. The slice and the objects must outlive the server.
    objects: []const *const Object,

    /// The object at `path`.
    pub fn object(s: *const Server, path: []const u8) ?*const Object {
        for (s.objects) |o| if (std.mem.eql(u8, o.path, path)) return o;
        return null;
    }

    /// Handles `m` if it is a method call: runs the method, or answers Properties,
    /// Introspectable and Peer itself, or sends the right error. Returns false for anything
    /// that isn't a call, so the app can look at it.
    pub fn handle(s: *const Server, c: *Conn, m: *const wire.Message) bool {
        if (m.kind != .call) return false;
        s.dispatch(c, m) catch |err| switch (err) {
            error.BadMessage, error.TooBig => c.fail(m, errors.invalid_args, "arguments of the wrong type"),
        };
        return true;
    }

    fn dispatch(s: *const Server, c: *Conn, m: *const wire.Message) wire.Error!void {
        const eq = std.mem.eql;
        if (eq(u8, m.interface, peer_interface)) return peer(c, m);
        if (eq(u8, m.interface, introspectable_interface)) {
            if (!eq(u8, m.member, "Introspect")) return c.fail(m, errors.unknown_method, "no such method");
            return s.introspect(c, m);
        }
        const o = s.object(m.path) orelse {
            if (m.interface.len == 0 and eq(u8, m.member, "Introspect")) return s.introspect(c, m);
            return c.fail(m, errors.unknown_object, "no such object");
        };
        if (eq(u8, m.interface, properties_interface)) return propertiesCall(c, m, o);
        const found: ?*const Method = if (m.interface.len == 0) blk: {
            // No interface named: find the method by name, as the spec allows.
            for (o.interfaces) |i| if (i.method(m.member)) |method| break :blk method;
            if (eq(u8, m.member, "Ping") or eq(u8, m.member, "GetMachineId")) return peer(c, m);
            if (eq(u8, m.member, "Introspect")) return s.introspect(c, m);
            break :blk null;
        } else blk: {
            const i = o.interface(m.interface) orelse return c.fail(m, errors.unknown_interface, "no such interface");
            break :blk i.method(m.member);
        };
        const method = found orelse return c.fail(m, errors.unknown_method, "no such method");
        if (!eq(u8, m.signature, method.in)) return c.fail(m, errors.invalid_args, "arguments of the wrong type");
        var call: Call = .{ .conn = c, .message = m, .object = o, .args = m.body() };
        method.handler(o.ctx, &call) catch |err| {
            if (!call.answered or (call.unsent and !call.lost)) return err;
        };
        if (call.unsent) return c.fail(m, errors.failed, if (call.lost) "the answer didn't fit" else "the answer was never sent");
        if (!call.answered) c.replyEmpty(m);
    }

    fn peer(c: *Conn, m: *const wire.Message) wire.Error!void {
        if (std.mem.eql(u8, m.member, "Ping")) {
            if (m.signature.len != 0) return error.BadMessage;
            return c.replyEmpty(m);
        }
        if (std.mem.eql(u8, m.member, "GetMachineId")) {
            if (m.signature.len != 0) return error.BadMessage;
            var buf: [64]u8 = undefined;
            const id = os.private_file.read("/etc/machine-id", &buf) catch return c.fail(m, errors.failed, "no machine id");
            var w = c.reply(m, "s");
            w.string(std.mem.trim(u8, id, " \n"));
            if (m.wantsReply()) _ = c.send(&w);
            return;
        }
        c.fail(m, errors.unknown_method, "no such method");
    }

    /// The property `name` of `o`'s interface `from`, or with an empty `from` (which the spec allows) of the first
    /// interface that has one of that name.
    fn named(o: *const Object, from: []const u8, name: []const u8) error{ NoInterface, NoProperty }!struct { *const Interface, usize } {
        if (from.len > 0) {
            const i = o.interface(from) orelse return error.NoInterface;
            return .{ i, i.property(name) orelse return error.NoProperty };
        }
        for (o.interfaces) |i| if (i.property(name)) |at| return .{ i, at };
        return error.NoProperty;
    }

    fn propertiesCall(c: *Conn, m: *const wire.Message, o: *const Object) wire.Error!void {
        const eq = std.mem.eql;
        var r = m.body();
        if (eq(u8, m.member, "Get")) {
            if (!eq(u8, m.signature, "ss")) return error.BadMessage;
            const i, const at = named(o, try r.string(), try r.string()) catch |err| return switch (err) {
                error.NoInterface => c.fail(m, errors.unknown_interface, "no such interface"),
                error.NoProperty => c.fail(m, errors.unknown_property, "no such property"),
            };
            const get = i.get orelse return c.fail(m, errors.unknown_property, "no such property");
            var w = c.reply(m, "v");
            w.variant(i.properties[at].signature);
            get(o.ctx, at, &w);
            if (m.wantsReply() and !c.send(&w)) c.fail(m, errors.failed, "the value didn't fit");
        } else if (eq(u8, m.member, "GetAll")) {
            if (!eq(u8, m.signature, "s")) return error.BadMessage;
            const name = try r.string();
            const one = o.interface(name);
            if (one == null and name.len > 0) return c.fail(m, errors.unknown_interface, "no such interface");
            var w = c.reply(m, "a{sv}");
            if (one) |i| writeProperties(&w, i, o.ctx, null) else {
                const a = w.beginArray(8);
                for (o.interfaces) |i| if (i.get) |get| for (0..i.properties.len) |at| writeProperty(&w, i, o.ctx, get, at);
                w.endArray(a);
            }
            if (m.wantsReply() and !c.send(&w)) c.fail(m, errors.failed, "the values didn't fit");
        } else if (eq(u8, m.member, "Set")) {
            if (!eq(u8, m.signature, "ssv")) return error.BadMessage;
            const i, const at = named(o, try r.string(), try r.string()) catch |err| return switch (err) {
                error.NoInterface => c.fail(m, errors.unknown_interface, "no such interface"),
                error.NoProperty => c.fail(m, errors.unknown_property, "no such property"),
            };
            const sig = try r.variant();
            const p = i.properties[at];
            const set = i.set orelse return c.fail(m, errors.property_read_only, "it can't be set");
            if (p.access != .readwrite) return c.fail(m, errors.property_read_only, "it can't be set");
            if (!eq(u8, sig, p.signature)) return c.fail(m, errors.invalid_args, "a value of the wrong type");
            set(o.ctx, at, &r) catch |err| return switch (err) {
                error.ReadOnly => c.fail(m, errors.property_read_only, "it can't be set now"),
                error.BadMessage, error.TooBig => c.fail(m, errors.invalid_args, "a value out of range"),
            };
            c.replyEmpty(m);
        } else c.fail(m, errors.unknown_method, "no such method");
    }

    /// Answers `Introspect` for `m.path`: the object's interfaces, and the paths below it as
    /// child nodes. A path that is neither an object nor above one is `UnknownObject`.
    fn introspect(s: *const Server, c: *Conn, m: *const wire.Message) wire.Error!void {
        if (m.signature.len != 0) return error.BadMessage;
        const o = s.object(m.path);
        if (o == null and !s.hasChildren(m.path)) return c.fail(m, errors.unknown_object, "no such object");
        var w = c.reply(m, "s");
        const text = beginText(&w);
        w.raw(introspection_head);
        w.raw("<node>");
        if (o) |obj| {
            w.raw(standard_interfaces);
            for (obj.interfaces) |i| writeInterface(&w, i);
        }
        s.writeChildren(&w, m.path);
        w.raw("</node>\n");
        endText(&w, text);
        if (!m.wantsReply()) return;
        if (!c.send(&w)) c.fail(m, errors.failed, "the description didn't fit");
    }

    fn hasChildren(s: *const Server, path: []const u8) bool {
        for (s.objects) |o| if (childName(path, o.path) != null) return true;
        return false;
    }

    fn writeChildren(s: *const Server, w: *wire.Writer, path: []const u8) void {
        for (s.objects, 0..) |o, i| {
            const name = childName(path, o.path) orelse continue;
            // Each child once, though several objects may lie below it.
            const seen = for (s.objects[0..i]) |earlier| {
                if (childName(path, earlier.path)) |n| if (std.mem.eql(u8, n, name)) break true;
            } else false;
            if (seen) continue;
            w.raw("<node name=\"");
            w.raw(name);
            w.raw("\"/>");
        }
    }
};

/// The first element of `path` below `parent`: `childName("/org", "/org/mpris/X")` is "mpris".
fn childName(parent: []const u8, path: []const u8) ?[]const u8 {
    const rest = if (std.mem.eql(u8, parent, "/"))
        (if (path.len > 1 and path[0] == '/') path[1..] else return null)
    else if (std.mem.startsWith(u8, path, parent) and path.len > parent.len + 1 and path[parent.len] == '/')
        path[parent.len + 1 ..]
    else
        return null;
    return rest[0 .. std.mem.findScalar(u8, rest, '/') orelse rest.len];
}

/// Writes `a{sv}` of `i`'s properties: all of them (`only` null), or those at the indexes in
/// `only`.
pub fn writeProperties(w: *wire.Writer, i: *const Interface, ctx: *anyopaque, only: ?[]const usize) void {
    const a = w.beginArray(8);
    if (i.get) |get| {
        if (only) |indexes| {
            for (indexes) |at| writeProperty(w, i, ctx, get, at);
        } else for (0..i.properties.len) |at| writeProperty(w, i, ctx, get, at);
    }
    w.endArray(a);
}

fn writeProperty(w: *wire.Writer, i: *const Interface, ctx: *anyopaque, get: *const fn (*anyopaque, usize, *wire.Writer) void, at: usize) void {
    w.beginStruct();
    w.string(i.properties[at].name);
    w.variant(i.properties[at].signature);
    get(ctx, at, w);
}

/// Sends `PropertiesChanged` for `o`'s interface `i`: the properties at `changed` with their
/// new values, and the names of those at `invalidated` (changed, value not sent). False if it
/// didn't fit.
pub fn propertiesChanged(c: *Conn, o: *const Object, i: *const Interface, changed: []const usize, invalidated: []const usize) bool {
    var w = c.signal(o.path, properties_interface, "PropertiesChanged", "sa{sv}as");
    w.string(i.name);
    writeProperties(&w, i, o.ctx, changed);
    const names = w.beginArray(4);
    for (invalidated) |at| w.string(i.properties[at].name);
    w.endArray(names);
    return c.send(&w);
}

// ---- introspection text ----

/// The DOCTYPE line every introspection document starts with.
pub const introspection_head = "<!DOCTYPE node PUBLIC \"-//freedesktop//DTD D-BUS Object Introspection 1.0//EN\" \"http://www.freedesktop.org/standards/dbus/1.0/introspect.dtd\">\n";

const standard_interfaces =
    \\<interface name="org.freedesktop.DBus.Peer"><method name="Ping"/><method name="GetMachineId"><arg type="s" direction="out"/></method></interface>
    \\<interface name="org.freedesktop.DBus.Introspectable"><method name="Introspect"><arg type="s" direction="out"/></method></interface>
    \\<interface name="org.freedesktop.DBus.Properties"><method name="Get"><arg type="s" direction="in"/><arg type="s" direction="in"/><arg type="v" direction="out"/></method><method name="GetAll"><arg type="s" direction="in"/><arg type="a{sv}" direction="out"/></method><method name="Set"><arg type="s" direction="in"/><arg type="s" direction="in"/><arg type="v" direction="in"/></method><signal name="PropertiesChanged"><arg type="s"/><arg type="a{sv}"/><arg type="as"/></signal></interface>
    \\
;

/// A string being written piece by piece: its length word is filled in by `endText`.
const Text = struct { length_at: usize, start: usize };

fn beginText(w: *wire.Writer) Text {
    w.uint32(0);
    return .{ .length_at = w.len -| 4, .start = w.len };
}

fn endText(w: *wire.Writer, t: Text) void {
    if (w.overflow) return;
    std.mem.writeInt(u32, w.buf[t.length_at..][0..4], @intCast(w.len - t.start), w.order);
    w.byte(0);
}

fn writeInterface(w: *wire.Writer, i: *const Interface) void {
    w.raw("<interface name=\"");
    w.raw(i.name);
    w.raw("\">");
    for (i.methods) |m| {
        w.raw("<method name=\"");
        w.raw(m.name);
        w.raw("\">");
        writeArgs(w, m.in, "in");
        writeArgs(w, m.out, "out");
        w.raw("</method>");
    }
    for (i.signals) |s| {
        w.raw("<signal name=\"");
        w.raw(s.name);
        w.raw("\">");
        writeArgs(w, s.args, null);
        w.raw("</signal>");
    }
    for (i.properties) |p| {
        w.raw("<property name=\"");
        w.raw(p.name);
        w.raw("\" type=\"");
        w.raw(p.signature);
        w.raw(if (p.access == .read) "\" access=\"read\"/>" else "\" access=\"readwrite\"/>");
    }
    w.raw("</interface>\n");
}

fn writeArgs(w: *wire.Writer, signature: []const u8, direction: ?[]const u8) void {
    var rest = signature;
    while (rest.len > 0) {
        const one = wire.singleLength(rest);
        if (one == 0) return;
        w.raw("<arg type=\"");
        w.raw(rest[0..one]);
        if (direction) |d| {
            w.raw("\" direction=\"");
            w.raw(d);
        }
        w.raw("\"/>");
        rest = rest[one..];
    }
}

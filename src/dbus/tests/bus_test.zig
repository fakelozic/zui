//! Tests of the bus helpers and the object server, against the in-process fake bus.

const std = @import("std");
const os = @import("os");
const wire = @import("../wire.zig");
const conn = @import("../conn.zig");
const bus = @import("../bus.zig");
const fake_bus = @import("../testing.zig");
const testing = std.testing;
const Conn = conn.Conn;

var fake: fake_bus.FakeBus = .{};
var mem: fake_bus.TestBuffers = .{};

fn start(c: *Conn) !void {
    fake = .{};
    try fake.start(c, mem.buffers());
    _ = try fake_bus.nextOf(c); // NameAcquired
}

test "names: RequestName and its answer, only from the bus; ReleaseName; GetNameOwner" {
    var c: Conn = undefined;
    try start(&c);
    defer fake.stop(&c);
    const serial = bus.requestName(&c, "org.example.App", bus.name_flags.do_not_queue).?;
    const req = try fake.receive();
    try testing.expect(req.is(bus.bus_name, "RequestName"));
    var r = req.body();
    try testing.expectEqualStrings("org.example.App", try r.string());
    try testing.expectEqual(bus.name_flags.do_not_queue, try r.uint32());
    try testing.expect(fake.serveBus(&req));
    const answer = try c.waitReply(serial, fake_bus.timeout_ns);
    const result = bus.requestNameReply(&answer).?;
    try testing.expectEqual(bus.RequestNameReply.primary_owner, result);
    try testing.expect(result.owned());
    try testing.expectEqualStrings(":1.7", fake.ownerOf("org.example.App").?);

    // The same answer from anyone else, or as an error, is no answer.
    var forged = fake.replyFrom(":1.66", &req, "u");
    forged.uint32(1);
    fake.send(&forged);
    const f = try fake_bus.nextOf(&c);
    try testing.expect(bus.requestNameReply(&f) == null);
    fake.failWith(&req, bus.errors.access_denied, "no");
    const e = try fake_bus.nextOf(&c);
    try testing.expect(bus.requestNameReply(&e) == null);
    try testing.expect(!(@as(bus.RequestNameReply, .exists)).owned());

    const owner_serial = bus.getNameOwner(&c, "org.example.App").?;
    try testing.expect(try fake.serveAll() == 1);
    const owner = try c.waitReply(owner_serial, fake_bus.timeout_ns);
    var or_ = owner.body();
    try testing.expectEqualStrings(":1.7", try or_.string());

    _ = bus.releaseName(&c, "org.example.App").?;
    try testing.expect(try fake.serveAll() == 1);
    try testing.expect(fake.ownerOf("org.example.App") == null);
    const nobody = bus.getNameOwner(&c, "org.example.App").?;
    _ = try fake.serveAll();
    const none = try c.waitReply(nobody, fake_bus.timeout_ns);
    try testing.expectEqualStrings(bus.errors.name_has_no_owner, none.error_name);
}

test "match rules are quoted, and AddMatch and RemoveMatch carry them" {
    var buf: [256]u8 = undefined;
    try testing.expectEqualStrings(
        "type='signal',sender='org.freedesktop.DBus',interface='org.freedesktop.DBus',member='NameOwnerChanged',arg0='org.kde.StatusNotifierWatcher'",
        try bus.matchRule(&buf, .{ .sender = bus.bus_name, .interface = bus.bus_name, .member = "NameOwnerChanged", .arg0 = "org.kde.StatusNotifierWatcher" }),
    );
    try testing.expectEqualStrings("arg0='it'\\''s'", try bus.matchRule(&buf, .{ .type = null, .arg0 = "it's" }));
    // Keys come in a fixed order, whatever order the fields are given in.
    try testing.expectEqualStrings("type='method_call',path='/x',path_namespace='/org',destination=':1.2',arg0namespace='org.a'", try bus.matchRule(&buf, .{ .type = "method_call", .path_namespace = "/org", .destination = ":1.2", .arg0namespace = "org.a", .path = "/x" }));
    var tiny: [10]u8 = undefined;
    try testing.expectError(error.NoSpaceLeft, bus.matchRule(&tiny, .{ .member = "LongerThanTen" }));

    var c: Conn = undefined;
    try start(&c);
    defer fake.stop(&c);
    _ = bus.addMatch(&c, .{ .interface = "org.example.I", .member = "Changed" }).?;
    _ = bus.removeMatch(&c, .{ .interface = "org.example.I", .member = "Changed" }).?;
    try testing.expectEqual(@as(usize, 2), try fake.serveAll());
    try testing.expectEqualStrings("type='signal',interface='org.example.I',member='Changed'", fake.match(0));
    var long: [600]u8 = @splat('x');
    try testing.expect(bus.addMatch(&c, .{ .member = &long }) == null);
}

test "NameOwnerChanged is read only from the bus" {
    var c: Conn = undefined;
    try start(&c);
    defer fake.stop(&c);
    for ([_][]const u8{ ":1.66", bus.bus_name }) |sender| {
        var s = fake.signal(sender, bus.bus_path, bus.bus_name, "NameOwnerChanged", "sss");
        s.string("org.kde.StatusNotifierWatcher");
        s.string("");
        s.string(":1.9");
        fake.send(&s);
    }
    const spoofed = try fake_bus.nextOf(&c);
    try testing.expect(bus.nameOwnerChanged(&spoofed) == null);
    const real = try fake_bus.nextOf(&c);
    const change = bus.nameOwnerChanged(&real).?;
    try testing.expectEqualStrings("org.kde.StatusNotifierWatcher", change.name);
    try testing.expectEqualStrings("", change.old);
    try testing.expectEqualStrings(":1.9", change.new);
}

fn answerOf(buf: []u8, kind: wire.Kind, reply_serial: u32, sender: []const u8) !wire.Message {
    var w: wire.Writer = .{ .buf = buf };
    wire.begin(&w, kind, wire.no_reply, 9, .{ .reply_serial = reply_serial, .sender = sender, .error_name = if (kind == .failure) "org.example.E" else null });
    wire.finish(&w);
    return wire.parse(buf[0..w.len]);
}

test "Pending matches answers to calls, believes the bus only from the bus, and is bounded" {
    const Tag = enum { name, register, notify };
    var p: bus.Pending(Tag, 3) = .{};
    try testing.expect(!p.expect(null, .notify));
    try testing.expect(p.expectFromBus(5, .name));
    try testing.expect(p.expect(6, .register));
    try testing.expect(p.expect(7, .notify));
    try testing.expect(!p.expect(8, .notify));
    var buf: [128]u8 align(8) = undefined;
    // Not from the bus: the name's answer doesn't count, and stays expected.
    try testing.expect(p.take(&try answerOf(&buf, .reply, 5, ":1.66")) == null);
    try testing.expectEqual(Tag.name, p.take(&try answerOf(&buf, .reply, 5, bus.bus_name)).?);
    try testing.expectEqual(Tag.register, p.take(&try answerOf(&buf, .failure, 6, ":1.3")).?);
    try testing.expect(p.take(&try answerOf(&buf, .reply, 6, ":1.3")) == null);
    try testing.expectEqual(@as(usize, 1), p.len());
    // Known to be asked of ":1.3": no one else is believed, and the call stays expected.
    try testing.expect(p.takeFrom(&try answerOf(&buf, .reply, 7, ":1.66"), ":1.3") == null);
    try testing.expectEqual(Tag.notify, p.takeFrom(&try answerOf(&buf, .reply, 7, ":1.3"), ":1.3").?);
    // The bus answers for a program that has gone.
    try testing.expect(p.expect(7, .notify));
    try testing.expectEqual(Tag.notify, p.takeFrom(&try answerOf(&buf, .failure, 7, bus.bus_name), ":1.3").?);
    try testing.expect(p.expect(7, .notify));
    p.forget(.notify);
    try testing.expectEqual(@as(usize, 0), p.len());
    try testing.expect(p.take(&try answerOf(&buf, .reply, 7, ":1.3")) == null);
}

// ---- an object served through `Server` ----

/// More than the connection has room for.
const mem_size = 1 << 20;

const Counter = struct {
    count: i32 = 0,
    name_buf: [32]u8 = undefined,
    name_len: usize = 0,
    kept: bus.Caller = .{},

    fn from(ctx: *anyopaque) *Counter {
        return @ptrCast(@alignCast(ctx));
    }

    fn add(ctx: *anyopaque, call: *bus.Call) bus.HandlerError!void {
        const self = from(ctx);
        const by = try call.args.int32();
        if (by < 0) return error.BadMessage;
        self.count += by;
        var w = call.reply("i");
        w.int32(self.count);
        _ = call.send(&w);
    }

    fn reset(ctx: *anyopaque, call: *bus.Call) bus.HandlerError!void {
        _ = call;
        from(ctx).count = 0;
    }

    fn later(ctx: *anyopaque, call: *bus.Call) bus.HandlerError!void {
        from(ctx).kept = call.later();
    }

    /// Starts its answer, then finds the argument wrong.
    fn half(ctx: *anyopaque, call: *bus.Call) bus.HandlerError!void {
        _ = ctx;
        _ = call.reply("i");
        return error.BadMessage;
    }

    /// An answer bigger than any message; then, for 1, an error that says so, and for 2, one that isn't needed.
    fn huge(ctx: *anyopaque, call: *bus.Call) bus.HandlerError!void {
        _ = ctx;
        const then = try call.args.int32();
        var w = call.reply("s");
        w.string(&(@as([mem_size]u8, @splat('x'))));
        const sent = call.send(&w);
        std.debug.assert(!sent);
        if (then == 1) call.fail(bus.errors.access_denied, "too much");
        if (then == 2) return error.BadMessage;
        if (then == 3) call.ok();
    }

    /// Answers over and over.
    fn twice(ctx: *anyopaque, call: *bus.Call) bus.HandlerError!void {
        _ = ctx;
        call.ok();
        call.fail(bus.errors.access_denied, "no");
        call.ok();
        return error.BadMessage;
    }

    /// Answers, then starts another answer and sends that too.
    fn again(ctx: *anyopaque, call: *bus.Call) bus.HandlerError!void {
        _ = ctx;
        call.ok();
        var w = call.reply("i");
        w.int32(2);
        const sent = call.send(&w);
        std.debug.assert(!sent);
        return error.BadMessage;
    }

    /// Starts its answer and forgets to send it.
    fn started(ctx: *anyopaque, call: *bus.Call) bus.HandlerError!void {
        _ = ctx;
        _ = call.reply("i");
    }

    fn refuse(ctx: *anyopaque, call: *bus.Call) bus.HandlerError!void {
        _ = ctx;
        call.fail(bus.errors.access_denied, "not you");
    }

    fn get(ctx: *anyopaque, index: usize, w: *wire.Writer) void {
        const self = from(ctx);
        switch (index) {
            0 => w.int32(self.count),
            1 => w.string(self.name_buf[0..self.name_len]),
            else => w.value("as", &[_][]const u8{ "a", "b" }),
        }
    }

    fn set(ctx: *anyopaque, index: usize, r: *wire.Reader) bus.SetError!void {
        const self = from(ctx);
        if (index != 1) return error.ReadOnly;
        const text = try r.string();
        if (text.len > self.name_buf.len) return error.BadMessage;
        @memcpy(self.name_buf[0..text.len], text);
        self.name_len = text.len;
    }

    const interface: bus.Interface = .{
        .name = "org.example.Counter",
        .methods = &.{
            .{ .name = "Add", .in = "i", .out = "i", .handler = add },
            .{ .name = "Reset", .handler = reset },
            .{ .name = "Later", .handler = later },
            .{ .name = "Refuse", .handler = refuse },
            .{ .name = "Half", .handler = half },
            .{ .name = "Huge", .in = "i", .out = "s", .handler = huge },
            .{ .name = "Twice", .handler = twice },
            .{ .name = "Again", .handler = again },
            .{ .name = "Started", .handler = started },
        },
        .signals = &.{.{ .name = "Changed", .args = "i" }},
        .properties = &.{
            .{ .name = "Count", .signature = "i" },
            .{ .name = "Name", .signature = "s", .access = .readwrite },
            .{ .name = "Tags", .signature = "as", .access = .readwrite },
        },
        .get = get,
        .set = set,
    };
};

const Served = struct {
    counter: Counter = .{},
    object: bus.Object = undefined,
    other: bus.Object = undefined,
    objects: [2]*const bus.Object = undefined,
    server: bus.Server = undefined,

    fn init(s: *Served) void {
        s.* = .{};
        s.object = .{ .path = "/org/example/Counter", .interfaces = &.{&Counter.interface}, .ctx = &s.counter };
        s.other = .{ .path = "/org/example/deep/Other", .interfaces = &.{}, .ctx = &s.counter };
        s.objects = .{ &s.object, &s.other };
        s.server = .{ .objects = &s.objects };
    }
};

var served: Served = .{};

/// Sends a call from a peer, lets the client's server handle it, and returns the answer (or
/// null when none came).
fn roundTrip(c: *Conn, path: []const u8, interface: ?[]const u8, member: []const u8, signature: []const u8, args: anytype, flags: u8) !?wire.Message {
    var serial: u32 = 0;
    var w = fake.callFrom(":1.50", path, interface, member, signature, &serial);
    if (flags != 0) w.buf[2] = flags;
    inline for (args) |a| {
        switch (@TypeOf(a)) {
            i32 => w.int32(a),
            else => w.string(a),
        }
    }
    fake.send(&w);
    const m = try fake_bus.nextOfKind(c, .call);
    try testing.expect(served.server.handle(c, &m));
    if (!try fake.pending()) return null;
    const got = try fake.receive();
    try testing.expectEqual(serial, got.reply_serial);
    return got;
}

fn expectError(got: ?wire.Message, name: []const u8) !void {
    try testing.expectEqual(wire.Kind.failure, got.?.kind);
    try testing.expectEqualStrings(name, got.?.error_name);
}

test "a method that fails after starting its answer is answered with the error" {
    var c: Conn = undefined;
    try start(&c);
    defer fake.stop(&c);
    served.init();
    try expectError(try roundTrip(&c, "/org/example/Counter", "org.example.Counter", "Half", "", .{}, 0), bus.errors.invalid_args);
}

test "a caller gets one answer: an error when the answer doesn't fit, and never two" {
    var c: Conn = undefined;
    try start(&c);
    defer fake.stop(&c);
    served.init();
    const path = "/org/example/Counter";
    try expectError(try roundTrip(&c, path, "org.example.Counter", "Huge", "i", .{@as(i32, 0)}, 0), bus.errors.failed);
    try testing.expect(!try fake.pending());
    try expectError(try roundTrip(&c, path, "org.example.Counter", "Huge", "i", .{@as(i32, 1)}, 0), bus.errors.access_denied);
    try testing.expect(!try fake.pending());
    try expectError(try roundTrip(&c, path, "org.example.Counter", "Huge", "i", .{@as(i32, 2)}, 0), bus.errors.failed);
    try testing.expect(!try fake.pending());
    const empty = (try roundTrip(&c, path, "org.example.Counter", "Huge", "i", .{@as(i32, 3)}, 0)).?;
    try testing.expectEqual(wire.Kind.reply, empty.kind);
    try testing.expect(!try fake.pending());
    for ([_][]const u8{ "Twice", "Again" }) |name| {
        const once = (try roundTrip(&c, path, "org.example.Counter", name, "", .{}, 0)).?;
        try testing.expectEqual(wire.Kind.reply, once.kind);
        try testing.expectEqualStrings("", once.signature);
        try testing.expect(!try fake.pending());
    }
}

test "a method that starts its answer and never sends it is answered with an error" {
    var c: Conn = undefined;
    try start(&c);
    defer fake.stop(&c);
    served.init();
    try expectError(try roundTrip(&c, "/org/example/Counter", "org.example.Counter", "Started", "", .{}, 0), bus.errors.failed);
    try testing.expect(!try fake.pending());
}

test "a property asked for without an interface is found by its name" {
    var c: Conn = undefined;
    try start(&c);
    defer fake.stop(&c);
    served.init();
    served.counter.count = 7;
    const at = "/org/example/Counter";
    var got = (try roundTrip(&c, at, bus.properties_interface, "Get", "ss", .{ "", "Count" }, 0)).?;
    try testing.expectEqual(wire.Kind.reply, got.kind);
    var r = got.body();
    try testing.expectEqualStrings("i", try r.variant());
    try testing.expectEqual(@as(i32, 7), try r.int32());
    try expectError(try roundTrip(&c, at, bus.properties_interface, "Get", "ss", .{ "", "Nothing" }, 0), bus.errors.unknown_property);
    try expectError(try roundTrip(&c, at, bus.properties_interface, "Get", "ss", .{ "org.example.No", "Count" }, 0), bus.errors.unknown_interface);
    got = (try roundTrip(&c, at, bus.properties_interface, "GetAll", "s", .{""}, 0)).?;
    try testing.expectEqual(wire.Kind.reply, got.kind);
    r = got.body();
    const end = try r.arrayEnd(8);
    try r.alignTo(8);
    try testing.expectEqualStrings("Count", try r.string());
    try testing.expect(end > r.pos);
    // An object with no interfaces has no properties, and says so.
    got = (try roundTrip(&c, "/org/example/deep/Other", bus.properties_interface, "GetAll", "s", .{""}, 0)).?;
    r = got.body();
    try testing.expectEqual(try r.arrayEnd(8), r.pos);
}

test "the server runs methods by path and interface, and answers the wrong ones with errors" {
    var c: Conn = undefined;
    try start(&c);
    defer fake.stop(&c);
    served.init();
    const path = "/org/example/Counter";
    const iface = "org.example.Counter";

    var got = (try roundTrip(&c, path, iface, "Add", "i", .{@as(i32, 5)}, 0)).?;
    try testing.expectEqual(wire.Kind.reply, got.kind);
    var r = got.body();
    try testing.expectEqual(@as(i32, 5), try r.int32());
    try testing.expectEqualStrings(":1.50", got.destination);

    // No interface named: found by its name.
    got = (try roundTrip(&c, path, null, "Add", "i", .{@as(i32, 2)}, 0)).?;
    r = got.body();
    try testing.expectEqual(@as(i32, 7), try r.int32());

    // A handler that answers nothing gets an empty reply sent for it.
    got = (try roundTrip(&c, path, iface, "Reset", "", .{}, 0)).?;
    try testing.expectEqual(wire.Kind.reply, got.kind);
    try testing.expectEqualStrings("", got.signature);
    try testing.expectEqual(@as(i32, 0), served.counter.count);

    try expectError(try roundTrip(&c, path, iface, "Add", "s", .{"five"}, 0), bus.errors.invalid_args);
    try expectError(try roundTrip(&c, path, iface, "Add", "i", .{@as(i32, -1)}, 0), bus.errors.invalid_args);
    try expectError(try roundTrip(&c, path, iface, "Refuse", "", .{}, 0), bus.errors.access_denied);
    try expectError(try roundTrip(&c, path, iface, "Nope", "", .{}, 0), bus.errors.unknown_method);
    try expectError(try roundTrip(&c, path, null, "Nope", "", .{}, 0), bus.errors.unknown_method);
    try expectError(try roundTrip(&c, path, "org.example.Nothing", "Add", "i", .{@as(i32, 1)}, 0), bus.errors.unknown_interface);
    try expectError(try roundTrip(&c, "/nowhere", iface, "Add", "i", .{@as(i32, 1)}, 0), bus.errors.unknown_object);

    // No reply wanted: none is sent, the method still runs.
    try testing.expect(try roundTrip(&c, path, iface, "Add", "i", .{@as(i32, 3)}, wire.no_reply) == null);
    try testing.expectEqual(@as(i32, 3), served.counter.count);
    try testing.expect(try roundTrip(&c, path, iface, "Nope", "", .{}, wire.no_reply) == null);

    // Kept for later: no answer now, the right one when the app gives it.
    try testing.expect(try roundTrip(&c, path, iface, "Later", "", .{}, 0) == null);
    try testing.expect(served.counter.kept.waiting());
    try testing.expectEqualStrings(":1.50", served.counter.kept.sender());
    served.counter.kept.fail(&c, bus.errors.failed, "busy");
    const late = try fake.receive();
    try testing.expectEqual(served.counter.kept.serial, late.reply_serial);
    try testing.expectEqualStrings(bus.errors.failed, late.error_name);
    served.counter.kept.ok(&c);
    try testing.expectEqual(wire.Kind.reply, (try fake.receive()).kind);
    var lw = served.counter.kept.reply(&c, "u");
    lw.uint32(9);
    try testing.expect(c.send(&lw));
    const late_body = try fake.receive();
    var lr = late_body.body();
    try testing.expectEqual(@as(u32, 9), try lr.uint32());

    // Kept, but nobody waits: an answer with a body isn't sent either.
    try testing.expect(try roundTrip(&c, path, iface, "Later", "", .{}, wire.no_reply) == null);
    try testing.expect(!served.counter.kept.waiting());
    var none = served.counter.kept.reply(&c, "u");
    none.uint32(9);
    try testing.expect(!c.send(&none));

    // Not a call: left to the app.
    var s = fake.signal(":1.50", path, iface, "Changed", "i");
    s.int32(1);
    fake.send(&s);
    const sig = try fake_bus.nextOfKind(&c, .signal);
    try testing.expect(!served.server.handle(&c, &sig));
}

test "Properties: Get, GetAll, Set, and PropertiesChanged" {
    var c: Conn = undefined;
    try start(&c);
    defer fake.stop(&c);
    served.init();
    served.counter.count = 41;
    const path = "/org/example/Counter";
    const props = bus.properties_interface;

    var got = (try roundTrip(&c, path, props, "Get", "ss", .{ "org.example.Counter", "Count" }, 0)).?;
    try testing.expectEqualStrings("v", got.signature);
    var r = got.body();
    try testing.expectEqualStrings("i", try r.variant());
    try testing.expectEqual(@as(i32, 41), try r.int32());

    var serial: u32 = 0;
    var w = fake.callFrom(":1.50", path, props, "Set", "ssv", &serial);
    w.string("org.example.Counter");
    w.string("Name");
    w.variant("s");
    w.string("abacus");
    fake.send(&w);
    var m = try fake_bus.nextOfKind(&c, .call);
    try testing.expect(served.server.handle(&c, &m));
    got = try fake.receive();
    try testing.expectEqual(wire.Kind.reply, got.kind);
    try testing.expectEqualStrings("abacus", served.counter.name_buf[0..served.counter.name_len]);

    // Set with a value of the wrong type, a read-only property, an unknown one, and a value the
    // app refuses.
    const cases = [_]struct { name: []const u8, sig: []const u8, err: []const u8 }{
        .{ .name = "Name", .sig = "i", .err = bus.errors.invalid_args },
        .{ .name = "Count", .sig = "i", .err = bus.errors.property_read_only },
        .{ .name = "Missing", .sig = "i", .err = bus.errors.unknown_property },
        .{ .name = "Tags", .sig = "as", .err = bus.errors.property_read_only },
    };
    for (cases) |case| {
        w = fake.callFrom(":1.50", path, props, "Set", "ssv", &serial);
        w.string("org.example.Counter");
        w.string(case.name);
        w.variant(case.sig);
        if (case.sig[0] == 'i') w.int32(1) else w.value("as", &[_][]const u8{"x"});
        fake.send(&w);
        m = try fake_bus.nextOfKind(&c, .call);
        try testing.expect(served.server.handle(&c, &m));
        try expectError(try fake.receive(), case.err);
    }
    w = fake.callFrom(":1.50", path, props, "Set", "ssv", &serial);
    w.string("org.example.Counter");
    w.string("Name");
    w.variant("s");
    w.string("a name far too long for the thirty-two bytes it has");
    fake.send(&w);
    m = try fake_bus.nextOfKind(&c, .call);
    try testing.expect(served.server.handle(&c, &m));
    try expectError(try fake.receive(), bus.errors.invalid_args);

    got = (try roundTrip(&c, path, props, "GetAll", "s", .{"org.example.Counter"}, 0)).?;
    r = got.body();
    const end = try r.arrayEnd(8);
    var names: [3][]const u8 = undefined;
    var n: usize = 0;
    while (r.pos < end) : (n += 1) {
        try r.alignTo(8);
        names[n] = try r.string();
        try r.skip("v");
    }
    try testing.expectEqual(@as(usize, 3), n);
    try testing.expectEqualStrings("Count", names[0]);
    try testing.expectEqualStrings("Tags", names[2]);

    try expectError(try roundTrip(&c, path, props, "Get", "ss", .{ "org.example.Nothing", "Count" }, 0), bus.errors.unknown_interface);
    try expectError(try roundTrip(&c, path, props, "Get", "ss", .{ "org.example.Counter", "Nothing" }, 0), bus.errors.unknown_property);
    try expectError(try roundTrip(&c, path, props, "GetAll", "s", .{"org.example.Nothing"}, 0), bus.errors.unknown_interface);
    try expectError(try roundTrip(&c, path, props, "Get", "s", .{"org.example.Counter"}, 0), bus.errors.invalid_args);
    try expectError(try roundTrip(&c, path, props, "Frob", "", .{}, 0), bus.errors.unknown_method);

    // PropertiesChanged: the changed values, and the invalidated names.
    try testing.expect(bus.propertiesChanged(&c, &served.object, &Counter.interface, &.{0}, &.{1}));
    const changed = try fake.receive();
    try testing.expect(changed.is(props, "PropertiesChanged"));
    try testing.expectEqualStrings("sa{sv}as", changed.signature);
    try testing.expectEqualStrings(path, changed.path);
    r = changed.body();
    try testing.expectEqualStrings("org.example.Counter", try r.string());
    _ = try r.arrayEnd(8);
    try r.alignTo(8);
    try testing.expectEqualStrings("Count", try r.string());
    try testing.expectEqualStrings("i", try r.variant());
    try testing.expectEqual(@as(i32, 41), try r.int32());
    _ = try r.arrayEnd(4);
    try testing.expectEqualStrings("Name", try r.string());
}

test "introspection is generated from the tables, with child nodes; Peer answers on any object" {
    var c: Conn = undefined;
    try start(&c);
    defer fake.stop(&c);
    served.init();
    const intro = bus.introspectable_interface;

    var got = (try roundTrip(&c, "/org/example/Counter", intro, "Introspect", "", .{}, 0)).?;
    var r = got.body();
    var xml = try r.string();
    try testing.expect(std.mem.startsWith(u8, xml, bus.introspection_head));
    for ([_][]const u8{
        "<interface name=\"org.freedesktop.DBus.Properties\">",
        "<interface name=\"org.example.Counter\">",
        "<method name=\"Add\"><arg type=\"i\" direction=\"in\"/><arg type=\"i\" direction=\"out\"/></method>",
        "<method name=\"Reset\"></method>",
        "<signal name=\"Changed\"><arg type=\"i\"/></signal>",
        "<property name=\"Name\" type=\"s\" access=\"readwrite\"/>",
        "<property name=\"Count\" type=\"i\" access=\"read\"/>",
    }) |piece| {
        if (std.mem.find(u8, xml, piece) == null) {
            std.debug.print("missing: {s}\nin: {s}\n", .{ piece, xml });
            return error.TestUnexpectedResult;
        }
    }
    try testing.expect(std.mem.endsWith(u8, xml, "</node>\n"));

    // Above the objects: only child nodes, each once.
    got = (try roundTrip(&c, "/", intro, "Introspect", "", .{}, 0)).?;
    r = got.body();
    xml = try r.string();
    try testing.expectEqualStrings(bus.introspection_head ++ "<node><node name=\"org\"/></node>\n", xml);
    got = (try roundTrip(&c, "/org/example", intro, "Introspect", "", .{}, 0)).?;
    r = got.body();
    xml = try r.string();
    try testing.expectEqualStrings(bus.introspection_head ++ "<node><node name=\"Counter\"/><node name=\"deep\"/></node>\n", xml);
    // No interface named, still found.
    got = (try roundTrip(&c, "/org", null, "Introspect", "", .{}, 0)).?;
    try testing.expectEqual(wire.Kind.reply, got.kind);
    try expectError(try roundTrip(&c, "/elsewhere", intro, "Introspect", "", .{}, 0), bus.errors.unknown_object);
    try expectError(try roundTrip(&c, "/org", intro, "Frob", "", .{}, 0), bus.errors.unknown_method);

    got = (try roundTrip(&c, "/org/example/Counter", bus.peer_interface, "Ping", "", .{}, 0)).?;
    try testing.expectEqual(wire.Kind.reply, got.kind);
    got = (try roundTrip(&c, "/org/example/Counter", null, "Ping", "", .{}, 0)).?;
    try testing.expectEqual(wire.Kind.reply, got.kind);
    got = (try roundTrip(&c, "/org/example/Counter", bus.peer_interface, "GetMachineId", "", .{}, 0)).?;
    // A machine without /etc/machine-id answers with an error; one with it, with the id.
    var id_buf: [64]u8 = undefined;
    if (os.private_file.read("/etc/machine-id", &id_buf)) |_| {
        try testing.expectEqual(wire.Kind.reply, got.kind);
        r = got.body();
        const id = try r.string();
        try testing.expectEqual(@as(usize, 32), id.len);
    } else |_| try testing.expectEqualStrings(bus.errors.failed, got.error_name);
    try expectError(try roundTrip(&c, "/org/example/Counter", bus.peer_interface, "Ping", "s", .{"x"}, 0), bus.errors.invalid_args);
}

//! Tests of the connection against the in-process fake bus (a socket pair), and, when
//! `dbus-daemon` is installed, against a private one with its own config and socket under
//! `.zig-cache/tmp`. None of them reads the inherited environment or touches the real bus.

const std = @import("std");
const os = @import("os");
const wire = @import("../wire.zig");
const conn = @import("../conn.zig");
const bus = @import("../bus.zig");
const fake_bus = @import("../testing.zig");
const sys = os.sys;
const linux = std.os.linux;
const testing = std.testing;
const Conn = conn.Conn;
const FakeBus = fake_bus.FakeBus;

// Statics: the fake and the buffers are large, and one test runs at a time.
var fake: FakeBus = .{};
var mem: fake_bus.TestBuffers = .{};

fn startFake(c: *Conn) !void {
    fake = .{};
    try fake.start(c, mem.buffers());
}

test "the sign-in, Hello and the unique name, then the bus's first signal" {
    var c: Conn = undefined;
    try startFake(&c);
    defer fake.stop(&c);
    try testing.expect(c.ready());
    try testing.expectEqualStrings(":1.7", c.uniqueName().?);
    // NameAcquired came after Hello's answer, and waits for `next`.
    const m = try fake_bus.nextOf(&c);
    try testing.expect(m.is(conn.bus_name, "NameAcquired"));
    try testing.expectEqual(wire.Kind.signal, m.kind);
}

test "messages sent while signing in wait for the OK, and go after BEGIN and Hello" {
    fake = .{};
    const pair = try sys.socketPair();
    fake.fd = pair[1];
    var c: Conn = .init(mem.buffers());
    try c.adopt(pair[0]);
    defer fake.stop(&c);
    try testing.expectEqual(Conn.State.authenticating, c.state);
    try testing.expect(!c.ready());
    // Queued now, before the bus has said anything.
    const early = c.call("org.example.Peer", "/x", "org.example.I", "Early", "s", .{"first"}).?;
    // Not even BEGIN can go before the OK, so nothing is ready to write.
    try testing.expect(!c.wantsWrite());
    try testing.expect(c.out_len > 0);
    try fake.handshake(&c);
    const m = try fake.receive();
    try testing.expect(m.is("org.example.I", "Early"));
    try testing.expectEqual(early, m.serial);
    var r = m.body();
    try testing.expectEqualStrings("first", try r.string());
}

test "a refused sign-in is an error, and so is a bus that hangs up" {
    for ([_][]const u8{ "REJECTED EXTERNAL\r\n", "ERROR\r\n", "DATA\r\n" }) |answer| {
        fake = .{};
        const pair = try sys.socketPair();
        fake.fd = pair[1];
        var c: Conn = .init(mem.buffers());
        try c.adopt(pair[0]);
        _ = try fake.readLine();
        try fake.writeAll(answer);
        var fds = [_]linux.pollfd{c.pollfd()};
        try sys.poll(&fds, fake_bus.timeout_ns);
        try testing.expectError(error.Refused, c.pump(fds[0].revents));
        fake.stop(&c);
    }
    fake = .{};
    const pair = try sys.socketPair();
    fake.fd = pair[1];
    var c: Conn = .init(mem.buffers());
    try c.adopt(pair[0]);
    defer c.close();
    sys.close(fake.fd);
    fake.fd = -1;
    try testing.expectError(error.Closed, c.waitReady(fake_bus.timeout_ns));
}

test "a Hello the bus refuses, or answers with no name, is an error" {
    fake = .{};
    const pair = try sys.socketPair();
    fake.fd = pair[1];
    var c: Conn = .init(mem.buffers());
    try c.adopt(pair[0]);
    defer fake.stop(&c);
    fake.client = &c;
    _ = try fake.readLine();
    try fake.writeAll("OK 0123456789abcdef0123456789abcdef\r\n");
    try fake.settle(&c);
    _ = try fake.readLine();
    const hello = try fake.receive();
    fake.failWith(&hello, "org.freedesktop.DBus.Error.AccessDenied", "no");
    try testing.expectError(error.Refused, c.waitReady(fake_bus.timeout_ns));
}

test "Hello's answer only counts from the bus itself" {
    fake = .{};
    const pair = try sys.socketPair();
    fake.fd = pair[1];
    var c: Conn = .init(mem.buffers());
    try c.adopt(pair[0]);
    defer fake.stop(&c);
    fake.client = &c;
    _ = try fake.readLine();
    try fake.writeAll("OK 0123456789abcdef0123456789abcdef\r\n");
    try fake.settle(&c);
    _ = try fake.readLine();
    const hello = try fake.receive();
    // A peer that answers in the bus's place (with a matching serial) is handed out, not believed.
    var w = fake.replyFrom(":1.99", &hello, "s");
    w.string(":1.666");
    fake.send(&w);
    const m = try fake_bus.nextOf(&c);
    try testing.expectEqualStrings(":1.99", m.sender);
    try testing.expect(c.uniqueName() == null);
}

test "waitReady refuses a bus that sends anything before Hello's answer" {
    fake = .{};
    const pair = try sys.socketPair();
    fake.fd = pair[1];
    var c: Conn = .init(mem.buffers());
    try c.adopt(pair[0]);
    defer fake.stop(&c);
    fake.client = &c;
    _ = try fake.readLine();
    try fake.writeAll("OK 0123456789abcdef0123456789abcdef\r\n");
    try fake.settle(&c);
    _ = try fake.readLine();
    const hello = try fake.receive();
    // A bus answers Hello first; this one sends a signal ahead of the answer. It hit an
    // `unreachable` (zui review 2026-12-09).
    var s = fake.signal(conn.bus_name, conn.bus_path, conn.bus_name, "NameAcquired", "s");
    s.string(":1.7");
    fake.send(&s);
    try testing.expect(fake.serveBus(&hello));
    try testing.expectError(error.Refused, c.waitReady(fake_bus.timeout_ns));
}

test "waiting on a closed connection fails at once instead of sleeping out its timeout" {
    var c: Conn = undefined;
    try startFake(&c);
    defer fake.stop(&c);
    const serial = c.call("org.example.Peer", "/", "org.example.I", "Never", "", .{}).?;
    c.close();
    const start = sys.monoNs();
    try testing.expectError(error.Closed, c.waitReply(serial, 10 * std.time.ns_per_s));
    try testing.expectError(error.Closed, c.waitReady(10 * std.time.ns_per_s));
    try testing.expect(sys.monoNs() - start < std.time.ns_per_s);
}

test "calls and their replies, errors, and replies to calls from others" {
    var c: Conn = undefined;
    try startFake(&c);
    defer fake.stop(&c);
    // A call out, answered by its peer.
    const serial = c.call("org.example.Peer", "/obj", "org.example.I", "Add", "iiasao", .{ @as(i32, 2), @as(i32, 3), &[_][]const u8{ "a", "b" }, &[_][]const u8{"/x"} }).?;
    const m = try fake.receiveOther();
    try testing.expect(m.is("org.example.I", "Add"));
    try testing.expectEqualStrings("org.example.Peer", m.destination);
    try testing.expectEqualStrings("/obj", m.path);
    var r = m.body();
    try testing.expectEqual(@as(i32, 2), try r.int32());
    try testing.expectEqual(@as(i32, 3), try r.int32());
    try r.skip("as");
    try r.skip("ao");
    var w = fake.replyFrom(":1.20", &m, "i");
    w.int32(5);
    fake.send(&w);
    const answer = try c.waitReply(serial, fake_bus.timeout_ns);
    try testing.expectEqual(wire.Kind.reply, answer.kind);
    var ar = answer.body();
    try testing.expectEqual(@as(i32, 5), try ar.int32());

    // beginCall for arguments `call` can't write.
    var call_serial: u32 = 0;
    var cw = c.beginCall("org.example.Peer", "/obj", "org.example.I", "Dict", "a{sv}", &call_serial);
    const a = cw.beginArray(8);
    cw.entry("k", "s", "v");
    cw.endArray(a);
    try testing.expect(c.send(&cw));
    const dict_call = try fake.receiveOther();
    try testing.expectEqual(call_serial, dict_call.serial);
    fake.failFrom(":1.20", &dict_call, "org.example.Error.No", "not today");
    const failed = try c.waitReply(call_serial, fake_bus.timeout_ns);
    try testing.expectEqual(wire.Kind.failure, failed.kind);
    try testing.expectEqualStrings("org.example.Error.No", failed.error_name);

    // A call in: reply, replyEmpty, fail and their "later" forms reach the caller.
    var in_serial: u32 = 0;
    var iw = fake.callFrom(":1.30", "/me", "org.example.Me", "Echo", "s", &in_serial);
    iw.string("ping");
    fake.send(&iw);
    const in = try fake_bus.nextOfKind(&c, .call);
    try testing.expectEqualStrings(":1.30", in.sender);
    var echo = c.reply(&in, "s");
    var ir = in.body();
    echo.string(try ir.string());
    try testing.expect(c.send(&echo));
    const echoed = try fake.receive();
    try testing.expectEqual(wire.Kind.reply, echoed.kind);
    try testing.expectEqual(in_serial, echoed.reply_serial);
    try testing.expectEqualStrings(":1.30", echoed.destination);
    var er = echoed.body();
    try testing.expectEqualStrings("ping", try er.string());

    iw = fake.callFrom(":1.30", "/me", "org.example.Me", "Nothing", "", &in_serial);
    fake.send(&iw);
    const nothing = try fake_bus.nextOfKind(&c, .call);
    c.replyEmpty(&nothing);
    const empty = try fake.receive();
    try testing.expectEqual(in_serial, empty.reply_serial);
    try testing.expectEqualStrings("", empty.signature);

    iw = fake.callFrom(":1.30", "/me", "org.example.Me", "Bad", "", &in_serial);
    fake.send(&iw);
    const bad = try fake_bus.nextOfKind(&c, .call);
    c.fail(&bad, "org.freedesktop.DBus.Error.InvalidArgs", "why");
    const err = try fake.receive();
    try testing.expectEqual(wire.Kind.failure, err.kind);
    try testing.expectEqualStrings("org.freedesktop.DBus.Error.InvalidArgs", err.error_name);
    var errr = err.body();
    try testing.expectEqualStrings("why", try errr.string());

    // No reply wanted: none is sent.
    var quiet: wire.Writer = .{ .buf = &fake.scratch };
    wire.begin(&quiet, .call, wire.no_reply, 99, .{ .sender = ":1.30", .path = "/me", .member = "Quiet" });
    fake.send(&quiet);
    const q = try fake_bus.nextOfKind(&c, .call);
    try testing.expect(!q.wantsReply());
    c.replyEmpty(&q);
    c.fail(&q, "org.example.E", "x");
    try testing.expect(!try fake.pending());

    // Answered later, by sender and serial.
    c.replyEmptyTo(":1.31", 77);
    c.failTo(":1.32", 78, "org.example.E", "later");
    const later = try fake.receive();
    try testing.expectEqual(@as(u32, 77), later.reply_serial);
    try testing.expectEqualStrings(":1.31", later.destination);
    const later_err = try fake.receive();
    try testing.expectEqual(@as(u32, 78), later_err.reply_serial);
    try testing.expectEqualStrings("org.example.E", later_err.error_name);

    // Signals, to everyone and to one peer.
    var s = c.signal("/me", "org.example.Me", "Changed", "u");
    s.uint32(1);
    try testing.expect(c.send(&s));
    var st = c.signalTo(":1.30", "/me", "org.example.Me", "Hi", "");
    try testing.expect(c.send(&st));
    const sig1 = try fake.receive();
    try testing.expect(sig1.is("org.example.Me", "Changed"));
    try testing.expectEqualStrings("", sig1.destination);
    const sig2 = try fake.receive();
    try testing.expectEqualStrings(":1.30", sig2.destination);
}

test "waitReply gives up after its timeout" {
    var c: Conn = undefined;
    try startFake(&c);
    defer fake.stop(&c);
    const serial = c.call("org.example.Peer", "/", "org.example.I", "Never", "", .{}).?;
    try testing.expectError(error.Timeout, c.waitReply(serial, 20 * std.time.ns_per_ms));
}

test "a message too big for the buffer is dropped unread, and the next one still comes" {
    var c: Conn = undefined;
    try startFake(&c);
    defer fake.stop(&c);
    _ = try fake_bus.nextOf(&c); // NameAcquired
    // 100 KiB of body: more than the 64 KiB read buffer.
    var big: [120 * 1024]u8 align(8) = undefined;
    var w: wire.Writer = .{ .buf = &big };
    wire.begin(&w, .signal, 0, 50, .{ .sender = ":1.40", .path = "/", .interface = "org.example.I", .member = "Big", .signature = "ay" });
    const a = w.beginArray(1);
    var chunk: [1024]u8 = @splat(7);
    for (0..100) |_| w.raw(&chunk);
    w.endArray(a);
    wire.finish(&w);
    try testing.expect(!w.overflow);
    // Written in pieces, as the client reads them, so neither end's socket buffer fills.
    var sent: usize = 0;
    while (sent < w.len) {
        const piece = @min(w.len - sent, 16 * 1024);
        try fake.writeAll(big[sent..][0..piece]);
        sent += piece;
        var fds = [_]linux.pollfd{c.pollfd()};
        try sys.poll(&fds, fake_bus.timeout_ns);
        try c.pump(fds[0].revents);
        try testing.expect(try c.next() == null);
    }
    var s = fake.signal(":1.40", "/", "org.example.I", "Small", "");
    fake.send(&s);
    const m = try fake_bus.nextOf(&c);
    try testing.expect(m.is("org.example.I", "Small"));
}

test "an answer too big for the buffer is an error for its call, and the next message still comes" {
    var c: Conn = undefined;
    try startFake(&c);
    defer fake.stop(&c);
    _ = try fake_bus.nextOf(&c); // NameAcquired
    const serial = c.call(":1.40", "/", "org.example.I", "Everything", "", .{}).?;
    var pending: bus.Pending(u8, 4) = .{};
    try testing.expect(pending.expect(serial, 'e'));
    var big: [120 * 1024]u8 align(8) = undefined;
    // From someone else, too: what is too big is still believed only from the program that was asked.
    for ([_][]const u8{ ":1.66", ":1.40" }, 0..) |sender, round| {
        var w: wire.Writer = .{ .buf = &big };
        wire.begin(&w, .reply, wire.no_reply, 50, .{ .reply_serial = serial, .sender = sender, .destination = fake.unique_name, .signature = "ay" });
        const a = w.beginArray(1);
        var chunk: [1024]u8 = @splat(7);
        for (0..100) |_| w.raw(&chunk);
        w.endArray(a);
        wire.finish(&w);
        try testing.expect(!w.overflow);
        // The first piece ends inside the header.
        var sent: usize = 0;
        var answers: usize = 0;
        while (sent < w.len) {
            const piece = @min(w.len - sent, @as(usize, if (sent == 0) 24 else 16 * 1024));
            try fake.writeAll(big[sent..][0..piece]);
            sent += piece;
            var fds = [_]linux.pollfd{c.pollfd()};
            try sys.poll(&fds, fake_bus.timeout_ns);
            try c.pump(fds[0].revents);
            while (try c.next()) |m| {
                answers += 1;
                try testing.expect(sent > 24);
                try testing.expectEqual(wire.Kind.failure, m.kind);
                try testing.expectEqualStrings(conn.too_big, m.error_name);
                try testing.expectEqualStrings(sender, m.sender);
                try testing.expectEqualStrings("", m.signature);
                try testing.expectEqual(if (round == 0) null else @as(?u8, 'e'), pending.takeFrom(&m, ":1.40"));
            }
        }
        try testing.expectEqual(1, answers);
    }
    try testing.expectEqual(0, pending.len());
    var s = fake.signal(":1.40", "/", "org.example.I", "Small", "");
    fake.send(&s);
    const m = try fake_bus.nextOf(&c);
    try testing.expect(m.is("org.example.I", "Small"));
}

test "a message that arrives in pieces comes out whole" {
    var c: Conn = undefined;
    try startFake(&c);
    defer fake.stop(&c);
    _ = try fake_bus.nextOf(&c);
    var buf: [256]u8 align(8) = undefined;
    var w: wire.Writer = .{ .buf = &buf };
    wire.begin(&w, .signal, 0, 51, .{ .sender = ":1.40", .path = "/", .interface = "org.example.I", .member = "Split", .signature = "s" });
    w.string("in two halves");
    wire.finish(&w);
    for ([_]usize{ 1, 15, 16, 17, w.len - 1 }) |cut| {
        try fake.writeAll(buf[0..cut]);
        var fds = [_]linux.pollfd{c.pollfd()};
        try sys.poll(&fds, fake_bus.timeout_ns);
        try c.pump(fds[0].revents);
        try testing.expect(try c.next() == null);
        try fake.writeAll(buf[cut..w.len]);
        const m = try fake_bus.nextOf(&c);
        var r = m.body();
        try testing.expectEqualStrings("in two halves", try r.string());
    }
}

test "a broken message is dropped and the stream goes on; nonsense ends it" {
    var c: Conn = undefined;
    try startFake(&c);
    defer fake.stop(&c);
    _ = try fake_bus.nextOf(&c);
    // Right length, wrong body: dropped.
    var buf: [256]u8 align(8) = undefined;
    var w: wire.Writer = .{ .buf = &buf };
    wire.begin(&w, .signal, 0, 52, .{ .sender = ":1.40", .path = "/", .interface = "org.example.I", .member = "Bad", .signature = "b" });
    w.uint32(7);
    wire.finish(&w);
    try fake.writeAll(buf[0..w.len]);
    var s = fake.signal(":1.40", "/", "org.example.I", "Good", "");
    fake.send(&s);
    const m = try fake_bus.nextOf(&c);
    try testing.expect(m.is("org.example.I", "Good"));
    // A header no message starts with: the connection can't find the next message, so it ends.
    try fake.writeAll("garbage that is not a header at all");
    try testing.expectError(error.BadMessage, fake_bus.nextOf(&c));
}

test "a send that doesn't fit, or a writer that overflowed, is refused whole" {
    fake = .{};
    var in: [4096]u8 = undefined;
    var out: [512]u8 = undefined;
    var scratch: [1024]u8 = undefined;
    var c: Conn = undefined;
    try fake.start(&c, .{ .in = &in, .out = &out, .scratch = &scratch });
    defer fake.stop(&c);
    var w = c.writer();
    wire.begin(&w, .signal, 0, c.nextSerial(), .{ .path = "/", .interface = "org.example.I", .member = "Huge", .signature = "s" });
    var text: [2000]u8 = @splat('x');
    w.string(&text);
    try testing.expect(w.overflow);
    try testing.expect(!c.send(&w));
    // Fill the out buffer while the socket is full: the fake doesn't read, so stop at the first refusal.
    var refused = false;
    var block: [600]u8 = @splat('y');
    for (0..2000) |_| {
        var sw = c.signal("/", "org.example.I", "Fill", "s");
        sw.string(block[0..400]);
        if (!c.send(&sw)) {
            refused = true;
            break;
        }
    }
    try testing.expect(refused);
    try testing.expect(c.wantsWrite());
    try testing.expect(c.pollEvents() & linux.POLL.OUT != 0);
    // A closed connection sends nothing.
    var cw = c.signal("/", "org.example.I", "Late", "");
    c.close();
    try testing.expect(!c.send(&cw));
    try testing.expect(!c.wantsWrite());
    try testing.expectError(error.Closed, c.fill());
}

test "connect finds a bus listening at a path, and fails where nothing listens" {
    const dir = try os.private_file.testing_dir.make("dbus-connect");
    defer os.private_file.testing_dir.removeTree(dir.slice()) catch {};
    const socket_path = try sys.Path.join(&.{ dir.slice(), "bus" });

    var c: Conn = .init(mem.buffers());
    try testing.expectError(error.NoBus, c.connect(try conn.Address.path(socket_path.slice())));

    // A listening socket, as dbus-daemon has; the fake signs the client in on the accepted end.
    const listener: sys.fd_t = @intCast(try sys.check(linux.socket(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.CLOEXEC, 0)));
    defer sys.close(listener);
    const address = try conn.Address.path(socket_path.slice());
    const bound = linux.bind(listener, @ptrCast(&address.sockaddr), address.len);
    // Android's SELinux refuses socket files to the adb shell, where these tests also run
    // (scripts/android-tests.sh; logcat shows the avc denial).
    if (@import("builtin").abi.isAndroid() and linux.errno(bound) == .ACCES) return error.SkipZigTest;
    _ = try sys.check(bound);
    _ = try sys.check(linux.listen(listener, 4));
    // Through the environment, as an app does it: the address variable wins, and each of its
    // entries is tried in turn: nothing listens at the first (zui review 2026-12-11, ZUI-23).
    var value: [320]u8 = undefined;
    const dead = try std.fmt.bufPrintSentinel(&value, "DBUS_SESSION_BUS_ADDRESS=tcp:host=x;unix:path={s}/gone", .{dir.slice()}, 0);
    try testing.expectError(error.NoBus, c.connectSession(.{ .block = &[_:null]?[*:0]const u8{dead.ptr} }));
    const entry = try std.fmt.bufPrintSentinel(&value, "DBUS_SESSION_BUS_ADDRESS=unix:path={s}/gone;unix:path={s}", .{ dir.slice(), socket_path.slice() }, 0);
    const block = [_:null]?[*:0]const u8{ entry.ptr, "XDG_RUNTIME_DIR=/nonexistent" };
    try c.connectSession(.{ .block = &block });
    defer c.close();
    const accepted: sys.fd_t = @intCast(try sys.check(linux.accept4(listener, null, null, linux.SOCK.CLOEXEC)));
    fake = .{ .fd = accepted };
    defer {
        sys.close(fake.fd);
        fake.fd = -1;
    }
    try fake.handshake(&c);
    try testing.expect(c.ready());

    // Set but empty is as good as unset: the runtime folder's bus, which listens at the same path.
    const folder = try std.fmt.bufPrintSentinel(&value, "XDG_RUNTIME_DIR={s}", .{dir.slice()}, 0);
    try c.connectSession(.{ .block = &[_:null]?[*:0]const u8{ "DBUS_SESSION_BUS_ADDRESS=", folder.ptr } });
    try testing.expect(c.state == .authenticating);
}

test "the buffers come from the caller's allocator and go back to it" {
    const b = try conn.Buffers.alloc(testing.allocator, .{ .in = 100, .out = 200, .scratch = 300 });
    defer b.free(testing.allocator);
    try testing.expectEqual(@as(usize, 100), b.in.len);
    try testing.expectEqual(@as(usize, 200), b.out.len);
    try testing.expectEqual(@as(usize, 300), b.scratch.len);
    // Running out of memory half-way frees what was taken.
    var failing = std.testing.FailingAllocator.init(testing.allocator, .{ .fail_index = 1 });
    try testing.expectError(error.OutOfMemory, conn.Buffers.alloc(failing.allocator(), .{}));
    failing = std.testing.FailingAllocator.init(testing.allocator, .{ .fail_index = 2 });
    try testing.expectError(error.OutOfMemory, conn.Buffers.alloc(failing.allocator(), .{}));
}

test "an empty session address is no address: the runtime folder's bus is used" {
    const set = [_:null]?[*:0]const u8{ "DBUS_SESSION_BUS_ADDRESS=", "XDG_RUNTIME_DIR=/run/example" };
    const a = try conn.Address.session(.{ .block = &set });
    try testing.expectEqualStrings("/run/example/bus", std.mem.sliceTo(&a.sockaddr.path, 0));
}

test "serials never repeat 0, and the poll events follow the queue" {
    var c: Conn = .init(mem.buffers());
    c.serial = std.math.maxInt(u32);
    try testing.expectEqual(@as(u32, 1), c.nextSerial());
    try testing.expectEqual(@as(i16, linux.POLL.IN), c.pollEvents());
    try testing.expectEqual(@as(sys.fd_t, -1), c.pollfd().fd);
    try testing.expectError(error.Closed, c.pump(linux.POLL.HUP));
}

test "the private daemon's core limit only ever lowers the caller's" {
    // `prlimit --core=1:1` under a hard limit of 0 fails with EPERM: a hard limit only goes down
    // (zui review 2026-12-09; reproduced with `prlimit --core=0:0 zig build test`).
    try testing.expectEqualStrings("--core=0:0", std.mem.span(fake_bus.coreLimitArg(0)));
    try testing.expectEqualStrings("--core=1:1", std.mem.span(fake_bus.coreLimitArg(1)));
    try testing.expectEqualStrings("--core=1:1", std.mem.span(fake_bus.coreLimitArg(std.math.maxInt(u64))));
}

test "a private dbus-daemon: sign-in, Hello, a name, a call to ourselves through the bus" {
    var daemon = try fake_bus.PrivateDaemon.start("dbus-daemon");
    defer daemon.stop();
    var c: Conn = .init(mem.buffers());
    try c.connect(daemon.address);
    defer c.close();
    try c.waitReady(2 * std.time.ns_per_s);
    const name = c.uniqueName().?;
    try testing.expect(std.mem.startsWith(u8, name, ":1."));

    // A well-known name, granted by the real bus.
    const req = c.call(conn.bus_name, conn.bus_path, conn.bus_name, "RequestName", "su", .{ "io.github.fakelozic.zui.Test", @as(u32, 4) }).?;
    const granted = try c.waitReply(req, 2 * std.time.ns_per_s);
    try testing.expectEqual(wire.Kind.reply, granted.kind);
    try testing.expectEqualStrings(conn.bus_name, granted.sender);
    var gr = granted.body();
    try testing.expectEqual(@as(u32, 1), try gr.uint32());

    // A call to our own name goes out through the bus and comes back to us as a call.
    const ping = c.call("io.github.fakelozic.zui.Test", "/zui", "org.example.Echo", "Say", "s", .{"round trip"}).?;
    var got_call = false;
    const deadline = sys.monoNs() + 2 * std.time.ns_per_s;
    while (!got_call) {
        while (try c.next()) |m| {
            if (m.kind == .call and m.is("org.example.Echo", "Say")) {
                try testing.expectEqualStrings(name, m.sender);
                var r = m.body();
                var w = c.reply(&m, "s");
                w.string(try r.string());
                try testing.expect(c.send(&w));
                got_call = true;
                break;
            }
        }
        if (got_call) break;
        if (sys.monoNs() >= deadline) return error.Timeout;
        var fds = [_]linux.pollfd{c.pollfd()};
        try sys.poll(&fds, 100 * std.time.ns_per_ms);
        try c.pump(fds[0].revents);
    }
    const echoed = try c.waitReply(ping, 2 * std.time.ns_per_s);
    try testing.expectEqual(wire.Kind.reply, echoed.kind);
    var er = echoed.body();
    try testing.expectEqualStrings("round trip", try er.string());

    // A method the bus doesn't have comes back as its error, from the bus.
    const bad = c.call(conn.bus_name, conn.bus_path, conn.bus_name, "NoSuchMethod", "", .{}).?;
    const failed = try c.waitReply(bad, 2 * std.time.ns_per_s);
    try testing.expectEqual(wire.Kind.failure, failed.kind);
    try testing.expectEqualStrings("org.freedesktop.DBus.Error.UnknownMethod", failed.error_name);
}

test "a private dbus-daemon: an answer forged by a third program, with a serial that waits" {
    var daemon = try fake_bus.PrivateDaemon.start("dbus-forged");
    defer daemon.stop();
    const gpa = testing.allocator;
    var conns: [3]Conn = undefined;
    var made: usize = 0;
    var buffers: [3]conn.Buffers = undefined;
    defer for (conns[0..made], buffers[0..made]) |*c, *b| {
        c.close();
        b.free(gpa);
    };
    for (&conns, &buffers) |*c, *b| {
        b.* = try .alloc(gpa, .{});
        c.* = .init(b.*);
        made += 1;
        try c.connect(daemon.address);
        try c.waitReady(2 * std.time.ns_per_s);
    }
    const asks, const asked, const forger = .{ &conns[0], &conns[1], &conns[2] };
    const serial = asks.call(asked.uniqueName().?, "/zui", "org.example.Echo", "Say", "", .{}).?;
    // Everyone's serials are easy to guess: they count from 1.
    const fake_call: wire.Message = .{ .kind = .call, .flags = 0, .serial = serial, .sender = asks.uniqueName().?, .data = "", .body_start = 0 };
    var w = forger.reply(&fake_call, "s");
    w.string("forged");
    try testing.expect(forger.send(&w));
    // Once the bus has answered this, it has passed the forged one on.
    _ = try forger.waitReply(pingBus(forger), 2 * std.time.ns_per_s);
    const deadline = sys.monoNs() + 2 * std.time.ns_per_s;
    const call = while (true) {
        if (try asked.next()) |m| if (m.kind == .call) break m else continue;
        if (sys.monoNs() >= deadline) return error.Timeout;
        var fds = [_]linux.pollfd{asked.pollfd()};
        try sys.poll(&fds, 100 * std.time.ns_per_ms);
        try asked.pump(fds[0].revents);
    };
    w = asked.reply(&call, "s");
    w.string("real");
    try testing.expect(asked.send(&w));
    _ = try asked.waitReply(pingBus(asked), 2 * std.time.ns_per_s);
    // dbus-daemon passes on both, the forged one first (seen 2026-12-24); only the real one is taken.
    var pending: bus.Pending(u8, 2) = .{};
    try testing.expect(pending.expect(serial, 1));
    while (true) {
        const m = try asks.waitReply(serial, 2 * std.time.ns_per_s);
        if (pending.takeFrom(&m, asked.uniqueName()) == null) continue;
        var r = m.body();
        try testing.expectEqualStrings("real", try r.string());
        break;
    }
}

fn pingBus(c: *Conn) u32 {
    return c.call(conn.bus_name, conn.bus_path, "org.freedesktop.DBus.Peer", "Ping", "", .{}).?;
}

/// Reads what the client sent, and the files that came with it.
fn receiveFiles(fd: sys.fd_t, buf: []u8, files: *[Conn.most_files]sys.fd_t) !struct { usize, usize } {
    var iov = [_]std.posix.iovec{.{ .base = buf.ptr, .len = buf.len }};
    var control: [256]u8 align(@alignOf(linux.cmsghdr)) = undefined;
    var msg: linux.msghdr = .{ .name = null, .namelen = 0, .iov = &iov, .iovlen = 1, .control = &control, .controllen = control.len, .flags = 0 };
    const n = try sys.check(linux.recvmsg(fd, &msg, linux.MSG.CMSG_CLOEXEC));
    if (msg.controllen == 0) return .{ n, 0 };
    const header = std.mem.bytesToValue(linux.cmsghdr, control[0..@sizeOf(linux.cmsghdr)]);
    const count = (header.len - @sizeOf(linux.cmsghdr)) / 4;
    @memcpy(std.mem.sliceAsBytes(files[0..count]), control[@sizeOf(linux.cmsghdr)..][0 .. count * 4]);
    return .{ n, count };
}

test "open files go with a message, once the bus agreed to take them" {
    for ([_]bool{ true, false }) |agrees| {
        fake = .{};
        const pair = try sys.socketPair();
        fake.fd = pair[1];
        fake.takes_files = agrees;
        var c: Conn = .init(mem.buffers());
        c.files = .ask;
        try c.adopt(pair[0]);
        defer fake.stop(&c);
        try testing.expect(!sendOne(&c, &.{0}));
        try fake.handshake(&c);
        try testing.expectEqual(if (agrees) Conn.Files.yes else .no, c.files);
        if (!agrees) {
            try testing.expect(!sendOne(&c, &.{0}));
            continue;
        }
        var ends: [2]sys.fd_t = undefined;
        _ = try sys.check(linux.pipe2(&ends, .{ .CLOEXEC = true }));
        defer sys.close(ends[0]);
        // More than one message takes: nothing goes.
        try testing.expect(!sendOne(&c, &@as([Conn.most_files + 1]sys.fd_t, @splat(ends[1]))));
        try testing.expect(sendOne(&c, &.{ ends[1], ends[1] }));
        sys.close(ends[1]);
        var buf: [1024]u8 align(8) = undefined;
        var files: [Conn.most_files]sys.fd_t = undefined;
        const n, const count = try receiveFiles(fake.fd, &buf, &files);
        try testing.expectEqual(2, count);
        const m = try wire.parse(buf[0..n]);
        try testing.expect(m.is("org.example.I", "Take"));
        var r = m.body();
        const end = try r.arrayEnd(4);
        try testing.expectEqual(0, try r.uint32());
        try testing.expectEqual(1, try r.uint32());
        try testing.expectEqual(end, r.pos);
        // They are the same pipe, and ours.
        try sys.writeAll(files[1], "x");
        for (files[0..count]) |fd| sys.close(fd);
        var got: [2]u8 = undefined;
        try testing.expectEqual(1, try sys.read(ends[0], &got));
        // The connection goes on as before.
        _ = c.call("org.example.Peer", "/x", "org.example.I", "Next", "", .{}).?;
        try testing.expect((try fake.receive()).is("org.example.I", "Next"));
    }
}

fn sendOne(c: *Conn, files: []const sys.fd_t) bool {
    var w = c.writer();
    wire.begin(&w, .call, 0, c.nextSerial(), .{ .destination = "org.example.Peer", .path = "/x", .interface = "org.example.I", .member = "Take", .signature = "ah", .files = @intCast(files.len) });
    const a = w.beginArray(4);
    for (0..files.len) |i| w.uint32(@intCast(i));
    w.endArray(a);
    return c.sendFiles(&w, files);
}

//! A fake bus for tests: the other end of a socket pair, in the same process. It signs a `Conn`
//! in with EXTERNAL, answers the bus's own methods (`Hello`, `RequestName`, `AddMatch`,
//! `GetNameOwner`...), and lets a test play any other peer: call the app's objects, answer its
//! calls, send it signals. Tests built on it never touch the user's real session bus.
//!
//! Single-threaded: the test drives both ends in turn. The fake's waits flush the client's
//! queued bytes (never read them), and give up after a second, so a test that expects a
//! message that never comes fails instead of hanging.
//!
//! ```zig
//! var fake: FakeBus = .{};
//! var c: Conn = undefined;
//! try fake.start(&c, buffers);              // a Conn on the other end, signed in, Hello answered
//! defer fake.stop(&c);
//! _ = c.call("org.example.Peer", "/x", "org.example.I", "Ping", "", .{});
//! const m = try fake.receive();             // what the app sent
//! ```

const std = @import("std");
const os = @import("os");
const wire = @import("wire.zig");
const conn_file = @import("conn.zig");
const sys = os.sys;
const linux = std.os.linux;
const Conn = conn_file.Conn;

/// How long the fake waits for anything before failing the test.
pub const timeout_ns: u64 = std.time.ns_per_s;

/// A bus in a test, on one end of a socket pair. Fields may be set before `start`.
pub const FakeBus = struct {
    /// The bus's end of the socket pair; -1 before `start`.
    fd: sys.fd_t = -1,
    /// The connection the fake talks to, so its waits can flush what the client queued.
    client: ?*Conn = null,
    /// The unique name `Hello` gives the client.
    unique_name: []const u8 = ":1.7",
    /// Well-known names and their owners, for `GetNameOwner` and `NameHasOwner`. A name the
    /// client asks for with `RequestName` is added here.
    owners: [8]Owner = @splat(.{}),
    /// What `RequestName` answers: 1 (primary owner) unless a test wants another answer.
    request_name_reply: u32 = 1,
    /// Match rules the client added, oldest first (16 of up to 255 bytes; others are answered,
    /// not kept).
    matches: [16][256]u8 = undefined,
    /// How many of `matches` are set.
    match_count: usize = 0,
    in: [256 * 1024]u8 = undefined,
    in_start: usize = 0,
    in_end: usize = 0,
    /// Where the fake builds the messages it sends.
    scratch: [64 * 1024]u8 align(8) = undefined,
    serial: u32 = 0,
    /// False until the client's BEGIN came.
    begun: bool = false,
    /// Whether it lets open files go with messages, when the client asks (`Conn.files`). It doesn't
    /// read them itself.
    takes_files: bool = false,
    /// Room for names that came off the wire: the receive buffer moves on, so they are copied.
    names: [8][256]u8 = undefined,
    names_used: usize = 0,

    /// A well-known name and the unique name that owns it.
    pub const Owner = struct {
        /// The well-known name; empty for a free slot.
        name: []const u8 = "",
        /// Its owner's unique name.
        owner: []const u8 = "",
    };

    /// Makes the socket pair, puts a connection working in `buffers` on the client end at `c`,
    /// and runs the sign-in and `Hello`. The fake keeps `c`'s address: neither may move while
    /// the other is in use.
    pub fn start(f: *FakeBus, c: *Conn, buffers: conn_file.Buffers) !void {
        const pair = try sys.socketPair();
        f.fd = pair[1];
        c.* = .init(buffers);
        c.adopt(pair[0]) catch |err| {
            sys.close(f.fd);
            f.fd = -1;
            return err;
        };
        try f.handshake(c);
    }

    /// Closes both ends.
    pub fn stop(f: *FakeBus, c: *Conn) void {
        c.close();
        if (f.fd >= 0) sys.close(f.fd);
        f.fd = -1;
        f.client = null;
    }

    /// Plays the bus's side of the sign-in for `c`, then answers its `Hello`. On return the
    /// client is `ready()`.
    pub fn handshake(f: *FakeBus, c: *Conn) !void {
        f.client = c;
        const line = try f.readLine();
        var expected: [64]u8 = undefined;
        var w: std.Io.Writer = .fixed(&expected);
        try w.writeAll("\x00AUTH EXTERNAL ");
        var uid_buf: [16]u8 = undefined;
        for (try std.fmt.bufPrint(&uid_buf, "{d}", .{linux.getuid()})) |ch| try w.print("{x:0>2}", .{ch});
        try std.testing.expectEqualStrings(w.buffered(), line);
        try f.writeAll("OK 0123456789abcdef0123456789abcdef\r\n");
        try f.settle(c);
        var begin = try f.readLine();
        if (std.mem.eql(u8, begin, "NEGOTIATE_UNIX_FD")) {
            try f.writeAll(if (f.takes_files) "AGREE_UNIX_FD\r\n" else "ERROR\r\n");
            try f.settle(c);
            begin = try f.readLine();
        }
        try std.testing.expectEqualStrings("BEGIN", begin);
        f.begun = true;
        const hello = try f.receive();
        try std.testing.expect(hello.is(conn_file.bus_name, "Hello"));
        try std.testing.expect(f.serveBus(&hello));
        try c.waitReady(timeout_ns);
    }

    /// Lets the client read what the fake sent, as its loop would after a poll.
    pub fn settle(f: *FakeBus, c: *Conn) !void {
        _ = f;
        var fds = [_]linux.pollfd{c.pollfd()};
        try sys.poll(&fds, timeout_ns);
        try c.pump(fds[0].revents);
    }

    /// The next whole message the client sent. It points into the fake's buffer and holds
    /// until the next `receive`. Fails after `timeout_ns`.
    pub fn receive(f: *FakeBus) !wire.Message {
        while (true) {
            if (f.in_end - f.in_start >= 16) {
                const len = try wire.messageLength(f.in[f.in_start..][0..16]);
                if (len > f.in.len) return error.TooBig;
                if (f.in_end - f.in_start >= len) {
                    const at = f.in_start;
                    f.in_start += len;
                    return wire.parse(f.in[at..][0..len]);
                }
            }
            try f.readMore();
        }
    }

    /// Like `receive`, but answers the bus's own methods (see `serveBus`) on the way, and
    /// returns the first message that isn't one of them.
    pub fn receiveOther(f: *FakeBus) !wire.Message {
        while (true) {
            const m = try f.receive();
            if (!f.serveBus(&m)) return m;
        }
    }

    /// Answers every message the client sent so far that is a call to the bus itself, and
    /// fails the test if anything else came. Returns how many were answered.
    pub fn serveAll(f: *FakeBus) !usize {
        var n: usize = 0;
        while (try f.pending()) {
            const m = try f.receive();
            if (!f.serveBus(&m)) {
                std.debug.print("unexpected message: {s}.{s} on {s}\n", .{ m.interface, m.member, m.path });
                return error.UnexpectedMessage;
            }
            n += 1;
        }
        return n;
    }

    /// True if bytes from the client are waiting (after flushing the client).
    pub fn pending(f: *FakeBus) !bool {
        if (f.in_end > f.in_start) return true;
        if (f.client) |c| c.flush() catch {};
        var fds = [_]linux.pollfd{.{ .fd = f.fd, .events = linux.POLL.IN, .revents = 0 }};
        try sys.poll(&fds, 0);
        if (fds[0].revents & linux.POLL.IN == 0) return false;
        try f.readMore();
        return f.in_end > f.in_start;
    }

    /// If `m` is a call to the bus itself, answers it as dbus-daemon would and returns true.
    pub fn serveBus(f: *FakeBus, m: *const wire.Message) bool {
        if (m.kind != .call or !std.mem.eql(u8, m.destination, conn_file.bus_name)) return false;
        var r = m.body();
        const member = m.member;
        const eq = std.mem.eql;
        if (eq(u8, member, "Hello")) {
            var w = f.reply(m, "s");
            w.string(f.unique_name);
            f.send(&w);
            var s = f.signal(conn_file.bus_name, conn_file.bus_path, conn_file.bus_name, "NameAcquired", "s");
            s.string(f.unique_name);
            f.send(&s);
        } else if (eq(u8, member, "RequestName")) {
            const name = r.string() catch return f.failBadArgs(m);
            var w = f.reply(m, "u");
            w.uint32(f.request_name_reply);
            f.send(&w);
            if (f.request_name_reply == 1 or f.request_name_reply == 4) f.setOwner(name, f.unique_name);
        } else if (eq(u8, member, "ReleaseName")) {
            const name = r.string() catch return f.failBadArgs(m);
            f.setOwner(name, "");
            var w = f.reply(m, "u");
            w.uint32(1);
            f.send(&w);
        } else if (eq(u8, member, "AddMatch") or eq(u8, member, "RemoveMatch")) {
            const rule = r.string() catch return f.failBadArgs(m);
            if (eq(u8, member, "AddMatch") and f.match_count < f.matches.len and rule.len <= 255) {
                @memcpy(f.matches[f.match_count][0..rule.len], rule);
                f.matches[f.match_count][rule.len] = 0;
                f.match_count += 1;
            }
            var w = f.reply(m, "");
            f.send(&w);
        } else if (eq(u8, member, "GetNameOwner") or eq(u8, member, "NameHasOwner")) {
            const name = r.string() catch return f.failBadArgs(m);
            const owner = f.ownerOf(name);
            if (eq(u8, member, "NameHasOwner")) {
                var w = f.reply(m, "b");
                w.boolean(owner != null);
                f.send(&w);
            } else if (owner) |o| {
                var w = f.reply(m, "s");
                w.string(o);
                f.send(&w);
            } else f.failWith(m, "org.freedesktop.DBus.Error.NameHasNoOwner", "no owner");
        } else if (eq(u8, member, "GetId")) {
            var w = f.reply(m, "s");
            w.string("0123456789abcdef0123456789abcdef");
            f.send(&w);
        } else {
            f.failWith(m, "org.freedesktop.DBus.Error.UnknownMethod", "the fake bus doesn't have it");
        }
        return true;
    }

    fn failBadArgs(f: *FakeBus, m: *const wire.Message) bool {
        f.failWith(m, "org.freedesktop.DBus.Error.InvalidArgs", "bad arguments");
        return true;
    }

    /// The rule at `i` of the match rules the client added.
    pub fn match(f: *const FakeBus, i: usize) []const u8 {
        return std.mem.sliceTo(&f.matches[i], 0);
    }

    /// The owner of `name`: a unique name owns itself.
    pub fn ownerOf(f: *const FakeBus, name: []const u8) ?[]const u8 {
        if (name.len > 0 and name[0] == ':') return name;
        for (&f.owners) |o| if (o.name.len > 0 and std.mem.eql(u8, o.name, name)) return o.owner;
        return null;
    }

    /// Gives `name` to `owner`, or frees it when `owner` is empty. The slices must outlive the
    /// fake (string literals do); a name the client requested is copied into the fake's spare
    /// room first.
    pub fn setOwner(f: *FakeBus, name: []const u8, owner: []const u8) void {
        const kept = f.keep(name);
        for (&f.owners) |*o| if (std.mem.eql(u8, o.name, kept)) {
            if (owner.len == 0) o.* = .{} else o.owner = owner;
            return;
        };
        if (owner.len == 0) return;
        for (&f.owners) |*o| if (o.name.len == 0) {
            o.* = .{ .name = kept, .owner = owner };
            return;
        };
    }

    fn keep(f: *FakeBus, name: []const u8) []const u8 {
        // A name already kept, or a literal outside the receive buffer, is used as is.
        const in_buffer = @intFromPtr(name.ptr) >= @intFromPtr(&f.in) and @intFromPtr(name.ptr) < @intFromPtr(&f.in) + f.in.len;
        if (!in_buffer) return name;
        for (f.names[0..f.names_used]) |*n| if (std.mem.eql(u8, std.mem.sliceTo(n, 0), name)) return std.mem.sliceTo(n, 0);
        if (f.names_used == f.names.len or name.len >= 256) return "";
        const slot = &f.names[f.names_used];
        f.names_used += 1;
        @memcpy(slot[0..name.len], name);
        slot[name.len] = 0;
        return slot[0..name.len];
    }

    // ---- sending, as the bus or as any peer ----

    /// Starts a reply from the bus to `m`. Write the body, then `send`.
    pub fn reply(f: *FakeBus, m: *const wire.Message, signature: []const u8) wire.Writer {
        return f.replyFrom(conn_file.bus_name, m, signature);
    }

    /// Starts a reply from `sender` to `m`. Write the body, then `send`.
    pub fn replyFrom(f: *FakeBus, sender: []const u8, m: *const wire.Message, signature: []const u8) wire.Writer {
        var w: wire.Writer = .{ .buf = &f.scratch };
        wire.begin(&w, .reply, wire.no_reply, f.nextSerial(), .{ .reply_serial = m.serial, .sender = sender, .destination = f.unique_name, .signature = signature });
        return w;
    }

    /// Sends an error from the bus in answer to `m`.
    pub fn failWith(f: *FakeBus, m: *const wire.Message, name: []const u8, text: []const u8) void {
        f.failFrom(conn_file.bus_name, m, name, text);
    }

    /// Sends an error from `sender` in answer to `m`.
    pub fn failFrom(f: *FakeBus, sender: []const u8, m: *const wire.Message, name: []const u8, text: []const u8) void {
        var w: wire.Writer = .{ .buf = &f.scratch };
        wire.begin(&w, .failure, wire.no_reply, f.nextSerial(), .{ .reply_serial = m.serial, .sender = sender, .destination = f.unique_name, .error_name = name, .signature = "s" });
        w.string(text);
        f.send(&w);
    }

    /// Starts a signal from `sender` to every listener (here, the client). Write the body, then
    /// `send`.
    pub fn signal(f: *FakeBus, sender: []const u8, path: []const u8, interface: []const u8, member: []const u8, signature: []const u8) wire.Writer {
        var w: wire.Writer = .{ .buf = &f.scratch };
        wire.begin(&w, .signal, wire.no_reply, f.nextSerial(), .{ .sender = sender, .path = path, .interface = interface, .member = member, .signature = signature });
        return w;
    }

    /// Starts a call from `sender` to the client's object `path`. Write the body, then `send`.
    /// The call's serial is in `serial.*`, to match the client's answer.
    pub fn callFrom(f: *FakeBus, sender: []const u8, path: []const u8, interface: ?[]const u8, member: []const u8, signature: []const u8, serial: *u32) wire.Writer {
        var w: wire.Writer = .{ .buf = &f.scratch };
        serial.* = f.nextSerial();
        wire.begin(&w, .call, 0, serial.*, .{ .sender = sender, .destination = f.unique_name, .path = path, .interface = interface, .member = member, .signature = signature });
        return w;
    }

    /// Finishes and sends a message built on the fake's writer. Panics if it didn't fit: that is
    /// a mistake in the test.
    pub fn send(f: *FakeBus, w: *wire.Writer) void {
        wire.finish(w);
        if (w.overflow) @panic("the fake's message didn't fit its buffer");
        f.writeAll(w.buf[0..w.len]) catch @panic("the fake couldn't write");
    }

    /// Writes bytes to the client as they are: broken messages, raw sign-in lines.
    pub fn writeAll(f: *FakeBus, bytes: []const u8) !void {
        try sys.writeAll(f.fd, bytes);
    }

    fn nextSerial(f: *FakeBus) u32 {
        f.serial +%= 1;
        if (f.serial == 0) f.serial = 1;
        return f.serial;
    }

    /// One line of the client's sign-in, without its CRLF: for tests that play the sign-in
    /// themselves.
    pub fn readLine(f: *FakeBus) ![]const u8 {
        while (true) {
            const waiting = f.in[f.in_start..f.in_end];
            if (std.mem.find(u8, waiting, "\r\n")) |end| {
                f.in_start += end + 2;
                return waiting[0..end];
            }
            try f.readMore();
        }
    }

    /// Waits for more bytes from the client, flushing the client while it waits.
    fn readMore(f: *FakeBus) !void {
        if (f.in_start > 0) {
            std.mem.copyForwards(u8, f.in[0 .. f.in_end - f.in_start], f.in[f.in_start..f.in_end]);
            f.in_end -= f.in_start;
            f.in_start = 0;
        }
        if (f.in_end == f.in.len) return error.TooBig;
        const deadline = sys.monoNs() + timeout_ns;
        while (true) {
            if (f.client) |c| c.flush() catch {};
            var fds = [_]linux.pollfd{.{ .fd = f.fd, .events = linux.POLL.IN, .revents = 0 }};
            const now = sys.monoNs();
            if (now >= deadline) return error.Timeout;
            // Short waits, so a client whose bytes didn't all fit the socket gets flushed again.
            try sys.poll(&fds, @min(deadline - now, 10 * std.time.ns_per_ms));
            if (fds[0].revents & linux.POLL.IN == 0) {
                if (fds[0].revents & linux.POLL.HUP != 0) return error.Closed;
                continue;
            }
            const got = try sys.read(f.fd, f.in[f.in_end..]);
            if (got == 0) return error.Closed;
            f.in_end += got;
            return;
        }
    }
};

/// Waits (up to `timeout_ns`) for the client's next message, reading as its loop would.
/// The message holds until the client's next `next` or `fill`.
pub fn nextOf(c: *Conn) !wire.Message {
    const deadline = sys.monoNs() + timeout_ns;
    while (true) {
        if (try c.next()) |m| return m;
        const now = sys.monoNs();
        if (now >= deadline) return error.Timeout;
        var fds = [_]linux.pollfd{c.pollfd()};
        try sys.poll(&fds, deadline - now);
        try c.pump(fds[0].revents);
    }
}

/// Like `nextOf`, skipping messages of other kinds (the bus's `NameAcquired`, for one).
pub fn nextOfKind(c: *Conn, kind: wire.Kind) !wire.Message {
    while (true) {
        const m = try nextOf(c);
        if (m.kind == kind) return m;
    }
}

/// Buffers for a test connection, as statics in the caller's test (no allocator needed):
/// `var mem: TestBuffers = .{};` then `try fake.start(&c, mem.buffers());`.
pub const TestBuffers = struct {
    /// Incoming bytes.
    in: [64 * 1024]u8 = undefined,
    /// Outgoing bytes.
    out: [256 * 1024]u8 = undefined,
    /// One message being built.
    scratch: [192 * 1024]u8 = undefined,

    /// The three as `conn.Buffers`.
    pub fn buffers(t: *TestBuffers) conn_file.Buffers {
        return .{ .in = &t.in, .out = &t.out, .scratch = &t.scratch };
    }
};

/// The `prlimit` option that caps the daemon's core dumps, given the caller's hard core limit. A
/// process can only lower a hard limit, so `--core=1:1` fails (EPERM) under a hard limit of 0,
/// which is stricter already: then it is kept at 0 (zui review 2026-12-09).
pub fn coreLimitArg(hard: u64) [*:0]const u8 {
    return if (hard >= 1) "--core=1:1" else "--core=0:0";
}

/// A private `dbus-daemon` for tests that want a real bus: its own config file and socket in a
/// fresh folder under `.zig-cache/tmp`, started through `prlimit --core=1:1` (or `0:0` when the
/// caller's hard core limit is already 0; see `coreLimitArg`) with an
/// environment of only `PATH` and that folder as `XDG_RUNTIME_DIR`. It never sees the user's
/// session bus. `start` returns `error.SkipZigTest` when `dbus-daemon` or `prlimit` isn't
/// installed, so the test reports as skipped instead of passing unverified.
pub const PrivateDaemon = struct {
    /// The daemon's process (prlimit execs it, so it is the same process).
    pid: os.spawn.pid_t,
    /// The test's folder, with `bus.conf` and the `bus` socket.
    dir: sys.Path,
    /// The bus's address, for `Conn.connect`.
    address: conn_file.Address,

    /// Starts the daemon and waits (up to a second) for its socket to appear.
    pub fn start(name: []const u8) !PrivateDaemon {
        const path_var = "PATH=/usr/bin:/bin";
        const search = [_:null]?[*:0]const u8{path_var};
        const search_env: os.Environ = .{ .block = &search };
        const daemon = os.spawn.onPath(search_env, "dbus-daemon") orelse return error.SkipZigTest;
        const prlimit = os.spawn.onPath(search_env, "prlimit") orelse return error.SkipZigTest;
        const dir = try os.private_file.testing_dir.make(name);
        errdefer os.private_file.testing_dir.removeTree(dir.slice()) catch {};
        const socket = try sys.Path.join(&.{ dir.slice(), "bus" });
        const config_path = try sys.Path.join(&.{ dir.slice(), "bus.conf" });
        var config_buf: [1024]u8 = undefined;
        const config = try std.fmt.bufPrint(&config_buf,
            \\<!DOCTYPE busconfig PUBLIC "-//freedesktop//DTD D-Bus Bus Configuration 1.0//EN"
            \\ "http://www.freedesktop.org/standards/dbus/1.0/busconfig.dtd">
            \\<busconfig>
            \\  <type>session</type>
            \\  <listen>unix:path={s}</listen>
            \\  <auth>EXTERNAL</auth>
            \\  <policy context="default">
            \\    <allow send_destination="*" eavesdrop="true"/>
            \\    <allow eavesdrop="true"/>
            \\    <allow own="*"/>
            \\  </policy>
            \\</busconfig>
            \\
        , .{socket.slice()});
        try os.private_file.replace(config_path.slice(), config);

        var config_arg_buf: [4096 + 16]u8 = undefined;
        const config_arg = try std.fmt.bufPrintSentinel(&config_arg_buf, "--config-file={s}", .{config_path.slice()}, 0);
        var runtime_buf: [4096 + 24]u8 = undefined;
        const runtime = try std.fmt.bufPrintSentinel(&runtime_buf, "XDG_RUNTIME_DIR={s}", .{dir.slice()}, 0);
        const env = [_:null]?[*:0]const u8{ path_var, runtime.ptr };
        var core: linux.rlimit = .{ .cur = 0, .max = 0 };
        _ = linux.getrlimit(.CORE, &core);
        const pid = try os.spawn.spawn(prlimit.z(), &.{ prlimit.z(), coreLimitArg(core.max), "--", daemon.z(), "--nofork", "--nopidfile", "--nosyslog", config_arg.ptr }, .{ .environ = .{ .block = &env }, .own_group = true });
        errdefer {
            os.spawn.kill(pid);
            _ = os.spawn.wait(pid) catch {};
        }
        const deadline = sys.monoNs() + timeout_ns;
        while (true) {
            if (sys.stat(socket.z(), true)) |_| break else |_| {}
            if (try os.spawn.tryWait(pid)) |_| return error.DaemonExited;
            if (sys.monoNs() >= deadline) return error.Timeout;
            sys.sleepNs(5 * std.time.ns_per_ms);
        }
        return .{ .pid = pid, .dir = dir, .address = try conn_file.Address.path(socket.slice()) };
    }

    /// Stops the daemon and removes its folder.
    pub fn stop(d: *PrivateDaemon) void {
        os.spawn.kill(d.pid);
        _ = os.spawn.wait(d.pid) catch {};
        os.private_file.testing_dir.removeTree(d.dir.slice()) catch {};
    }
};

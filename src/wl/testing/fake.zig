//! An in-process fake compositor for tests: zui's own wire code as the server end of a
//! socketpair, on a thread of its own, so `Conn` is tested without a real compositor.
//!
//! What it does: answers `wl_display.sync` and `get_registry`, advertises the globals it is
//! given, takes binds, pings on an `xdg_wm_base` bind and counts the pongs, and sends `delete_id`
//! for every destructor request. Tests add the rest through hooks.
//!
//! `call` runs a test's function on the fake's own thread, between requests, so a test can send
//! an event at an exact point (a configure, a frame callback, an output coming or going). The
//! surface layer's scripted compositor (src/surface/testing.zig) is built on it and the hooks.
//!
//! **A test never hangs on it.** The fake stops after `idle_ns` with nothing to do, or after
//! `watchdog_ns` in all, and when it stops for any reason it shuts both its sockets down: the
//! client's next read fails with `error.Closed` (a loop sleeping in `poll` wakes for the hang-up),
//! and so does a later `call`. `join` then returns why it stopped.

const std = @import("std");
const wire = @import("../wire.zig");
const types = @import("../types.zig");
const sys = @import("../sys.zig");
const p = @import("protocol");

/// A global the fake advertises.
pub const Offer = struct {
    /// Its interface descriptor (`&p.wl_compositor.interface`; an app's own works too).
    interface: *const types.Interface,
    /// The newest version offered.
    version: u32,
};

/// An object a client bound.
pub const Bound = struct {
    /// The client's id for it.
    id: u32,
    /// Its interface.
    interface: *const types.Interface,
    /// The version it was bound at.
    version: u32,
};

/// The globals a desktop compositor offers at least, at KWin 6's versions or lower.
pub const desktop = [_]Offer{
    .{ .interface = &p.wl_compositor.interface, .version = 6 },
    .{ .interface = &p.wl_shm.interface, .version = 1 },
    .{ .interface = &p.wl_seat.interface, .version = 9 },
    .{ .interface = &p.wl_output.interface, .version = 4 },
    .{ .interface = &p.xdg_wm_base.interface, .version = 6 },
};

/// The fake compositor. Set it up, `start` it, use the `wire.Conn` it returns, `deinit` that
/// Conn (which ends the fake's loop), then `join`. Fields below the hooks are for assertions
/// after `join`.
pub const Fake = struct {
    /// The globals to advertise; the registry name of `globals[i]` is `i + 1`.
    globals: []const Offer = &desktop,
    /// Called on each request before the fake looks at it. True: handled, skip the default.
    on_request: ?*const fn (f: *Fake, m: wire.Message) anyerror!bool = null,
    /// Called after each bind, once the object is known.
    on_bind: ?*const fn (f: *Fake, bound: Bound) anyerror!void = null,
    /// Called after each `wl_display.sync` is answered, in the same batch, so whatever it sends
    /// arrives right behind the `done` (the case of the 2026-12-08 missed configure).
    after_sync: ?*const fn (f: *Fake) anyerror!void = null,
    /// Anything a hook wants to keep.
    context: ?*anyopaque = null,
    /// Stop (with `error.Timeout`) after this long with no request and no `call`.
    idle_ns: u64 = 10 * std.time.ns_per_s,
    /// Stop (with `error.Timeout`) this long after `start` (or after the last `restartWatchdog`),
    /// busy or not; null for no limit. A test whose client never stops talking still ends.
    watchdog_ns: ?u64 = null,

    /// The server end. Hooks send events with `post`.
    conn: wire.Conn = undefined,
    /// The registry the client asked for (0: none yet).
    registry: u32 = 0,
    /// What the client bound, in order.
    bound: [32]Bound = undefined,
    bound_count: usize = 0,
    /// Requests seen, of any kind.
    requests: u32 = 0,
    /// Syncs answered.
    syncs: u32 = 0,
    /// Pings sent, and pongs that came back with the serial of one of them.
    pings: u32 = 0,
    pongs: u32 = 0,
    /// Pongs with a serial no ping had.
    bad_pongs: u32 = 0,
    first_ping: u32 = 0,
    last_ping: u32 = 0,
    /// Why the loop stopped, when it wasn't the client hanging up.
    failure: ?anyerror = null,
    /// The loop has stopped (read after `join`, or from a hook).
    stopped: bool = false,
    serial: u32 = 100,
    /// When the watchdog's time started (monotonic ns): at `start`, or the last `restartWatchdog`.
    watch_from: u64 = 0,
    thread: std.Thread = undefined,
    /// `call`'s socketpair: [0] the test's end, [1] the fake's.
    control: [2]sys.fd_t = .{ -1, -1 },

    /// Makes the socketpair, starts the fake on its own thread and returns the client end.
    pub fn start(f: *Fake) !wire.Conn {
        const pair = try sys.socketPair();
        var client = wire.Conn.fromFd(pair[0], .client) catch |err| {
            sys.close(pair[1]);
            return err;
        };
        errdefer client.deinit();
        f.conn = try wire.Conn.fromFd(pair[1], .server);
        errdefer f.conn.deinit();
        f.control = try sys.socketPair();
        errdefer f.closeControl();
        // 0.17 keeps a 256 KB signal stack in each thread's TLS: give it room (lessons 2026-12-06).
        f.thread = try std.Thread.spawn(.{ .stack_size = 1 << 20 }, serve, .{f});
        return client;
    }

    /// Waits for the fake to stop (after the client's Conn is closed) and closes its end.
    /// Returns what stopped it, if that was an error.
    pub fn join(f: *Fake) !void {
        f.thread.join();
        f.conn.deinit();
        f.closeControl();
        if (f.failure) |err| return err;
    }

    fn closeControl(f: *Fake) void {
        for (&f.control) |*fd| if (fd.* >= 0) {
            sys.close(fd.*);
            fd.* = -1;
        };
    }

    /// One `call` on its way to the fake's thread.
    const Call = struct {
        run: *const fn (f: *Fake, context: ?*anyopaque) anyerror!void,
        context: ?*anyopaque,
        failure: ?anyerror = null,
    };

    /// Runs `run(f, context)` on the fake's thread and waits for it. First the fake handles every
    /// request already sent to it (flush the client's `Conn` before calling), then it runs `run`,
    /// then it sends what `run` posted. So an event posted here reaches the client after the
    /// answers to everything the client sent before. Returns `run`'s error, if any, and
    /// `error.Closed` once the fake has stopped (the client hung up, a request failed, a time
    /// limit passed): `join` says why. Only from the thread that started the fake.
    pub fn call(f: *Fake, run: *const fn (f: *Fake, context: ?*anyopaque) anyerror!void, context: ?*anyopaque) !void {
        var one: Call = .{ .run = run, .context = context };
        const address: usize = @intFromPtr(&one);
        // MSG_NOSIGNAL: a fake that has stopped shut its end down, and a plain write would raise
        // SIGPIPE and end the test process.
        f.handOver();
        const sent = sys.check(std.os.linux.sendto(f.control[0], std.mem.asBytes(&address), @sizeOf(usize), std.os.linux.MSG.NOSIGNAL, null, 0)) catch return error.Closed;
        if (sent != @sizeOf(usize)) return error.Closed;
        // A stopped fake shuts its end down, so this returns 0 instead of waiting forever. The
        // fake reads the address before running it and answers only after, so `one` outlives
        // every use of it.
        var done: [1]u8 = undefined;
        while (true) {
            const got = sys.check(std.os.linux.read(f.control[0], &done, 1)) catch |err| switch (err) {
                error.Interrupted => continue,
                else => return error.Closed,
            };
            if (got != 1) return error.Closed;
            break;
        }
        f.takeOver();
        if (one.failure) |err| return err;
    }

    /// The fake's side of `call`: reads one, runs it, answers. If handling the requests before
    /// it or sending what it posted fails, the fake stops without answering, and `call` sees the
    /// shut-down socket.
    fn answerCall(f: *Fake) !void {
        var address: usize = 0;
        if (try sys.check(std.os.linux.read(f.control[1], std.mem.asBytes(&address), @sizeOf(usize))) != @sizeOf(usize)) return error.Closed;
        f.takeOver();
        const one: *Call = @ptrFromInt(address);
        while (try f.conn.next()) |m| try f.request(m);
        one.run(f, one.context) catch |err| {
            one.failure = err;
        };
        try f.conn.flushBlocking();
        f.handOver();
        _ = try sys.check(std.os.linux.sendto(f.control[1], "!", 1, std.os.linux.MSG.NOSIGNAL, null, 0));
    }

    // The control socket orders the test's thread and the fake's; `sys.order` tells
    // ThreadSanitizer so.
    fn handOver(f: *Fake) void {
        sys.order.released(&f.control);
    }

    fn takeOver(f: *Fake) void {
        sys.order.acquired(&f.control);
    }

    /// The `i`th object the client bound of interface `I`, if any.
    pub fn boundOf(f: *const Fake, comptime I: type) ?Bound {
        for (f.bound[0..f.bound_count]) |b| if (b.interface == &I.interface) return b;
        return null;
    }

    /// Sends event `event` of interface `I` on object `id`.
    pub fn post(f: *Fake, comptime I: type, id: u32, event: I.Event) wire.Error!void {
        switch (event) {
            inline else => |payload, tag| try f.conn.send(id, @backingInt(tag), payload),
        }
    }

    /// Pings the client's `xdg_wm_base` object `id`.
    pub fn ping(f: *Fake, id: u32) wire.Error!void {
        f.last_ping = f.nextSerial();
        if (f.pings == 0) f.first_ping = f.last_ping;
        f.pings += 1;
        try f.post(p.xdg_wm_base, id, .{ .ping = .{ .serial = f.last_ping } });
    }

    /// Starts the watchdog's time again from now. Only from the fake's thread (a hook or a `call`):
    /// a test whose setup can take long under load starts the clock where the waiting begins.
    pub fn restartWatchdog(f: *Fake) void {
        f.watch_from = sys.monoNs();
    }

    /// A new serial for a ping or a configure.
    pub fn nextSerial(f: *Fake) u32 {
        f.serial += 1;
        return f.serial;
    }

    fn serve(f: *Fake) void {
        f.watch_from = sys.monoNs();
        f.loop() catch |err| switch (err) {
            error.Closed => {},
            else => f.failure = err,
        };
        f.stopped = true;
        // Whatever stopped it, nobody may wait on it now: the client's reads and `call` see the
        // hang-up at once. The descriptors stay open until `join`, so no number is reused early.
        _ = std.os.linux.shutdown(f.conn.fd, std.os.linux.SHUT.RDWR);
        _ = std.os.linux.shutdown(f.control[1], std.os.linux.SHUT.RDWR);
    }

    fn loop(f: *Fake) !void {
        while (true) {
            while (try f.conn.next()) |m| try f.request(m);
            try f.conn.flushBlocking();
            var fds = [_]std.os.linux.pollfd{
                .{ .fd = f.conn.fd, .events = std.os.linux.POLL.IN, .revents = 0 },
                .{ .fd = f.control[1], .events = std.os.linux.POLL.IN, .revents = 0 },
            };
            // A test that forgets to close its end, or whose client waits for something that
            // never comes, still ends, with an error.
            const before = sys.monoNs();
            var timeout = f.idle_ns;
            if (f.watchdog_ns) |limit| {
                const used = before -| f.watch_from;
                if (used >= limit) return error.Timeout;
                timeout = @min(timeout, limit - used);
            }
            try sys.poll(&fds, timeout);
            if (fds[0].revents == 0 and fds[1].revents == 0 and sys.monoNs() - before >= timeout) return error.Timeout;
            if (fds[1].revents & std.os.linux.POLL.IN != 0) try f.answerCall();
        }
    }

    fn request(f: *Fake, m: wire.Message) !void {
        f.requests += 1;
        if (f.on_request) |hook| if (try hook(f, m)) return;
        const info = m.info() orelse return error.BadMessage;
        var buf: [16]types.Arg = undefined;
        const args = try m.args(&buf);
        // Fds sent to the fake end here (a test that wants one uses `on_request`).
        for (args) |a| if (a == .fd) sys.close(@backingInt(a.fd));

        if (m.is(p.wl_display)) switch (m.opcode) {
            0 => { // sync
                const callback = args[0].new_id;
                try f.post(p.wl_callback, callback, .{ .done = .{ .callback_data = f.nextSerial() } });
                // A destructor event: the id comes back to the client with delete_id.
                f.conn.release(callback);
                try f.post(p.wl_display, 1, .{ .delete_id = .{ .id = callback } });
                f.syncs += 1;
                if (f.after_sync) |hook| try hook(f);
            },
            1 => { // get_registry
                f.registry = args[0].new_id;
                for (f.globals, 1..) |offer, name| {
                    try f.post(p.wl_registry, f.registry, .{ .global = .{
                        .name = @intCast(name),
                        .interface = offer.interface.name,
                        .version = offer.version,
                    } });
                }
            },
            else => return error.BadMessage,
        } else if (m.is(p.wl_registry)) {
            // bind: name, then the untyped new_id as interface, version, id.
            const name = args[0].uint;
            if (name == 0 or name > f.globals.len) return error.BadMessage;
            const offer = f.globals[name - 1];
            const version = args[2].uint;
            if (!std.mem.eql(u8, args[1].string orelse "", offer.interface.name)) return error.BadMessage;
            if (version == 0 or version > offer.version) return error.BadMessage;
            const bound: Bound = .{ .id = args[3].new_id, .interface = offer.interface, .version = version };
            try f.conn.adopt(bound.id, bound.interface, version);
            if (f.bound_count < f.bound.len) {
                f.bound[f.bound_count] = bound;
                f.bound_count += 1;
            }
            if (bound.interface == &p.xdg_wm_base.interface) {
                try f.ping(bound.id);
            }
            if (f.on_bind) |hook| try hook(f, bound);
        } else if (m.is(p.xdg_wm_base) and std.mem.eql(u8, info.name, "pong")) {
            const serial = args[0].uint;
            // Serials only grow, and pings are the only ones answered with a pong.
            if (f.pings > 0 and serial >= f.first_ping and serial <= f.last_ping) f.pongs += 1 else f.bad_pongs += 1;
        }

        if (info.destructor) {
            f.conn.release(m.id);
            // As libwayland-server: delete_id only for ids the client made.
            if (m.id < wire.server_start) try f.post(p.wl_display, 1, .{ .delete_id = .{ .id = m.id } });
        }
    }
};

// ---- the fake's own tests: `call`, and that a stopped fake never leaves a test waiting ----

const testing = std.testing;
const linux = std.os.linux;

fn pingFirst(f: *Fake, _: ?*anyopaque) anyerror!void {
    const wm = f.boundOf(p.xdg_wm_base) orelse return error.NotBound;
    try f.ping(wm.id);
}

fn fails(_: *Fake, _: ?*anyopaque) anyerror!void {
    return error.Scripted;
}

/// Polls the client's socket for up to `ns`: true when it says hang-up or readable.
fn wakes(c: *const wire.Conn, ns: ?u64) !bool {
    var fds = [_]linux.pollfd{.{ .fd = c.fd, .events = linux.POLL.IN, .revents = 0 }};
    try sys.poll(&fds, ns);
    return fds[0].revents & (linux.POLL.IN | linux.POLL.HUP) != 0;
}

test "call runs on the fake's thread after the requests sent before it, and returns its error" {
    var f: Fake = .{};
    var c = try f.start();
    {
        defer c.deinit();
        const registry = try p.wl_display.get_registry(&c, 1);
        // The registry's globals tell the client the names; the desktop list has xdg_wm_base fifth.
        _ = try p.wl_registry.bind(&c, registry, p.xdg_wm_base, 1, 5);
        try c.flushBlocking();
        // The bind is handled before the call runs, so the object is known, and the call's ping
        // reaches the client behind the bind's own.
        try f.call(pingFirst, null);
        try testing.expectEqual(@as(u32, 2), f.pings);
        try testing.expectError(error.Scripted, f.call(fails, null));
        // A failing call doesn't stop the fake.
        try f.call(pingFirst, null);
        try testing.expectEqual(@as(u32, 3), f.pings);
    }
    try f.join();
    try testing.expect(f.stopped);
}

test "call returns error.Closed once the client has hung up, instead of waiting" {
    var f: Fake = .{};
    var c = try f.start();
    c.deinit();
    // The fake may or may not have seen the hang-up yet: either the call is answered, or it
    // fails; it never waits forever. Once the fake has stopped, every call fails.
    f.call(pingFirst, null) catch {};
    f.thread.join();
    try testing.expect(f.stopped);
    try testing.expectError(error.Closed, f.call(pingFirst, null));
    // `join` would join the thread again: close the rest by hand.
    f.conn.deinit();
    f.closeControl();
    try testing.expect(f.failure == null);
}

test "the watchdog stops a busy fake, and the client sees the hang-up at once" {
    var f: Fake = .{ .watchdog_ns = 50 * std.time.ns_per_ms };
    var c = try f.start();
    defer c.deinit();
    const started = sys.monoNs();
    // A client that keeps talking: the idle limit alone would never stop the fake.
    while (true) {
        if (sys.monoNs() - started > 5 * std.time.ns_per_s) return error.Stuck;
        _ = p.wl_display.sync(&c, 1) catch break;
        c.flush() catch |err| switch (err) {
            error.WouldBlock => {},
            else => break,
        };
        _ = try wakes(&c, 10 * std.time.ns_per_ms);
        const alive = read: {
            while (c.next() catch break :read false) |_| {}
            break :read true;
        };
        if (!alive) break;
    }
    // The client's read failed: the fake shut its socket down.
    try testing.expect(sys.monoNs() - started < 2 * std.time.ns_per_s);
    try testing.expectError(error.Closed, f.call(pingFirst, null));
    try testing.expectError(error.Timeout, f.join());
}

test "an idle fake stops after idle_ns, and a client sleeping in poll wakes" {
    var f: Fake = .{ .idle_ns = 30 * std.time.ns_per_ms };
    var c = try f.start();
    defer c.deinit();
    const started = sys.monoNs();
    // A client waiting with no timeout for an event that never comes.
    try testing.expect(try wakes(&c, null));
    try testing.expect(sys.monoNs() - started < 2 * std.time.ns_per_s);
    try testing.expectError(error.Closed, c.fill());
    try testing.expectError(error.Timeout, f.join());
}

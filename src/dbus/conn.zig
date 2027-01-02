//! A connection to a bus: the address, the EXTERNAL sign-in, `Hello`, and messages in and out.
//!
//! It never blocks. `connect` starts the sign-in and returns at once; the app polls `fd` with
//! `pollEvents()` in its own loop and calls `pump` and `next` when it wakes. What the socket
//! won't take waits in a buffer, and a message too big for the read buffer is read and dropped
//! without being kept. `waitReady` and `waitReply` block on purpose, for tools and tests.
//!
//! No hidden allocations: the caller passes the buffers (`Buffers`, or `Buffers.alloc` with its
//! own allocator). Nothing reads a global environment: the address comes from an `os.Environ`.
//!
//! From lull's `dbus/conn.zig` (ryos's copy differs only in names and lacks the framing fuzz
//! test, which is kept here). Changed: the buffers come from the caller instead of
//! `c_allocator`; the sign-in no longer blocks for up to two seconds; `Hello` is sent and its
//! answer kept by the connection; the address comes from an `Environ`; the read buffer's size
//! is the caller's choice (ryos found 32 KiB drops notifications with big images).

const std = @import("std");
const os = @import("os");
const wire = @import("wire.zig");
const sys = os.sys;
const linux = std.os.linux;

/// What connecting and talking can fail with. `NoBus`: no address, or nothing listens there.
/// `Refused`: the bus said no to the sign-in or to `Hello` (or, in `waitReady`, sent something
/// else before answering it). `Closed`: the bus hung up, or the
/// socket failed. `Timeout`: only from the waiting helpers.
pub const Error = sys.Error || wire.Error || error{ NoBus, Refused, Timeout, Closed, NameTooLong };

/// The bus itself: its name, path and interface.
pub const bus_name = "org.freedesktop.DBus";
/// The bus's object path.
pub const bus_path = "/org/freedesktop/DBus";

/// How big each buffer is. The defaults are lull's.
pub const Sizes = struct {
    /// The read buffer. A message longer than this is dropped unread, so it is also the biggest
    /// message the app accepts. lull keeps 36 KiB; a notification server wants more for images.
    in: usize = 36 * 1024,
    /// Bytes that may wait to be sent: a few icon updates.
    out: usize = 512 * 1024,
    /// Room to build one outgoing message in.
    scratch: usize = 192 * 1024,
};

/// The memory a connection works in. The caller owns it and frees it after `close`.
pub const Buffers = struct {
    /// Incoming bytes.
    in: []u8,
    /// Outgoing bytes not yet taken by the socket.
    out: []u8,
    /// Where `Conn.writer` builds a message.
    scratch: []u8,

    /// Allocates all three from `gpa`, once. Free them with `free` and the same allocator.
    pub fn alloc(gpa: std.mem.Allocator, sizes: Sizes) error{OutOfMemory}!Buffers {
        const in = try untouched(gpa, sizes.in);
        errdefer give(gpa, in);
        const out = try untouched(gpa, sizes.out);
        errdefer give(gpa, out);
        return .{ .in = in, .out = out, .scratch = try untouched(gpa, sizes.scratch) };
    }

    /// A safe build fills what `gpa.alloc` gives, and then all of it is in memory. Most of a buffer is never used: the tray's
    /// has room for a message of 17 MB.
    fn untouched(gpa: std.mem.Allocator, size: usize) error{OutOfMemory}![]u8 {
        if (size == 0) return &.{};
        return (gpa.rawAlloc(size, .of(u8), @returnAddress()) orelse return error.OutOfMemory)[0..size];
    }

    fn give(gpa: std.mem.Allocator, buffer: []u8) void {
        if (buffer.len > 0) gpa.rawFree(buffer, .of(u8), @returnAddress());
    }

    /// Frees what `alloc` allocated.
    pub fn free(b: Buffers, gpa: std.mem.Allocator) void {
        for ([_][]u8{ b.in, b.out, b.scratch }) |one| give(gpa, one);
    }
};

/// Where a bus listens: a Unix socket address, by path or abstract name.
pub const Address = struct {
    /// The socket address.
    sockaddr: linux.sockaddr.un,
    /// How many bytes of `sockaddr` count.
    len: linux.socklen_t,

    /// The session bus: `DBUS_SESSION_BUS_ADDRESS`, else (unset or empty) `$XDG_RUNTIME_DIR/bus`.
    pub fn session(env: os.Environ) Error!Address {
        if (env.get("DBUS_SESSION_BUS_ADDRESS")) |text| if (text.len > 0) return parse(text);
        const runtime = env.folder("XDG_RUNTIME_DIR") orelse return error.NoBus;
        var buf: [108]u8 = undefined;
        return path(std.mem.print(&buf, "{s}/bus", .{runtime}) catch return error.NameTooLong);
    }

    /// A socket at a path in the file system.
    pub fn path(p: []const u8) Error!Address {
        return make(p, false);
    }

    /// A D-Bus address string: the first `unix:` entry with a `path=` or `abstract=` key.
    /// Other transports (tcp, launchd) and listen-only keys (dir, tmpdir, runtime) are skipped.
    /// `connectSession` tries every entry in turn (`List`).
    pub fn parse(text: []const u8) Error!Address {
        var list: List = .of(text);
        return try list.next() orelse error.NoBus;
    }

    /// The usable entries of a D-Bus address string, in order: "multiple server addresses can be
    /// separated by a semi-colon. The library will then try to connect to the first address and
    /// if that fails, it'll try to connect to the next one" (D-Bus specification, "Server
    /// Addresses"; zui review 2026-12-11, ZUI-23).
    pub const List = struct {
        entries: std.mem.SplitIterator(u8, .scalar),

        /// The entries of `text`.
        pub fn of(text: []const u8) List {
            return .{ .entries = std.mem.splitScalar(u8, text, ';') };
        }

        /// The next `unix:` entry with a `path=` or `abstract=` key, or null after the last. An
        /// entry whose path is too long or badly escaped is an error; the next call goes on.
        pub fn next(l: *List) Error!?Address {
            var buf: [108]u8 = undefined;
            while (l.entries.next()) |entry| {
                if (!std.mem.startsWith(u8, entry, "unix:")) continue;
                var keys = std.mem.splitScalar(u8, entry["unix:".len..], ',');
                while (keys.next()) |pair| {
                    const key, const value = std.mem.cutScalar(u8, pair, '=') orelse continue;
                    const abstract = std.mem.eql(u8, key, "abstract");
                    if (abstract or std.mem.eql(u8, key, "path")) return try make(try unescape(value, &buf), abstract);
                }
            }
            return null;
        }
    };

    fn make(p: []const u8, abstract: bool) Error!Address {
        var a: Address = .{ .sockaddr = .{ .family = linux.AF.UNIX, .path = @splat(0) }, .len = 0 };
        if (p.len == 0) return error.NoBus;
        const offset: usize = @intFromBool(abstract);
        if (p.len + offset >= a.sockaddr.path.len) return error.NameTooLong;
        @memcpy(a.sockaddr.path[offset..][0..p.len], p);
        a.len = @intCast(@offsetOf(linux.sockaddr.un, "path") + offset + p.len + @intFromBool(!abstract));
        return a;
    }
};

/// Undoes the address format's %XX escapes.
fn unescape(text: []const u8, buf: []u8) Error![]const u8 {
    var len: usize = 0;
    var i: usize = 0;
    while (i < text.len) : (len += 1) {
        if (len == buf.len) return error.NameTooLong;
        if (text[i] == '%') {
            if (i + 2 >= text.len) return error.NoBus;
            buf[len] = std.fmt.parseInt(u8, text[i + 1 .. i + 3], 16) catch return error.NoBus;
            i += 3;
        } else {
            buf[len] = text[i];
            i += 1;
        }
    }
    return buf[0..len];
}

/// One connection to a bus.
pub const Conn = struct {
    /// The socket; -1 when closed. Poll it for `pollEvents()`.
    fd: sys.fd_t = -1,
    /// Where the connection is.
    state: State = .closed,
    /// The last serial used.
    serial: u32 = 0,
    in: []u8,
    in_start: usize = 0,
    in_end: usize = 0,
    /// Bytes still to throw away from a message that was too big.
    discard: usize = 0,
    out: []u8,
    out_len: usize = 0,
    /// Room to build one message in.
    scratch: []u8,
    /// Sign-in lines not yet taken by the socket. They go before any message.
    auth: [64]u8 = undefined,
    auth_len: usize = 0,
    /// The serial of `Hello`, until its answer comes.
    hello_serial: u32 = 0,
    /// Whether open files may go with messages (`sendFiles`). Set it to `.ask` before `connect`;
    /// once signed in it is `.yes` or `.no`.
    files: Files = .no,
    name: [256]u8 = undefined,
    name_len: usize = 0,

    /// See `files`.
    pub const Files = enum {
        /// They can't.
        no,
        /// The bus is to be asked.
        ask,
        /// It was asked, and hasn't answered.
        asked,
        /// They can.
        yes,
    };

    /// The most open files one message takes: what dbus-daemon allows by default.
    pub const most_files = 16;

    /// Where a connection is.
    pub const State = enum {
        /// No socket.
        closed,
        /// Signing in: messages wait in the buffer until the bus says OK.
        authenticating,
        /// Signed in. `Hello`'s answer may still be on its way (see `uniqueName`).
        ready,
    };

    /// A closed connection working in `buffers`. `connect` opens it.
    pub fn init(buffers: Buffers) Conn {
        return .{ .in = buffers.in, .out = buffers.out, .scratch = buffers.scratch };
    }

    /// Connects to the session bus named by `env` (see `Address.session`), trying each address
    /// of a list in turn. Never blocks. When none works, the first entry's error (`NoBus` if
    /// there was none).
    pub fn connectSession(c: *Conn, env: os.Environ) Error!void {
        const text = env.get("DBUS_SESSION_BUS_ADDRESS") orelse "";
        if (text.len == 0) return c.connect(try Address.session(env));
        var list: Address.List = .of(text);
        var first: ?Error = null;
        while (true) {
            const address = list.next() catch |err| {
                first = first orelse err;
                continue;
            } orelse break;
            c.connect(address) catch |err| {
                first = first orelse err;
                continue;
            };
            return;
        }
        return first orelse error.NoBus;
    }

    /// Connects to `address` and starts signing in. Never blocks: the sign-in and `Hello`
    /// finish as the app pumps the connection. Messages sent before then wait in the buffer.
    pub fn connect(c: *Conn, address: Address) Error!void {
        c.close();
        const fd: sys.fd_t = @intCast(try sys.check(linux.socket(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.CLOEXEC | linux.SOCK.NONBLOCK, 0)));
        // A Unix stream socket connects at once or not at all (EAGAIN only when the bus's
        // queue of new connections is full), so a non-blocking connect is enough.
        _ = sys.check(linux.connect(fd, @ptrCast(&address.sockaddr), address.len)) catch {
            sys.close(fd);
            return error.NoBus;
        };
        try c.adopt(fd);
    }

    /// Starts signing in on a socket that is already connected, and takes it over: tests and
    /// fakes use a socket pair. The socket is made non-blocking.
    pub fn adopt(c: *Conn, fd: sys.fd_t) Error!void {
        c.close();
        sys.setNonblocking(fd, true) catch |err| {
            sys.close(fd);
            return err;
        };
        c.fd = fd;
        c.state = .authenticating;
        c.serial = 0;
        if (c.files != .no) c.files = .ask;
        c.in_start = 0;
        c.in_end = 0;
        c.discard = 0;
        c.out_len = 0;
        c.name_len = 0;
        // EXTERNAL: the bus checks our uid on the socket. The uid goes as hex of its decimal digits.
        var uid_buf: [16]u8 = undefined;
        const uid = std.mem.print(&uid_buf, "{d}", .{linux.getuid()}) catch unreachable;
        var w: std.Io.Writer = .fixed(&c.auth);
        w.writeAll("\x00AUTH EXTERNAL ") catch unreachable;
        for (uid) |ch| w.print("{x:0>2}", .{ch}) catch unreachable;
        w.writeAll("\r\n") catch unreachable;
        c.auth_len = w.buffered().len;
        // Hello is the first message every connection must send; it waits for the OK.
        c.hello_serial = c.call(bus_name, bus_path, bus_name, "Hello", "", .{}) orelse {
            c.close();
            return error.TooBig;
        };
        c.flush() catch |err| {
            c.close();
            return err;
        };
    }

    /// Closes the socket. The buffers stay the caller's; the connection can connect again.
    pub fn close(c: *Conn) void {
        if (c.fd >= 0) sys.close(c.fd);
        c.fd = -1;
        c.state = .closed;
        c.auth_len = 0;
        c.out_len = 0;
        c.in_start = 0;
        c.in_end = 0;
        c.discard = 0;
        c.hello_serial = 0;
        c.name_len = 0;
    }

    /// Signed in and `Hello` answered: the connection has its unique name.
    pub fn ready(c: *const Conn) bool {
        return c.state == .ready and c.name_len > 0;
    }

    /// The connection's unique name on the bus (":1.42"), once `Hello` is answered.
    pub fn uniqueName(c: *const Conn) ?[]const u8 {
        return if (c.name_len == 0) null else c.name[0..c.name_len];
    }

    /// The events to poll `fd` for: always input, and output while bytes wait to go.
    pub fn pollEvents(c: *const Conn) i16 {
        return linux.POLL.IN | if (c.wantsWrite()) @as(i16, linux.POLL.OUT) else 0;
    }

    /// A `pollfd` for this connection, ready for `sys.poll`.
    pub fn pollfd(c: *const Conn) linux.pollfd {
        return .{ .fd = c.fd, .events = c.pollEvents(), .revents = 0 };
    }

    /// Does what a poll woke the connection for: writes on `POLL.OUT`, reads on `POLL.IN`.
    /// Then take messages with `next` until it returns null. `Closed` when the bus hung up.
    pub fn pump(c: *Conn, revents: i16) Error!void {
        if (revents & linux.POLL.OUT != 0) try c.flush();
        if (revents & linux.POLL.IN != 0) {
            _ = try c.fill();
        } else if (revents & (linux.POLL.HUP | linux.POLL.ERR) != 0) return error.Closed;
    }

    /// The next serial for an outgoing message. Never 0.
    pub fn nextSerial(c: *Conn) u32 {
        c.serial +%= 1;
        if (c.serial == 0) c.serial = 1;
        return c.serial;
    }

    /// A writer for a new message, on the shared scratch buffer: build one message at a time,
    /// and `send` it before starting the next.
    pub fn writer(c: *Conn) wire.Writer {
        return .{ .buf = c.scratch };
    }

    /// Queues a finished message and writes what the socket takes now. False if it didn't fit,
    /// the writer overflowed, or the connection is closed: the message is not sent.
    pub fn send(c: *Conn, w: *wire.Writer) bool {
        if (w.overflow or c.state == .closed) return false;
        wire.finish(w);
        if (w.overflow) return false;
        const bytes = w.buf[0..w.len];
        if (bytes.len > c.out.len - c.out_len) return false;
        @memcpy(c.out[c.out_len..][0..bytes.len], bytes);
        c.out_len += bytes.len;
        c.flush() catch {};
        return true;
    }

    /// Sends a finished message with open files, which stay the caller's: the other side gets its
    /// own. The header must say how many (`wire.Fields.files`). They can't wait in the buffer, so
    /// it is false, and nothing is sent, when anything else still waits, the socket is full, the
    /// bus doesn't take files or there are more than `most_files`.
    pub fn sendFiles(c: *Conn, w: *wire.Writer, files: []const sys.fd_t) bool {
        if (files.len == 0) return c.send(w);
        if (w.overflow or c.state != .ready or c.files != .yes or files.len > most_files) return false;
        wire.finish(w);
        c.flush() catch return false;
        if (w.overflow or c.auth_len > 0 or c.out_len > 0 or w.len > c.out.len) return false;
        const head = comptime std.mem.alignForward(usize, @sizeOf(linux.cmsghdr), @sizeOf(usize));
        const data = std.mem.sliceAsBytes(files);
        var control: [head + most_files * @sizeOf(sys.fd_t)]u8 align(@alignOf(linux.cmsghdr)) = @splat(0);
        const header: linux.cmsghdr = .{ .len = head + data.len, .level = linux.SOL.SOCKET, .type = linux.SCM.RIGHTS };
        @memcpy(control[0..@sizeOf(linux.cmsghdr)], std.mem.asBytes(&header));
        @memcpy(control[head..][0..data.len], data);
        var iov = [_]std.posix.iovec_const{.{ .base = w.buf.ptr, .len = w.len }};
        const msg: linux.msghdr_const = .{ .name = null, .namelen = 0, .iov = &iov, .iovlen = 1, .control = &control, .controllen = std.mem.alignForward(usize, head + data.len, @sizeOf(usize)), .flags = 0 };
        const sent = while (true) {
            break sys.check(linux.sendmsg(c.fd, &msg, linux.MSG.NOSIGNAL | linux.MSG.DONTWAIT)) catch |err| switch (err) {
                error.Interrupted => continue,
                else => return false,
            };
        };
        // The files went with the first byte; the rest is bytes like any others.
        const rest = w.buf[sent..w.len];
        @memcpy(c.out[0..rest.len], rest);
        c.out_len = rest.len;
        return true;
    }

    /// True while bytes wait to be written: poll for `POLL.OUT` too.
    pub fn wantsWrite(c: *const Conn) bool {
        if (c.state == .closed) return false;
        return c.auth_len > 0 or (c.state == .ready and c.out_len > 0);
    }

    /// Writes what the socket takes now: sign-in lines first, then messages once signed in.
    pub fn flush(c: *Conn) Error!void {
        if (c.state == .closed) return;
        if (!try c.writeSome(c.auth[0..c.auth_len], &c.auth_len)) return;
        if (c.state != .ready) return;
        _ = try c.writeSome(c.out, &c.out_len);
    }

    /// Writes from `buf[0..len.*]`, keeping what's left at the front. True if all went.
    fn writeSome(c: *Conn, buf: []u8, len: *usize) Error!bool {
        while (len.* > 0) {
            const sent = sys.check(linux.sendto(c.fd, buf.ptr, len.*, linux.MSG.NOSIGNAL | linux.MSG.DONTWAIT, null, 0)) catch |err| switch (err) {
                error.Interrupted => continue,
                error.WouldBlock => return false,
                else => return error.Closed,
            };
            @memmove(buf[0 .. len.* - sent], buf[sent..len.*]);
            len.* -= sent;
        }
        return true;
    }

    /// Reads what has arrived, without waiting. False if nothing was there. While signing in,
    /// it also reads the bus's answer and, on OK, sends BEGIN and the waiting messages.
    pub fn fill(c: *Conn) Error!bool {
        if (c.state == .closed) return error.Closed;
        if (c.in_start > 0) {
            @memmove(c.in[0 .. c.in_end - c.in_start], c.in[c.in_start..c.in_end]);
            c.in_end -= c.in_start;
            c.in_start = 0;
        }
        if (c.in_end == c.in.len) {
            // Full of whole messages nobody took yet: take them first.
            return false;
        }
        const got = while (true) {
            break sys.read(c.fd, c.in[c.in_end..]) catch |err| switch (err) {
                error.Interrupted => continue,
                error.WouldBlock => return false,
                else => return error.Closed,
            };
        };
        if (got == 0) return error.Closed;
        c.in_end += got;
        if (c.state == .authenticating) try c.signIn();
        return true;
    }

    /// Reads the bus's answer to AUTH, once a whole line is in.
    fn signIn(c: *Conn) Error!void {
        const waiting = c.in[c.in_start..c.in_end];
        const end = std.mem.find(u8, waiting, "\r\n") orelse {
            if (waiting.len > 512) return error.Refused;
            return;
        };
        const line = waiting[0..end];
        c.in_start += end + 2;
        if (c.files == .asked) {
            // "AGREE_UNIX_FD", or an ERROR from a bus that can't: it goes on without.
            c.files = if (std.mem.eql(u8, line, "AGREE_UNIX_FD")) .yes else .no;
        } else {
            // "OK <server guid>". Anything else (REJECTED, ERROR, DATA) means EXTERNAL didn't
            // work, and it is the only mechanism zui offers.
            if (!std.mem.startsWith(u8, line, "OK ")) return error.Refused;
            if (c.files == .ask) {
                const ask_line = "NEGOTIATE_UNIX_FD\r\n";
                @memcpy(c.auth[c.auth_len..][0..ask_line.len], ask_line);
                c.auth_len += ask_line.len;
                c.files = .asked;
                return c.flush();
            }
        }
        const begin_line = "BEGIN\r\n";
        @memcpy(c.auth[c.auth_len..][0..begin_line.len], begin_line);
        c.auth_len += begin_line.len;
        c.state = .ready;
        try c.flush();
    }

    /// The next whole message, or null when none is waiting. It points into the read buffer and
    /// holds until the next call to `next` or `fill`. Messages too big for the buffer and ones
    /// that don't parse are dropped, but an answer too big comes out as an error, `too_big` with no
    /// body: whoever waits for it would wait for ever. A stream that makes no sense ends the
    /// connection with an error. `Hello`'s answer is taken here (see `uniqueName`), not handed out.
    pub fn next(c: *Conn) Error!?wire.Message {
        return c.nextMessage(false);
    }

    fn nextMessage(c: *Conn, stop_after_hello: bool) Error!?wire.Message {
        if (c.state != .ready) return null;
        while (true) {
            if (c.discard > 0) {
                const drop = @min(c.discard, c.in_end - c.in_start);
                c.in_start += drop;
                c.discard -= drop;
                if (c.discard > 0) return null;
            }
            const waiting = c.in[c.in_start..c.in_end];
            if (waiting.len < 16) return null;
            const len = try wire.messageLength(waiting[0..16]);
            const kind: wire.Kind = @fromBackingInt(@intCast(waiting[1]));
            const whole = len <= c.in.len;
            // Of an answer too big, the header says which call it is for.
            const need = if (whole) len else wire.headLength(waiting[0..16]);
            if (!whole and ((kind != .reply and kind != .failure) or need > c.in.len)) {
                c.discard = len;
                continue;
            }
            if (waiting.len < need) {
                // Make room for the rest: what is read must sit in one piece.
                if (c.in_start > 0 and c.in_start + need > c.in.len) {
                    @memmove(c.in[0..waiting.len], waiting);
                    c.in_end = waiting.len;
                    c.in_start = 0;
                }
                return null;
            }
            // Its header stays where it is until the next call, which throws all of it away.
            if (whole) c.in_start += len else c.discard = len;
            var m = (if (whole) wire.parse(waiting[0..len]) else wire.parseHead(waiting[0..need])) catch continue;
            if (!whole) {
                if (m.kind == .reply) m.error_name = too_big;
                m.kind = .failure;
                m.signature = "";
            }
            if (c.hello_serial != 0 and m.reply_serial == c.hello_serial and std.mem.eql(u8, m.sender, bus_name)) {
                c.hello_serial = 0;
                if (m.kind != .reply or !std.mem.eql(u8, m.signature, "s")) return error.Refused;
                var r = m.body();
                const name = r.string() catch return error.Refused;
                if (name.len == 0 or name.len > c.name.len) return error.Refused;
                @memcpy(c.name[0..name.len], name);
                c.name_len = name.len;
                if (stop_after_hello) return null;
                continue;
            }
            return m;
        }
    }

    // ---- common messages ----

    /// Calls a method whose arguments are all simple (see `wire.Writer.value`): `args` is a
    /// tuple, one value per type in `signature`. Returns the serial, to match the reply, or
    /// null if it couldn't be queued.
    pub fn call(c: *Conn, destination: []const u8, path: []const u8, interface: []const u8, member: []const u8, comptime signature: []const u8, args: anytype) ?u32 {
        var w = c.writer();
        const serial = c.nextSerial();
        wire.begin(&w, .call, 0, serial, .{ .destination = destination, .path = path, .interface = interface, .member = member, .signature = signature });
        inline for (args, 0..) |arg, i| {
            const at = comptime position(signature, i);
            w.value(signature[at..][0..comptime wire.singleLength(signature[at..])], arg);
        }
        return if (c.send(&w)) serial else null;
    }

    /// Starts a call with any arguments: write the body, then `send`. `serial.*` is the
    /// call's serial, to match the reply.
    pub fn beginCall(c: *Conn, destination: ?[]const u8, path: []const u8, interface: ?[]const u8, member: []const u8, signature: []const u8, serial: *u32) wire.Writer {
        var w = c.writer();
        serial.* = c.nextSerial();
        wire.begin(&w, .call, 0, serial.*, .{ .destination = destination, .path = path, .interface = interface, .member = member, .signature = signature });
        return w;
    }

    /// Starts a reply to `m`. Write the body, then `send`.
    pub fn reply(c: *Conn, m: *const wire.Message, signature: []const u8) wire.Writer {
        var w = c.writer();
        wire.begin(&w, .reply, wire.no_reply, c.nextSerial(), .{ .reply_serial = m.serial, .destination = if (m.sender.len > 0) m.sender else null, .signature = signature });
        return w;
    }

    /// Replies with nothing, if a reply is wanted.
    pub fn replyEmpty(c: *Conn, m: *const wire.Message) void {
        if (!m.wantsReply()) return;
        c.replyEmptyTo(m.sender, m.serial);
    }

    /// Replies with nothing to call `serial` from `sender`, answered later than it came.
    pub fn replyEmptyTo(c: *Conn, sender: []const u8, serial: u32) void {
        var w = c.writer();
        wire.begin(&w, .reply, wire.no_reply, c.nextSerial(), .{ .reply_serial = serial, .destination = if (sender.len > 0) sender else null, .signature = "" });
        _ = c.send(&w);
    }

    /// Replies with an error, if a reply is wanted.
    pub fn fail(c: *Conn, m: *const wire.Message, name: []const u8, text: []const u8) void {
        if (!m.wantsReply()) return;
        c.failTo(m.sender, m.serial, name, text);
    }

    /// Replies with an error to call `serial` from `sender`.
    pub fn failTo(c: *Conn, sender: []const u8, serial: u32, name: []const u8, text: []const u8) void {
        var w = c.writer();
        wire.begin(&w, .failure, wire.no_reply, c.nextSerial(), .{ .reply_serial = serial, .destination = if (sender.len > 0) sender else null, .error_name = name, .signature = "s" });
        w.string(text);
        _ = c.send(&w);
    }

    /// Starts a signal to every listener. Write the body, then `send`.
    pub fn signal(c: *Conn, path: []const u8, interface: []const u8, member: []const u8, signature: []const u8) wire.Writer {
        return c.signalTo(null, path, interface, member, signature);
    }

    /// Starts a signal to one peer (`destination`), or to every listener (null).
    pub fn signalTo(c: *Conn, destination: ?[]const u8, path: []const u8, interface: []const u8, member: []const u8, signature: []const u8) wire.Writer {
        var w = c.writer();
        wire.begin(&w, .signal, wire.no_reply, c.nextSerial(), .{ .destination = destination, .path = path, .interface = interface, .member = member, .signature = signature });
        return w;
    }

    // ---- waiting, for tools and tests ----

    /// Blocks until signed in and `Hello` is answered, for at most `timeout_ns`. Messages that
    /// came after `Hello`'s answer stay in the buffer for `next`. `Refused` when anything else
    /// comes before that answer: a bus answers `Hello` first (nothing can be routed to a
    /// connection without a name), so such a stream can't be trusted, and keeping the message
    /// would mean reading past it in the same buffer. `Closed` at once on a closed connection.
    /// For tools and tests: an app with a loop pumps the connection instead (and its `next`
    /// hands such a message out).
    pub fn waitReady(c: *Conn, timeout_ns: u64) Error!void {
        const deadline = sys.monoNs() +| timeout_ns;
        while (!c.ready()) {
            // This was `unreachable`, which any early message reached (zui review 2026-12-09).
            if (c.state == .ready and try c.nextMessage(true) != null) return error.Refused;
            if (c.ready()) return;
            try c.waitOnce(deadline);
        }
    }

    /// Blocks until the reply (or error) to `serial` comes, for at most `timeout_ns`, and
    /// returns it. **Every other message that comes meanwhile is dropped.** `Closed` at once on a
    /// closed connection. For tools like a second launch handing over to the first; an app with
    /// a loop matches replies instead. The answer is known by its serial alone, which another program
    /// could guess: where that matters, look at its `sender`.
    pub fn waitReply(c: *Conn, serial: u32, timeout_ns: u64) Error!wire.Message {
        const deadline = sys.monoNs() +| timeout_ns;
        while (true) {
            while (try c.next()) |m| {
                if ((m.kind == .reply or m.kind == .failure) and m.reply_serial == serial) return m;
            }
            try c.waitOnce(deadline);
        }
    }

    fn waitOnce(c: *Conn, deadline: u64) Error!void {
        // `poll` skips an fd of -1, so a closed connection would sleep out the whole timeout
        // (zui review 2026-12-09).
        if (c.state == .closed or c.fd < 0) return error.Closed;
        const now = sys.monoNs();
        if (now >= deadline) return error.Timeout;
        var fds = [_]linux.pollfd{c.pollfd()};
        try sys.poll(&fds, deadline - now);
        try c.pump(fds[0].revents);
    }
};

/// The error name of an answer that was too big for `Buffers.in`, as `Conn.next` gives it.
pub const too_big = "org.freedesktop.DBus.Error.LimitsExceeded";

/// Where the `i`th simple argument's letter is in a signature of simple types and arrays of them.
fn position(comptime signature: []const u8, comptime i: usize) usize {
    comptime var at: usize = 0;
    comptime var n: usize = 0;
    inline while (n < i) : (n += 1) at += wire.singleLength(signature[at..]);
    return at;
}

test "bus addresses: escapes, abstract names, the first usable entry, the environment" {
    var buf: [108]u8 = undefined;
    try std.testing.expectEqualStrings("/run/user/1000/bus", try unescape("/run/user/1000/bus", &buf));
    try std.testing.expectEqualStrings("/a b", try unescape("/a%20b", &buf));
    try std.testing.expectError(error.NoBus, unescape("/a%2", &buf));
    try std.testing.expectError(error.NoBus, unescape("/a%zz", &buf));

    const a = try Address.parse("tcp:host=x,port=1;unix:guid=abc,path=/x/b%20us");
    try std.testing.expectEqualStrings("/x/b us", std.mem.sliceTo(&a.sockaddr.path, 0));
    try std.testing.expectEqual(@as(usize, @offsetOf(linux.sockaddr.un, "path") + 8), a.len);
    const ab = try Address.parse("unix:abstract=/tmp/dbus-x");
    try std.testing.expectEqual(@as(u8, 0), ab.sockaddr.path[0]);
    try std.testing.expectEqualStrings("/tmp/dbus-x", std.mem.sliceTo(ab.sockaddr.path[1..], 0));
    try std.testing.expectEqual(@as(usize, @offsetOf(linux.sockaddr.un, "path") + 12), ab.len);
    try std.testing.expectError(error.NoBus, Address.parse("unix:dir=/run;tcp:host=x"));
    try std.testing.expectError(error.NoBus, Address.parse(""));
    var long: [200]u8 = @splat('a');
    long[0] = '/';
    try std.testing.expectError(error.NameTooLong, Address.path(&long));

    // The environment: the address variable first, then the runtime folder, else no bus.
    const both = [_:null]?[*:0]const u8{ "XDG_RUNTIME_DIR=/r", "DBUS_SESSION_BUS_ADDRESS=unix:path=/s" };
    const s = try Address.session(.{ .block = &both });
    try std.testing.expectEqualStrings("/s", std.mem.sliceTo(&s.sockaddr.path, 0));
    const runtime = [_:null]?[*:0]const u8{"XDG_RUNTIME_DIR=/r"};
    const r = try Address.session(.{ .block = &runtime });
    try std.testing.expectEqualStrings("/r/bus", std.mem.sliceTo(&r.sockaddr.path, 0));
    const relative = [_:null]?[*:0]const u8{"XDG_RUNTIME_DIR=r"};
    try std.testing.expectError(error.NoBus, Address.session(.{ .block = &relative }));
    try std.testing.expectError(error.NoBus, Address.session(.empty));
}

test "the buffers of a connection cost nothing before they are used" {
    var memory: [4096]u8 = @splat(7);
    var fixed: std.heap.FixedBufferAllocator = .init(&memory);
    const b = try Buffers.alloc(fixed.allocator(), .{ .in = 2048, .out = 1024, .scratch = 0 });
    for ([_][]u8{ b.in, b.out }) |one| for (one) |byte| try std.testing.expectEqual(7, byte);
    b.free(fixed.allocator());
    for (memory) |byte| try std.testing.expectEqual(7, byte);
    // None is left behind when there isn't room for all three.
    for (0..3) |n| {
        var failing: std.testing.FailingAllocator = .init(std.testing.allocator, .{ .fail_index = n });
        try std.testing.expectError(error.OutOfMemory, Buffers.alloc(failing.allocator(), .{}));
    }
}

test "fuzz: no byte stream can confuse the framing" {
    var rng = os.fuzz.Rng.init(0x66726d);
    var in: [36 * 1024]u8 = undefined;
    var nothing: [0]u8 = .{};
    var c: Conn = .init(.{ .in = &in, .out = &nothing, .scratch = &nothing });
    c.state = .ready;
    var chunk: [9000]u8 align(8) = undefined;
    for (0..os.fuzz.rounds * 20) |_| {
        // A valid header with a lying length, a real small message, or noise, cut anywhere.
        var len: usize = 0;
        switch (rng.below(3)) {
            0 => {
                var w: wire.Writer = .{ .buf = &chunk };
                wire.begin(&w, .call, 0, 1, .{ .path = "/", .member = "M", .signature = "s" });
                w.string("hello");
                wire.finish(&w);
                len = w.len;
            },
            1 => {
                @memcpy(chunk[0..16], &[16]u8{ 'l', 1, 0, 1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 0, 0, 0 });
                std.mem.writeInt(u32, chunk[4..8], rng.edgy(u32), .little);
                std.mem.writeInt(u32, chunk[12..16], rng.edgy(u32) & 0xffff, .little);
                len = 16 + rng.below(200);
                rng.random().bytes(chunk[16..len]);
            },
            else => {
                len = rng.below(chunk.len);
                rng.random().bytes(chunk[0..len]);
            },
        }
        const bytes = rng.damage(&chunk, len);
        // What `fill` would have read.
        if (c.in_start > 0) {
            @memmove(c.in[0 .. c.in_end - c.in_start], c.in[c.in_start..c.in_end]);
            c.in_end -= c.in_start;
            c.in_start = 0;
        }
        const room = c.in.len - c.in_end;
        const take = @min(room, bytes.len);
        @memcpy(c.in[c.in_end..][0..take], bytes[0..take]);
        c.in_end += take;
        var seen: usize = 0;
        while (seen < 64) : (seen += 1) {
            const m = c.next() catch {
                // Nonsense ends the connection: start again as a reconnect would.
                c.in_start = 0;
                c.in_end = 0;
                c.discard = 0;
                break;
            } orelse break;
            var r = m.body();
            _ = r.string() catch {};
        }
        try std.testing.expect(c.in_start <= c.in_end and c.in_end <= c.in.len);
    }
}

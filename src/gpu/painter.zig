//! The painter: one process that has the card and paints for every app that connects.
//!
//! It takes each app for hostile. What an app can do is in talk.zig, and it is little: ask for pictures for a window, and
//! ask for a frame. All it says is checked before anything else looks at it, and an app that says something no working
//! app says is hung up on. It holds up nobody else:
//!
//! - One frame at a time. An app's next ask isn't even read until the card has finished its last.
//! - No frame is more than so much work (`gate.allowed`), and no app has more than so much of the card's memory.
//! - Nothing here waits for an app: neither to read an answer nor to send the rest of something.
//!
//! `Hand` is the card (`Card`), or a stand-in for tests that need none.
//!
//! Lock the process in (`os.confine.lock(rules(card.device))`) after opening the card and before the first `turn`. tools/painter.zig is the
//! program that does.

const std = @import("std");
const builtin = @import("builtin");
const os = @import("os");
const draw = @import("draw");
const talk = @import("talk.zig");
const gate_mod = @import("gate.zig");
const shape_mod = @import("shape.zig");
const sys = os.sys;
const linux = sys.linux;
const Shape = shape_mod.Shape;

/// The room for one mark that is kept from frame to frame.
const mark_kept = 64 * 1024;
const Limits = shape_mod.Limits;
const Ask = talk.Ask;
const Answer = talk.Answer;

/// The most apps at a time.
pub const max_guests = 64;
/// The most connections from one process. An app needs one.
pub const max_from_one = 4;
/// The most pixels all of an app's pictures may have together: 512 MB on the card, or five 4K windows of three.
pub const max_pixels = 128 << 20;
/// The most those of all apps may have together: 2 GB, or ten 4K windows of three and as many again.
pub const max_pixels_of_all = 512 << 20;

/// What the painter's process still needs once the card is open (os.confine). `device` is `Card.device`.
///
/// NVIDIA's driver opens its control device anew for every picture that another process shall see, so with that driver this
/// one file can still be opened. The painter has it open already: whoever got in would gain nothing by it.
pub fn rules(device: u64) os.confine.Rules {
    const own = drivenBy(device, "nvidia");
    return .{ .calls = if (own) calls ++ callsNamed("openat") else calls, .devices = devices, .files = if (own) &.{"/dev/nvidiactl"} else &.{} };
}

/// Whether the driver of that name has the device. True if the kernel doesn't say.
fn drivenBy(device: u64, name: []const u8) bool {
    // `makedev`, as `Card.device` has it.
    const major = (device >> 8 & 0xfff) | (device >> 32 & ~@as(u64, 0xfff));
    const minor = (device & 0xff) | (device >> 12 & ~@as(u64, 0xff));
    var buf: [96]u8 = undefined;
    const link = std.mem.printSentinel(&buf, "/sys/dev/char/{d}:{d}/device/driver", .{ major, minor }, 0) catch return true;
    var to: [256]u8 = undefined;
    const len = sys.check(linux.readlink(link, &to, to.len)) catch return true;
    return std.mem.eql(u8, std.Io.Dir.path.basename(to[0..len]), name);
}

const calls = callsNamed("accept4 recvfrom sendmsg getsockopt setsockopt memfd_create ftruncate fcntl close ppoll clock_gettime " ++
    // The driver's, seen on NVIDIA 620 on 2026-12-24. One that needs others fails in `zig build test-card`.
    "ioctl read lseek poll dup futex sched_yield clock_nanosleep epoll_wait epoll_pwait recvmsg getpid " ++
    "mmap mprotect munmap mremap madvise brk " ++
    // Last words.
    "write writev rt_sigaction rt_sigreturn rt_sigprocmask gettid tgkill exit exit_group");

/// DRM, NVIDIA's own, dma-buf, sync files, and the 0 of NVIDIA's memory manager.
const devices = "dFb>\x00";

inline fn callsNamed(comptime names: []const u8) []const linux.SYS {
    comptime {
        var list: []const linux.SYS = &.{};
        var each = std.mem.tokenizeScalar(u8, names, ' ');
        // `poll` and `epoll_wait` aren't there on every machine.
        while (each.next()) |name| if (@hasField(linux.SYS, name)) {
            list = list ++ &[_]linux.SYS{@field(linux.SYS, name)};
        };
        return list;
    }
}

/// Paints for every app that connects, on one thread.
pub fn Painter(comptime Hand: type) type {
    // Here, where it reads what other programs write: a program's own mode says nothing about this module's.
    if (!builtin.is_test and !builtin.mode.runtimeSafety()) @compileError("build the painter with -Doptimize=safe: it reads what other programs write");
    return struct {
        gpa: std.mem.Allocator,
        hand: *Hand,
        /// Where apps connect. The caller's to close.
        door: sys.fd_t,
        /// The user this process runs as. Nobody else is let in.
        owner: linux.uid_t,
        /// When to look at the door again, after it couldn't be opened.
        door_shut_until: u64 = 0,
        guests: [max_guests]?*Guest = @splat(null),
        /// Who goes first, so that nobody always does.
        first: usize = 0,
        /// A frame's shapes, out of reach of the app that wrote them.
        checked: []Shape,
        /// A mark's pixels, likewise.
        mark: std.ArrayList(u8) = .empty,
        /// When the last app left.
        alone_since: u64,
        /// How long an app isn't heard after a frame that was refused: it cost nothing on the card, so no fence holds it.
        rest_refused_ns: u64 = 16 * std.time.ns_per_ms,
        /// The same after new pictures. New memory is slow to get, for the whole system.
        rest_window_ns: u64 = 2 * std.time.ns_per_ms,
        /// The most pixels all apps' pictures may have together, and how many they have.
        most_pixels: u64 = max_pixels_of_all,
        pixels: u64 = 0,

        const Self = @This();

        const Guest = struct {
            fd: sys.fd_t,
            pid: linux.pid_t,
            since: u64,
            /// What it has after `hello`.
            room: ?Room = null,
            /// Turns readable when the card has done its last frame; -1 when it has.
            fence: sys.fd_t = -1,
            /// It isn't listened to before.
            rest_until: u64 = 0,
            /// When it last asked for something.
            asked: u64 = 0,
        };

        const Room = struct {
            desk: talk.Desk,
            gate: gate_mod.Gate = .{},
            paints: Hand.Guest,
            /// How many pages its pictures have, which count as pictures of windows do.
            pages: u32 = 0,
            windows: [talk.max_windows]Window = @splat(.{}),
            pixels: u64 = 0,
        };

        const Window = struct {
            width: u32 = 0,
            height: u32 = 0,
            count: u32 = 0,
            sheets: [talk.max_buffers]Hand.Sheet = undefined,

            fn area(w: *const Window) u64 {
                return @as(u64, w.width) * w.height * w.count;
            }
        };

        /// `door`: a listening `SOCK_SEQPACKET` socket.
        pub fn init(gpa: std.mem.Allocator, hand: *Hand, door: sys.fd_t) error{ OutOfMemory, Failed }!Self {
            refuseFiles(door);
            sys.setNonblocking(door, true) catch return error.Failed;
            return .{ .gpa = gpa, .hand = hand, .door = door, .owner = linux.geteuid(), .checked = try gpa.alloc(Shape, Limits.shapes), .alone_since = sys.monoNs() };
        }

        /// Hangs up on everyone and frees everything but the card.
        pub fn deinit(p: *Self) void {
            for (&p.guests) |*slot| if (slot.* != null) p.hangUp(slot, .ending);
            p.mark.deinit(p.gpa);
            p.gpa.free(p.checked);
            p.* = undefined;
        }

        /// Paints until nobody has been connected for `idle_ns`. `Lost`: the card was reset, and all on it is gone.
        /// `Failed`: the kernel won't let it wait for anyone.
        pub fn run(p: *Self, idle_ns: u64) error{ Lost, Failed }!void {
            while (true) {
                const now = sys.monoNs();
                const alone = p.count() == 0;
                if (alone and now -| p.alone_since >= idle_ns) return;
                try p.turn(if (alone) p.alone_since + idle_ns - now else null);
            }
        }

        /// How many apps are connected.
        pub fn count(p: *const Self) usize {
            var n: usize = 0;
            for (p.guests) |g| n += @intFromBool(g != null);
            return n;
        }

        /// Waits up to `timeout_ns` (null: for as long as it takes) and does one thing for each app that asks for something.
        pub fn turn(p: *Self, timeout_ns: ?u64) error{ Lost, Failed }!void {
            var fds: [1 + 2 * max_guests]linux.pollfd = @splat(.{ .fd = -1, .events = 0, .revents = 0 });
            var now = sys.monoNs();
            var until: u64 = if (timeout_ns) |t| now +| t else std.math.maxInt(u64);
            if (now >= p.door_shut_until) {
                fds[0] = .{ .fd = p.door, .events = linux.POLL.IN, .revents = 0 };
            } else until = @min(until, p.door_shut_until);
            for (p.guests, 0..) |slot, i| {
                const g = slot orelse continue;
                // With no events asked for, a socket still tells that the other side is gone.
                fds[1 + 2 * i] = .{ .fd = g.fd, .events = 0, .revents = 0 };
                if (g.fence >= 0) {
                    fds[2 + 2 * i] = .{ .fd = g.fence, .events = linux.POLL.IN, .revents = 0 };
                } else if (now < g.rest_until) {
                    until = @min(until, g.rest_until);
                } else fds[1 + 2 * i].events = linux.POLL.IN;
                if (g.room == null) until = @min(until, g.since + time_for_hello);
            }
            // It won't work the next time either: with too few open files allowed, say.
            sys.poll(&fds, if (until == std.math.maxInt(u64)) null else until -| now) catch return error.Failed;
            now = sys.monoNs();
            defer p.first = (p.first + 1) % max_guests;
            for (0..max_guests) |n| {
                const i = (p.first + n) % max_guests;
                const slot = &p.guests[i];
                const g = slot.* orelse continue;
                const socket = fds[1 + 2 * i].revents;
                if (socket & (linux.POLL.HUP | linux.POLL.ERR | linux.POLL.NVAL) != 0) {
                    p.hangUp(slot, null);
                    continue;
                }
                if (fds[2 + 2 * i].revents != 0) {
                    sys.close(g.fence);
                    g.fence = -1;
                }
                if (socket & linux.POLL.IN != 0) {
                    const from = sys.monoNs();
                    p.hear(g) catch |err| switch (err) {
                        error.Lost => |e| return e,
                        error.Closed => p.hangUp(slot, null),
                        error.Nonsense => p.hangUp(slot, .nonsense),
                        error.OtherVersion => p.hangUp(slot, .other_version),
                        error.NoMemory => p.hangUp(slot, .no_memory),
                    };
                    // Whatever an app asks for, a card's fence holds only what the card does. The rest is this thread's
                    // time, new marks above all, and while another app is at work too, none gets more than a quarter of it.
                    const till = sys.monoNs();
                    if (slot.*) |still| {
                        still.asked = till;
                        if (p.shared(i, till)) still.rest_until = @max(still.rest_until, till +| 3 * (till - from));
                    }
                } else if (g.room == null and now -| g.since >= time_for_hello) p.hangUp(slot, .nonsense);
            }
            if (fds[0].revents != 0) p.letIn();
        }

        /// Whether an app other than the one at `slot` asked for something in the last second.
        fn shared(p: *const Self, slot: usize, now: u64) bool {
            for (p.guests, 0..) |guest, i| if (guest) |g| {
                if (i != slot and g.asked +| std.time.ns_per_s > now) return true;
            };
            return false;
        }

        /// How long an app may stay without a word.
        const time_for_hello = 5 * std.time.ns_per_s;

        fn letIn(p: *Self) void {
            const fd: sys.fd_t = @intCast(sys.check(linux.accept4(p.door, null, null, linux.SOCK.CLOEXEC | linux.SOCK.NONBLOCK)) catch |err| {
                // No files left, say: the door would go on ringing.
                if (err != error.WouldBlock and err != error.Interrupted) p.door_shut_until = sys.monoNs() + 100 * std.time.ns_per_ms;
                return;
            });
            p.seat(fd) catch sys.close(fd);
        }

        fn seat(p: *Self, fd: sys.fd_t) error{ OutOfMemory, Failed, Refused }!void {
            // Who connected, as the kernel saw it then. The folder the door is in keeps others out already.
            const Who = extern struct { pid: linux.pid_t, uid: linux.uid_t, gid: linux.gid_t };
            var who: Who = undefined;
            var len: linux.socklen_t = @sizeOf(Who);
            _ = sys.check(linux.getsockopt(fd, linux.SOL.SOCKET, linux.SO.PEERCRED, std.mem.asBytes(&who), &len)) catch return error.Failed;
            if (len != @sizeOf(Who) or who.uid != p.owner) return error.Refused;
            var same: usize = 0;
            var free: ?*?*Guest = null;
            for (&p.guests) |*slot| {
                if (slot.*) |g| same += @intFromBool(g.pid == who.pid) else free = free orelse slot;
            }
            if (same >= max_from_one) return error.Refused;
            const slot = free orelse return error.Refused;
            refuseFiles(fd);
            // Room for a few answers. The kernel counts files on their way against the painter as a whole, so an app that
            // never reads its answers could otherwise use them all up for everyone.
            const small: c_int = 4096;
            _ = sys.check(linux.setsockopt(fd, linux.SOL.SOCKET, linux.SO.SNDBUF, std.mem.asBytes(&small), @sizeOf(c_int))) catch return error.Failed;
            const g = try p.gpa.create(Guest);
            g.* = .{ .fd = fd, .pid = who.pid, .since = sys.monoNs() };
            slot.* = g;
        }

        fn hangUp(p: *Self, slot: *?*Guest, why: ?Answer.Reason) void {
            const g = slot.*.?;
            slot.* = null;
            if (why) |w| talk.answer(g.fd, &.{ .kind = @backingInt(Answer.Kind.goodbye), .count = @backingInt(w) }, &.{}) catch {};
            if (g.room) |*r| {
                for (&r.windows) |*w| p.empty(r, w);
                p.shrink(r);
                p.hand.dropGuest(&r.paints);
                r.desk.close();
            }
            if (g.fence >= 0) sys.close(g.fence);
            sys.close(g.fd);
            p.gpa.destroy(g);
            p.alone_since = sys.monoNs();
        }

        const Trouble = error{ Lost, Closed, Nonsense, OtherVersion, NoMemory };

        /// Does one thing an app asks for.
        fn hear(p: *Self, g: *Guest) Trouble!void {
            const a = talk.nextAsk(g.fd) catch |err| switch (err) {
                error.WouldBlock => return,
                error.Closed, error.Nonsense => |e| return e,
            };
            const kind = std.enums.fromInt(Ask.Kind, a.kind) orelse return error.Nonsense;
            if (kind == .hello) return p.welcome(g, &a);
            const r = if (g.room) |*r| r else return error.Nonsense;
            if (a.window >= talk.max_windows) return error.Nonsense;
            const done = switch (kind) {
                .hello => unreachable,
                .window => p.window(g, r, &a),
                .frame => p.frame(g, r, &a),
            };
            done catch |err| {
                const why: Answer.Reason = switch (err) {
                    error.NoMemory => .no_memory,
                    error.TooMuchWork => .too_much_work,
                    error.Lost, error.Closed, error.Nonsense => |e| return e,
                };
                // The app starts its marks afresh after this.
                r.gate.forget();
                g.rest_until = sys.monoNs() + p.rest_refused_ns;
                try reply(g, &.{ .kind = @backingInt(Answer.Kind.refused), .window = a.window, .serial = a.serial, .count = @backingInt(why) }, &.{});
            };
        }

        /// An app that lets its answers pile up is hung up on, like one that is gone.
        fn reply(g: *Guest, a: *const Answer, files: []const sys.fd_t) error{Closed}!void {
            talk.answer(g.fd, a, files) catch return error.Closed;
        }

        fn welcome(p: *Self, g: *Guest, a: *const Ask) Trouble!void {
            if (g.room != null) return error.Nonsense;
            if (a.version != talk.version) return error.OtherVersion;
            var desk, const file = talk.Desk.make() catch return error.NoMemory;
            defer sys.close(file);
            // Made first: Zig writes a value in place, and a room that fails halfway would count as there.
            const paints = p.hand.makeGuest() catch |err| {
                desk.close();
                return err;
            };
            g.room = .{ .desk = desk, .paints = paints };
            const list = p.hand.layouts();
            var out: Answer = .{ .kind = @backingInt(Answer.Kind.welcome), .serial = a.serial, .device = p.hand.device, .version = talk.version, .layout_count = @intCast(list.len) };
            @memcpy(out.layouts[0..list.len], list);
            try reply(g, &out, &.{file});
        }

        /// Gives a window's pictures back.
        fn empty(p: *Self, r: *Room, w: *Window) void {
            r.pixels -= w.area();
            p.pixels -= w.area();
            for (w.sheets[0..w.count]) |*s| p.hand.dropSheet(s);
            w.* = .{};
        }

        const page_pixels = Limits.atlas * Limits.atlas;

        /// Gives its marks' pages back.
        fn shrink(p: *Self, r: *Room) void {
            p.hand.dropPictures(&r.paints);
            r.pixels -= @as(u64, r.pages) * page_pixels;
            p.pixels -= @as(u64, r.pages) * page_pixels;
            r.pages = 0;
        }

        /// Has at least `least` pages for its pictures.
        fn grow(p: *Self, r: *Room, least: u32) error{ Lost, NoMemory }!void {
            if (least <= r.pages) return;
            // Half as many again: each time all that is there is copied.
            const to = @min(@max(least, r.pages + r.pages / 2), Limits.pages);
            const more = @as(u64, to - r.pages) * page_pixels;
            if (r.pixels + more > max_pixels or p.pixels + more > p.most_pixels) return error.NoMemory;
            try p.hand.grow(&r.paints, to);
            r.pages = to;
            r.pixels += more;
            p.pixels += more;
        }

        fn window(p: *Self, g: *Guest, r: *Room, a: *const Ask) error{ Lost, Closed, Nonsense, NoMemory }!void {
            const w = &r.windows[a.window];
            var out: Answer = .{ .kind = @backingInt(Answer.Kind.buffers), .window = a.window, .serial = a.serial };
            if (a.width == 0 and a.height == 0) {
                p.empty(r, w);
                // With its last window an app's marks go. It starts afresh, should it have another.
                if (for (&r.windows) |*other| {
                    if (other.count > 0) break false;
                } else true) {
                    r.gate.forget();
                    p.shrink(r);
                }
                return reply(g, &out, &.{});
            }
            if (a.width == 0 or a.height == 0 or a.width > Limits.window or a.height > Limits.window) return error.Nonsense;
            if (a.buffer == 0 or a.buffer > talk.max_buffers) return error.Nonsense;
            g.rest_until = sys.monoNs() + p.rest_window_ns;
            p.empty(r, w);
            w.width = a.width;
            w.height = a.height;
            errdefer p.empty(r, w);
            var files: [talk.max_files]sys.fd_t = undefined;
            for (0..a.buffer) |i| {
                const more = @as(u64, a.width) * a.height;
                if (r.pixels + more > max_pixels or p.pixels + more > p.most_pixels) return error.NoMemory;
                w.sheets[i] = try p.hand.makeSheet(a.width, a.height, a.layouts);
                w.count += 1;
                r.pixels += more;
                p.pixels += more;
                const handed = w.sheets[i].handed;
                files[i] = handed.file;
                out.offset[i] = handed.offset;
                out.stride[i] = handed.stride;
                out.layout[i] = handed.layout;
            }
            out.count = a.buffer;
            try reply(g, &out, files[0..a.buffer]);
            // The app has them now, and nobody else needs them.
            for (w.sheets[0..w.count]) |*s| s.closeFile();
        }

        fn frame(p: *Self, g: *Guest, r: *Room, a: *const Ask) error{ Lost, Closed, Nonsense, NoMemory, TooMuchWork }!void {
            const w = &r.windows[a.window];
            if (a.buffer >= w.count) return error.Nonsense;
            if (a.shapes > Limits.shapes or a.marks > Limits.marks or a.bytes > Limits.bytes) return error.Nonsense;
            if (a.afresh != 0) {
                r.gate.forget();
                p.shrink(r);
            }
            r.gate.empty(a.pages) catch return error.Nonsense;
            var at: usize = 0;
            for (r.desk.marks()[0..a.marks]) |*theirs| {
                const m = theirs.*;
                const place = r.gate.admit(m) catch return error.Nonsense;
                if (m.size() > a.bytes - at) return error.Nonsense;
                p.mark.resize(p.gpa, m.size()) catch return error.NoMemory;
                @memcpy(p.mark.items, r.desk.pixels()[at..][0..m.size()]);
                at += m.size();
                if (place.picture) try p.grow(r, @as(u32, place.page) + 1);
                try p.hand.putMark(&r.paints, place, p.mark.items);
            }
            // A large picture comes once. Letters are smaller than this.
            if (p.mark.capacity > mark_kept) p.mark.clearAndFree(p.gpa);
            _ = r.gate.pass(r.desk.shapes()[0..a.shapes], p.checked, w.width, w.height) catch |err| switch (err) {
                error.TooMuchWork => |e| return e,
                else => return error.Nonsense,
            };
            const area: draw.DeviceRect = .{ .x0 = a.area[0], .y0 = a.area[1], .x1 = a.area[2], .y1 = a.area[3] };
            g.fence = try p.hand.paint(&w.sheets[a.buffer], &r.paints, p.checked[0..a.shapes], area, a.base);
            try reply(g, &.{ .kind = @backingInt(Answer.Kind.done), .window = a.window, .serial = a.serial }, &.{g.fence});
        }
    };
}

/// Tells the kernel that nobody may send files over `fd`, or over a connection to it. Should it refuse, they are dropped when the
/// painter reads (`talk.nextAsk`).
fn refuseFiles(fd: sys.fd_t) void {
    const pass_rights = 83;
    const no: c_int = 0;
    _ = linux.setsockopt(fd, linux.SOL.SOCKET, pass_rights, std.mem.asBytes(&no), @sizeOf(c_int));
}

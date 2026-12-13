//! `Loop`: one thread's `poll` loop. It waits on the Wayland socket, the app's own descriptors
//! (a socket to another process, a pidfd, an inotify watch) and `zui.os.Queue` wake descriptors,
//! until the nearest deadline. With nothing changing and no deadline it waits with no timeout, so
//! an idle app costs nothing (PLAN.md §4.10).
//!
//! **Order, every pass.** Every buffered Wayland message is handed out before the app updates:
//! a roundtrip can leave a surface's first configure in the read buffer with the socket quiet, and
//! an update that only dispatches when the fd is readable never sees it (lesson 2026-12-08). The
//! socket is read at most `max_reads` times per pass, so a compositor that never stops sending
//! can't keep the app's other descriptors waiting (lull). Then the app updates (draws frames,
//! reads its descriptors, sets its next deadline with `wakeAt`), then the loop flushes and sleeps.
//!
//! **Animation** is paced by frame callbacks, not timers: a surface asks for one with each frame
//! and the callback arrives as a Wayland message, which wakes the loop. `wakeAt` is for later
//! work: a tooltip in 500 ms, the next second of a clock, a key repeat.
//!
//! **Both ways to run.** `run` owns the loop for a simple app. An app with its own loop keeps it
//! and uses what this is made of: `Display.conn.fd` and `Conn.pollEvents()` for its `poll`,
//! `Conn.pending()` (don't sleep while true), each surface's `deadline()`, and `Conn.next()`
//! before every update.
//!
//! The pattern is lull's window `serve` (one poll for Wayland, its socket and the frame clock;
//! a bounded read), tape's worker queue that wakes the UI's poll through an eventfd, and lull's
//! glass `due` (the next deadline, or none).

const std = @import("std");
const os = @import("os");
const wl = @import("wl");

const linux = std.os.linux;

/// The most descriptors besides the Wayland socket.
pub const max_sources = 16;
/// The most socket reads per pass (lull's bound).
pub const max_reads = 8;

/// What the loop can fail with.
pub const Error = wl.Error || os.sys.Error || error{
    /// Every source slot is in use.
    TooManySources,
};

/// One descriptor the loop waits on for the app.
pub const Source = struct {
    /// The descriptor; -1 for a free slot (`poll` skips it).
    fd: os.sys.fd_t = -1,
    /// What to wait for (`POLL.IN`, `POLL.OUT`).
    events: i16 = 0,
    /// What `poll` said last pass; 0 when it didn't wake for this one.
    revents: i16 = 0,
    /// A wake eventfd (from `zui.os.Queue`): the loop drains it as it wakes, so the app only
    /// pops.
    drain: bool = false,
};

/// The poll loop. Make it with `init`, add descriptors, then `run` it or call `wait` from your
/// own loop.
pub const Loop = struct {
    /// The Wayland connection.
    conn: *wl.Conn,
    /// The app's descriptors.
    sources: [max_sources]Source = @splat(.{}),
    /// The earliest `wakeAt` since the last wait, monotonic ns.
    deadline: ?u64 = null,
    /// Set by `stop`: `run` returns after this pass.
    stopped: bool = false,
    /// The socket was readable or hung up last pass.
    socket_ready: bool = false,
    /// How many times `wait` slept in `poll` (a timeout of 0 isn't sleeping), and how many of
    /// those with no timeout: for tests and for measuring that an idle app really sleeps.
    sleeps: u64 = 0,
    /// See `sleeps`.
    endless_sleeps: u64 = 0,

    /// A loop over `conn` (usually `&display.conn`).
    pub fn init(conn: *wl.Conn) Loop {
        return .{ .conn = conn };
    }

    /// Waits on `fd` for `events` too. Returns its slot, for `ready` and `remove`.
    pub fn add(loop: *Loop, fd: os.sys.fd_t, events: i16) Error!usize {
        for (&loop.sources, 0..) |*s, i| if (s.fd < 0) {
            s.* = .{ .fd = fd, .events = events };
            return i;
        };
        return error.TooManySources;
    }

    /// Waits on a `zui.os.Queue`'s wake descriptor (opening it if needed): each push wakes the
    /// loop. The loop drains the wake before the app's update, so the app just pops until null.
    pub fn addQueue(loop: *Loop, queue: anytype) Error!usize {
        try queue.openWake();
        const i = try loop.add(queue.wake_fd, linux.POLL.IN);
        loop.sources[i].drain = true;
        return i;
    }

    /// Stops waiting on slot `i`. The descriptor is not closed.
    pub fn remove(loop: *Loop, i: usize) void {
        loop.sources[i] = .{};
    }

    /// What `poll` said of slot `i` last pass (0: nothing). Remove a source once it hangs up
    /// (`POLL.HUP`): `poll` keeps waking for it at once, and the loop would never sleep.
    pub fn ready(loop: *const Loop, i: usize) i16 {
        return loop.sources[i].revents;
    }

    /// Wakes the loop at `t` (monotonic ns, `zui.os.sys.monoNs`) at the latest. Deadlines last one
    /// wait: set the ones still needed on every update. Null does nothing, so a surface's
    /// `deadline()` can be passed straight in. A time that has passed makes the next `wait` not
    /// sleep, so do (or drop) what was due before asking again: call `Surface.check` before passing
    /// its `deadline()` on, and don't ask for a time only a frame would deal with while the window is
    /// hidden. Asked again every pass, it keeps a core busy.
    pub fn wakeAt(loop: *Loop, t: ?u64) void {
        const at = t orelse return;
        loop.deadline = if (loop.deadline) |d| @min(d, at) else at;
    }

    /// Makes `run` return after this pass.
    pub fn stop(loop: *Loop) void {
        loop.stopped = true;
    }

    /// Hands every buffered message, and what the socket has now, to `handler.handle(m)`:
    /// whole messages already in the buffer always; the socket at most `max_reads` times.
    pub fn dispatch(loop: *Loop, handler: anytype) !void {
        var reads: usize = 0;
        while (true) {
            while (try loop.conn.nextBuffered()) |m| try handler.handle(m);
            // Every read counts, even one that brings only the connection's own messages.
            if (reads == max_reads) return;
            reads += 1;
            if (!try loop.conn.fill()) return;
        }
    }

    /// Flushes, then sleeps in `poll` until the socket, a source or the deadline wakes it. With no
    /// deadline it waits with no timeout. When a whole message is already buffered or the
    /// deadline has passed it doesn't sleep, but still looks at every descriptor (a timeout of 0),
    /// so an app that is always busy never starves its sources. Clears the deadline and drains
    /// queue wakes.
    pub fn wait(loop: *Loop) Error!void {
        defer loop.deadline = null;
        for (&loop.sources) |*s| s.revents = 0;
        loop.socket_ready = false;
        var blocked = false;
        loop.conn.flush() catch |err| switch (err) {
            error.WouldBlock => blocked = true,
            else => return err,
        };
        var timeout: ?u64 = if (loop.conn.pending()) 0 else null;
        if (loop.deadline) |d| {
            const now = os.sys.monoNs();
            const left = if (d > now) d - now else 0;
            timeout = if (timeout) |t| @min(t, left) else left;
        }
        var fds: [max_sources + 1]linux.pollfd = undefined;
        const out: i16 = if (blocked) linux.POLL.OUT else 0;
        fds[0] = .{ .fd = loop.conn.fd, .events = linux.POLL.IN | out, .revents = 0 };
        for (loop.sources, fds[1..]) |s, *f| f.* = .{ .fd = s.fd, .events = s.events, .revents = 0 };
        if (timeout != @as(?u64, 0)) loop.sleeps += 1;
        if (timeout == null) loop.endless_sleeps += 1;
        try os.sys.poll(&fds, timeout);
        loop.socket_ready = fds[0].revents != 0;
        for (&loop.sources, fds[1..]) |*s, f| {
            if (s.fd < 0) continue;
            s.revents = f.revents;
            if (s.drain and f.revents & linux.POLL.IN != 0) os.sys.drain(s.fd);
        }
    }

    /// Runs until `stop`: dispatch (`app.handle(m)` for each message), `app.update(loop)`, wait.
    /// The app draws its frames and reads its sources (`loop.ready(i)`) in `update`, and calls
    /// `wakeAt` for anything it needs later.
    pub fn run(loop: *Loop, app: anytype) !void {
        loop.stopped = false;
        while (true) {
            try loop.dispatch(app);
            try app.update(loop);
            if (loop.stopped) return;
            try loop.wait();
        }
    }
};

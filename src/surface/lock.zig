//! Lock surfaces (`ext-session-lock-v1`): a lock screen. The app asks the compositor to lock the
//! session; once it says `locked`, nothing but the lock surfaces is drawn or gets input until the
//! app unlocks. If the app dies while locked, the session stays locked: the compositor
//! guarantees that part, not the app.
//!
//! - `Lock`: the lock itself, and one `LockSurface` per output, including outputs that arrive
//!   while locked: covered as soon as their `wl_output` is bound (`output_bound`), before their
//!   description arrives, as ryos does. An output that goes takes its lock surface with it.
//! - `LockSurface`: one output's surface. The compositor dictates its size (the whole output);
//!   every frame must be exactly that size, or the compositor ends the connection.
//!
//! From ryos's `lock.zig`. Kept: lock surfaces made at once for every output (the compositor may
//! wait for them before it says `locked`, to show no unlocked frame) and for each output that
//! comes later; the size taken from each configure, drawn whole on a change; an output that goes
//! destroys its lock surface and releases the output; `finished` before `locked` means refused
//! (another locker holds the session), after it means the compositor ended the lock; a roundtrip
//! after `unlock_and_destroy` before the process exits (`Lock.unlock` says so). New here: the
//! protocol's rules kept by the type, so a mistake can't end the connection: no commit before
//! the first configure and never one without a buffer (`LockSurface` has no bare commit); after
//! `finished` the lock is destroyed the right way (`destroy` before `locked`, `unlock_and_destroy`
//! after); `deinit` while locked leaves the lock alone (`destroy` would be a protocol error, and
//! a locker that quits must leave the session locked); `deinit` while still asking destroys the
//! lock only if the compositor's `finished` is already in the read buffer, since `destroy` after a
//! `locked` the compositor has sent (even one not read yet) is a protocol error; a configure size
//! of 0 or past `surface.max_side` is acked and ignored; scale and buffer age from `Surface`,
//! which ryos's lock screen lacked (it drew at scale 1).

const std = @import("std");
const wl = @import("wl");
const surface_mod = @import("surface.zig");
const display_mod = @import("display.zig");

const p = wl.protocol;
const Display = display_mod.Display;
const Surface = surface_mod.Surface;
const Event = surface_mod.Event;
const Frame = surface_mod.Frame;

/// What locking can fail with.
pub const Error = surface_mod.Error || error{
    /// The compositor has no `ext_session_lock_manager_v1`.
    NoSessionLock,
    /// `unlock` before the compositor said `locked` (a protocol error if it were sent).
    NotLocked,
    /// Every lock surface slot is in use.
    TooMany,
};

/// Where the lock stands.
pub const State = enum {
    /// Asked for; the compositor hasn't answered yet.
    asking,
    /// Locked: only the lock surfaces are shown.
    locked,
    /// The compositor refused the lock, or ended it (see `LockEvent.finished`). The lock object
    /// is destroyed.
    finished,
    /// Unlocked by the app. The lock object is destroyed.
    unlocked,
};

/// One output's lock surface. The `Lock` makes and destroys it.
pub const LockSurface = struct {
    /// The `wl_surface` part: buffers, scale, frames.
    surface: Surface,
    /// The `ext_session_lock_surface_v1`.
    role: u32 = 0,
    /// The `wl_output` it covers.
    output: u32 = 0,

    fn init(l: *LockSurface, d: *Display, lock: u32, output: u32, options: surface_mod.Options) Error!void {
        l.* = .{ .surface = undefined, .output = output };
        try l.surface.init(d, options);
        errdefer l.deinit();
        // No commit: committing before the first configure is acked is a protocol error. The
        // compositor configures a lock surface as soon as it exists.
        l.role = try p.ext_session_lock_v1.get_lock_surface(&d.conn, lock, l.surface.id, output);
    }

    fn deinit(l: *LockSurface) void {
        const c = &l.surface.display.conn;
        if (l.role != 0) p.ext_session_lock_surface_v1.destroy(c, l.role) catch {};
        l.role = 0;
        l.surface.deinit();
    }

    /// Takes this surface's messages: its configures (acked here; the size is taken as it is),
    /// then the `Surface`'s own. Null for anything else.
    pub fn handle(l: *LockSurface, m: wl.Message) Error!?Event {
        if (l.role != 0 and m.id == l.role and m.is(p.ext_session_lock_surface_v1)) {
            switch (try m.decode(p.ext_session_lock_surface_v1)) {
                .configure => |e| {
                    try p.ext_session_lock_surface_v1.ack_configure(&l.surface.display.conn, l.role, e.serial);
                    // A size that can't be drawn (0, or past `surface.max_side`) is a compositor's
                    // mistake: acked, and otherwise ignored, so `begin` never meets it.
                    if (!surface_mod.usable(.{ e.width, e.height })) return null;
                    l.surface.configure(e.width, e.height);
                    try l.surface.answer();
                    return .configure;
                },
            }
        }
        return l.surface.handle(m);
    }

    /// The logical size the compositor dictated; 0 until the first configure.
    pub fn size(l: *const LockSurface) [2]u32 {
        return l.surface.size;
    }

    /// Whether drawing a frame now would be shown (see `Surface.wantsFrame`).
    pub fn wantsFrame(l: *const LockSurface) bool {
        return l.surface.wantsFrame();
    }

    /// A buffer to draw the next frame into, at the dictated size (see `Surface.begin`).
    pub fn begin(l: *LockSurface) Error!?Frame {
        return l.surface.begin();
    }

    /// Shows a frame from `begin`.
    pub fn present(l: *LockSurface, f: *const Frame) Error!void {
        try l.surface.present(f);
    }
};

/// What `Lock.handle` tells the app.
pub const LockEvent = union(enum) {
    /// The session is locked. Only now is it safe to, say, suspend.
    locked,
    /// The lock is over without the app unlocking: refused before `locked` (false: another
    /// locker holds the session, or the compositor said no), or ended by the compositor after it
    /// (true). The lock and its surfaces are already destroyed.
    finished: bool,
    /// A lock surface's event (configure, scale, frame...).
    surface: struct {
        /// The slot (`Lock.get`).
        slot: usize,
        /// The output it covers.
        output: u32,
        /// What happened.
        event: Event,
    },
};

/// What `Lock.displayEvent` did.
pub const Change = union(enum) {
    /// A new output got a lock surface, in this slot.
    added: usize,
    /// An output went, and its lock surface (in this slot) with it.
    removed: usize,
};

/// The session lock and its surfaces, one per output. Make it in place with `init` and don't
/// move it: its surfaces live inside it.
pub const Lock = struct {
    /// The display.
    display: *Display,
    /// The `ext_session_lock_v1`, or 0 once destroyed.
    lock: u32 = 0,
    /// Where the lock stands.
    state: State = .asking,
    /// How each lock surface draws.
    options: surface_mod.Options,
    /// The lock surfaces; `used` says which slots hold one.
    slots: [display_mod.max_outputs]LockSurface = undefined,
    /// See `slots`.
    used: [display_mod.max_outputs]bool = @splat(false),

    /// Asks the compositor to lock the session, and makes a lock surface for every output at
    /// once. The answer comes as `.locked` or `.finished` from `handle`; draw each surface as it
    /// is configured, even before `.locked` (the compositor may wait for the frames).
    ///
    /// An output whose surface can't be made stays blank: the compositor covers it. If none can, that is the error,
    /// and by then the session may lock: while `lock` isn't 0, keep handling messages, and `unlock` works once
    /// `.locked` has come.
    pub fn init(k: *Lock, d: *Display, options: surface_mod.Options) Error!void {
        if (d.lock_manager == 0) return error.NoSessionLock;
        k.* = .{ .display = d, .options = options };
        // Before anything is asked: the wish to lock can't be taken back.
        if (!options.valid()) return error.BadSize;
        k.lock = try p.ext_session_lock_manager_v1.lock(&d.conn, d.lock_manager);
        var failed: ?Error = null;
        for (d.outputs()) |*o| _ = k.add(o.id) catch |err| {
            failed = err;
        };
        if (k.count() == 0) if (failed) |err| return err;
    }

    /// Destroys the lock surfaces. A lock that is locked is left alone, so the session **stays
    /// locked** (as when the locker dies): call `unlock` first to unlock. A lock still asked for
    /// is withdrawn (`destroy`) only when the compositor's answer, read or still in the read
    /// buffer, is `finished`. Otherwise it is left alone too: the compositor may already have
    /// sent `locked`, and `destroy` after that is a protocol error that ends the connection.
    /// The race can't be closed without waiting for the compositor, so `deinit` takes the side
    /// a locker must take anyway: when in doubt, the session may lock.
    pub fn deinit(k: *Lock) void {
        k.dropSurfaces();
        if (k.lock != 0 and k.state == .asking and k.bufferedAnswer() == .finished) {
            p.ext_session_lock_v1.destroy(&k.display.conn, k.lock) catch {};
        }
        k.lock = 0;
    }

    /// The first `locked` or `finished` for this lock still in the connection's read buffer,
    /// without taking anything out of it (the app's other messages stay for its dispatch).
    fn bufferedAnswer(k: *const Lock) ?std.meta.Tag(p.ext_session_lock_v1.Event) {
        const Tag = std.meta.Tag(p.ext_session_lock_v1.Event);
        const c = &k.display.conn;
        // The wire format: each message starts with its object id and a word of size << 16 |
        // opcode, little-endian (wayland.xml; `wl.Conn` reads it the same way).
        var at = c.in_start;
        while (c.in_end - at >= 8) {
            const id = std.mem.readInt(u32, c.in[at..][0..4], .little);
            const word = std.mem.readInt(u32, c.in[at + 4 ..][0..4], .little);
            const size = word >> 16;
            if (size < 8 or size % 4 != 0 or c.in_end - at < size) return null;
            if (id == k.lock) switch (word & 0xffff) {
                @backingInt(Tag.locked) => return .locked,
                @backingInt(Tag.finished) => return .finished,
                else => {},
            };
            at += size;
        }
        return null;
    }

    fn add(k: *Lock, output: u32) Error!usize {
        for (&k.used, 0..) |used, i| if (!used) {
            try k.slots[i].init(k.display, k.lock, output, k.options);
            k.used[i] = true;
            return i;
        };
        return error.TooMany;
    }

    fn drop(k: *Lock, i: usize) void {
        k.slots[i].deinit();
        k.used[i] = false;
    }

    fn dropSurfaces(k: *Lock) void {
        for (k.used, 0..) |used, i| if (used) k.drop(i);
    }

    /// Whether lock surfaces are wanted: asked for or locked.
    pub fn active(k: *const Lock) bool {
        return k.lock != 0 and (k.state == .asking or k.state == .locked);
    }

    /// The lock surface in slot `i`, if there is one.
    pub fn get(k: *Lock, i: usize) ?*LockSurface {
        if (i >= k.slots.len or !k.used[i]) return null;
        return &k.slots[i];
    }

    /// The lock surface on output `id`, if any.
    pub fn on(k: *Lock, id: u32) ?*LockSurface {
        for (&k.slots, k.used) |*l, used| if (used and l.output == id) return l;
        return null;
    }

    /// How many lock surfaces there are.
    pub fn count(k: *const Lock) usize {
        var n: usize = 0;
        for (k.used) |used| n += @intFromBool(used);
        return n;
    }

    /// Takes the lock's messages and its surfaces'. Null for anything else.
    pub fn handle(k: *Lock, m: wl.Message) Error!?LockEvent {
        const c = &k.display.conn;
        if (k.lock != 0 and m.id == k.lock and m.is(p.ext_session_lock_v1)) {
            switch (try m.decode(p.ext_session_lock_v1)) {
                .locked => {
                    if (k.state != .asking) return null;
                    k.state = .locked;
                    return .locked;
                },
                .finished => {
                    const was_locked = k.state == .locked;
                    k.dropSurfaces();
                    // The protocol: `destroy` if `locked` never came, `unlock_and_destroy` if it did.
                    if (was_locked) {
                        p.ext_session_lock_v1.unlock_and_destroy(c, k.lock) catch {};
                    } else p.ext_session_lock_v1.destroy(c, k.lock) catch {};
                    k.lock = 0;
                    k.state = .finished;
                    return .{ .finished = was_locked };
                },
            }
        }
        for (&k.slots, k.used, 0..) |*l, used, i| {
            if (!used) continue;
            const event = try l.handle(m) orelse continue;
            return .{ .surface = .{ .slot = i, .output = l.output, .event = event } };
        }
        return null;
    }

    /// Follows the outputs: pass every event `Display.handle` returns. While the lock is asked
    /// for or locked, a new output gets a lock surface as soon as its `wl_output` is bound
    /// (`output_bound`, or `output_added` for a version 1 output), so zui never waits for its
    /// description; an output that goes takes its lock surface with it.
    pub fn displayEvent(k: *Lock, event: display_mod.Event) Error!?Change {
        switch (event) {
            .output_bound, .output_added => |id| {
                if (!k.active() or k.on(id) != null) return null;
                return .{ .added = try k.add(id) };
            },
            .output_removed => |gone| {
                for (&k.slots, k.used, 0..) |*l, used, i| {
                    if (!used or l.output != gone.id) continue;
                    k.drop(i);
                    return .{ .removed = i };
                }
                return null;
            },
            .output_changed, .blur => return null,
        }
    }

    /// Unlocks the session and destroys the lock and its surfaces. `error.NotLocked` before the
    /// compositor said `locked`. Before the process exits, make sure the compositor got it: send
    /// it and wait for an answer (`display.conn.roundtrip`), or the session may stay locked.
    pub fn unlock(k: *Lock) Error!void {
        if (k.state != .locked or k.lock == 0) return error.NotLocked;
        try p.ext_session_lock_v1.unlock_and_destroy(&k.display.conn, k.lock);
        k.lock = 0;
        k.state = .unlocked;
        k.dropSurfaces();
    }
};

//! `Seat`: one `wl_seat` with its pointer, its keyboard and the pointer's cursor shape.
//!
//! `init` binds the first `wl_seat` (and `wp_cursor_shape_manager_v1`, if offered). The seat's
//! `capabilities` then arrive as ordinary messages: `handle` gets the pointer and the keyboard
//! when they appear, and lets them go (`release` from v3) when they vanish, telling the app what
//! was lost. Like a surface, `handle(m)` takes every Wayland message, ignores what isn't its own
//! and returns at most one `Event`.
//!
//! **Versions.** zui binds `wl_seat` up to 11 by default: frames from 5, `axis_value120` from 8,
//! `axis_relative_direction` from 9, compositor-side repeat from 10, `warp` from 11. Older seats
//! work too; their pointers hand out each event alone, and a keyboard older than 4 repeats at
//! 25 a second after 600 ms.
//!
//! **One seat.** Desktops have one. More would be one `Seat` each, bound from their own
//! globals; each `handle` already ignores the others' objects (their ids differ). Only the
//! first is bound today, and a seat's `global_remove` isn't followed.
//!
//! **Cursor.** On every pointer enter the seat sets the shape the app last asked for
//! (`setCursor`; `Options.cursor` until then), with the enter's serial, as the protocol asks.
//! Without `wp_cursor_shape_v1` (`canShapeCursor`) nothing is sent and the compositor's cursor is
//! left alone, `.hidden` included: hiding works without the protocol, but showing a cursor again
//! needs a cursor surface with an image, so a hidden cursor would stay hidden for good. Drawing
//! cursors from an xcursor theme for such compositors is later work.
//!
//! **Devices below v3.** A `wl_pointer` or `wl_keyboard` older than v3 has no `release`, so the
//! object stays on the compositor's side and its id can never be used again (no `delete_id`
//! comes). When the device comes back the seat still asks for a new one: the protocol says an old
//! object must not be relied on to send events again (`wl_seat.capabilities`), and wlroots makes
//! it inert (`wlr_seat_set_capabilities`). So each unplug of such a device costs an id for good,
//! and an app whose connection runs out of ids can't even ask for a frame callback. Once only
//! `reserve_ids` are left, a device below v3 isn't got again: the seat reports it absent and sets
//! `out_of_ids`. (No compositor of today offers a seat below v3; an app can still ask for one
//! with `Options.max_version`.)
//!
//! From lull's window `seatChanged` (pointer, cursor device and keyboard made and released with
//! the capabilities), tape's `onSeat` (`release` only from v3, a leave and a focus loss told when
//! a device goes, one seat bound) and ryos (shape set on every enter).

const std = @import("std");
const os = @import("os");
const wl = @import("wl");
const pointer_mod = @import("pointer.zig");
const keyboard_mod = @import("keyboard.zig");
const xkb = @import("xkb.zig");
const compose = @import("compose.zig");
const cursor = @import("cursor.zig");
const event = @import("event.zig");

const p = wl.protocol;

/// The newest `wl_seat` version zui knows all of.
pub const max_version: u32 = 11;

/// Free object ids the seat leaves for the rest of the app: a pointer or keyboard below v3 (whose
/// id is never freed) isn't got again once only this many are free.
pub const reserve_ids: usize = 64;

/// What the seat can fail with: only the wire's errors (a request that can't be sent, an event
/// that doesn't fit its signature). A missing library or a bad keymap is not an error.
pub const Error = wl.Error;

/// How the seat reads input.
pub const Options = struct {
    /// Read keys through libxkbcommon when it's there: keysyms, text, the person's layout.
    /// False: positional keys only, and the library is never loaded (smaller, for an app that
    /// only needs shortcuts).
    xkb: bool = true,
    /// Dead keys and Compose sequences, and typed text as commits: for an app a person types into.
    /// `.compose = .of(environ)` takes the sequences of the person's locale. Text then comes from
    /// `Seat.takeCommit` and no longer from `KeyEvent.text`. Null: neither, and nothing is loaded.
    /// Needs `xkb`.
    compose: ?compose.Source = null,
    /// When a keymap is read. That takes about 0.6 ms, and it comes before the first picture.
    keymap: enum {
        /// As it comes. A `keymap` event says how keys are read now.
        now,
        /// When a surface of ours has the keyboard, which is after its first picture; at once if one
        /// has it already. Until then `Seat.keyMode` says `positional`. There is no `keymap` event
        /// for one that waited: the `focus` event that ends the wait comes after it is read.
        on_focus,
    } = .now,
    /// The newest `wl_seat` version to bind, 1 to `max_version`.
    max_version: u32 = max_version,
    /// The cursor shape set when the pointer enters a surface, until `setCursor` changes it.
    cursor: cursor.Shape = .default,
    /// Loads libxkbcommon, or says why it can't. Tests replace it; apps leave it.
    load_xkb: *const fn (why: []u8) ?*const xkb.Api = xkb.load,
};

/// One seat: its pointer, keyboard and cursor. Set it up in place with `init` and don't move it
/// while the connection lives.
pub const Seat = struct {
    /// The connection it was bound on.
    conn: *wl.Conn,
    /// The `wl_seat`, or 0 when the compositor offers none (the seat then stays empty).
    id: u32 = 0,
    /// Its version.
    version: u32 = 0,
    /// `wp_cursor_shape_manager_v1`, or 0.
    shape_manager: u32 = 0,
    /// The last `capabilities` (`wl_seat.Capability` bits).
    capabilities: u32 = 0,
    name_buf: [64]u8 = undefined,
    name_len: u8 = 0,
    /// The pointer's state.
    pointer: pointer_mod.Pointer = .{},
    /// The keyboard's state.
    keyboard: keyboard_mod.Keyboard = .{},
    /// The cursor shape the app wants.
    cursor: cursor.Shape = .default,
    /// The shape last sent since the pointer entered (null: none yet).
    shown: ?cursor.Shape = null,
    /// The latest key or button press's serial (0: none yet), for `lastSerial`.
    last_press_serial: u32 = 0,
    /// A device below v3 came back but wasn't got again: only `reserve_ids` object ids were left
    /// (see "Devices below v3" above).
    out_of_ids: bool = false,
    options: Options = .{},

    /// Binds the first `wl_seat` in `globals` (from `Display.globals`, or your own registry
    /// roundtrip) and the cursor-shape manager, and loads libxkbcommon if `options.xkb`. Its
    /// devices come with the `capabilities` event: pass every message to `handle`.
    pub fn init(s: *Seat, conn: *wl.Conn, globals: *const wl.Globals, options: Options) Error!void {
        s.* = .{ .conn = conn, .options = options, .cursor = options.cursor };
        const most = std.math.clamp(options.max_version, 1, max_version);
        s.id = try globals.bind(conn, p.wl_seat, most) orelse 0;
        if (s.id != 0) s.version = conn.version(s.id);
        s.shape_manager = try globals.bind(conn, p.wp_cursor_shape_manager_v1, 2) orelse 0;
        if (options.xkb) {
            var why: [192]u8 = undefined;
            const api = options.load_xkb(&why);
            if (api) |a| {
                s.keyboard.useXkb(a, "no keymap yet");
            } else {
                s.keyboard.useXkb(null, std.mem.sliceTo(&why, 0));
            }
        } else s.keyboard.useXkb(null, "xkb is off (Options.xkb)");
        s.keyboard.useCompose(options.compose);
        s.keyboard.on_focus = options.keymap == .on_focus;
    }

    /// Lets the devices, the cursor device, the manager and the seat go (on a live connection),
    /// and gives the keymap back.
    pub fn deinit(s: *Seat) void {
        const c = s.conn;
        s.dropPointer();
        s.dropKeyboard();
        s.keyboard.deinit();
        if (s.shape_manager != 0) p.wp_cursor_shape_manager_v1.destroy(c, s.shape_manager) catch {};
        if (s.id != 0 and s.version >= 5) p.wl_seat.release(c, s.id) catch {};
        s.shape_manager = 0;
        s.id = 0;
    }

    /// The seat's name ("seat0"), from `wl_seat` v2; empty until known.
    pub fn name(s: *const Seat) []const u8 {
        return s.name_buf[0..s.name_len];
    }

    /// The serial of the latest key press or button press: what `wl_data_device.set_selection`,
    /// `xdg_popup.grab`, `xdg_toplevel.move` and `resize` want. 0 before the first press.
    pub fn lastSerial(s: *const Seat) u32 {
        return s.last_press_serial;
    }

    /// The compositor draws cursor shapes by name (`wp_cursor_shape_manager_v1`). Without it
    /// `setCursor` sends nothing.
    pub fn canShapeCursor(s: *const Seat) bool {
        return s.shape_manager != 0;
    }

    /// How keys are read now (see `Keyboard.why` for why when positional).
    pub fn keyMode(s: *const Seat) event.Mode {
        return s.keyboard.mode();
    }

    /// When the held key next repeats (monotonic ns), or null: give it to `Loop.wakeAt`.
    pub fn deadline(s: *const Seat) ?u64 {
        return s.keyboard.deadline();
    }

    /// The held key's repeat, if one is due at `now` (monotonic ns): call it in the update until
    /// it returns null. A late wake gives one repeat, not a burst.
    pub fn repeat(s: *Seat, now: u64) ?event.Event {
        const e = s.keyboard.repeatDue(now) orelse return null;
        return .{ .key = e };
    }

    /// The text typed since the last call, or null: with `Options.compose`, ask after every `handle`
    /// and every `repeat`, whatever they returned (a composed "é" comes with no key event), and
    /// after the event they returned. The commit is the caller's, and is given once.
    ///
    /// Ask also while nothing takes text, and drop what comes: text left here is joined by the next
    /// (or replaced, for another surface or past `Commit.max`), and would turn up in the next field
    /// opened. Drop it too for a key that was a shortcut of its own, such as "/" to open a search.
    pub fn takeCommit(s: *Seat) ?event.Commit {
        return s.keyboard.takeCommit();
    }

    /// Takes one Wayland message, now. Null for messages that aren't the seat's, and for its
    /// messages that need nothing from the app.
    pub fn handle(s: *Seat, m: wl.Message) Error!?event.Event {
        return s.handleAt(m, os.sys.monoNs());
    }

    /// `handle` at a given time (monotonic ns), for the repeat's clock: tests pass exact times.
    pub fn handleAt(s: *Seat, m: wl.Message, now: u64) Error!?event.Event {
        if (m.id == 0) return null;
        if (m.id == s.id and m.is(p.wl_seat)) {
            switch (try m.decode(p.wl_seat)) {
                .capabilities => |e| return try s.setCapabilities(e.capabilities),
                .name => |e| {
                    const n = @min(e.name.len, s.name_buf.len);
                    @memcpy(s.name_buf[0..n], e.name[0..n]);
                    s.name_len = @intCast(n);
                    return null;
                },
            }
        }
        if (m.id == s.pointer.id and m.is(p.wl_pointer)) {
            const e = try m.decode(p.wl_pointer);
            if (e == .button and e.button.state == p.wl_pointer.ButtonState.pressed) s.last_press_serial = e.button.serial;
            const out = s.pointer.take(e);
            if (out.entered) {
                s.shown = null;
                try s.showCursor();
            }
            return if (out.frame) |f| .{ .pointer = f } else null;
        }
        if (m.id == s.keyboard.id and m.is(p.wl_keyboard)) {
            const e = try m.decode(p.wl_keyboard);
            if (e == .key and e.key.state == p.wl_keyboard.KeyState.pressed) s.last_press_serial = e.key.serial;
            return s.keyboard.take(e, now);
        }
        return null;
    }

    /// The cursor shape to show over the app's surfaces. Sent at once if the pointer is over one
    /// and the shape changed, and again on every enter. Returns `canShapeCursor()`: false means
    /// the compositor has no cursor shapes, nothing is sent and its own cursor stays, even for
    /// `.hidden` (a cursor hidden without the protocol couldn't be shown again).
    pub fn setCursor(s: *Seat, shape: cursor.Shape) Error!bool {
        s.cursor = shape;
        try s.showCursor();
        return s.canShapeCursor();
    }

    fn showCursor(s: *Seat) Error!void {
        const ptr = &s.pointer;
        // No protocol: the compositor's cursor stays, never hidden.
        if (ptr.id == 0 or ptr.surface == 0 or ptr.shape_device == 0) return;
        if (s.shown == s.cursor) return;
        const c = s.conn;
        if (s.cursor == .hidden) {
            // No surface: hidden. A later `set_shape` shows a cursor again.
            try p.wl_pointer.set_cursor(c, ptr.id, ptr.enter_serial, 0, 0, 0);
        } else {
            const shape = s.cursor.forVersion(c.version(ptr.shape_device));
            try p.wp_cursor_shape_device_v1.set_shape(c, ptr.shape_device, ptr.enter_serial, @backingInt(shape));
        }
        s.shown = s.cursor;
    }

    fn setCapabilities(s: *Seat, caps: u32) Error!?event.Event {
        const C = p.wl_seat.Capability;
        s.capabilities = caps;
        var out: event.Devices = .{
            .pointer = caps & C.pointer != 0,
            .keyboard = caps & C.keyboard != 0,
            .touch = caps & C.touch != 0,
        };
        // A device unplugged: let go of it, so one plugged in again is got afresh (tape).
        if (!out.pointer and s.pointer.id != 0) {
            // Including what the frame still pending held (a leave, a release).
            const lost = s.pointer.lose();
            out.pointer_left = lost.left;
            out.cancelled = lost.cancelled;
            s.dropPointer();
        }
        if (!out.keyboard and s.keyboard.id != 0) {
            out.keyboard_left = s.keyboard.focus;
            s.dropKeyboard();
        }
        const c = s.conn;
        s.out_of_ids = false;
        if (out.pointer and s.pointer.id == 0 and !s.affords()) out.pointer = false;
        if (out.pointer and s.pointer.id == 0) {
            const id = try p.wl_seat.get_pointer(c, s.id);
            s.pointer = .{ .id = id, .version = c.version(id) };
            if (s.shape_manager != 0) s.pointer.shape_device = try p.wp_cursor_shape_manager_v1.get_pointer(c, s.shape_manager, id);
            s.shown = null;
        }
        if (out.keyboard and s.keyboard.id == 0 and !s.affords()) out.keyboard = false;
        if (out.keyboard and s.keyboard.id == 0) {
            const id = try p.wl_seat.get_keyboard(c, s.id);
            s.keyboard.id = id;
            s.keyboard.version = c.version(id);
        }
        return .{ .devices = out };
    }

    /// Whether a new device may be got: always from v3 (its id comes back on release); below
    /// v3 only while more than `reserve_ids` ids are free. Sets `out_of_ids` when not.
    fn affords(s: *Seat) bool {
        if (s.version >= 3) return true;
        var free: usize = 0;
        for (2..s.conn.objects.len) |id| {
            if (s.conn.interfaceOf(@intCast(id)) == null) free += 1;
        }
        if (free > reserve_ids) return true;
        s.out_of_ids = true;
        return false;
    }

    fn dropPointer(s: *Seat) void {
        const c = s.conn;
        const ptr = &s.pointer;
        if (ptr.shape_device != 0) p.wp_cursor_shape_device_v1.destroy(c, ptr.shape_device) catch {};
        // Before v3 there is no release: the object stays on the compositor's side, its id is
        // never free again, and its events are dropped here (see "Devices below v3").
        if (ptr.id != 0) {
            if (ptr.version >= 3) p.wl_pointer.release(c, ptr.id) catch {} else c.forget(ptr.id);
        }
        s.pointer = .{};
        s.shown = null;
    }

    fn dropKeyboard(s: *Seat) void {
        const c = s.conn;
        const k = &s.keyboard;
        if (k.id != 0) {
            if (k.version >= 3) p.wl_keyboard.release(c, k.id) catch {} else c.forget(k.id);
        }
        _ = k.lose();
    }
};

test "a seat with no compositor's seat stays empty and ignores everything" {
    // A connection over one end of a socketpair; nothing is read from the other.
    const pair = try os.sys.socketPair();
    defer os.sys.close(pair[1]);
    var conn = try wl.Conn.fromFd(pair[0], .client);
    defer conn.deinit();
    const globals: wl.Globals = .{};
    var seat: Seat = undefined;
    try seat.init(&conn, &globals, .{ .xkb = false });
    defer seat.deinit();
    try std.testing.expectEqual(@as(u32, 0), seat.id);
    try std.testing.expectEqual(@as(?u64, null), seat.deadline());
    try std.testing.expect(seat.repeat(std.math.maxInt(u64)) == null);
    try std.testing.expectEqual(event.Mode.positional, seat.keyMode());
    try std.testing.expectEqualStrings("xkb is off (Options.xkb)", seat.keyboard.why());
    try std.testing.expectEqualStrings("", seat.name());
    try std.testing.expect(!try seat.setCursor(.text)); // no protocol, no pointer: nothing to send
    try std.testing.expectEqual(cursor.Shape.text, seat.cursor);
    try std.testing.expectEqual(@as(usize, 0), conn.out_len);
}

//! A scripted seat compositor for the input layer's tests, on top of `wl.testing.Fake`, and a
//! harness that connects a `Seat` to it.
//!
//! It offers `wl_compositor` (so tests have real surface ids), `wl_seat` at a chosen version with
//! chosen capabilities and a name, `wp_cursor_shape_manager_v1` (or not) and
//! `wl_data_device_manager` (the clipboard, or not). When the client
//! gets a keyboard it sends a keymap (an xkb text in a memfd, `no_keymap`, a short file, a
//! write-only descriptor...) and `repeat_info`. Tests then post pointer and keyboard events in
//! any order and grouping, and change the capabilities mid-session. It records what the client
//! did: devices got and released, cursor shapes set (with their serials), cursors hidden.
//!
//! Where a real compositor's habits expose bugs, it has them: every keyboard `enter` is followed
//! by `modifiers` (the protocol requires it), `movePointer` can put a release, a leave and an
//! enter in one frame (a popup mapped under the pointer), and a `set_shape` or `set_cursor`
//! whose serial is no enter's is recorded in `problems` (a real compositor ignores it, so the
//! cursor silently wouldn't change). A test asserts `problem_count == 0`.
//!
//! The fake runs on its own thread. Scripted events go through `send` (run on the fake's thread
//! after every request sent so far); records are safe to read after `sync`.

const std = @import("std");
const os = @import("os");
const wl = @import("wl");
const seat_mod = @import("seat.zig");
const event = @import("event.zig");
const xkb = @import("xkb.zig");

const p = wl.protocol;
const Fake = wl.testing.Fake;
const linux = std.os.linux;

/// The keymap the compositor sends with each new keyboard.
pub const KeymapSpec = struct {
    /// `wl_keyboard.keymap_format`: 1 for xkb_v1, 0 for none, anything else for a broken one.
    format: u32 = p.wl_keyboard.KeymapFormat.xkb_v1,
    /// The file's bytes; a NUL is added after them.
    bytes: []const u8 = "",
    /// The size sent; null for the file's real size (the bytes and the NUL).
    size: ?u32 = null,
    /// Send a write-only descriptor of the file, which can't be mapped for reading.
    write_only: bool = false,
};

/// One cursor shape the client set.
pub const ShapeSet = struct {
    /// The shape's value (`wp_cursor_shape_device_v1.shape`).
    shape: u32,
    /// The serial it came with.
    serial: u32,
};

/// A pointer moving from one of the app's surfaces to another, for `Compositor.movePointer`.
pub const Move = struct {
    /// The surface it leaves.
    from: u32,
    /// The surface it enters.
    to: u32,
    /// The leave's serial; the enter's is one more, a release's one less.
    serial: u32,
    /// Where on `to`.
    x: f64 = 0,
    /// See `x`.
    y: f64 = 0,
    /// A button released just before (in the same frame when `grouped`).
    release: ?u32 = null,
    /// One `frame` for all of it, as compositors may send it; false: a frame after each.
    grouped: bool = true,
};

/// The scripted compositor. Set its fields, `start` it, use the connection; after the test close
/// the connection, then `join`.
pub const Compositor = struct {
    /// A drag the client started (`wl_data_device.start_drag`).
    pub const Drag = struct {
        /// Its `wl_data_source`.
        source: u32 = 0,
        /// The surface it began on.
        origin: u32 = 0,
        /// The surface that follows the pointer, or 0.
        icon: u32 = 0,
        /// The button press's serial.
        serial: u32 = 0,
        /// What the source allows (`wl_data_device_manager.DndAction` bits).
        actions: u32 = 0,
        /// What the client last answered while it was over its own surface.
        accepted: bool = false,
        /// How many it has started.
        count: u32 = 0,
    };

    /// What another app drags over the client (`dragIn`), and what the client says of it.
    pub const DragIn = struct {
        /// Its `wl_data_offer`.
        offer: u32 = 0,
        /// What the other app allows (`wl_data_device_manager.DndAction` bits).
        allows: u32 = 0,
        /// What the person's keys ask for, or 0 (`dragInKeys`).
        keys: u32 = 0,
        /// The client accepted a MIME type of it.
        accepted: bool = false,
        /// How often it said whether it does.
        answers: u32 = 0,
        /// What the client allows, and prefers.
        takes: u32 = 0,
        /// See `takes`.
        prefers: u32 = 0,
        /// What would be done, as both sides were told.
        action: u32 = 0,
        /// Where it stands. The other app hears `finished`, or `cancelled` where the client let go
        /// of it without.
        state: enum { none, over, dropped, finished, cancelled } = .none,
    };

    /// The fake underneath.
    fake: Fake = .{},
    /// The `wl_seat` version offered.
    seat_version: u32 = seat_mod.max_version,
    /// The capabilities sent when the seat is bound (`wl_seat.Capability` bits).
    capabilities: u32 = p.wl_seat.Capability.pointer | p.wl_seat.Capability.keyboard,
    /// The seat's name (sent from v2).
    seat_name: []const u8 = "seat0",
    /// The cursor-shape manager's version offered; 0 offers none.
    shape_version: u32 = 2,
    /// The `wl_data_device_manager` version offered (the clipboard); 0 offers none.
    data_version: u32 = 3,
    /// The primary selection's manager is offered (the words picked last); false is a desktop that has it switched off.
    picks: bool = true,
    /// The last drag the client started.
    drag: Drag = .{},
    /// What another app dragged over the client last.
    incoming: DragIn = .{},
    /// Offer no seat at all.
    no_seat: bool = false,
    /// The keymap sent with each new keyboard; null sends `no_keymap` with an empty file.
    keymap: ?KeymapSpec = null,
    /// The `repeat_info` sent with each new keyboard (v4+); null sends none.
    repeat_info: ?[2]i32 = .{ 25, 600 },
    /// The `modifiers` sent right after every keyboard `enter`: depressed, latched, locked, group.
    enter_mods: [4]u32 = .{ 0, 0, 0, 0 },

    /// The client's `wl_seat` (0: not bound), and whether it released it.
    seat: u32 = 0,
    /// See `seat`.
    seat_released: bool = false,
    /// The client's current pointer and keyboard (0: none), and how many it got and released.
    pointer: u32 = 0,
    /// See `pointer`.
    keyboard: u32 = 0,
    /// See `pointer`.
    pointers_made: u32 = 0,
    /// See `pointer`.
    keyboards_made: u32 = 0,
    /// See `pointer`.
    pointers_released: u32 = 0,
    /// See `pointer`.
    keyboards_released: u32 = 0,
    /// The current cursor-shape device (0: none), and how many were made and destroyed.
    shape_device: u32 = 0,
    /// See `shape_device`.
    shape_devices_made: u32 = 0,
    /// See `shape_device`.
    shape_devices_destroyed: u32 = 0,
    /// The client destroyed the cursor-shape manager.
    shape_manager_destroyed: bool = false,
    /// The shapes set, in order (the first 16).
    shapes: [16]ShapeSet = undefined,
    /// How many shapes were set.
    shape_count: usize = 0,
    /// Cursors hidden (`wl_pointer.set_cursor` with no surface), and the last one's serial.
    hidden: u32 = 0,
    /// See `hidden`.
    hidden_serial: u32 = 0,
    /// Keymaps sent.
    keymaps_sent: u32 = 0,
    /// The latest pointer enter's serial, and the recent ones (a request may come with an
    /// older one when the client hadn't read the newest enter yet).
    last_enter_serial: u32 = 0,
    enter_serials: [32]u32 = undefined,
    enter_count: usize = 0,
    /// Cursor requests with an older enter's serial: a real compositor ignores them.
    stale_cursor_serials: u32 = 0,
    /// The client's data device (0: none), and whether it released it.
    data_device: u32 = 0,
    /// See `data_device`.
    data_device_released: bool = false,
    /// The client's data source made last, and the MIME types it offered, each ending in a line end.
    data_source: u32 = 0,
    /// See `data_source`.
    source_mimes_buf: [512]u8 = undefined,
    /// See `data_source`.
    source_mimes_len: usize = 0,
    /// Data sources the client destroyed.
    sources_destroyed: u32 = 0,
    /// The data source on the clipboard (0: none, or another app's), and the serial it came with.
    selected: u32 = 0,
    /// See `selected`.
    selected_serial: u32 = 0,
    /// The client's device for picked words (0: none).
    picked_device: u32 = 0,
    /// The client's source of picked words made last, and how often it gave one.
    picked_source: u32 = 0,
    /// See `picked_source`.
    picked_count: u32 = 0,
    /// How many types the client's source comes as.
    picked_types: u32 = 0,
    /// What of ours is picked now (0: none, or another app's).
    picked_now: u32 = 0,
    /// The offers another app's clipboard was sent as that the client destroyed.
    offers_destroyed: u32 = 0,
    /// The client accepted a MIME type of something dragged over it.
    offer_accepted: bool = false,
    /// The MIME type the client last asked an offer for.
    asked_mime_buf: [64]u8 = undefined,
    /// See `asked_mime_buf`.
    asked_mime_len: usize = 0,
    /// The writing end the client gave with it, for the test to write into; -1 once taken.
    asked_fd: os.sys.fd_t = -1,
    /// Problems seen with what the client did, as text (`problem(i)`); only the first 8 are kept.
    problems: [8][96]u8 = undefined,
    /// How many problems were seen (only the first 8 are kept).
    problem_count: usize = 0,

    offers: [5]wl.testing.Offer = undefined,

    /// Starts the fake on its thread and returns the client's end.
    pub fn start(comp: *Compositor) !wl.Conn {
        var n: usize = 0;
        comp.offers[n] = .{ .interface = &p.wl_compositor.interface, .version = 6 };
        n += 1;
        if (!comp.no_seat) {
            comp.offers[n] = .{ .interface = &p.wl_seat.interface, .version = comp.seat_version };
            n += 1;
        }
        if (comp.shape_version > 0) {
            comp.offers[n] = .{ .interface = &p.wp_cursor_shape_manager_v1.interface, .version = comp.shape_version };
            n += 1;
        }
        if (comp.data_version > 0) {
            comp.offers[n] = .{ .interface = &p.wl_data_device_manager.interface, .version = comp.data_version };
            n += 1;
        }
        if (comp.picks) {
            comp.offers[n] = .{ .interface = &p.zwp_primary_selection_device_manager_v1.interface, .version = 1 };
            n += 1;
        }
        comp.fake = .{ .globals = comp.offers[0..n], .on_request = onRequest, .on_bind = onBind, .context = comp };
        return comp.fake.start();
    }

    /// Waits for the fake to stop (close the client's connection first); returns what stopped
    /// it, if that was an error.
    pub fn join(comp: *Compositor) !void {
        defer if (comp.takeAsked()) |fd| os.sys.close(fd);
        try comp.fake.join();
    }

    /// Flushes the client's connection, then runs `what(comp, args...)` on the fake's thread once
    /// it has handled every request sent so far, and sends what it posted. Returns `what`'s error.
    pub fn send(comp: *Compositor, client: *wl.Conn, comptime what: anytype, args: anytype) !void {
        try client.flushBlocking();
        const Args = @TypeOf(args);
        const Wrap = struct {
            comp: *Compositor,
            args: Args,
            fn go(f: *Fake, context: ?*anyopaque) anyerror!void {
                _ = f;
                const self: *@This() = @ptrCast(@alignCast(context.?));
                try @call(.auto, what, .{self.comp} ++ self.args);
            }
        };
        var wrap: Wrap = .{ .comp = comp, .args = args };
        try comp.fake.call(Wrap.go, &wrap);
    }

    /// Flushes the client and waits until the fake has handled all of it and sent its answers.
    pub fn sync(comp: *Compositor, client: *wl.Conn) !void {
        try comp.send(client, nothing, .{});
    }

    /// The MIME types the client's last data source offered, each ending in a line end.
    pub fn sourceMimes(comp: *const Compositor) []const u8 {
        return comp.source_mimes_buf[0..comp.source_mimes_len];
    }

    /// The MIME type the client last asked an offer for.
    pub fn askedMime(comp: *const Compositor) []const u8 {
        return comp.asked_mime_buf[0..comp.asked_mime_len];
    }

    /// The writing end the client gave when it asked an offer for its data, once. The caller
    /// writes into it, as the other app would, and closes it.
    pub fn takeAsked(comp: *Compositor) ?os.sys.fd_t {
        if (comp.asked_fd < 0) return null;
        defer comp.asked_fd = -1;
        return comp.asked_fd;
    }

    /// The shapes set so far.
    pub fn shapesSet(comp: *const Compositor) []const ShapeSet {
        return comp.shapes[0..@min(comp.shape_count, comp.shapes.len)];
    }

    /// Problem `i` as text (`i < @min(problem_count, problems.len)`).
    pub fn problem(comp: *const Compositor, i: usize) []const u8 {
        return std.mem.sliceTo(&comp.problems[i], 0);
    }

    fn note(comp: *Compositor, comptime fmt: []const u8, args: anytype) void {
        if (comp.problem_count < comp.problems.len) {
            const buf = &comp.problems[comp.problem_count];
            @memset(buf, 0);
            _ = std.fmt.bufPrint(buf[0 .. buf.len - 1], fmt, args) catch {};
        }
        comp.problem_count += 1;
    }

    fn rememberEnter(comp: *Compositor, serial: u32) void {
        comp.last_enter_serial = serial;
        comp.enter_serials[comp.enter_count % comp.enter_serials.len] = serial;
        comp.enter_count += 1;
    }

    /// A cursor request's serial must be an enter's: the latest, or a recent one the client
    /// hadn't caught up with (counted in `stale_cursor_serials`).
    fn checkCursorSerial(comp: *Compositor, what: []const u8, serial: u32) void {
        if (comp.enter_count > 0 and serial == comp.last_enter_serial) return;
        const recent = comp.enter_serials[0..@min(comp.enter_count, comp.enter_serials.len)];
        if (std.mem.findScalar(u32, recent, serial) != null) {
            comp.stale_cursor_serials += 1;
            return;
        }
        comp.note("{s} with serial {d}, which no pointer enter had", .{ what, serial });
    }

    // ---- scripted events: run these through `send` ----

    /// Sends new capabilities.
    pub fn setCapabilities(comp: *Compositor, caps: u32) anyerror!void {
        comp.capabilities = caps;
        try comp.fake.post(p.wl_seat, comp.seat, .{ .capabilities = .{ .capabilities = caps } });
    }

    /// Posts `events` to the client's pointer, in order (add `.frame` where the test wants one).
    pub fn pointerEvents(comp: *Compositor, events: []const p.wl_pointer.Event) anyerror!void {
        if (comp.pointer == 0) return error.NoPointer;
        for (events) |e| try comp.postPointer(e);
    }

    /// Posts one event to the client's pointer, remembering an enter's serial.
    pub fn postPointer(comp: *Compositor, e: p.wl_pointer.Event) anyerror!void {
        if (comp.pointer == 0) return error.NoPointer;
        if (e == .enter) comp.rememberEnter(e.enter.serial);
        try comp.fake.post(p.wl_pointer, comp.pointer, e);
    }

    /// Moves the pointer from one surface to another: an optional release, a leave and an enter,
    /// in one frame (`m.grouped`) or a frame each.
    pub fn movePointer(comp: *Compositor, m: Move) anyerror!void {
        if (m.release) |b| {
            try comp.postPointer(.{ .button = .{ .serial = m.serial -% 1, .time = 0, .button = b, .state = p.wl_pointer.ButtonState.released } });
            if (!m.grouped) try comp.postPointer(.{ .frame = .{} });
        }
        try comp.postPointer(.{ .leave = .{ .serial = m.serial, .surface = m.from } });
        if (!m.grouped) try comp.postPointer(.{ .frame = .{} });
        try comp.postPointer(.{ .enter = .{ .serial = m.serial +% 1, .surface = m.to, .surface_x = .fromFloat(m.x), .surface_y = .fromFloat(m.y) } });
        try comp.postPointer(.{ .frame = .{} });
    }

    /// Posts `events` to the client's keyboard, in order. Not for `keymap` (use `sendKeymap`).
    /// Every `enter` is followed by `modifiers` (`enter_mods`), as the protocol requires.
    pub fn keyboardEvents(comp: *Compositor, events: []const p.wl_keyboard.Event) anyerror!void {
        if (comp.keyboard == 0) return error.NoKeyboard;
        for (events) |e| {
            if (e == .keymap) return error.UseSendKeymap;
            try comp.postKeyboard(e);
        }
    }

    /// Posts one event to the client's keyboard, with `modifiers` after an `enter`.
    pub fn postKeyboard(comp: *Compositor, e: p.wl_keyboard.Event) anyerror!void {
        if (comp.keyboard == 0) return error.NoKeyboard;
        try comp.fake.post(p.wl_keyboard, comp.keyboard, e);
        if (e == .enter) {
            const m = comp.enter_mods;
            try comp.fake.post(p.wl_keyboard, comp.keyboard, .{ .modifiers = .{ .serial = e.enter.serial, .mods_depressed = m[0], .mods_latched = m[1], .mods_locked = m[2], .group = m[3] } });
        }
    }

    /// Sends a keymap to the client's keyboard now (a layout switch).
    pub fn sendKeymap(comp: *Compositor, spec: ?KeymapSpec) anyerror!void {
        if (comp.keyboard == 0) return error.NoKeyboard;
        try comp.postKeymap(comp.keyboard, spec);
    }

    /// Another app's clipboard: a new offer with `mimes`, put on the client's clipboard. The
    /// client's own source, if it was there, is told it was replaced.
    pub fn offerSelection(comp: *Compositor, mimes: []const []const u8) anyerror!void {
        const id = try comp.offerData(mimes);
        try comp.fake.post(p.wl_data_device, comp.data_device, .{ .selection = .{ .id = id } });
        if (comp.selected != 0) try comp.fake.post(p.wl_data_source, comp.selected, .{ .cancelled = .{} });
        comp.selected = 0;
    }

    /// Something was picked in another app, with `mimes`; none: what was picked is gone.
    pub fn offerPicked(comp: *Compositor, mimes: []const []const u8) anyerror!void {
        if (comp.picked_now != 0) try comp.fake.post(p.zwp_primary_selection_source_v1, comp.picked_now, .{ .cancelled = .{} });
        comp.picked_now = 0;
        try comp.sendPicked(mimes);
    }

    fn sendPicked(comp: *Compositor, mimes: []const []const u8) !void {
        if (comp.picked_device == 0) return error.NoPickedDevice;
        const D = p.zwp_primary_selection_device_v1;
        if (mimes.len == 0) return comp.fake.post(D, comp.picked_device, .{ .selection = .{ .id = 0 } });
        const id = try comp.fake.conn.create(&p.zwp_primary_selection_offer_v1.interface, 1);
        try comp.fake.post(D, comp.picked_device, .{ .data_offer = .{ .offer = id } });
        for (mimes) |m| try comp.fake.post(p.zwp_primary_selection_offer_v1, id, .{ .offer = .{ .mime_type = m } });
        try comp.fake.post(D, comp.picked_device, .{ .selection = .{ .id = id } });
    }

    /// Another app asks for the words picked in the client, as `askSource` does for what it copied.
    pub fn askPicked(comp: *Compositor, mime: []const u8, fd: os.sys.fd_t) anyerror!void {
        try comp.fake.post(p.zwp_primary_selection_source_v1, comp.picked_source, .{ .send = .{ .mime_type = mime, .fd = @fromBackingInt(fd) } });
    }

    /// Empties the clipboard: an app cleared it, or quit.
    pub fn clearSelection(comp: *Compositor) anyerror!void {
        try comp.fake.post(p.wl_data_device, comp.data_device, .{ .selection = .{ .id = 0 } });
    }

    /// Drags something with `mimes` over `surface`, and away again or dropped.
    pub fn dragOver(comp: *Compositor, surface: u32, mimes: []const []const u8, dropped: bool) anyerror!void {
        const id = try comp.offerData(mimes);
        const dev = comp.data_device;
        try comp.fake.post(p.wl_data_device, dev, .{ .enter = .{ .serial = comp.fake.nextSerial(), .surface = surface, .x = .fromInt(5), .y = .fromInt(5), .id = id } });
        try comp.fake.post(p.wl_data_device, dev, .{ .motion = .{ .time = 1, .x = .fromInt(6), .y = .fromInt(6) } });
        if (dropped) try comp.fake.post(p.wl_data_device, dev, .{ .drop = .{} }) else try comp.fake.post(p.wl_data_device, dev, .{ .leave = .{} });
    }

    /// The drag the client started comes over its `surface`, as real compositors offer an app its
    /// own drag too.
    pub fn dragEnter(comp: *Compositor, surface: u32, x: i32, y: i32) anyerror!void {
        const id = try comp.offerData(&.{"text/uri-list"});
        try comp.fake.post(p.wl_data_device, comp.data_device, .{ .enter = .{ .serial = comp.fake.nextSerial(), .surface = surface, .x = .fromInt(x), .y = .fromInt(y), .id = id } });
    }

    /// One more event of the drag over the client's surface: `motion`, `leave` or `drop`.
    pub fn dragEvent(comp: *Compositor, e: p.wl_data_device.Event) anyerror!void {
        try comp.fake.post(p.wl_data_device, comp.data_device, e);
    }

    /// Tells the client's drag something: `action`, `dnd_drop_performed`, `dnd_finished` or
    /// `cancelled`.
    pub fn dragSource(comp: *Compositor, e: p.wl_data_source.Event) anyerror!void {
        try comp.fake.post(p.wl_data_source, comp.drag.source, e);
    }

    /// Another app drags something with `mimes` over the client's `surface`, and allows `actions`.
    pub fn dragIn(comp: *Compositor, surface: u32, x: i32, y: i32, mimes: []const []const u8, actions: u32) anyerror!void {
        const id = try comp.offerData(mimes);
        comp.incoming = .{ .offer = id, .allows = actions, .state = .over };
        try comp.fake.post(p.wl_data_offer, id, .{ .source_actions = .{ .source_actions = actions } });
        try comp.fake.post(p.wl_data_device, comp.data_device, .{ .enter = .{ .serial = comp.fake.nextSerial(), .surface = surface, .x = .fromInt(x), .y = .fromInt(y), .id = id } });
    }

    /// The person holds the keys that ask for `action` (a `DndAction`), or 0: none.
    pub fn dragInKeys(comp: *Compositor, action: u32) anyerror!void {
        comp.incoming.keys = action;
        try comp.settleAction();
    }

    /// The person lets go of what is dragged over the client. As real compositors do, it is dropped
    /// only where the client takes it, and leaves otherwise.
    pub fn dragInLetGo(comp: *Compositor) anyerror!void {
        const in = &comp.incoming;
        if (in.state != .over) return error.NothingDragged;
        const taken = in.accepted and in.action != 0;
        in.state = if (taken) .dropped else .cancelled;
        try comp.fake.post(p.wl_data_device, comp.data_device, if (taken) .{ .drop = .{} } else .{ .leave = .{} });
    }

    fn settleAction(comp: *Compositor) !void {
        const in = &comp.incoming;
        const both = in.allows & in.takes;
        const does = if (both & in.keys != 0) in.keys else if (both & in.prefers != 0) in.prefers else both & (~both +% 1);
        if (does == in.action) return;
        in.action = does;
        try comp.fake.post(p.wl_data_offer, in.offer, .{ .action = .{ .dnd_action = does } });
    }

    /// The client's requests about what is dragged in, and what a compositor would end it for.
    fn onIncoming(comp: *Compositor, name: []const u8, args: []const wl.Arg) !void {
        const in = &comp.incoming;
        if (in.state == .finished and !eq(name, "destroy")) comp.note("wl_data_offer.{s} after finish", .{name});
        if (eq(name, "accept")) {
            in.accepted = args[1].string != null;
            in.answers += 1;
        } else if (eq(name, "set_actions")) {
            if (in.state != .over) comp.note("wl_data_offer.set_actions after the drop", .{});
            in.takes = args[0].uint;
            in.prefers = args[1].uint;
            try comp.settleAction();
        } else if (eq(name, "finish")) {
            if (in.state != .dropped or !in.accepted or in.action == 0) comp.note("wl_data_offer.finish of nothing dropped", .{});
            in.state = .finished;
        } else if (eq(name, "destroy")) {
            if (in.state == .dropped) in.state = .cancelled;
            in.offer = 0;
        }
    }

    fn offerData(comp: *Compositor, mimes: []const []const u8) !u32 {
        if (comp.data_device == 0) return error.NoDataDevice;
        const id = try comp.fake.conn.create(&p.wl_data_offer.interface, comp.fake.conn.version(comp.data_device));
        try comp.fake.post(p.wl_data_device, comp.data_device, .{ .data_offer = .{ .id = id } });
        for (mimes) |m| try comp.fake.post(p.wl_data_offer, id, .{ .offer = .{ .mime_type = m } });
        return id;
    }

    /// Another app asks for what the client copied, as `mime`, to be written into `fd` (which is
    /// closed here once it is sent).
    pub fn askSource(comp: *Compositor, mime: []const u8, fd: os.sys.fd_t) anyerror!void {
        try comp.fake.post(p.wl_data_source, comp.data_source, .{ .send = .{ .mime_type = mime, .fd = @fromBackingInt(fd) } });
    }

    /// Posts a message of raw words to object `id` with `opcode`, whatever its signature says:
    /// for the fuzz test's malformed messages. Only for opcodes that carry no descriptor.
    pub fn raw(comp: *Compositor, id: u32, opcode: u16, words: []const u32) anyerror!void {
        var buf: [16]u8 align(4) = undefined;
        const n: usize = @min(words.len, 4);
        for (words[0..n], 0..) |w, i| std.mem.writeInt(u32, buf[i * 4 ..][0..4], w, .little);
        // A pointer enter read from this body has the length word as its serial.
        if (id == comp.pointer and opcode == 0) comp.rememberEnter(@intCast(n * 4));
        // An array argument writes a length word and the bytes: a body of any shape.
        try comp.fake.conn.send(id, opcode, .{wl.Array{ .bytes = buf[0 .. n * 4] }});
    }

    fn nothing(comp: *Compositor) anyerror!void {
        _ = comp;
    }

    fn postKeymap(comp: *Compositor, keyboard: u32, spec_in: ?KeymapSpec) !void {
        const spec = spec_in orelse KeymapSpec{ .format = p.wl_keyboard.KeymapFormat.no_keymap };
        const len = spec.bytes.len + @intFromBool(spec.format != p.wl_keyboard.KeymapFormat.no_keymap);
        var fd = try os.sys.sharedMemory("zui-test-keymap", len);
        errdefer os.sys.close(fd);
        var done: usize = 0;
        while (done < spec.bytes.len) {
            done += try os.sys.check(linux.pwrite(fd, spec.bytes[done..].ptr, spec.bytes.len - done, @intCast(done)));
        }
        if (spec.write_only) {
            var path_buf: [64]u8 = undefined;
            const path = try std.fmt.bufPrintSentinel(&path_buf, "/proc/self/fd/{d}", .{fd}, 0);
            const wo = try os.sys.open(path.ptr, .{ .ACCMODE = .WRONLY, .CLOEXEC = true }, 0);
            os.sys.close(fd);
            fd = wo;
        }
        const size: u32 = spec.size orelse @intCast(len);
        comp.keymaps_sent += 1;
        // The connection owns the descriptor from here, sent or not.
        try comp.fake.post(p.wl_keyboard, keyboard, .{ .keymap = .{ .format = spec.format, .fd = @fromBackingInt(fd), .size = size } });
    }

    fn onBind(f: *Fake, b: wl.testing.Bound) anyerror!void {
        const comp: *Compositor = @ptrCast(@alignCast(f.context.?));
        if (b.interface != &p.wl_seat.interface) return;
        comp.seat = b.id;
        try f.post(p.wl_seat, b.id, .{ .capabilities = .{ .capabilities = comp.capabilities } });
        if (b.version >= 2) try f.post(p.wl_seat, b.id, .{ .name = .{ .name = comp.seat_name } });
    }

    fn onRequest(f: *Fake, m: wl.Message) anyerror!bool {
        const comp: *Compositor = @ptrCast(@alignCast(f.context.?));
        const info = m.info() orelse return false;
        const name = info.name;
        var buf: [8]wl.Arg = undefined;
        if (m.is(p.wl_seat)) {
            const args = try m.args(&buf);
            if (eq(name, "get_pointer")) {
                comp.pointer = args[0].new_id;
                comp.pointers_made += 1;
            } else if (eq(name, "get_keyboard")) {
                const id = args[0].new_id;
                comp.keyboard = id;
                comp.keyboards_made += 1;
                try comp.postKeymap(id, comp.keymap);
                if (comp.repeat_info) |r| if (f.conn.version(id) >= 4) {
                    try f.post(p.wl_keyboard, id, .{ .repeat_info = .{ .rate = r[0], .delay = r[1] } });
                };
            } else if (eq(name, "release")) comp.seat_released = true;
        } else if (m.is(p.wl_pointer)) {
            const args = try m.args(&buf);
            if (eq(name, "set_cursor")) {
                comp.checkCursorSerial("wl_pointer.set_cursor", args[0].uint);
                if (args[1].object == 0) {
                    comp.hidden += 1;
                    comp.hidden_serial = args[0].uint;
                }
            } else if (eq(name, "release")) {
                comp.pointers_released += 1;
                if (comp.pointer == m.id) comp.pointer = 0;
            }
        } else if (m.is(p.wl_keyboard) and eq(name, "release")) {
            comp.keyboards_released += 1;
            if (comp.keyboard == m.id) comp.keyboard = 0;
        } else if (m.is(p.wp_cursor_shape_manager_v1)) {
            const args = try m.args(&buf);
            if (eq(name, "get_pointer")) {
                comp.shape_device = args[0].new_id;
                comp.shape_devices_made += 1;
            } else if (eq(name, "destroy")) comp.shape_manager_destroyed = true;
        } else if (m.is(p.wp_cursor_shape_device_v1)) {
            const args = try m.args(&buf);
            if (eq(name, "set_shape")) {
                comp.checkCursorSerial("wp_cursor_shape_device_v1.set_shape", args[0].uint);
                if (comp.shape_count < comp.shapes.len) comp.shapes[comp.shape_count] = .{ .serial = args[0].uint, .shape = args[1].uint };
                comp.shape_count += 1;
            } else if (eq(name, "destroy")) {
                comp.shape_devices_destroyed += 1;
                if (comp.shape_device == m.id) comp.shape_device = 0;
            }
        } else return comp.onData(m, name);
        return false;
    }

    /// The clipboard's requests. True for one that carried a descriptor, which is taken here: the
    /// fake would take it again.
    fn onData(comp: *Compositor, m: wl.Message, name: []const u8) !bool {
        var buf: [8]wl.Arg = undefined;
        if (m.is(p.wl_data_device_manager)) {
            const args = try m.args(&buf);
            if (eq(name, "get_data_device")) {
                comp.data_device = args[0].new_id;
            } else if (eq(name, "create_data_source")) {
                comp.data_source = args[0].new_id;
                comp.source_mimes_len = 0;
            }
        } else if (m.is(p.wl_data_source)) {
            const args = try m.args(&buf);
            if (eq(name, "offer")) {
                const mime = args[0].string orelse "";
                const left = comp.source_mimes_buf[comp.source_mimes_len..];
                const line = std.fmt.bufPrint(left, "{s}\n", .{mime}) catch {
                    comp.note("too many MIME types", .{});
                    return false;
                };
                comp.source_mimes_len += line.len;
            } else if (eq(name, "set_actions")) {
                comp.drag.actions = args[0].uint;
            } else if (eq(name, "destroy")) {
                comp.sources_destroyed += 1;
                if (comp.selected == m.id) comp.selected = 0;
            }
        } else if (m.is(p.wl_data_device)) {
            const args = try m.args(&buf);
            if (eq(name, "set_selection")) {
                const was = comp.selected;
                comp.selected = args[0].object;
                comp.selected_serial = args[1].uint;
                // The replaced source is told, as real compositors do.
                if (was != 0 and was != comp.selected) try comp.fake.post(p.wl_data_source, was, .{ .cancelled = .{} });
            } else if (eq(name, "start_drag")) {
                comp.drag = .{ .source = args[0].object, .origin = args[1].object, .icon = args[2].object, .serial = args[3].uint, .actions = comp.drag.actions, .count = comp.drag.count + 1 };
            } else if (eq(name, "release")) comp.data_device_released = true;
        } else if (m.is(p.zwp_primary_selection_device_manager_v1)) {
            const args = try m.args(&buf);
            if (eq(name, "get_device")) comp.picked_device = args[0].new_id else if (eq(name, "create_source")) {
                comp.picked_source = args[0].new_id;
                comp.picked_types = 0;
            }
        } else if (m.is(p.zwp_primary_selection_source_v1)) {
            if (eq(name, "offer")) comp.picked_types += 1 else if (comp.picked_now == m.id) comp.picked_now = 0;
        } else if (m.is(p.zwp_primary_selection_device_v1)) {
            const args = try m.args(&buf);
            if (eq(name, "set_selection")) {
                const was = comp.picked_now;
                comp.picked_now = args[0].object;
                comp.picked_count += 1;
                if (was != 0) try comp.fake.post(p.zwp_primary_selection_source_v1, was, .{ .cancelled = .{} });
                // It is offered to everyone, the app it comes from too.
                try comp.sendPicked(&.{"text/plain;charset=utf-8"});
            } else comp.picked_device = 0;
        } else if (m.is(p.zwp_primary_selection_offer_v1)) {
            if (eq(name, "destroy")) return false;
            const args = try m.args(&buf);
            if (comp.takeAsked()) |fd| os.sys.close(fd);
            const mime = args[0].string orelse "";
            comp.asked_mime_len = @min(mime.len, comp.asked_mime_buf.len);
            @memcpy(comp.asked_mime_buf[0..comp.asked_mime_len], mime[0..comp.asked_mime_len]);
            const fd = @backingInt(args[1].fd);
            // A compositor passes the client's own question on to it.
            if (comp.picked_now != 0) try comp.askPicked(mime, fd) else comp.asked_fd = fd;
            return true;
        } else if (m.is(p.wl_data_offer)) {
            const args = try m.args(&buf);
            if (m.id == comp.incoming.offer) try comp.onIncoming(name, args);
            if (eq(name, "receive")) {
                if (comp.takeAsked()) |fd| os.sys.close(fd);
                const mime = args[0].string orelse "";
                comp.asked_mime_len = @min(mime.len, comp.asked_mime_buf.len);
                @memcpy(comp.asked_mime_buf[0..comp.asked_mime_len], mime[0..comp.asked_mime_len]);
                comp.asked_fd = @backingInt(args[1].fd);
                return true;
            } else if (eq(name, "accept")) {
                comp.offer_accepted = comp.offer_accepted or args[1].string != null;
                comp.drag.accepted = args[1].string != null;
            } else if (eq(name, "destroy")) comp.offers_destroyed += 1;
        }
        return false;
    }
};

fn eq(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

/// A scripted compositor, a connection to it, the registry's globals and a `Seat`: the set-up
/// every input test shares.
pub const Harness = struct {
    /// The compositor; set its fields before `start`.
    comp: Compositor = .{},
    /// The client's connection.
    conn: wl.Conn = undefined,
    /// The globals the compositor announced.
    globals: wl.Globals = .{},
    /// The seat under test.
    seat: seat_mod.Seat = undefined,
    /// The client's `wl_compositor`, for `surface`.
    compositor: u32 = 0,
    /// `pump` fails with `error.CompositorProblem` (and prints them) once the compositor has
    /// seen a problem; a test that makes one on purpose sets this false.
    strict: bool = true,
    events_buf: [64]event.Event = undefined,
    started: bool = false,
    seat_ready: bool = false,

    /// Starts the compositor, reads the globals, binds the seat with `options`, and pumps until
    /// its devices (and the keyboard's keymap) are in.
    pub fn start(h: *Harness, options: seat_mod.Options) !void {
        h.conn = try h.comp.start();
        h.started = true;
        errdefer h.finish() catch {};
        try h.globals.listen(&h.conn);
        var collect: Collect = .{ .globals = &h.globals };
        try h.conn.roundtrip(&collect);
        h.compositor = try h.globals.bind(&h.conn, p.wl_compositor, 6) orelse return error.NoCompositor;
        try h.seat.init(&h.conn, &h.globals, options);
        h.seat_ready = true;
        _ = try h.pump(0);
    }

    /// A new `wl_surface` id, for enter events.
    pub fn surface(h: *Harness) !u32 {
        return p.wl_compositor.create_surface(&h.conn, h.compositor);
    }

    /// Runs `what(comp, args...)` on the compositor's thread (see `Compositor.send`).
    pub fn send(h: *Harness, comptime what: anytype, args: anytype) !void {
        try h.comp.send(&h.conn, what, args);
    }

    /// Waits for the compositor, then hands every message to the seat at time `now` and returns
    /// what it said. Repeats while the seat's own requests bring answers (a new keyboard's
    /// keymap). The slice holds until the next `pump`.
    pub fn pump(h: *Harness, now: u64) ![]const event.Event {
        var n: usize = 0;
        while (true) {
            try h.comp.sync(&h.conn);
            while (try h.conn.next()) |m| {
                if (try h.seat.handleAt(m, now)) |e| {
                    if (n == h.events_buf.len) return error.TooManyEvents;
                    h.events_buf[n] = e;
                    n += 1;
                }
            }
            if (h.conn.out_len == 0) break;
        }
        if (h.strict and h.comp.problem_count > 0) {
            for (0..@min(h.comp.problem_count, h.comp.problems.len)) |i| std.debug.print("compositor: {s}\n", .{h.comp.problem(i)});
            return error.CompositorProblem;
        }
        return h.events_buf[0..n];
    }

    /// Lets the seat go (its requests reach the compositor), closes the connection and waits
    /// for the compositor.
    pub fn finish(h: *Harness) !void {
        if (!h.started) return;
        h.started = false;
        if (h.seat_ready) {
            h.seat_ready = false;
            h.seat.deinit();
            h.comp.sync(&h.conn) catch {};
        }
        h.conn.deinit();
        try h.comp.join();
    }

    /// A roundtrip handler that only reads the registry's globals.
    pub const Collect = struct {
        /// Where the globals go.
        globals: *wl.Globals,
        /// What `handle` can fail with.
        pub const HandleError = wl.Error;
        /// Takes one message: a registry event, or nothing.
        pub fn handle(self: *Collect, m: wl.Message) wl.Error!void {
            _ = try self.globals.handle(m);
        }
    };
};

/// The xkb rule names (`struct xkb_rule_names`).
pub const RuleNames = extern struct {
    /// The rules file ("evdev").
    rules: ?[*:0]const u8 = "evdev",
    /// The keyboard model ("pc105").
    model: ?[*:0]const u8 = "pc105",
    /// The layout ("us", "de").
    layout: ?[*:0]const u8 = "us",
    /// The variant ("").
    variant: ?[*:0]const u8 = "",
    /// Options ("").
    options: ?[*:0]const u8 = "",
};

const NamesApi = struct {
    xkb_context_new: *const fn (flags: c_int) callconv(.c) ?*xkb.Context,
    xkb_context_unref: *const fn (ctx: *xkb.Context) callconv(.c) void,
    xkb_context_set_log_level: *const fn (ctx: *xkb.Context, level: c_int) callconv(.c) void,
    xkb_keymap_new_from_names: *const fn (ctx: *xkb.Context, names: *const RuleNames, flags: c_int) callconv(.c) ?*xkb.Keymap,
    xkb_keymap_get_as_string: *const fn (keymap: *xkb.Keymap, format: c_int) callconv(.c) ?[*:0]u8,
    xkb_keymap_unref: *const fn (keymap: *xkb.Keymap) callconv(.c) void,
};

const Names = os.load.Library(NamesApi, xkb.soname);

/// A keymap as a compositor sends it: compiled by libxkbcommon from the system's xkb data for
/// `layout`, then written out as text. Owned by `gpa`. Fails when the library or the data
/// (/usr/share/X11/xkb) is missing: such tests skip.
pub fn serializedKeymap(gpa: std.mem.Allocator, layout: [*:0]const u8) error{ NoLibrary, NoKeymap, OutOfMemory }![]u8 {
    return serializedKeymapNames(gpa, .{ .layout = layout });
}

/// `serializedKeymap` from full rule names: several layouts ("us,ru"), variants ("dvorak,").
pub fn serializedKeymapNames(gpa: std.mem.Allocator, names: RuleNames) error{ NoLibrary, NoKeymap, OutOfMemory }![]u8 {
    const api = Names.get() catch return error.NoLibrary;
    const ctx = api.xkb_context_new(1 << 1) orelse return error.NoKeymap; // no environment names
    defer api.xkb_context_unref(ctx);
    api.xkb_context_set_log_level(ctx, 10);
    const keymap = api.xkb_keymap_new_from_names(ctx, &names, 0) orelse return error.NoKeymap;
    defer api.xkb_keymap_unref(keymap);
    const text = api.xkb_keymap_get_as_string(keymap, 1) orelse return error.NoKeymap;
    defer std.c.free(text);
    return gpa.dupe(u8, std.mem.span(text));
}

/// A keymap for `layout`, or `error.SkipZigTest` with a line saying why (no libxkbcommon, or no
/// xkb data on this machine).
pub fn keymapOrSkip(gpa: std.mem.Allocator, layout: [*:0]const u8) ![]u8 {
    return keymapNamesOrSkip(gpa, .{ .layout = layout });
}

/// `keymapOrSkip` from full rule names.
pub fn keymapNamesOrSkip(gpa: std.mem.Allocator, names: RuleNames) ![]u8 {
    return serializedKeymapNames(gpa, names) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => {
            var buf: [256]u8 = undefined;
            const why = xkb.missing(&buf) orelse "no xkb data in /usr/share/X11/xkb";
            std.debug.print("skipped: an xkb test needs libxkbcommon and its data ({s})\n", .{why});
            return error.SkipZigTest;
        },
    };
}

test "a serialized keymap comes from the system's xkb data, or the test says why it skips" {
    const text = try keymapOrSkip(std.testing.allocator, "us");
    defer std.testing.allocator.free(text);
    try std.testing.expect(std.mem.startsWith(u8, text, "xkb_keymap {"));
}

/// libxkbcommon's functions, or `error.SkipZigTest` with a line saying why (for tests with
/// hand-written keymaps, which need the library but no xkb data).
pub fn xkbOrSkip() !*const xkb.Api {
    var buf: [256]u8 = undefined;
    return xkb.load(&buf) orelse {
        std.debug.print("skipped: an xkb test needs libxkbcommon ({s})\n", .{std.mem.sliceTo(&buf, 0)});
        return error.SkipZigTest;
    };
}

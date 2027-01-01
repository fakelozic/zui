//! The clipboard: Wayland's data device, for text, files and pictures. What the app copies stays here until
//! another app copies something; what another app copied is asked for when it is pasted.
//!
//! **Nothing waits.** On Wayland the bytes go from one app to the other through a pipe, so either
//! one can keep the other waiting. A paste is a `Reading` the app's loop carries on with, and what
//! another app takes from us goes out as fast as it reads, on `Clipboard.fd`. Neither ever holds
//! up a frame:
//!
//! ```zig
//! const slot = try loop.add(clipboard.fd, POLL.IN); // once
//! clipboard.step(now);                              // on every update
//! ```
//!
//! **Cut files.** KDE marks a cut with a type of its own (`application/x-kde-cutselection`), GNOME
//! and most file managers with the first word of `x-special/gnome-copied-files`. `Content.cut`
//! writes both, and `Kind.kde_cut` reads KDE's.
//!
//! **Dragging out.** `Clipboard.drag` hands what the pointer holds to the compositor, which carries
//! it over every window, this app's own too, and tells the app about it through `takeDrag`.
//!
//! **Dragging in.** What another app (or another window of this one, started by itself) drags over
//! the window comes through `takeIncoming`. It is turned down until `acceptIncoming` says
//! otherwise, so an app that doesn't ask need not do anything.
//!
//! **Pictures** come and go as whole files, a PNG or a JPEG: what is in them is the app's business
//! (`draw.png` reads the one kind). A screenshot has a few megabytes, so give `paste` room for them.
//!
//! **Not here:** the primary selection (middle-click paste).
//!
//! From ryos's tally (the paste that doesn't wait) and buzz (files). New here: sending without
//! waiting, KDE's cut, and a pipe closed early by the other app, which used to end the program
//! (SIGPIPE: Zig's start-up doesn't turn it off; `init` does).

const std = @import("std");
const os = @import("os");
const wl = @import("wl");

const p = wl.protocol;
const sys = os.sys;
const linux = std.os.linux;

/// How long the app we paste from may do nothing before the paste is given up. An app that reads what
/// we copied may take its time: it only loses its place to another one, and only after this long.
pub const patience_ns: u64 = 2 * std.time.ns_per_s;

/// The kinds of data known here.
pub const Kind = enum(u3) {
    /// "copy" or "cut" on the first line, then a file address on each: GNOME and most file
    /// managers.
    files,
    /// File addresses alone, one on each line: what KDE, browsers and chat apps take.
    uris,
    /// Text, in UTF-8.
    text,
    /// KDE's mark beside `uris`: "1" when the files were cut, "0" or absent when copied.
    kde_cut,
    /// A key of the desktop's file transfer (org.freedesktop.portal.FileTransfer): the only way an
    /// app in a sandbox (Flatpak) gets to open files it was given.
    transfer,
    /// A picture, as a PNG file: what screenshots are, and what browsers make of any picture.
    png,
    /// A picture, as a JPEG file.
    jpeg,

    /// The kind a MIME type is, or null for one not known here.
    pub fn of(mime: []const u8) ?Kind {
        for (names, 0..) |list, i| for (list) |n| if (std.mem.eql(u8, n, mime)) return @fromBackingInt(@intCast(i));
        return null;
    }
};

/// Each kind's MIME types, the best first.
const names = [_][]const []const u8{
    &.{"x-special/gnome-copied-files"},
    &.{"text/uri-list"},
    &.{ "text/plain;charset=utf-8", "UTF8_STRING", "text/plain", "TEXT", "STRING" },
    &.{"application/x-kde-cutselection"},
    &.{ "application/vnd.portal.filetransfer", "application/vnd.portal.files" },
    &.{"image/png"},
    &.{"image/jpeg"},
};
const kinds = names.len;
/// Our own, with a random number after it. No app asks for it.
const mark_start = "application/x-zui-copy-";
/// A kind an offer doesn't have.
const absent = 0xff;

/// What to copy: the same thing in each form there is of it.
pub const Content = struct {
    /// The text form (for files, usually their paths).
    text: ?[]const u8 = null,
    /// Files, as `Kind.files` writes them.
    files: ?[]const u8 = null,
    /// Files, as `Kind.uris` writes them.
    uris: ?[]const u8 = null,
    /// The files were cut, not copied: marked for KDE too (`files` says it in its first word).
    cut: bool = false,
    /// The same files for an app in a sandbox, as `Kind.transfer` says.
    transfer: ?[]const u8 = null,
    /// A picture, as `Kind.png` and `Kind.jpeg` say. Give the PNG too: some apps take nothing else.
    png: ?[]const u8 = null,
    jpeg: ?[]const u8 = null,

    fn all(c: Content) [kinds]?[]const u8 {
        return .{ c.files, c.uris, c.text, if (c.uris == null) null else if (c.cut) "1" else "0", c.transfer, c.png, c.jpeg };
    }
};

/// How something is dragged.
pub const DragOptions = struct {
    /// The `wl_surface` it is dragged from.
    origin: u32,
    /// The serial of the button press that holds it (`Button.serial`). Not `Seat.lastSerial`: a key
    /// may have been pressed since, and the compositor ignores a drag that isn't a held button's.
    serial: u32,
    /// A `wl_surface` with no role yet, which then follows the pointer, its corner at the pointer's
    /// tip; 0: none. Draw into it after `Clipboard.drag`, and keep it until `DragEvent.ended` or
    /// `dropped`.
    icon: u32 = 0,
    /// Another app may move it, not only copy it.
    move: bool = false,
};

/// What dropping would do, as the compositor has it from the keys held and what both sides allow.
pub const DragAction = enum { none, copy, move };

/// What becomes of a drag of ours. While it goes on, the pointer's own events don't come.
pub const DragEvent = union(enum) {
    /// It is over a surface of this app, there. Answer with `Clipboard.acceptDrag`.
    over: struct { surface: u32, x: f64, y: f64 },
    /// It left the app's surfaces.
    out,
    /// What dropping would do changed.
    action: DragAction,
    /// Dropped on this app, where it was last `over`. The drag is over.
    dropped,
    /// The drag is over: dropped on another app, or on nothing, or given up. Another app may still
    /// be reading it.
    ended,
};

/// What another app drags over this app's surfaces.
pub const Incoming = union(enum) {
    /// It is over this surface, there. Answer with `Clipboard.acceptIncoming`.
    over: struct { surface: u32, x: f64, y: f64 },
    /// It left, or was given up, or was let go where it isn't taken.
    out,
    /// What dropping would do changed: the keys held, and what both sides allow. `none` until it is
    /// taken.
    action: DragAction,
    /// Let go where it was last `over`, for the last `action` to be done. Do it, then
    /// `Clipboard.finishIncoming`.
    dropped,
};

/// How something dragged in is taken. Neither copied nor moved is a refusal.
pub const Take = struct {
    /// The kind that will be read: one it has (`Clipboard.incomingHas`).
    kind: Kind,
    /// It may be copied.
    copy: bool = true,
    /// It may be moved, which is then what happens unless the person's keys say otherwise. The app
    /// it comes from may not allow it: `Incoming.action` has what will be done.
    move: bool = false,
};

/// Bytes on the clipboard: what the app copied may be replaced while another app still reads it.
const Blob = struct {
    users: u32 = 1,
    bytes: []const u8,

    fn make(gpa: std.mem.Allocator, bytes: []const u8) !*Blob {
        const b = try gpa.create(Blob);
        errdefer gpa.destroy(b);
        b.* = .{ .bytes = try gpa.dupe(u8, bytes) };
        return b;
    }

    fn drop(b: *Blob, gpa: std.mem.Allocator) void {
        b.users -= 1;
        if (b.users > 0) return;
        gpa.free(b.bytes);
        gpa.destroy(b);
    }
};

/// What another app offers, and for each kind which of its MIME types (an index into `names`).
const Offer = struct {
    id: u32 = 0,
    has: [kinds]u8 = @splat(absent),
    /// It is what we copied ourselves (`Clipboard.mark`).
    ours: bool = false,
};
/// What we offer.
const Own = struct { source: u32 = 0, data: [kinds]?*Blob = @splat(null) };

/// What we drag.
const Drag = struct {
    own: Own = .{},
    /// The button still holds it.
    held: bool = false,
    /// Our surface it is over, and the enter's serial.
    over: u32 = 0,
    serial: u32 = 0,
    /// What was last answered there.
    accepted: ?bool = null,
};

/// What another app drags over us.
const In = struct {
    /// Our surface it is over (0: it isn't), and the enter's serial.
    over: u32 = 0,
    serial: u32 = 0,
    /// What was last answered.
    takes: ?Take = null,
    action: DragAction = .none,
    /// It was let go here; the offer stays until `finishIncoming`.
    dropped: bool = false,
};

/// One app reading what we copied.
const Send = struct {
    fd: sys.fd_t = -1,
    blob: *Blob = undefined,
    /// How much of it is written.
    done: usize = 0,
    /// When it last took something.
    moved: u64 = 0,
};
/// The most reads at once. Some apps ask for every type there is at the same time, five for a text: that
/// is room for three of them. One more takes the place of whoever has read nothing for longest.
const max_sends = 16;

/// The clipboard, through one seat. Pass every Wayland message to `handle`.
pub const Clipboard = struct {
    gpa: std.mem.Allocator,
    conn: *wl.Conn,
    manager: u32 = 0,
    device: u32 = 0,
    offers: [4]Offer = @splat(.{}),
    selection: u32 = 0,
    dragged: u32 = 0,
    own: Own = .{},
    /// Whether what is on the clipboard is `own`: a compositor may ignore a copy, and says nothing then.
    own_there: bool = false,
    /// A type only this clipboard offers, to know our own by when the compositor offers it back.
    mark: [mark_start.len + 16]u8 = undefined,
    out: Drag = .{},
    drag_event: ?DragEvent = null,
    in: In = .{},
    in_event: ?Incoming = null,
    sends: [max_sends]Send = @splat(.{}),
    /// Readable when an app that is reading what we copied can take more: put it in the loop once,
    /// and call `step`. It stays the same until `deinit`, and is never ready while nothing is sent.
    fd: sys.fd_t = -1,

    /// What `init` can fail with.
    pub const Error = wl.Error || sys.Error;

    /// The clipboard of `seat` (`Seat.id`). Where the compositor has no `wl_data_device_manager`
    /// it is always empty and `copy` fails. The connection must stay where it is. Turns SIGPIPE
    /// off for the process (`os.signals.ignorePipe`): an app that stops reading what we copied
    /// must not end us.
    pub fn init(gpa: std.mem.Allocator, conn: *wl.Conn, globals: *const wl.Globals, seat: u32) Error!Clipboard {
        os.signals.ignorePipe();
        var c: Clipboard = .{ .gpa = gpa, .conn = conn };
        c.fd = @intCast(try sys.check(linux.epoll_create1(linux.EPOLL.CLOEXEC)));
        errdefer sys.close(c.fd);
        var random: [8]u8 = undefined;
        _ = try sys.check(linux.getrandom(&random, random.len, 0));
        c.mark = markOf(std.mem.readInt(u64, &random, .little));
        c.manager = try globals.bind(conn, p.wl_data_device_manager, 3) orelse 0;
        if (c.manager != 0 and seat != 0) c.device = try p.wl_data_device_manager.get_data_device(conn, c.manager, seat);
        return c;
    }

    /// Lets everything go. What we copied is gone unless a clipboard manager kept it (Plasma's
    /// does). `Reading`s are their owner's to end.
    pub fn deinit(c: *Clipboard) void {
        for (&c.sends) |*s| if (s.fd >= 0) c.stop(s);
        c.forgetOwn();
        c.forget(&c.out.own);
        for (&c.offers) |o| if (o.id != 0) p.wl_data_offer.destroy(c.conn, o.id) catch {};
        if (c.device != 0 and c.conn.version(c.device) >= 2) p.wl_data_device.release(c.conn, c.device) catch {};
        if (c.fd >= 0) sys.close(c.fd);
        c.* = .{ .gpa = c.gpa, .conn = c.conn };
    }

    /// Takes the clipboard's messages; ignores any other.
    pub fn handle(c: *Clipboard, m: wl.Message) wl.Error!void {
        if (c.device == 0 or m.id == 0) return;
        if (m.id == c.device) return c.onDevice(try m.decode(p.wl_data_device));
        if (c.offer(m.id)) |o| switch (try m.decode(p.wl_data_offer)) {
            .offer => |e| if (std.mem.eql(u8, e.mime_type, &c.mark)) {
                o.ours = true;
            } else if (Kind.of(e.mime_type)) |k| {
                const i = @backingInt(k);
                for (names[i], 0..) |n, at| if (std.mem.eql(u8, n, e.mime_type) and at < o.has[i]) {
                    o.has[i] = @intCast(at);
                };
            },
            .action => |e| if (c.in.over != 0 and m.id == c.dragged) {
                c.in.action = actionOf(e.dnd_action);
                c.in_event = .{ .action = c.in.action };
            },
            else => {},
        };
        if (c.own.source != 0 and m.id == c.own.source) switch (try m.decode(p.wl_data_source)) {
            .send => |e| c.give(&c.own, @backingInt(e.fd), e.mime_type, sys.monoNs()),
            // Another app copied something.
            .cancelled => c.forgetOwn(),
            else => {},
        };
        if (c.out.own.source != 0 and m.id == c.out.own.source) switch (try m.decode(p.wl_data_source)) {
            .send => |e| c.give(&c.out.own, @backingInt(e.fd), e.mime_type, sys.monoNs()),
            .action => |e| if (c.out.held) {
                c.drag_event = .{ .action = actionOf(e.dnd_action) };
            },
            // Over ourselves the `drop` says it, before this or after. Another app may only now
            // begin to read, so the source stays.
            .dnd_drop_performed => if (c.out.over == 0) c.endHold(),
            .dnd_finished, .cancelled => {
                c.endHold();
                c.forget(&c.out.own);
            },
            else => {},
        };
    }

    fn actionOf(bits: u32) DragAction {
        const A = p.wl_data_device_manager.DndAction;
        return if (bits & A.move != 0) .move else if (bits & A.copy != 0) .copy else .none;
    }

    fn endHold(c: *Clipboard) void {
        if (!c.out.held) return;
        c.out.held = false;
        c.out.over = 0;
        c.drag_event = .ended;
    }

    fn onDevice(c: *Clipboard, event: p.wl_data_device.Event) wl.Error!void {
        switch (event) {
            .data_offer => |e| {
                const free = for (&c.offers) |*o| {
                    if (o.id == 0) break o;
                } else for (&c.offers) |*o| {
                    // The clipboard and what is dragged are in use; the others nobody named since.
                    if (o.id != c.selection and o.id != c.dragged) break o;
                } else unreachable;
                if (free.id != 0) try c.drop(free.id);
                free.* = .{ .id = e.id };
            },
            .selection => |e| {
                if (c.selection != e.id) try c.drop(c.selection);
                c.selection = e.id;
                // Not `forgetOwn`: this may be from before our copy arrived there, which then follows.
                c.own_there = if (c.offer(e.id)) |o| o.ours else false;
            },
            // What another app drags over the window isn't accepted until the app says so, and the
            // compositor shows that it can't be dropped here; its offer goes when it leaves.
            .enter => |e| {
                if (c.dragged != e.id) try c.drop(c.dragged);
                c.dragged = e.id;
                c.in = .{};
                if (!c.out.held) {
                    // Without an offer it is a drag inside the app it comes from. Before version 3
                    // nobody says what became of it.
                    if (e.id == 0 or c.conn.version(c.device) < 3) return;
                    c.in = .{ .over = e.surface, .serial = e.serial };
                    c.in_event = .{ .over = .{ .surface = e.surface, .x = e.x.toFloat(), .y = e.y.toFloat() } };
                    return;
                }
                c.out.over = e.surface;
                c.out.serial = e.serial;
                c.out.accepted = null;
                const A = p.wl_data_device_manager.DndAction;
                if (e.id != 0) try p.wl_data_offer.set_actions(c.conn, e.id, A.copy | A.move, A.move);
                c.drag_event = .{ .over = .{ .surface = e.surface, .x = e.x.toFloat(), .y = e.y.toFloat() } };
            },
            .motion => |e| if (c.out.over != 0) {
                c.drag_event = .{ .over = .{ .surface = c.out.over, .x = e.x.toFloat(), .y = e.y.toFloat() } };
            } else if (c.in.over != 0) {
                c.in_event = .{ .over = .{ .surface = c.in.over, .x = e.x.toFloat(), .y = e.y.toFloat() } };
            },
            .leave => {
                // A compositor may say that it left after it was let go too.
                if (c.in.dropped) return;
                try c.drop(c.dragged);
                c.dragged = 0;
                if (c.in.over != 0) c.in_event = .out;
                c.in = .{};
                if (c.out.over != 0) c.drag_event = .out;
                c.out.over = 0;
            },
            .drop => {
                if (c.in.dropped) return;
                if (c.in.over != 0 and c.in.takes != null and c.in.action != .none) {
                    c.in.over = 0;
                    c.in.dropped = true;
                    c.in_event = .dropped;
                    return;
                }
                if (c.in.over != 0) c.in_event = .out;
                c.in = .{};
                try c.drop(c.dragged);
                c.dragged = 0;
                if (c.out.over == 0) return;
                c.out.over = 0;
                c.out.held = false;
                // The app has what it dragged itself, and nobody else reads it now.
                c.forget(&c.out.own);
                // A compositor may drop what was refused, or what is refused as it lets go.
                c.drag_event = if (c.out.accepted == true) .dropped else .ended;
            },
        }
    }

    fn offer(c: *Clipboard, id: u32) ?*Offer {
        if (id == 0) return null;
        for (&c.offers) |*o| if (o.id == id) return o;
        return null;
    }

    fn drop(c: *Clipboard, id: u32) wl.Error!void {
        const o = c.offer(id) orelse return;
        o.* = .{};
        try p.wl_data_offer.destroy(c.conn, id);
    }

    fn forgetOwn(c: *Clipboard) void {
        c.forget(&c.own);
    }

    fn forget(c: *Clipboard, own: *Own) void {
        if (own.source != 0) p.wl_data_source.destroy(c.conn, own.source) catch {};
        for (own.data) |d| if (d) |b| b.drop(c.gpa);
        own.* = .{};
    }

    /// A source of `data`, offered in every form there is.
    fn make(c: *Clipboard, data: [kinds]?[]const u8) CopyError!Own {
        var new: Own = .{};
        errdefer c.forget(&new);
        for (data, &new.data) |from, *to| if (from) |bytes| {
            to.* = try .make(c.gpa, bytes);
        };
        new.source = try p.wl_data_device_manager.create_data_source(c.conn, c.manager);
        for (new.data, names) |d, list| if (d != null) for (list) |n| try p.wl_data_source.offer(c.conn, new.source, n);
        return new;
    }

    fn markOf(number: u64) [mark_start.len + 16]u8 {
        var mark: [mark_start.len + 16]u8 = undefined;
        _ = std.fmt.bufPrint(&mark, "{s}{x:0>16}", .{ mark_start, number }) catch unreachable;
        return mark;
    }

    // ── copying ──────────────────────────────────────────────────────────────────────────────

    /// What `copy` can fail with.
    pub const CopyError = wl.Error || error{OutOfMemory};

    /// Puts `content` on the clipboard, in place of what was there. `serial` is the key or button
    /// press that asked for it (`Seat.lastSerial`): a compositor ignores a copy without one, or
    /// from a window that doesn't have the keyboard. The bytes are copied. On an error the
    /// clipboard is as it was. `Unsupported`: the compositor has no clipboard.
    pub fn copy(c: *Clipboard, content: Content, serial: u32) CopyError!void {
        if (c.device == 0) return error.Unsupported;
        var new = try c.make(content.all());
        errdefer c.forget(&new);
        // One for each copy: a clipboard manager may offer an older one again, with its mark.
        const mark = markOf(1 +% (std.fmt.parseInt(u64, c.mark[mark_start.len..], 16) catch unreachable));
        try p.wl_data_source.offer(c.conn, new.source, &mark);
        try p.wl_data_device.set_selection(c.conn, c.device, new.source, serial);
        c.forgetOwn();
        c.own = new;
        c.mark = mark;
        // Until the compositor says otherwise.
        c.own_there = true;
    }

    /// Empties the clipboard, if what is on it is still ours (cut files once they are pasted).
    pub fn clear(c: *Clipboard, serial: u32) wl.Error!void {
        if (!c.ownThere()) return;
        try p.wl_data_device.set_selection(c.conn, c.device, 0, serial);
        c.forgetOwn();
        // The compositor offered it back to us, and will only later say that it is gone.
        if (c.offer(c.selection)) |o| if (o.ours) {
            try c.drop(o.id);
            c.selection = 0;
        };
    }

    // ── dragging ─────────────────────────────────────────────────────────────────────────────

    /// Drags `content` with the pointer, whose button is down: the compositor takes the pointer
    /// over, and what happens comes through `takeDrag`. `Content.files` and `cut` are the
    /// clipboard's alone and stay out. A drag before it that another app still reads is cut short
    /// only where that app hasn't asked for it yet.
    ///
    /// The compositor says nothing if it ignores the drag, as when the button came up meanwhile:
    /// until the pointer leaves or the first `takeDrag`, the pointer's events may still come, and a
    /// release among them means it was ignored (`endDrag`). `Unsupported`: there is no clipboard, or
    /// one older than version 3, which can't say how a drag ends.
    pub fn drag(c: *Clipboard, content: Content, o: DragOptions) CopyError!void {
        if (c.device == 0 or c.conn.version(c.manager) < 3) return error.Unsupported;
        var data = content.all();
        data[@backingInt(Kind.files)] = null;
        data[@backingInt(Kind.kde_cut)] = null;
        var new = try c.make(data);
        errdefer c.forget(&new);
        const A = p.wl_data_device_manager.DndAction;
        try p.wl_data_source.set_actions(c.conn, new.source, if (o.move) A.copy | A.move else A.copy);
        try p.wl_data_device.start_drag(c.conn, c.device, new.source, o.origin, o.icon, o.serial);
        c.forget(&c.out.own);
        c.out = .{ .own = new, .held = true };
        c.drag_event = null;
    }

    /// Whether something of ours is being dragged now.
    pub fn dragging(c: *const Clipboard) bool {
        return c.out.held;
    }

    /// What the last message said of our drag, given once: ask after every `handle`.
    pub fn takeDrag(c: *Clipboard) ?DragEvent {
        defer c.drag_event = null;
        return c.drag_event;
    }

    /// Whether our own surface would take the drag where it is now. The cursor shows it, and letting
    /// go where it isn't taken gives `ended`, not `dropped`. Not taken until this says so.
    pub fn acceptDrag(c: *Clipboard, yes: bool) wl.Error!void {
        if (c.out.over == 0 or c.dragged == 0 or c.out.accepted == yes) return;
        const mime = for (c.out.own.data, names) |d, list| {
            if (d != null) break list[0];
        } else return;
        try p.wl_data_offer.accept(c.conn, c.dragged, c.out.serial, if (yes) mime else null);
        c.out.accepted = yes;
    }

    /// Gives our drag up, if there is one. No event comes of it.
    pub fn endDrag(c: *Clipboard) void {
        if (!c.out.held) return;
        c.forget(&c.out.own);
        c.out = .{};
        c.drag_event = null;
    }

    // ── what others drag in ──────────────────────────────────────────────────────────────────

    /// What the last message said of what another app drags over us, given once: ask after every
    /// `handle`. A drag of our own comes through `takeDrag` alone.
    pub fn takeIncoming(c: *Clipboard) ?Incoming {
        defer c.in_event = null;
        return c.in_event;
    }

    /// Whether what is dragged in comes as `kind`.
    pub fn incomingHas(c: *Clipboard, kind: Kind) bool {
        if (c.in.over == 0 and !c.in.dropped) return false;
        const o = c.offer(c.dragged) orelse return false;
        return o.has[@backingInt(kind)] != absent;
    }

    /// Whether it would be taken where it is now, and how; null turns it down, as before the first
    /// answer. The pointer shows it, and letting go where it isn't taken gives `out`, not `dropped`.
    pub fn acceptIncoming(c: *Clipboard, how: ?Take) wl.Error!void {
        if (c.in.over == 0 or std.meta.eql(c.in.takes, how)) return;
        const o = c.offer(c.dragged) orelse return;
        const mime = if (how) |h| mime: {
            const i = @backingInt(h.kind);
            if (o.has[i] == absent or !(h.copy or h.move)) return c.acceptIncoming(null);
            break :mime names[i][o.has[i]];
        } else null;
        try p.wl_data_offer.accept(c.conn, o.id, c.in.serial, mime);
        const A = p.wl_data_device_manager.DndAction;
        const bits: u32 = if (how) |h| (if (h.copy) A.copy else 0) | (if (h.move) A.move else 0) else 0;
        const best = if (bits & A.move != 0) A.move else bits;
        try p.wl_data_offer.set_actions(c.conn, o.id, bits, best);
        c.in.takes = how;
    }

    /// Reads what is dragged in, as `kind`; null: it doesn't come as that. It may be read while it
    /// is still over the window, to see whether it can be taken, and until `finishIncoming`.
    pub fn readIncoming(c: *Clipboard, kind: Kind, most: usize) PasteError!?Reading {
        if (!c.incomingHas(kind)) return null;
        return try c.ask(c.offer(c.dragged).?, kind, most);
    }

    /// Ends what was `dropped`. `done`: it was taken, and the app it comes from is told so; false:
    /// nothing came of it. Without this that app may wait for ever.
    pub fn finishIncoming(c: *Clipboard, done: bool) wl.Error!void {
        if (!c.in.dropped) return;
        c.in = .{};
        const id = c.dragged;
        c.dragged = 0;
        if (done) try p.wl_data_offer.finish(c.conn, id);
        try c.drop(id);
    }

    /// An app asks for what we copied or drag. Most of the time the pipe takes it all at once.
    fn give(c: *Clipboard, own: *const Own, fd: sys.fd_t, mime: []const u8, now: u64) void {
        const blob = (if (Kind.of(mime)) |k| own.data[@backingInt(k)] else null) orelse return sys.close(fd);
        const s = c.freeSend(now) orelse return sys.close(fd);
        sys.setNonblocking(fd, true) catch return sys.close(fd);
        blob.users += 1;
        s.* = .{ .fd = fd, .blob = blob, .moved = now };
        if (!c.write(s, now)) return;
        var event: linux.epoll_event = .{ .events = linux.EPOLL.OUT, .data = .{ .fd = fd } };
        _ = sys.check(linux.epoll_ctl(c.fd, linux.EPOLL.CTL_ADD, fd, &event)) catch c.stop(s);
    }

    /// A place for one more app to read from. When all are taken, whoever took nothing for longest gives
    /// its place up if that is past `patience_ns`: it hangs, or was forgotten.
    fn freeSend(c: *Clipboard, now: u64) ?*Send {
        var idle = &c.sends[0];
        for (&c.sends) |*s| {
            if (s.fd < 0) return s;
            if (s.moved < idle.moved) idle = s;
        }
        if (now -| idle.moved < patience_ns) return null;
        c.stop(idle);
        return idle;
    }

    /// Writes what the other app has room for. False once it is over: all written, or the app
    /// gone. One that only waits (a pager, a slow remote desktop) isn't cut off for it: it would take
    /// the part it has for the whole. It costs a descriptor, and `fd` says when it goes. Only when
    /// every place is taken does the one that waited longest give up its own (`freeSend`).
    fn write(c: *Clipboard, s: *Send, now: u64) bool {
        while (s.done < s.blob.bytes.len) {
            const n = sys.write(s.fd, s.blob.bytes[s.done..]) catch |err| switch (err) {
                error.Interrupted => continue,
                error.WouldBlock => return true,
                else => break,
            };
            s.done += n;
            s.moved = now;
        }
        c.stop(s);
        return false;
    }

    fn stop(c: *Clipboard, s: *Send) void {
        // Taken out by hand: the app that sent us this end may still have it open, and then
        // closing ours alone leaves it in the set. (Fails when it was never put in, which is fine.)
        _ = linux.epoll_ctl(c.fd, linux.EPOLL.CTL_DEL, s.fd, null);
        sys.close(s.fd);
        s.blob.drop(c.gpa);
        s.* = .{};
    }

    /// Carries on with what other apps are reading. Call it on every update; it does nothing while
    /// nothing is being read.
    pub fn step(c: *Clipboard, now: u64) void {
        for (&c.sends) |*s| if (s.fd >= 0) {
            _ = c.write(s, now);
        };
    }

    /// How many are still reading what we copied.
    pub fn sending(c: *const Clipboard) usize {
        var n: usize = 0;
        for (&c.sends) |*s| n += @intFromBool(s.fd >= 0);
        return n;
    }

    fn ownThere(c: *const Clipboard) bool {
        return c.own.source != 0 and c.own_there;
    }

    // ── pasting ──────────────────────────────────────────────────────────────────────────────

    /// Whether what is on the clipboard comes as `kind`. A window sees another app's clipboard only
    /// while it has the keyboard.
    pub fn has(c: *Clipboard, kind: Kind) bool {
        const i = @backingInt(kind);
        if (c.ownThere()) return c.own.data[i] != null;
        const o = c.offer(c.selection) orelse return false;
        return o.has[i] != absent;
    }

    /// What `paste` found.
    pub const Pasted = union(enum) {
        /// Nothing of that kind is there.
        none,
        /// Our own, at once. It belongs to the caller, who frees it with `gpa`.
        now: []u8,
        /// Another app's, on its way. It belongs to the caller, who ends it with `deinit`.
        reading: Reading,
    };

    /// What `paste` can fail with.
    pub const PasteError = Error || error{OutOfMemory};

    /// Asks for what is on the clipboard, as `kind`. Another app's comes through the `Reading`,
    /// which gives up past `most` bytes: a paste is whole or not at all.
    pub fn paste(c: *Clipboard, kind: Kind, most: usize) PasteError!Pasted {
        const i = @backingInt(kind);
        // Our own doesn't go through a pipe: we would be both ends of it.
        if (c.ownThere()) return if (c.own.data[i]) |b| .{ .now = try c.gpa.dupe(u8, b.bytes) } else .none;
        const o = c.offer(c.selection) orelse return .none;
        if (o.has[i] == absent) return .none;
        return .{ .reading = try c.ask(o, kind, most) };
    }

    /// Asks another app for `kind`, which `o` has.
    fn ask(c: *Clipboard, o: *const Offer, kind: Kind, most: usize) PasteError!Reading {
        const i = @backingInt(kind);
        var ends: [2]sys.fd_t = undefined;
        _ = try sys.check(linux.pipe2(&ends, .{ .CLOEXEC = true }));
        errdefer sys.close(ends[0]);
        // Only our end: the other app's is a pipe as it expects one, which waits.
        sys.setNonblocking(ends[0], true) catch |err| {
            sys.close(ends[1]);
            return err;
        };
        // The connection closes the writing end once it is sent, or if it can't be.
        try p.wl_data_offer.receive(c.conn, o.id, names[i][o.has[i]], @fromBackingInt(ends[1]));
        return .{ .gpa = c.gpa, .fd = ends[0], .most = most, .until = sys.monoNs() + patience_ns };
    }
};

/// Data on its way from another app, which writes it into `fd` and closes its end when done. The
/// app's loop waits on `fd` until `until`, and calls `step` each time it wakes. To drop a paste
/// that is no longer wanted, `deinit` it.
pub const Reading = struct {
    gpa: std.mem.Allocator,
    /// The reading end of the pipe, for `poll`; the Reading closes it.
    fd: sys.fd_t,
    /// What has arrived so far.
    got: std.ArrayList(u8) = .empty,
    /// The most bytes taken: past them `step` fails with `TooBig`.
    most: usize,
    /// When it is given up, monotonic ns, unless more arrives: then `step` fails with `TimedOut`.
    until: u64,

    /// What `step` can fail with. After any of them there is nothing to paste.
    pub const Error = sys.Error || error{ OutOfMemory, TooBig, TimedOut };

    /// Ends it, whole or not, wipes what arrived (it may be a password) and frees it.
    pub fn deinit(r: *Reading) void {
        if (r.fd >= 0) sys.close(r.fd);
        r.fd = -1;
        std.crypto.secureZero(u8, r.got.items);
        r.got.deinit(r.gpa);
        r.got = .empty;
    }

    /// Takes what has arrived, without waiting. True once it is all in `got`.
    pub fn step(r: *Reading, now: u64) Error!bool {
        while (true) {
            try r.got.ensureUnusedCapacity(r.gpa, 4096);
            const n = sys.read(r.fd, r.got.unusedCapacitySlice()) catch |err| switch (err) {
                error.WouldBlock => return if (now >= r.until) error.TimedOut else false,
                error.Interrupted => continue,
                else => return err,
            };
            if (n == 0) return true;
            r.got.items.len += n;
            r.until = now +| patience_ns;
            if (r.got.items.len > r.most) return error.TooBig;
        }
    }
};

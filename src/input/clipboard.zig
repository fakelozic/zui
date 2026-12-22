//! The clipboard: Wayland's data device, for text and files. What the app copies stays here until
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
//! loop.wakeAt(clipboard.deadline());
//! ```
//!
//! **Cut files.** KDE marks a cut with a type of its own (`application/x-kde-cutselection`), GNOME
//! and most file managers with the first word of `x-special/gnome-copied-files`. `Content.cut`
//! writes both, and `Kind.kde_cut` reads KDE's.
//!
//! **Not here:** dragging things in and out of a window, which uses the same protocol objects (a
//! drag over the window is turned down), images, and the primary selection (middle-click paste).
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

/// How long the other app may do nothing before a transfer is given up, in either direction.
pub const patience_ns: u64 = 2 * std.time.ns_per_s;

/// The kinds of data known here.
pub const Kind = enum(u2) {
    /// "copy" or "cut" on the first line, then a file address on each: GNOME and most file
    /// managers.
    files,
    /// File addresses alone, one on each line: what KDE, browsers and chat apps take.
    uris,
    /// Text, in UTF-8.
    text,
    /// KDE's mark beside `uris`: "1" when the files were cut, "0" or absent when copied.
    kde_cut,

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
};
const kinds = names.len;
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

    fn all(c: Content) [kinds]?[]const u8 {
        return .{ c.files, c.uris, c.text, if (c.uris == null) null else if (c.cut) "1" else "0" };
    }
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
const Offer = struct { id: u32 = 0, has: [kinds]u8 = @splat(absent) };
/// What we offer.
const Own = struct { source: u32 = 0, data: [kinds]?*Blob = @splat(null) };

/// One app reading what we copied.
const Send = struct {
    fd: sys.fd_t = -1,
    blob: *Blob = undefined,
    /// How much of it is written.
    done: usize = 0,
    /// When it is given up if nothing more goes out.
    until: u64 = 0,
};
/// The most apps reading at once; one more gets nothing. A clipboard history, a paste and a
/// remote desktop make three.
const max_sends = 8;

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
        c.manager = try globals.bind(conn, p.wl_data_device_manager, 3) orelse 0;
        if (c.manager != 0 and seat != 0) c.device = try p.wl_data_device_manager.get_data_device(conn, c.manager, seat);
        return c;
    }

    /// Lets everything go. What we copied is gone unless a clipboard manager kept it (Plasma's
    /// does). `Reading`s are their owner's to end.
    pub fn deinit(c: *Clipboard) void {
        for (&c.sends) |*s| if (s.fd >= 0) c.stop(s);
        c.forgetOwn();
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
            .offer => |e| if (Kind.of(e.mime_type)) |k| {
                const i = @backingInt(k);
                for (names[i], 0..) |n, at| if (std.mem.eql(u8, n, e.mime_type) and at < o.has[i]) {
                    o.has[i] = @intCast(at);
                };
            },
            else => {},
        };
        if (c.own.source != 0 and m.id == c.own.source) switch (try m.decode(p.wl_data_source)) {
            .send => |e| c.give(@backingInt(e.fd), e.mime_type, sys.monoNs()),
            // Another app copied something.
            .cancelled => c.forgetOwn(),
            else => {},
        };
    }

    fn onDevice(c: *Clipboard, event: p.wl_data_device.Event) wl.Error!void {
        switch (event) {
            .data_offer => |e| {
                const free = for (&c.offers) |*o| {
                    if (o.id == 0) break o;
                } else &c.offers[0];
                if (free.id != 0) try c.drop(free.id);
                free.* = .{ .id = e.id };
            },
            .selection => |e| {
                if (c.selection != e.id) try c.drop(c.selection);
                c.selection = e.id;
            },
            // Something dragged over the window. Never accepted, so the compositor shows that it
            // can't be dropped here; its offer goes when it leaves.
            .enter => |e| c.dragged = e.id,
            .motion => {},
            .leave, .drop => {
                try c.drop(c.dragged);
                c.dragged = 0;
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
        if (c.own.source != 0) p.wl_data_source.destroy(c.conn, c.own.source) catch {};
        for (c.own.data) |d| if (d) |b| b.drop(c.gpa);
        c.own = .{};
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
        var new: Own = .{};
        errdefer {
            if (new.source != 0) p.wl_data_source.destroy(c.conn, new.source) catch {};
            for (new.data) |d| if (d) |b| b.drop(c.gpa);
        }
        for (content.all(), &new.data) |from, *to| if (from) |bytes| {
            to.* = try .make(c.gpa, bytes);
        };
        new.source = try p.wl_data_device_manager.create_data_source(c.conn, c.manager);
        for (new.data, names) |d, list| if (d != null) for (list) |n| try p.wl_data_source.offer(c.conn, new.source, n);
        try p.wl_data_device.set_selection(c.conn, c.device, new.source, serial);
        c.forgetOwn();
        c.own = new;
    }

    /// Empties the clipboard, if what is on it is still ours (cut files once they are pasted).
    pub fn clear(c: *Clipboard, serial: u32) wl.Error!void {
        if (c.own.source == 0) return;
        try p.wl_data_device.set_selection(c.conn, c.device, 0, serial);
        c.forgetOwn();
    }

    /// An app asks for what we copied. Most of the time the pipe takes it all at once.
    fn give(c: *Clipboard, fd: sys.fd_t, mime: []const u8, now: u64) void {
        const blob = (if (Kind.of(mime)) |k| c.own.data[@backingInt(k)] else null) orelse return sys.close(fd);
        // Before anything is written: an app gets all of it or nothing, never the first part.
        const s = for (&c.sends) |*s| {
            if (s.fd < 0) break s;
        } else return sys.close(fd);
        sys.setNonblocking(fd, true) catch return sys.close(fd);
        blob.users += 1;
        s.* = .{ .fd = fd, .blob = blob, .until = now +| patience_ns };
        if (!c.write(s, now)) return;
        var event: linux.epoll_event = .{ .events = linux.EPOLL.OUT, .data = .{ .fd = fd } };
        _ = sys.check(linux.epoll_ctl(c.fd, linux.EPOLL.CTL_ADD, fd, &event)) catch c.stop(s);
    }

    /// Writes what the other app has room for. False once it is over: all written, or the app
    /// gone or idle too long.
    fn write(c: *Clipboard, s: *Send, now: u64) bool {
        while (s.done < s.blob.bytes.len) {
            const n = sys.write(s.fd, s.blob.bytes[s.done..]) catch |err| switch (err) {
                error.Interrupted => continue,
                error.WouldBlock => if (now < s.until) return true else break,
                else => break,
            };
            s.done += n;
            s.until = now +| patience_ns;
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

    /// When `step` must be called at the latest (to give up on an app that stopped reading), or
    /// null: for the loop's `wakeAt`.
    pub fn deadline(c: *const Clipboard) ?u64 {
        var first: ?u64 = null;
        for (&c.sends) |s| if (s.fd >= 0) {
            first = @min(first orelse s.until, s.until);
        };
        return first;
    }

    // ── pasting ──────────────────────────────────────────────────────────────────────────────

    /// Whether what is on the clipboard comes as `kind`. A window sees another app's clipboard only
    /// while it has the keyboard.
    pub fn has(c: *Clipboard, kind: Kind) bool {
        const i = @backingInt(kind);
        if (c.own.source != 0) return c.own.data[i] != null;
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
        if (c.own.source != 0) return if (c.own.data[i]) |b| .{ .now = try c.gpa.dupe(u8, b.bytes) } else .none;
        const o = c.offer(c.selection) orelse return .none;
        if (o.has[i] == absent) return .none;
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
        return .{ .reading = .{ .gpa = c.gpa, .fd = ends[0], .most = most, .until = sys.monoNs() + patience_ns } };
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

    /// Ends it, whole or not, and frees what arrived.
    pub fn deinit(r: *Reading) void {
        if (r.fd >= 0) sys.close(r.fd);
        r.fd = -1;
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

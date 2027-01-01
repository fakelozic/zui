//! The words picked last, in any app: what Linux desktops paste with the middle button (the primary selection). Picking is
//! enough, nobody copies anything, and the clipboard stays as it is.
//!
//! `Clipboard.picked` is one, and `Clipboard` gives it its messages. Text fields use it by themselves (`zui.run`). An app that
//! draws its own text calls `put` when a selecting drag ends, and `paste` when the middle button goes down.
//!
//! It is text alone. A desktop that has this switched off may not offer it at all (KDE): then `put` does nothing and nothing is
//! ever there. GNOME says it in a setting, `dbus.look.Look.middle_paste`, which is for the app to follow.

const std = @import("std");
const wl = @import("wl");
const pipes = @import("pipes.zig");

const p = wl.protocol;
const sys = @import("os").sys;

/// The types text goes by, the best first.
pub const text_types = [_][]const u8{ "text/plain;charset=utf-8", "UTF8_STRING", "text/plain", "TEXT", "STRING" };
const no_text = text_types.len;

/// What is picked in some app, and the best type it comes as.
const Offer = struct { id: u32 = 0, as: usize = no_text };

/// The picked words of one seat.
pub const Picked = struct {
    manager: u32 = 0,
    device: u32 = 0,
    /// What is picked now.
    there: Offer = .{},
    /// An offer the compositor hasn't said the use of yet.
    coming: Offer = .{},
    /// Ours, while nobody else picked something.
    source: u32 = 0,
    words: ?*pipes.Blob = null,

    /// What `put` and `paste` can fail with.
    pub const Error = wl.Error || sys.Error || error{OutOfMemory};

    /// The picked words of `seat`. Where the compositor has none of this, nothing is ever there.
    pub fn init(conn: *wl.Conn, globals: *const wl.Globals, seat: u32) wl.Error!Picked {
        var s: Picked = .{};
        s.manager = try globals.bind(conn, p.zwp_primary_selection_device_manager_v1, 1) orelse 0;
        if (s.manager != 0 and seat != 0) s.device = try p.zwp_primary_selection_device_manager_v1.get_device(conn, s.manager, seat);
        return s;
    }

    /// Lets everything go: what was picked here can't be pasted any more.
    pub fn deinit(s: *Picked, gpa: std.mem.Allocator, conn: *wl.Conn) void {
        s.forget(gpa, conn);
        for ([_]u32{ s.there.id, s.coming.id }) |id| if (id != 0) p.zwp_primary_selection_offer_v1.destroy(conn, id) catch {};
        if (s.device != 0) p.zwp_primary_selection_device_v1.destroy(conn, s.device) catch {};
        if (s.manager != 0) p.zwp_primary_selection_device_manager_v1.destroy(conn, s.manager) catch {};
        s.* = .{};
    }

    /// Takes its messages; true for one of them. What another app asks for goes out through `out`.
    pub fn handle(s: *Picked, gpa: std.mem.Allocator, conn: *wl.Conn, m: wl.Message, out: *pipes.Out) wl.Error!bool {
        if (s.device == 0 or m.id == 0) return false;
        if (m.id == s.device) {
            switch (try m.decode(p.zwp_primary_selection_device_v1)) {
                .data_offer => |e| {
                    if (s.coming.id != 0) try p.zwp_primary_selection_offer_v1.destroy(conn, s.coming.id);
                    s.coming = .{ .id = e.offer };
                },
                .selection => |e| {
                    if (e.id != 0 and e.id == s.there.id) return true;
                    if (s.there.id != 0) try p.zwp_primary_selection_offer_v1.destroy(conn, s.there.id);
                    s.there = .{};
                    if (e.id == 0 or e.id != s.coming.id) return true;
                    s.there = s.coming;
                    s.coming = .{};
                },
            }
        } else if (m.id == s.coming.id) {
            const mime = (try m.decode(p.zwp_primary_selection_offer_v1)).offer.mime_type;
            for (text_types[0..s.coming.as], 0..) |t, i| if (std.mem.eql(u8, t, mime)) {
                s.coming.as = i;
            };
        } else if (s.source != 0 and m.id == s.source) {
            switch (try m.decode(p.zwp_primary_selection_source_v1)) {
                .send => |e| {
                    const fd: sys.fd_t = @backingInt(e.fd);
                    const text = for (text_types) |t| {
                        if (std.mem.eql(u8, t, e.mime_type)) break true;
                    } else false;
                    if (text) out.give(s.words.?, fd, sys.monoNs()) else sys.close(fd);
                },
                // Something was picked in another app.
                .cancelled => s.forget(gpa, conn),
            }
        } else return false;
        return true;
    }

    fn forget(s: *Picked, gpa: std.mem.Allocator, conn: *wl.Conn) void {
        if (s.source != 0) p.zwp_primary_selection_source_v1.destroy(conn, s.source) catch {};
        if (s.words) |w| w.drop(gpa);
        s.source = 0;
        s.words = null;
    }

    /// These words were picked here: call it once, when the picking is over, and never for a password. They are copied, and stay
    /// until something is picked anywhere, also when they are no longer marked. `serial` is the press it began with
    /// (`Seat.lastSerial`).
    pub fn put(s: *Picked, gpa: std.mem.Allocator, conn: *wl.Conn, words: []const u8, serial: u32) Error!void {
        if (s.device == 0 or words.len == 0) return;
        const blob = try pipes.Blob.make(gpa, words);
        errdefer blob.drop(gpa);
        const source = try p.zwp_primary_selection_device_manager_v1.create_source(conn, s.manager);
        errdefer p.zwp_primary_selection_source_v1.destroy(conn, source) catch {};
        for (text_types) |t| try p.zwp_primary_selection_source_v1.offer(conn, source, t);
        try p.zwp_primary_selection_device_v1.set_selection(conn, s.device, source, serial);
        s.forget(gpa, conn);
        s.source = source;
        s.words = blob;
    }

    /// Whether there are words to paste. A window hears of them only while it has the keyboard.
    pub fn has(s: *const Picked) bool {
        return s.there.as != no_text;
    }

    /// Asks for the words, ours too. They come through the `Reading`, which the caller ends with `deinit`; past `most` bytes it
    /// gives up. Null: there are none.
    pub fn paste(s: *const Picked, gpa: std.mem.Allocator, conn: *wl.Conn, most: usize) Error!?pipes.Reading {
        if (!s.has()) return null;
        const ends = try pipes.open();
        errdefer sys.close(ends[0]);
        // The connection closes the writing end once it is sent, or if it can't be.
        try p.zwp_primary_selection_offer_v1.receive(conn, s.there.id, text_types[s.there.as], @fromBackingInt(ends[1]));
        return .init(gpa, ends[0], most);
    }
};

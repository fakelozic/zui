//! An app's line to the painter. Nothing here waits: poll `Link.fd` with everything else, and ask `next` what came.
//!
//! The painter may not be there, may take a while to start, and may go away at any time. An app paints on the processor
//! until `next` says `ready`, for every frame that is `refused`, and again after `gone`. So a window never waits for the
//! painter, and never goes blank with it.
//!
//! The app itself never opens the card, nor loads its driver.

const std = @import("std");
const os = @import("os");
const draw = @import("draw");
const talk = @import("talk.zig");
const card_mod = @import("card.zig");
const maker_mod = @import("maker.zig");
const sys = os.sys;
const linux = sys.linux;
const Answer = talk.Answer;

/// One app's conversation with the painter, for all of its windows.
pub const Link = struct {
    /// Poll it for `POLL.IN`.
    fd: sys.fd_t,
    desk: ?talk.Desk = null,
    /// An ask is on its way, and the desk is the painter's until its answer comes.
    waiting: bool = false,
    over: bool = false,
    serial: u32 = 0,
    /// The card's number, to compare with the compositor's `main_device`.
    device: u64 = 0,
    layout_list: [card_mod.max_layouts]u64 = undefined,
    layout_count: usize = 0,

    /// What the painter said.
    pub const Event = union(enum) {
        /// `window` and `frame` work from now on.
        ready,
        /// A window's pictures, to be made into `wl_buffer`s.
        buffers: Buffers,
        /// The painter has given a frame to the card.
        done: Done,
        /// It won't do that one. Call `Maker.forget`, and paint the frame on the processor.
        refused: struct { window: u32, serial: u32, why: ?Answer.Reason },
        /// It is gone, and the pictures with it. `close` this, and paint on the processor.
        gone: ?Answer.Reason,
    };

    /// A window's pictures. Close the files once the compositor has been told.
    pub const Buffers = struct {
        window: u32,
        count: usize,
        each: [talk.max_buffers]card_mod.Handed,

        /// Closes every file.
        pub fn close(b: *const Buffers) void {
            for (b.each[0..b.count]) |h| sys.close(h.file);
        }
    };

    /// A frame the card is painting.
    pub const Done = struct {
        window: u32,
        serial: u32,
        /// Turns readable when the picture is finished. Show it then, or tell the compositor to wait. The caller's to close.
        fence: sys.fd_t,
    };

    /// Connects to the painter that listens at `path`. An error means there is none, or it is swamped.
    pub fn connect(path: []const u8) (sys.Error || error{NameTooLong})!Link {
        const to = try sys.unixAddress(path);
        const fd: sys.fd_t = @intCast(try sys.check(linux.socket(linux.AF.UNIX, linux.SOCK.SEQPACKET | linux.SOCK.CLOEXEC | linux.SOCK.NONBLOCK, 0)));
        errdefer sys.close(fd);
        _ = try sys.check(linux.connect(fd, @ptrCast(&to), @sizeOf(linux.sockaddr.un)));
        return .through(fd);
    }

    /// Talks over a socket that is connected already: for an app locked in so tight that it can't connect itself.
    pub fn through(fd: sys.fd_t) Link {
        var l: Link = .{ .fd = fd };
        l.say(.{ .kind = @backingInt(talk.Ask.Kind.hello), .version = talk.version });
        return l;
    }

    /// Hangs up.
    pub fn close(l: *Link) void {
        if (l.desk) |*d| d.close();
        sys.close(l.fd);
        l.* = undefined;
    }

    /// The layouts the painter's pictures can have. Set a bit for each one that the compositor can show.
    pub fn layouts(l: *const Link) []const u64 {
        return l.layout_list[0..l.layout_count];
    }

    /// Whether something can be asked now. One thing at a time: wait for the answer.
    pub fn free(l: *const Link) bool {
        return l.desk != null and !l.waiting and !l.over;
    }

    /// Asks for `count` pictures of `width` × `height` device pixels for a window, instead of those it had. `buffers`
    /// answers. False when not `free`.
    pub fn window(l: *Link, index: u32, width: u32, height: u32, count: u32, which_layouts: u64) bool {
        if (!l.free()) return false;
        l.say(.{ .kind = @backingInt(talk.Ask.Kind.window), .window = index, .width = width, .height = height, .buffer = count, .layouts = which_layouts });
        return true;
    }

    /// Where `Maker.make` writes the next frame, or null when not `free`. Good until something is asked.
    pub fn room(l: *const Link) ?maker_mod.Room {
        if (!l.free()) return null;
        const d = l.desk.?;
        // The painter reads it only after it was asked to.
        return .{ .shapes = @volatileCast(d.shapes()), .marks = @volatileCast(d.marks()), .bytes = @volatileCast(d.pixels()) };
    }

    /// Hands over what `m` made last, in this link's `room`, to be painted into `area` of one of the window's pictures.
    /// `done` answers, with this frame's `serial`. False when not `free`.
    pub fn frame(l: *Link, index: u32, buffer: u32, m: *const maker_mod.Maker, area: draw.DeviceRect) bool {
        if (!l.free()) return false;
        std.debug.assert(m.shapes.items.ptr == @volatileCast(l.desk.?.shapes().ptr));
        l.say(.{
            .kind = @backingInt(talk.Ask.Kind.frame),
            .window = index,
            .buffer = buffer,
            .shapes = @intCast(m.shapes.items.len),
            .marks = @intCast(m.marks.items.len),
            .bytes = @intCast(m.bytes.items.len),
            .afresh = @intFromBool(m.afresh),
            .pages = m.pages.emptied,
            .area = .{ area.x0, area.y0, area.x1, area.y1 },
            .base = m.base,
        });
        return true;
    }

    fn say(l: *Link, what: talk.Ask) void {
        var a = what;
        l.serial +%= 1;
        a.serial = l.serial;
        l.waiting = true;
        // There is always room for one, so any error means the painter is gone. `next` says so.
        talk.ask(l.fd, &a) catch {
            l.over = true;
        };
    }

    /// What came, or null when nothing did. Call it until it says null, or `gone`.
    pub fn next(l: *Link) ?Event {
        var a: Answer = undefined;
        var files: [talk.max_files]sys.fd_t = undefined;
        const count = talk.nextAnswer(l.fd, &a, &files) catch |err| switch (err) {
            error.WouldBlock => return if (l.over) .{ .gone = null } else null,
            error.Closed, error.Nonsense => return l.end(null),
        };
        l.waiting = false;
        return l.heard(&a, files[0..count]) orelse {
            for (files[0..count]) |f| sys.close(f);
            return l.end(null);
        };
    }

    fn end(l: *Link, why: ?Answer.Reason) Event {
        l.over = true;
        return .{ .gone = why };
    }

    /// Null: it makes no sense, and the files are still open.
    fn heard(l: *Link, a: *const Answer, files: []const sys.fd_t) ?Event {
        const kind = std.enums.fromInt(Answer.Kind, a.kind) orelse return null;
        const files_due: usize = switch (kind) {
            .welcome, .done => 1,
            .buffers => a.count,
            .refused, .goodbye => 0,
        };
        if (files.len != files_due) return null;
        switch (kind) {
            .welcome => {
                if (l.desk != null or a.version != talk.version or a.layout_count > a.layouts.len) return null;
                l.desk = talk.Desk.open(files[0]) catch return null;
                sys.close(files[0]);
                l.device = a.device;
                l.layout_list = a.layouts;
                l.layout_count = a.layout_count;
                return .ready;
            },
            .buffers => {
                var b: Buffers = .{ .window = a.window, .count = files.len, .each = undefined };
                for (files, 0..) |f, i| b.each[i] = .{ .file = f, .offset = a.offset[i], .stride = a.stride[i], .layout = a.layout[i] };
                return .{ .buffers = b };
            },
            .done => return .{ .done = .{ .window = a.window, .serial = a.serial, .fence = files[0] } },
            .refused => return .{ .refused = .{ .window = a.window, .serial = a.serial, .why = std.enums.fromInt(Answer.Reason, a.count) } },
            .goodbye => return l.end(std.enums.fromInt(Answer.Reason, a.count)),
        }
    }
};

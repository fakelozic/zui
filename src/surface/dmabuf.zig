//! Pictures that lie in the graphics card's memory: which of them the compositor takes, and how one becomes a `wl_buffer`
//! (`linux-dmabuf`, version 4 or newer). Nobody copies such a picture: the program that painted it hands over a file, and the
//! compositor shows what is in it.
//!
//! Nothing here opens the card. Where the file comes from is somebody else's business (`gpu.Link`), and a window that
//! never asks has none of this: `Display` doesn't even bind the global.

const std = @import("std");
const os = @import("os");
const wl = @import("wl");
const draw = @import("draw");
const Display = @import("display.zig").Display;

const p = wl.protocol;
const sys = os.sys;
const linux = sys.linux;

/// What asking can fail with.
pub const Error = wl.Error;

/// The format's code, as the card's drivers and the compositor have it.
fn codeOf(format: draw.Format) u32 {
    return switch (format) {
        .xrgb8888 => 0x34325258, // "XR24"
        .argb8888 => 0x34325241, // "AR24"
    };
}

/// What the compositor takes. Ask with `ask`, and give `handle` every message until `known`.
pub const Takes = struct {
    /// The `zwp_linux_dmabuf_v1`.
    global: u32 = 0,
    feedback: u32 = 0,
    /// Everything has been said.
    known: bool = false,
    /// The card the compositor draws with (a `dev_t`).
    device: u64 = 0,
    /// Of the compositor's table, what is in one of our two formats, in its order.
    table: [most]Entry = undefined,
    table_len: usize = 0,
    target: u64 = 0,

    const Entry = struct {
        index: u16,
        format: draw.Format,
        layout: u64,
        /// Named by the group that is being told, and by one for the compositor's own card.
        told: bool = false,
        taken: bool = false,
    };
    /// Drivers name some ten layouts a format, the longest lists have about a hundred.
    const most = 384;

    /// Asks the compositor. Null: it takes no such pictures, or is too old to say which.
    pub fn ask(d: *Display) Error!?Takes {
        // From version 6 on it says for each group what it is good for, and no longer which card is its own.
        const global = try d.bindRange(p.zwp_linux_dmabuf_v1, 4, 5) orelse return null;
        errdefer p.zwp_linux_dmabuf_v1.destroy(&d.conn, global) catch {};
        return .{ .global = global, .feedback = try p.zwp_linux_dmabuf_v1.get_default_feedback(&d.conn, global) };
    }

    /// Ends it. Pictures made with it stay.
    pub fn deinit(t: *Takes, c: *wl.Conn) void {
        if (t.feedback != 0) p.zwp_linux_dmabuf_feedback_v1.destroy(c, t.feedback) catch {};
        if (t.global != 0) p.zwp_linux_dmabuf_v1.destroy(c, t.global) catch {};
        t.* = undefined;
    }

    /// Takes the compositor's answer, and ignores anything else.
    pub fn handle(t: *Takes, c: *wl.Conn, m: wl.Message) Error!void {
        if (t.feedback == 0 or m.id != t.feedback) return;
        switch (try m.decode(p.zwp_linux_dmabuf_feedback_v1)) {
            .format_table => |e| {
                const file: sys.fd_t = @backingInt(e.fd);
                defer sys.close(file);
                t.read(file, e.size);
            },
            .main_device => |e| t.device = number(e.device.bytes),
            .tranche_target_device => |e| t.target = number(e.device.bytes),
            .tranche_formats => |e| {
                var at: usize = 0;
                while (at + 2 <= e.indices.bytes.len) : (at += 2) {
                    const index = std.mem.readInt(u16, e.indices.bytes[at..][0..2], .native);
                    for (t.table[0..t.table_len]) |*entry| if (entry.index == index) {
                        entry.told = true;
                    };
                }
            },
            .tranche_flags => {},
            .tranche_done => {
                for (t.table[0..t.table_len]) |*entry| {
                    entry.taken = entry.taken or (entry.told and t.target == t.device);
                    entry.told = false;
                }
            },
            .done => {
                t.known = true;
                // Should it change its mind (another card, say), what it took it still takes, or the picture is refused and
                // the processor paints.
                try p.zwp_linux_dmabuf_feedback_v1.destroy(c, t.feedback);
                t.feedback = 0;
            },
        }
    }

    fn number(bytes: []const u8) u64 {
        return if (bytes.len == 8) std.mem.readInt(u64, bytes[0..8], .native) else 0;
    }

    /// The table: 16 bytes an entry, a format, four bytes of nothing and a layout. Read, not mapped: a file shorter than it was said
    /// to be would end the program.
    fn read(t: *Takes, file: sys.fd_t, size: u32) void {
        t.table_len = 0;
        var bytes: [4096]u8 = undefined;
        var at: usize = 0;
        while (at < size) {
            const got = sys.check(linux.pread(file, &bytes, @min(bytes.len, size - at), @intCast(at))) catch return;
            if (got < 16) return;
            var i: usize = 0;
            while (i + 16 <= got) : (i += 16) {
                const code = std.mem.readInt(u32, bytes[i..][0..4], .native);
                const index = (at + i) / 16;
                if (t.table_len == most or index > std.math.maxInt(u16)) return;
                const format: draw.Format = for ([_]draw.Format{ .argb8888, .xrgb8888 }) |f| {
                    if (codeOf(f) == code) break f;
                } else continue;
                t.table[t.table_len] = .{ .index = @intCast(index), .format = format, .layout = std.mem.readInt(u64, bytes[i + 8 ..][0..8], .native) };
                t.table_len += 1;
            }
            at += i;
        }
    }

    /// Which of `layouts` the compositor takes in `format`, a bit each. Only the first 64 are looked at.
    pub fn mask(t: *const Takes, format: draw.Format, layouts: []const u64) u64 {
        var out: u64 = 0;
        for (layouts[0..@min(layouts.len, 64)], 0..) |layout, i| for (t.table[0..t.table_len]) |*entry| {
            if (entry.taken and entry.format == format and entry.layout == layout) out |= @as(u64, 1) << @intCast(i);
        };
        return out;
    }

    /// Whether the compositor draws with the card that has the number `device`. One card has two of them, one for those who show
    /// pictures and one for those who only paint.
    pub fn sameCard(t: *const Takes, device: u64) bool {
        if (t.device == device) return true;
        var bufs: [2][256]u8 = undefined;
        const mine = folderOf(t.device, &bufs[0]) orelse return false;
        return std.mem.eql(u8, mine, folderOf(device, &bufs[1]) orelse return false);
    }

    /// Where the kernel keeps the card whose door has this number.
    fn folderOf(device: u64, buf: *[256]u8) ?[]const u8 {
        const major = (device >> 8 & 0xfff) | (device >> 32 & ~@as(u64, 0xfff));
        const minor = (device & 0xff) | (device >> 12 & ~@as(u64, 0xff));
        var path: [96]u8 = undefined;
        const link = std.fmt.bufPrintSentinel(&path, "/sys/dev/char/{d}:{d}/device", .{ major, minor }, 0) catch return null;
        const len = sys.check(linux.readlink(link, buf, buf.len)) catch return null;
        return buf[0..len];
    }
};

/// Where a picture lies.
pub const Place = struct {
    file: sys.fd_t,
    /// Where in the file it begins, and how many bytes a row has.
    offset: u32,
    stride: u32,
    /// How its pixels are arranged (a DRM modifier).
    layout: u64,
    width: u32,
    height: u32,
    format: draw.Format,
};

/// A picture on its way to being a `wl_buffer`. The compositor may refuse one, and says so: nothing breaks by it.
pub const Making = struct {
    id: u32,

    /// What became of it.
    pub const Made = union(enum) {
        /// The `wl_buffer`.
        buffer: u32,
        refused,
    };

    /// Asks for one. The file is closed in any case.
    pub fn start(c: *wl.Conn, t: *const Takes, at: Place) Error!Making {
        const id = p.zwp_linux_dmabuf_v1.create_params(c, t.global) catch |err| {
            sys.close(at.file);
            return err;
        };
        errdefer p.zwp_linux_buffer_params_v1.destroy(c, id) catch {};
        try p.zwp_linux_buffer_params_v1.add(c, id, @fromBackingInt(at.file), 0, at.offset, at.stride, @intCast(at.layout >> 32), @truncate(at.layout));
        try p.zwp_linux_buffer_params_v1.create(c, id, @intCast(at.width), @intCast(at.height), codeOf(at.format), 0);
        return .{ .id = id };
    }

    /// The compositor's answer, or null when `m` isn't that. After it this one is gone.
    pub fn handle(k: Making, c: *wl.Conn, m: wl.Message) Error!?Made {
        if (m.id != k.id) return null;
        const event = try m.decode(p.zwp_linux_buffer_params_v1);
        try p.zwp_linux_buffer_params_v1.destroy(c, k.id);
        return switch (event) {
            .created => |e| .{ .buffer = e.buffer },
            .failed => .refused,
        };
    }

    /// Gives up on it. If the compositor made it after all, it goes with the connection.
    pub fn drop(k: Making, c: *wl.Conn) void {
        p.zwp_linux_buffer_params_v1.destroy(c, k.id) catch {};
    }
};

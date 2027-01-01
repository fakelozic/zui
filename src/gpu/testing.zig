//! For tests that have no card: `Paper` takes its place, and `listen` opens a door for a painter as systemd would.

const std = @import("std");
const os = @import("os");
const draw = @import("draw");
const gpu = @import("root.zig");
const sys = os.sys;
const linux = sys.linux;
const Shape = gpu.Shape;
const Limits = gpu.Limits;

/// Stands in for the card, and looks at everything the painter hands it. Its pictures are plain memory that a test can read: what
/// lies under everything, and each box that hides what is under it, as a rectangle.
pub const Paper = struct {
    device: u64 = 0xe280,
    /// What there is, to find what isn't given back.
    sheets: usize = 0,
    guests: usize = 0,
    pages: usize = 0,
    frames: usize = 0,
    marks: usize = 0,
    last: ?Shape = null,
    /// Fences stay shut until `finish`.
    slow: bool = false,
    pending: ?sys.fd_t = null,
    lost: bool = false,
    /// How long a mark takes.
    mark_ns: u64 = 0,
    /// Pixels it has room for.
    room: u64 = std.math.maxInt(u64),
    /// No room for another app.
    full: bool = false,

    /// The layouts it has.
    pub const list = [_]u64{ 11, 22, 33 };

    /// One picture.
    pub const Sheet = struct {
        handed: gpu.Handed,
        width: u32,
        height: u32,
        memory: []align(std.heap.page_size_min) u8,

        /// The painter's own copy of the file goes.
        pub fn closeFile(s: *Sheet) void {
            if (s.handed.file >= 0) sys.close(s.handed.file);
            s.handed.file = -1;
        }
    };
    /// One app.
    pub const Guest = struct { number: usize, pages: u32 = 0 };

    /// As `Card.layouts`.
    pub fn layouts(_: *const Paper) []const u64 {
        return &list;
    }

    /// As `Card.makeSheet`.
    pub fn makeSheet(p: *Paper, width: u32, height: u32, mask: u64) gpu.card.Error!Sheet {
        if (mask & 0b111 == 0 or @as(u64, width) * height > p.room) return error.NoMemory;
        const size = @as(usize, width) * height * 4;
        const file = sys.sharedMemory("paper", size) catch return error.NoMemory;
        const memory = sys.mapShared(file, size) catch {
            sys.close(file);
            return error.NoMemory;
        };
        p.sheets += 1;
        return .{ .width = width, .height = height, .memory = memory, .handed = .{ .file = file, .offset = 0, .stride = width * 4, .layout = list[@min(@ctz(mask), 2)] } };
    }

    /// As `Card.dropSheet`.
    pub fn dropSheet(p: *Paper, s: *Sheet) void {
        s.closeFile();
        sys.unmap(s.memory);
        p.sheets -= 1;
    }

    /// As `Card.makeGuest`.
    pub fn makeGuest(p: *Paper) gpu.card.Error!Guest {
        if (p.full) return error.NoMemory;
        p.guests += 1;
        return .{ .number = p.guests };
    }

    /// As `Card.dropGuest`.
    pub fn dropGuest(p: *Paper, _: *Guest) void {
        p.guests -= 1;
    }

    /// As `Card.grow`.
    pub fn grow(p: *Paper, g: *Guest, pages: u32) gpu.card.Error!void {
        std.debug.assert(pages > g.pages and pages <= Limits.pages);
        p.pages += pages - g.pages;
        g.pages = pages;
    }

    /// As `Card.dropPictures`.
    pub fn dropPictures(p: *Paper, g: *Guest) void {
        p.pages -= g.pages;
        g.pages = 0;
    }

    /// As `Card.putMark`.
    pub fn putMark(p: *Paper, g: *Guest, at: gpu.Gate.Place, pixels: []const u8) gpu.card.Error!void {
        std.debug.assert(pixels.len == @as(usize, at.width) * at.height * @as(usize, if (at.picture) 4 else 1));
        std.debug.assert(@as(usize, at.x) + at.width <= Limits.atlas and @as(usize, at.y) + at.height <= Limits.atlas);
        std.debug.assert(at.page < @as(u32, if (at.picture) g.pages else 1));
        p.marks += 1;
        if (p.mark_ns > 0) sys.sleepNs(p.mark_ns);
    }

    /// As `Card.paint`.
    pub fn paint(p: *Paper, s: *const Sheet, _: *const Guest, shapes: []const Shape, area: draw.DeviceRect, base: gpu.shape.Base) gpu.card.Error!sys.fd_t {
        if (p.lost) return error.Lost;
        const inside = area.meet(.whole(s.width, s.height));
        std.debug.assert(inside.isEmpty() or (inside.x0 >= 0 and inside.y0 >= 0 and inside.x1 <= s.width and inside.y1 <= s.height));
        for (shapes) |*one| std.debug.assert(gpu.gate.sound(one, s.width, s.height));
        const pixels: []u32 = @ptrCast(s.memory);
        fill(pixels, s.width, inside, base.color);
        for (shapes) |*one| if (one.kind == @backingInt(gpu.Kind.box) and one.fill[3] == 255) {
            const r: draw.Rect = .{ .x = one.rect[0], .y = one.rect[1], .w = one.rect[2], .h = one.rect[3] };
            fill(pixels, s.width, r.snap(.one).meet(inside).meet(.{ .x0 = one.clip[0], .y0 = one.clip[1], .x1 = one.clip[2], .y1 = one.clip[3] }), one.fill);
        };
        p.frames += 1;
        p.last = if (shapes.len > 0) shapes[shapes.len - 1] else null;
        const fence = sys.eventFd() catch return error.NoMemory;
        if (p.slow) p.pending = fence else sys.wake(fence);
        return fence;
    }

    /// Ends what a `slow` frame waits for.
    pub fn finish(p: *Paper) void {
        sys.wake(p.pending.?);
        p.pending = null;
    }

    fn fill(pixels: []u32, width: u32, r: draw.DeviceRect, color: [4]u8) void {
        if (r.isEmpty()) return;
        const value = @as(u32, color[3]) << 24 | @as(u32, color[0]) << 16 | @as(u32, color[1]) << 8 | color[2];
        for (@intCast(r.y0)..@intCast(r.y1)) |y| @memset(pixels[y * width ..][@intCast(r.x0)..@intCast(r.x1)], value);
    }
};

/// A door at `path` that apps can connect to, before anyone is there to let them in.
pub fn listen(path: []const u8) !sys.fd_t {
    const at = try sys.unixAddress(path);
    const fd: sys.fd_t = @intCast(try sys.check(linux.socket(linux.AF.UNIX, linux.SOCK.SEQPACKET | linux.SOCK.CLOEXEC, 0)));
    errdefer sys.close(fd);
    _ = try sys.check(linux.bind(fd, @ptrCast(&at), @sizeOf(linux.sockaddr.un)));
    _ = try sys.check(linux.listen(fd, 128));
    return fd;
}

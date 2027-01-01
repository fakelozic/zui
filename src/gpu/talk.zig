//! What an app and the painter say to each other: two kinds of message, of one size each, over a socket that keeps
//! messages whole (`SOCK_SEQPACKET`). The kernel copies them, so neither side can change one it has sent.
//!
//! Shapes, marks and their pixels are too many for that. They lie in memory both can see (`Desk`), which the painter
//! makes itself and seals, so an app can't cut it short under the painter's hands.
//!
//! Files only ever go from the painter to the app. An app that sends one has it dropped by the kernel: closing a file
//! made by somebody else can take as long as they like.

const std = @import("std");
const os = @import("os");
const shape_mod = @import("shape.zig");
const card_mod = @import("card.zig");
const sys = os.sys;
const linux = sys.linux;
const Limits = shape_mod.Limits;

/// Counts up when an older app or painter wouldn't understand.
pub const version = 2;

/// The most windows an app may have, and the most pictures to a window.
pub const max_windows = 16;
/// Two to swap and one the compositor hasn't let go of.
pub const max_buffers = 3;

/// From the app.
pub const Ask = extern struct {
    /// An `Ask.Kind`, as a plain number.
    kind: u32,
    /// Which window: 0 to `max_windows` - 1, as the app likes.
    window: u32 = 0,
    /// Comes back in the answer.
    serial: u32 = 0,
    /// `window`: its size in device pixels. 0 × 0: it is gone.
    width: u32 = 0,
    height: u32 = 0,
    /// `window`: how many pictures it needs. `frame`: which one to paint.
    buffer: u32 = 0,
    /// `frame`: how much lies on the desk.
    shapes: u32 = 0,
    marks: u32 = 0,
    bytes: u32 = 0,
    /// `frame`: drop every mark first.
    afresh: u32 = 0,
    /// `frame`: what to paint: left, top, right, bottom. The rest of the picture stays.
    area: [4]i32 = @splat(0),
    /// `frame`: what lies under the shapes, and how their edges mix.
    base: shape_mod.Base = .{},
    /// `hello`: the app's `version`.
    version: u32 = 0,
    /// Would be padding, which goes out as whatever lay there.
    spare: u32 = 0,
    /// `window`: which of the painter's layouts the compositor can show, a bit each.
    layouts: u64 = 0,

    /// What an app can ask.
    pub const Kind = enum(u32) { hello = 1, window = 2, frame = 3 };

    comptime {
        std.debug.assert(@sizeOf(Ask) == 80);
    }
};

/// From the painter. Each ask gets one.
pub const Answer = extern struct {
    /// An `Answer.Kind`, as a plain number.
    kind: u32,
    window: u32 = 0,
    serial: u32 = 0,
    /// `buffers`: how many. `refused` and `goodbye`: a `Reason`.
    count: u32 = 0,
    /// `buffers`: where each picture lies in its file.
    offset: [max_buffers]u32 = @splat(0),
    stride: [max_buffers]u32 = @splat(0),
    /// `buffers`: the layout of each.
    layout: [max_buffers]u64 = @splat(0),
    /// `welcome`: the card's number, as in Wayland's `main_device`.
    device: u64 = 0,
    /// `welcome`: how many of `layouts` there are, and the painter's `version`.
    layout_count: u32 = 0,
    version: u32 = 0,
    /// `welcome`: what a picture's layout can be.
    layouts: [card_mod.max_layouts]u64 = @splat(0),

    /// What the painter answers, and the files that come with it.
    pub const Kind = enum(u32) {
        /// To `hello`, with the desk.
        welcome = 1,
        /// To `window`, with a file for each picture.
        buffers = 2,
        /// To `frame`, with a file that turns readable when the card is done.
        done = 3,
        /// This one can't be done; paint it on the processor. All else goes on.
        refused = 4,
        /// The painter hangs up.
        goodbye = 5,
    };

    /// Why something wasn't done.
    pub const Reason = enum(u32) {
        /// The card has no room, or the app has had its share.
        no_memory = 1,
        /// The frame would keep the card too long.
        too_much_work = 2,
        /// The app said something no working app says.
        nonsense = 3,
        /// Another version.
        other_version = 4,
        /// The card was reset, or the painter ends.
        ending = 5,
    };
};

/// The most files one answer brings.
pub const max_files = max_buffers;

/// How a conversation ends.
pub const Error = error{
    /// The other side is gone.
    Closed,
    /// Nothing there, or no room, at the moment.
    WouldBlock,
    /// A message that isn't one, or without the files it needs.
    Nonsense,
};

/// Sends an ask.
pub fn ask(fd: sys.fd_t, a: *const Ask) Error!void {
    return send(fd, std.mem.asBytes(a), &.{});
}

/// Sends an answer and lets the other side have `files` too. They stay open here.
pub fn answer(fd: sys.fd_t, a: *const Answer, files: []const sys.fd_t) Error!void {
    return send(fd, std.mem.asBytes(a), files);
}

const head = std.mem.alignForward(usize, @sizeOf(linux.cmsghdr), @sizeOf(usize));
const control_size = head + std.mem.alignForward(usize, max_files * @sizeOf(sys.fd_t), @sizeOf(usize));

/// Sends one message with files, whatever it says: for tests that play a hostile app.
pub fn send(fd: sys.fd_t, bytes: []const u8, files: []const sys.fd_t) Error!void {
    var control: [control_size]u8 align(@alignOf(linux.cmsghdr)) = @splat(0);
    const data = std.mem.sliceAsBytes(files);
    const header: linux.cmsghdr = .{ .len = head + data.len, .level = linux.SOL.SOCKET, .type = linux.SCM.RIGHTS };
    @memcpy(control[0..@sizeOf(linux.cmsghdr)], std.mem.asBytes(&header));
    @memcpy(control[head..][0..data.len], data);
    var iov = [_]std.posix.iovec_const{.{ .base = bytes.ptr, .len = bytes.len }};
    const msg: linux.msghdr_const = .{
        .name = null,
        .namelen = 0,
        .iov = &iov,
        .iovlen = 1,
        .control = if (files.len > 0) &control else null,
        .controllen = if (files.len > 0) head + std.mem.alignForward(usize, data.len, @sizeOf(usize)) else 0,
        .flags = 0,
    };
    while (true) {
        _ = sys.check(linux.sendmsg(fd, &msg, linux.MSG.NOSIGNAL | linux.MSG.DONTWAIT)) catch |err| switch (err) {
            error.Interrupted => continue,
            error.WouldBlock => return error.WouldBlock,
            else => return error.Closed,
        };
        return;
    }
}

/// Reads the next ask. Files that came with it are never taken: with no place to put them the kernel drops them.
pub fn nextAsk(fd: sys.fd_t) Error!Ask {
    // One byte more, to tell a message that is too long.
    var bytes: [@sizeOf(Ask) + 1]u8 align(@alignOf(Ask)) = undefined;
    const got = while (true) {
        break sys.check(linux.recvfrom(fd, &bytes, bytes.len, linux.MSG.DONTWAIT, null, null)) catch |err| switch (err) {
            error.Interrupted => continue,
            error.WouldBlock => return error.WouldBlock,
            else => return error.Closed,
        };
    };
    if (got == 0) return error.Closed;
    if (got != @sizeOf(Ask)) return error.Nonsense;
    return std.mem.bytesToValue(Ask, bytes[0..@sizeOf(Ask)]);
}

/// Reads the next answer and the files it brings into `files`, which are then the caller's to close. Says how many.
pub fn nextAnswer(fd: sys.fd_t, a: *Answer, files: *[max_files]sys.fd_t) Error!usize {
    var iov = [_]std.posix.iovec{.{ .base = std.mem.asBytes(a), .len = @sizeOf(Answer) }};
    var control: [control_size]u8 align(@alignOf(linux.cmsghdr)) = undefined;
    var msg: linux.msghdr = .{ .name = null, .namelen = 0, .iov = &iov, .iovlen = 1, .control = &control, .controllen = control.len, .flags = 0 };
    const got = while (true) {
        break sys.check(linux.recvmsg(fd, &msg, linux.MSG.DONTWAIT | linux.MSG.CMSG_CLOEXEC)) catch |err| switch (err) {
            error.Interrupted => continue,
            error.WouldBlock => return error.WouldBlock,
            else => return error.Closed,
        };
    };
    if (got == 0) return error.Closed;
    var count: usize = 0;
    var too_many = false;
    if (msg.controllen >= head) {
        const header = std.mem.bytesToValue(linux.cmsghdr, control[0..@sizeOf(linux.cmsghdr)]);
        if (header.level == linux.SOL.SOCKET and header.type == linux.SCM.RIGHTS) {
            // There is room for one more than an answer may bring, as the kernel counts in whole words.
            const all = std.mem.bytesAsSlice(sys.fd_t, control[head..@min(@max(header.len, head), msg.controllen)]);
            count = @min(all.len, max_files);
            for (files[0..count], all[0..count]) |*to, f| to.* = f;
            for (all[count..]) |f| {
                sys.close(f);
                too_many = true;
            }
        }
    }
    if (too_many or got != @sizeOf(Answer) or msg.flags & (linux.MSG.TRUNC | linux.MSG.CTRUNC) != 0) {
        for (files[0..count]) |f| sys.close(f);
        return error.Nonsense;
    }
    return count;
}

/// The memory an app writes its frame into. The painter reads each part of it once, into memory of its own, and looks
/// only at that.
pub const Desk = struct {
    memory: []align(std.heap.page_size_min) u8,

    const marks_at = Limits.shapes * @sizeOf(shape_mod.Shape);
    const bytes_at = marks_at + Limits.marks * @sizeOf(shape_mod.Mark);
    /// How large it is. Pages nobody wrote to take no memory.
    pub const size = std.mem.alignForward(usize, bytes_at + Limits.bytes, std.heap.page_size_min);

    /// Makes one, and the file to hand to the app: of this size for good, and never to be run.
    pub fn make() sys.Error!struct { Desk, sys.fd_t } {
        const no_exec_seal = 0x0008;
        const flags = linux.MFD.CLOEXEC | linux.MFD.ALLOW_SEALING;
        // Before Linux 6.3 there is no such flag.
        const fd: sys.fd_t = @intCast(sys.check(linux.memfd_create("zui-desk", flags | no_exec_seal)) catch
            try sys.check(linux.memfd_create("zui-desk", flags)));
        errdefer sys.close(fd);
        _ = try sys.check(linux.ftruncate(fd, size));
        const seals = linux.F.SEAL_SHRINK | linux.F.SEAL_GROW | linux.F.SEAL_SEAL;
        _ = try sys.check(linux.fcntl(fd, linux.F.ADD_SEALS, seals));
        return .{ .{ .memory = try sys.mapShared(fd, size) }, fd };
    }

    /// The app's view of one it was handed.
    pub fn open(fd: sys.fd_t) sys.Error!Desk {
        // A shorter one would end this process at the first touch past its end, and so would one that gets shorter later.
        const seals = try sys.check(linux.fcntl(fd, linux.F.GET_SEALS, 0));
        if (seals & linux.F.SEAL_SHRINK == 0 or (try sys.fstat(fd)).size < size) return error.Failed;
        return .{ .memory = try sys.mapShared(fd, size) };
    }

    /// Unmaps it.
    pub fn close(d: *Desk) void {
        sys.unmap(d.memory);
        d.* = undefined;
    }

    /// The shapes, which the other side may be writing this very moment.
    pub fn shapes(d: Desk) []volatile shape_mod.Shape {
        return @as([*]volatile shape_mod.Shape, @ptrCast(d.memory.ptr))[0..Limits.shapes];
    }

    /// The new marks.
    pub fn marks(d: Desk) []volatile shape_mod.Mark {
        return @as([*]volatile shape_mod.Mark, @ptrCast(@alignCast(d.memory.ptr + marks_at)))[0..Limits.marks];
    }

    /// Their pixels, one after another.
    pub fn pixels(d: Desk) []volatile u8 {
        return d.memory[bytes_at..][0..Limits.bytes];
    }
};

fn pair() ![2]sys.fd_t {
    var fds: [2]sys.fd_t = undefined;
    _ = try sys.check(linux.socketpair(linux.AF.UNIX, linux.SOCK.SEQPACKET | linux.SOCK.CLOEXEC, 0, &fds));
    return fds;
}

test "messages arrive whole, files only one way" {
    const testing = std.testing;
    const ends = try pair();
    defer for (ends) |fd| sys.close(fd);
    const painter, const app = ends;
    try testing.expectError(error.WouldBlock, nextAsk(painter));
    try ask(app, &.{ .kind = 3, .window = 7, .area = .{ 1, 2, 3, 4 }, .layouts = 5 });
    const got = try nextAsk(painter);
    try testing.expectEqual(Ask{ .kind = 3, .window = 7, .area = .{ 1, 2, 3, 4 }, .layouts = 5 }, got);

    // Too short, too long.
    try send(app, "hello", &.{});
    try testing.expectError(error.Nonsense, nextAsk(painter));
    try send(app, &(@as([@sizeOf(Ask) + 40]u8, @splat(1))), &.{});
    try testing.expectError(error.Nonsense, nextAsk(painter));

    // A file from the app opens nothing here.
    const file = try sys.eventFd();
    defer sys.close(file);
    const free = try sys.eventFd();
    sys.close(free);
    try send(app, std.mem.asBytes(&got), &.{ file, file });
    _ = try nextAsk(painter);
    const next_free = try sys.eventFd();
    defer sys.close(next_free);
    try testing.expectEqual(free, next_free);

    // More than an answer can bring are all closed, and it is refused.
    try send(painter, std.mem.asBytes(&Answer{ .kind = 3 }), &.{ file, file, file, file });
    var none: [max_files]sys.fd_t = undefined;
    var got_: Answer = undefined;
    try testing.expectError(error.Nonsense, nextAnswer(app, &got_, &none));
    const still_free = try sys.eventFd();
    defer sys.close(still_free);
    try testing.expectEqual(next_free + 1, still_free);

    // One from the painter does.
    try answer(painter, &.{ .kind = 3, .serial = 9 }, &.{file});
    var a: Answer = undefined;
    var files: [max_files]sys.fd_t = undefined;
    try testing.expectEqual(1, try nextAnswer(app, &a, &files));
    defer sys.close(files[0]);
    try testing.expectEqual(9, a.serial);
    sys.wake(files[0]);
    var count: u64 = 0;
    _ = try sys.read(file, std.mem.asBytes(&count));
    try testing.expectEqual(1, count);
}

test "a desk that could get shorter isn't opened" {
    const fd: sys.fd_t = @intCast(try sys.check(linux.memfd_create("zui-desk", linux.MFD.CLOEXEC | linux.MFD.ALLOW_SEALING)));
    defer sys.close(fd);
    _ = try sys.check(linux.ftruncate(fd, Desk.size));
    try std.testing.expectError(error.Failed, Desk.open(fd));
    _ = try sys.check(linux.fcntl(fd, linux.F.ADD_SEALS, linux.F.SEAL_SHRINK));
    var desk: Desk = try .open(fd);
    desk.close();
}

test "a desk keeps its size, whatever the app does to it" {
    const testing = std.testing;
    var ours, const fd = try Desk.make();
    defer ours.close();
    defer sys.close(fd);
    var theirs: Desk = try .open(fd);
    defer theirs.close();
    theirs.pixels()[Limits.bytes - 1] = 77;
    try testing.expectEqual(77, ours.pixels()[Limits.bytes - 1]);
    for ([_]usize{ 0, 4096, Desk.size * 2 }) |other| try testing.expectError(error.Failed, sys.check(linux.ftruncate(fd, @intCast(other))));
    // Nor can the seals come off, or more be put on.
    try testing.expectError(error.Failed, sys.check(linux.fcntl(fd, linux.F.ADD_SEALS, linux.F.SEAL_WRITE)));
}

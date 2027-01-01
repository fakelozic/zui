//! The painter against honest and hostile apps, with paper instead of a card. The same with a real card is in
//! tests/card.zig.

const std = @import("std");
const os = @import("os");
const draw = @import("draw");
const gpu = @import("root.zig");
const talk = gpu.talk;
const sys = os.sys;
const linux = sys.linux;
const testing = std.testing;
const gpa = testing.allocator;
const Shape = gpu.Shape;
const Limits = gpu.Limits;

const Paper = gpu.testing.Paper;
const listen = gpu.testing.listen;
const Painter = gpu.Painter(Paper);

/// A painter with paper, and a door to it.
const House = struct {
    paper: Paper = .{},
    painter: Painter,
    folder: std.testing.TmpDir,
    path: sys.Path,

    fn open() !*House {
        const h = try gpa.create(House);
        errdefer gpa.destroy(h);
        h.* = .{ .painter = undefined, .folder = testing.tmpDir(.{}), .path = undefined };
        errdefer h.folder.cleanup();
        var buf: [4096]u8 = undefined;
        const here = try sys.pathOf(h.folder.dir.handle, &buf);
        h.path = try .join(&.{ here, "/door" });
        h.painter = try .init(gpa, &h.paper, try listen(h.path.slice()));
        return h;
    }

    fn close(h: *House) !void {
        const door = h.painter.door;
        h.painter.deinit();
        sys.close(door);
        // Everything it had from the card went back.
        try testing.expectEqual(0, h.paper.sheets);
        try testing.expectEqual(0, h.paper.guests);
        try testing.expectEqual(0, h.paper.pages);
        h.folder.cleanup();
        gpa.destroy(h);
    }

    /// The painter works, then the app looks what came.
    fn next(h: *House, l: *gpu.Link) !gpu.Link.Event {
        for (0..100) |_| {
            if (l.next()) |e| return e;
            try h.painter.turn(20 * std.time.ns_per_ms);
        }
        return error.NothingCame;
    }

    fn app(h: *House) !gpu.Link {
        var l: gpu.Link = try .connect(h.path.slice());
        errdefer l.close();
        try testing.expectEqual(.ready, try h.next(&l));
        return l;
    }
};

/// Hands over a box and a letter for a window of 100 × 50, as an app does after `Maker.make`.
fn simple(l: *gpu.Link, window: u32, buffer: u32) !bool {
    var m: gpu.Maker = .init(gpa);
    defer m.deinit();
    const room = l.room() orelse return false;
    m.shapes = .initBuffer(room.shapes);
    m.marks = .initBuffer(room.marks);
    m.bytes = .initBuffer(room.bytes);
    m.marks.appendAssumeCapacity(.{ .mark = 3, .depth = 1, .width = 4, .height = 5 });
    m.bytes.appendNTimesAssumeCapacity(200, 20);
    m.shapes.appendAssumeCapacity(.{ .rect = .{ 1, 1, 30, 20 }, .clip = .{ 0, 0, 100, 50 }, .kind = 0 });
    m.shapes.appendAssumeCapacity(.{ .rect = .{ 7, 8, 0, 0 }, .clip = .{ 0, 0, 100, 50 }, .kind = 2, .mark = 3 });
    return l.frame(window, buffer, &m, .whole(100, 50));
}

fn openFiles() usize {
    var n: usize = 0;
    for (0..1024) |fd| n += @intFromBool(linux.errno(linux.fcntl(@intCast(fd), linux.F.GETFD, 0)) == .SUCCESS);
    return n;
}

test "an app gets its pictures and its frames, and nothing is left behind" {
    const before = openFiles();
    const h = try House.open();
    {
        var l = try h.app();
        defer l.close();
        try testing.expectEqualSlices(u64, &Paper.list, l.layouts());
        try testing.expectEqual(0xe280, l.device);
        try testing.expect(l.window(2, 100, 50, 3, 0b110));
        // One thing at a time.
        try testing.expect(!l.window(2, 100, 50, 3, 0b110));
        const b = (try h.next(&l)).buffers;
        b.close();
        try testing.expectEqual(2, b.window);
        try testing.expectEqual(3, b.count);
        try testing.expectEqual(22, b.each[1].layout);
        try testing.expectEqual(400, b.each[2].stride);

        try testing.expect(try simple(&l, 2, 1));
        const d = (try h.next(&l)).done;
        sys.close(d.fence);
        try testing.expectEqual(l.serial, d.serial);
        try testing.expectEqual(1, h.paper.marks);
        // The letter got its place and size from the painter.
        try testing.expectEqual([4]f32{ 7, 8, 4, 5 }, h.paper.last.?.rect);

        // Another size: the old pictures go back.
        try testing.expect(l.window(2, 120, 60, 2, 1));
        (try h.next(&l)).buffers.close();
        try testing.expectEqual(2, h.paper.sheets);
        // And away with it.
        try testing.expect(l.window(2, 0, 0, 0, 0));
        try testing.expectEqual(0, (try h.next(&l)).buffers.count);
        try testing.expectEqual(0, h.paper.sheets);
    }
    try h.painter.turn(0);
    try testing.expectEqual(0, h.painter.count());
    try h.close();
    try testing.expectEqual(before, openFiles());
}

test "an app isn't heard before the card has done its last frame, and holds up nobody" {
    const h = try House.open();
    var a = try h.app();
    var b = try h.app();
    for ([_]*gpu.Link{ &a, &b }) |l| {
        try testing.expect(l.window(0, 100, 50, 1, 1));
        (try h.next(l)).buffers.close();
    }
    h.paper.slow = true;
    try testing.expect(try simple(&a, 0, 0));
    const first = (try h.next(&a)).done;
    h.paper.slow = false;
    try testing.expect(try simple(&a, 0, 0));
    // The other app's frames go on.
    for (0..5) |_| {
        try testing.expect(try simple(&b, 0, 0));
        sys.close((try h.next(&b)).done.fence);
    }
    try testing.expectEqual(null, a.next());
    h.paper.finish();
    // Its second frame used a number that is taken, without starting afresh: `simple` says so by itself.
    sys.close((try h.next(&a)).done.fence);
    sys.close(first.fence);
    a.close();
    b.close();
    try h.close();
}

test "what no working app says ends the conversation, and only that one" {
    const h = try House.open();
    var honest = try h.app();
    defer honest.close();
    try testing.expect(honest.window(0, 100, 50, 1, 1));
    (try h.next(&honest)).buffers.close();

    const hello: talk.Ask = .{ .kind = 1, .version = talk.version };
    const window: talk.Ask = .{ .kind = 2, .width = 100, .height = 50, .buffer = 1, .layouts = 7 };
    const Case = struct { talk.Answer.Reason, []const talk.Ask };
    for ([_]Case{
        .{ .nonsense, &.{.{ .kind = 0 }} },
        .{ .nonsense, &.{.{ .kind = 99 }} },
        .{ .other_version, &.{.{ .kind = 1, .version = talk.version + 1 }} },
        .{ .nonsense, &.{window} }, // before hello
        .{ .nonsense, &.{ hello, hello } },
        .{ .nonsense, &.{ hello, .{ .kind = 2, .window = talk.max_windows, .width = 1, .height = 1, .buffer = 1, .layouts = 1 } } },
        .{ .nonsense, &.{ hello, .{ .kind = 2, .width = Limits.window + 1, .height = 1, .buffer = 1, .layouts = 1 } } },
        .{ .nonsense, &.{ hello, .{ .kind = 2, .width = 0, .height = 1, .buffer = 1, .layouts = 1 } } },
        .{ .nonsense, &.{ hello, .{ .kind = 2, .width = 9, .height = 9, .buffer = talk.max_buffers + 1, .layouts = 1 } } },
        .{ .nonsense, &.{ hello, .{ .kind = 3 } } }, // no such picture
        .{ .nonsense, &.{ hello, window, .{ .kind = 3, .buffer = 1 } } },
        .{ .nonsense, &.{ hello, window, .{ .kind = 3, .shapes = Limits.shapes + 1 } } },
        .{ .nonsense, &.{ hello, window, .{ .kind = 3, .marks = Limits.marks + 1 } } },
        .{ .nonsense, &.{ hello, window, .{ .kind = 3, .bytes = Limits.bytes + 1 } } },
        .{ .nonsense, &.{ hello, window, .{ .kind = 3, .marks = 1 } } }, // a mark of no size: the desk is empty
        .{ .nonsense, &.{ hello, window, .{ .kind = 3, .shapes = 4, .area = @splat(std.math.minInt(i32)) } } }, // shapes with no curve to their corners
    }) |case| {
        const said, const asks = case;
        const to = try sys.unixAddress(h.path.slice());
        const fd: sys.fd_t = @intCast(try sys.check(linux.socket(linux.AF.UNIX, linux.SOCK.SEQPACKET | linux.SOCK.CLOEXEC, 0)));
        defer sys.close(fd);
        _ = try sys.check(linux.connect(fd, @ptrCast(&to), @sizeOf(linux.sockaddr.un)));
        for (asks) |*one| try talk.ask(fd, one);
        var last: talk.Answer = undefined;
        for (0..200) |_| {
            var files: [talk.max_files]sys.fd_t = undefined;
            const n = talk.nextAnswer(fd, &last, &files) catch |err| switch (err) {
                error.WouldBlock => {
                    try h.painter.turn(5 * std.time.ns_per_ms);
                    continue;
                },
                error.Closed => break,
                error.Nonsense => return err,
            };
            for (files[0..n]) |f| sys.close(f);
        } else return error.NotHungUpOn;
        try testing.expectEqual(talk.Answer.Kind.goodbye, std.enums.fromInt(talk.Answer.Kind, last.kind).?);
        try testing.expectEqual(said, std.enums.fromInt(talk.Answer.Reason, last.count).?);

        try testing.expect(try simple(&honest, 0, 0));
        sys.close((try h.next(&honest)).done.fence);
    }
    try testing.expectEqual(1, h.painter.count());
    try h.close();
}

test "an app that wants too much is refused, and may go on with less" {
    const h = try House.open();
    var l = try h.app();
    defer l.close();
    // Pictures: more than its share, then more than the card has.
    try testing.expect(l.window(0, Limits.window, Limits.window, 1, 1));
    try testing.expectEqual(.no_memory, (try h.next(&l)).refused.why.?);
    h.paper.room = 1000;
    try testing.expect(l.window(0, 100, 50, 1, 1));
    try testing.expectEqual(.no_memory, (try h.next(&l)).refused.why.?);
    try testing.expectEqual(0, h.paper.sheets);
    h.paper.room = std.math.maxInt(u64);
    try testing.expect(l.window(0, 3840, 2160, 3, 1));
    (try h.next(&l)).buffers.close();
    // Work.
    var m: gpu.Maker = .init(gpa);
    defer m.deinit();
    m.shapes = .initBuffer(l.room().?.shapes);
    m.shapes.appendNTimesAssumeCapacity(.{ .rect = .{ 0, 0, 3840, 2160 }, .clip = .{ 0, 0, 3840, 2160 }, .kind = 1, .width = 90 }, 400);
    try testing.expect(l.frame(0, 0, &m, .whole(3840, 2160)));
    try testing.expectEqual(.too_much_work, (try h.next(&l)).refused.why.?);
    try testing.expectEqual(0, h.paper.frames);
    m.shapes.shrinkRetainingCapacity(3);
    try testing.expect(l.frame(0, 0, &m, .whole(3840, 2160)));
    sys.close((try h.next(&l)).done.fence);
    try h.close();
}

/// A picture on each of these pages, after those in `emptied` were emptied.
fn pictures(l: *gpu.Link, emptied: u32, pages: []const u8) !bool {
    var m: gpu.Maker = .init(gpa);
    defer m.deinit();
    const room = l.room() orelse return false;
    m.afresh = false;
    m.pages.emptied = emptied;
    m.shapes = .initBuffer(room.shapes);
    m.marks = .initBuffer(room.marks);
    m.bytes = .initBuffer(room.bytes);
    for (pages) |page| {
        m.marks.appendAssumeCapacity(.{ .mark = page, .depth = 4, .page = page, .width = 1024, .height = 9 });
        m.bytes.appendNTimesAssumeCapacity(200, 1024 * 9 * 4);
    }
    return l.frame(0, 0, &m, .{});
}

test "pages for pictures come as they are needed, count as memory, and go with the last window" {
    const h = try House.open();
    {
        var l = try h.app();
        defer l.close();
        try testing.expect(l.window(0, 100, 50, 1, 1));
        (try h.next(&l)).buffers.close();
        const bare = h.painter.pixels;
        try testing.expect(try pictures(&l, 0, &.{ 0, 1 }));
        sys.close((try h.next(&l)).done.fence);
        try testing.expectEqual(2, h.paper.pages);
        try testing.expectEqual(bare + 2 * 1024 * 1024, h.painter.pixels);
        // The same number again, once its page was emptied.
        try testing.expect(try pictures(&l, 0b10, &.{ 1, 5 }));
        sys.close((try h.next(&l)).done.fence);
        try testing.expectEqual(6, h.paper.pages);
        try testing.expect(l.window(0, 0, 0, 0, 0));
        try testing.expectEqual(0, (try h.next(&l)).buffers.count);
        try testing.expectEqual(0, h.paper.pages);
        try testing.expectEqual(0, h.painter.pixels);
    }
    {
        // No room for them: the frame is refused, and nothing is counted that isn't there.
        h.painter.most_pixels = 3 * 1024 * 1024;
        var l = try h.app();
        defer l.close();
        try testing.expect(l.window(0, 100, 50, 1, 1));
        (try h.next(&l)).buffers.close();
        try testing.expect(try pictures(&l, 0, &.{7}));
        try testing.expectEqual(.no_memory, (try h.next(&l)).refused.why.?);
        try testing.expectEqual(5000, h.painter.pixels);
    }
    {
        // No page has that number.
        var l = try h.app();
        defer l.close();
        h.painter.most_pixels = gpu.painter.max_pixels_of_all;
        try testing.expect(l.window(0, 100, 50, 1, 1));
        (try h.next(&l)).buffers.close();
        try testing.expect(try pictures(&l, 1 << Limits.pages, &.{}));
        try testing.expectEqual(.nonsense, (try h.next(&l)).gone.?);
    }
    try h.painter.turn(0);
    try h.close();
}

test "an app whose asks take long waits longer for its next, whatever they are, unless nobody else is there" {
    const h = try House.open();
    var greedy = try h.app();
    defer greedy.close();
    try testing.expect(greedy.window(0, 100, 50, 1, 1));
    (try h.next(&greedy)).buffers.close();
    h.paper.mark_ns = 3 * std.time.ns_per_ms;
    // Marks and nothing to paint with them: the card is done at once, so no fence holds it. Alone, the app has all of the painter's time.
    try testing.expect(try eight(h, &greedy) < 7 * 3 * h.paper.mark_ns);
    // At most a quarter of it is one app's when there is another.
    h.paper.mark_ns = 0;
    var other = try h.app();
    defer other.close();
    h.paper.mark_ns = 3 * std.time.ns_per_ms;
    try testing.expect(try eight(h, &greedy) >= 7 * 4 * h.paper.mark_ns);
    try h.close();
}

fn eight(h: *House, l: *gpu.Link) !u64 {
    const from = sys.monoNs();
    for (0..8) |_| {
        try testing.expect(try simple(l, 0, 0));
        sys.close((try h.next(l)).done.fence);
    }
    return sys.monoNs() - from;
}

test "all apps together have only so much of the card's memory" {
    const h = try House.open();
    h.painter.most_pixels = 25_000;
    var a = try h.app();
    defer a.close();
    var b = try h.app();
    defer b.close();
    try testing.expect(a.window(0, 100, 50, 3, 1));
    (try h.next(&a)).buffers.close();
    try testing.expect(b.window(0, 100, 50, 3, 1));
    try testing.expectEqual(.no_memory, (try h.next(&b)).refused.why.?);
    try testing.expect(b.window(0, 100, 50, 2, 1));
    (try h.next(&b)).buffers.close();
    // What one gives back, another can have.
    try testing.expect(a.window(0, 0, 0, 0, 0));
    (try h.next(&a)).buffers.close();
    try testing.expect(b.window(0, 100, 50, 3, 1));
    (try h.next(&b)).buffers.close();
    try h.close();
}

test "a painter that can't wait says so, and doesn't spin" {
    const h = try House.open();
    // ppoll refuses more descriptors than a process may have open.
    var had: linux.rlimit = undefined;
    _ = try sys.check(linux.getrlimit(.NOFILE, &had));
    _ = try sys.check(linux.setrlimit(.NOFILE, &.{ .cur = 64, .max = had.max }));
    const said = h.painter.turn(0);
    _ = try sys.check(linux.setrlimit(.NOFILE, &had));
    try testing.expectError(error.Failed, said);
    try h.close();
}

test "no process can take every seat, and a lost card is told to all" {
    const h = try House.open();
    var some: [gpu.painter.max_from_one]gpu.Link = undefined;
    for (&some) |*l| l.* = try h.app();
    var more: gpu.Link = try .connect(h.path.slice());
    try testing.expectEqual(gpu.Link.Event{ .gone = null }, try h.next(&more));
    more.close();
    // One leaves, one can come.
    some[0].close();
    try h.painter.turn(0);
    some[0] = try h.app();

    try testing.expect(some[1].window(0, 100, 50, 1, 1));
    (try h.next(&some[1])).buffers.close();
    h.paper.lost = true;
    try testing.expect(try simple(&some[1], 0, 0));
    try testing.expectError(error.Lost, h.next(&some[1]));
    const path = h.path;
    try h.close();
    for (&some) |*l| {
        try testing.expectEqual(gpu.Link.Event{ .gone = .ending }, l.next().?);
        l.close();
    }
    // Nobody there: an error at once, and the app paints on the processor.
    try testing.expect(std.meta.isError(gpu.Link.connect(path.slice())));
}

test "a file from an app never gets as far as the painter" {
    // Closing a file somebody else made can take as long as they like: a socket told to linger, or one on a disk that is
    // really a program.
    const h = try House.open();
    var l = try h.app();
    defer l.close();
    const file = try sys.eventFd();
    defer sys.close(file);
    const one: talk.Ask = .{ .kind = 2, .width = 8, .height = 8, .buffer = 1, .layouts = 1, .serial = 5 };
    try testing.expectError(error.Closed, talk.send(l.fd, std.mem.asBytes(&one), &.{file}));
    try testing.expectEqual(linux.E.PERM, sys.last);
    try h.close();
}

test "an app that never reads its answers is hung up on" {
    const h = try House.open();
    var l = try h.app();
    defer l.close();
    // Past `Link`, which keeps to one at a time.
    const one: talk.Ask = .{ .kind = 2, .window = 1, .width = 8, .height = 8, .buffer = 3, .layouts = 1 };
    for (0..2000) |_| {
        talk.ask(l.fd, &one) catch |err| if (err == error.Closed) break;
        try h.painter.turn(3 * std.time.ns_per_ms);
        if (h.painter.count() == 0) break;
    } else return error.StillThere;
    try h.close();
}

test "the painter leaves when nobody has been there for a while" {
    const h = try House.open();
    const from = sys.monoNs();
    try h.painter.run(30 * std.time.ns_per_ms);
    try testing.expect(sys.monoNs() - from >= 30 * std.time.ns_per_ms);
    try h.close();
}

test "fuzz: the painter, with an app that writes and says anything" {
    var rng: os.fuzz.Rng = .init(20261225);
    const h = try House.open();
    // The rests are for the card's sake.
    h.painter.rest_refused_ns = 0;
    h.painter.rest_window_ns = 0;
    var honest = try h.app();
    defer honest.close();
    try testing.expect(honest.window(0, 100, 50, 1, 1));
    (try h.next(&honest)).buffers.close();

    var bad: ?gpu.Link = null;
    defer if (bad) |*b| b.close();
    var painted: usize = 0;
    var hung_up: usize = 0;
    for (0..os.fuzz.rounds * 4) |round| {
        if (bad == null) {
            var fresh = try h.app();
            try testing.expect(fresh.window(0, 300, 200, 2, 1));
            (try h.next(&fresh)).buffers.close();
            bad = fresh;
        }
        const l = &bad.?;
        const d = l.desk.?;
        const count: u32 = @intCast(rng.below(6));
        const marks: u32 = @intCast(rng.below(3));
        for (d.shapes()[0..count]) |*s| s.* = .{
            .rect = .{ rng.pick(f32, &.{ 0, 5, -3, 1e6, 299 }), rng.pick(f32, &.{ 0, 5, -3, 1e6, 199 }), 40, 30 },
            .clip = .{ 0, 0, 300, 200 },
            .kind = @intCast(rng.below(5)),
            .mark = @intCast(rng.below(4)),
        };
        for (d.marks()[0..marks]) |*k| k.* = .{ .mark = @intCast(rng.below(4)), .depth = rng.pick(u8, &.{ 1, 4 }), .width = @intCast(1 + rng.below(9)), .height = @intCast(1 + rng.below(9)) };
        if (rng.chance(20)) rng.random().bytes(std.mem.asBytes(@volatileCast(&d.shapes()[rng.below(6)])));
        if (rng.chance(10)) rng.random().bytes(std.mem.asBytes(@volatileCast(&d.marks()[rng.below(3)])));
        var one: talk.Ask = .{
            .kind = if (rng.chance(85)) 3 else 2,
            .buffer = @intCast(rng.below(2) + @intFromBool(rng.chance(3))),
            .shapes = count,
            .marks = marks,
            .bytes = 4 * 9 * 9 * 3,
            .afresh = @intFromBool(rng.chance(70)),
            .area = .{ rng.edgy(i32), rng.edgy(i32), rng.edgy(i32), rng.edgy(i32) },
            .width = 300,
            .height = 200,
            .layouts = 7,
        };
        if (one.kind == 2) one.buffer = 2;
        if (rng.chance(5)) rng.random().bytes(std.mem.asBytes(&one));
        l.waiting = true;
        talk.ask(l.fd, &one) catch {};
        while (true) switch (try h.next(l)) {
            .done => |x| {
                sys.close(x.fence);
                painted += 1;
                break;
            },
            .buffers => |b| {
                b.close();
                break;
            },
            .refused => break,
            .gone => {
                l.close();
                bad = null;
                hung_up += 1;
                break;
            },
            .ready => return error.TestUnexpectedResult,
        };
        if (round % 8 == 0) {
            try testing.expect(try simple(&honest, 0, 0));
            sys.close((try h.next(&honest)).done.fence);
            try testing.expectEqual([4]f32{ 7, 8, 4, 5 }, h.paper.last.?.rect);
        }
    }
    try testing.expect(painted > 0 and hung_up > 0);
    try h.close();
}

test "an app that comes when the card is full is sent away, and nothing else happens" {
    const h = try House.open();
    h.paper.full = true;
    var l: gpu.Link = try .connect(h.path.slice());
    defer l.close();
    for (0..5) |_| {
        _ = l.next();
        try h.painter.turn(5 * std.time.ns_per_ms);
    }
    try testing.expectEqual(0, h.painter.count());
    try h.close();
}

//! `zui-painter` itself, as it will run: a process of its own, locked in, on a real card. Part of `zig build test-card`.
//! The apps here are this test, over the real socket; nothing is shown on the screen.

const std = @import("std");
const zui = @import("zui");
const options = @import("options");
const common = @import("card.zig");
const draw = zui.draw;
const gpu = zui.gpu;
const os = zui.os;
const sys = os.sys;
const linux = sys.linux;
const testing = std.testing;
const gpa = testing.allocator;

/// The painter's process and the door to it, as systemd would set them up.
const House = struct {
    pid: linux.pid_t,
    path: sys.Path,
    folder: testing.TmpDir,

    fn start() !House {
        var folder = testing.tmpDir(.{});
        errdefer folder.cleanup();
        var buf: [4096]u8 = undefined;
        const path: sys.Path = try .join(&.{ try sys.pathOf(folder.dir.handle, &buf), "/door" });
        const door: sys.fd_t = @intCast(try sys.check(linux.socket(linux.AF.UNIX, linux.SOCK.SEQPACKET | linux.SOCK.CLOEXEC, 0)));
        defer sys.close(door);
        const at = try sys.unixAddress(path.slice());
        _ = try sys.check(linux.bind(door, @ptrCast(&at), @sizeOf(linux.sockaddr.un)));
        _ = try sys.check(linux.listen(door, 16));

        const parent = linux.getpid();
        const pid: linux.pid_t = @intCast(try sys.check(linux.fork()));
        if (pid == 0) child(door, parent);
        return .{ .pid = pid, .path = path, .folder = folder };
    }

    fn child(door: sys.fd_t, parent: linux.pid_t) noreturn {
        // Never outlives a test that crashed.
        _ = linux.prctl(@backingInt(linux.PR.SET_PDEATHSIG), 9, 0, 0, 0);
        if (linux.getppid() != parent) linux.exit(126);
        // dup2 takes close-on-exec off, except onto itself.
        if (door == 3) _ = linux.fcntl(door, linux.F.SETFD, 0) else _ = linux.dup2(door, 3);
        var number: [32]u8 = undefined;
        const me = std.fmt.bufPrintSentinel(&number, "LISTEN_PID={d}", .{linux.getpid()}, 0) catch unreachable;
        var env: [512:null]?[*:0]const u8 = @splat(null);
        var n: usize = 0;
        for (os.Environ.of(testing.environ).block) |entry| if (n < env.len - 2) {
            env[n] = entry orelse continue;
            n += 1;
        };
        env[n] = me.ptr;
        env[n + 1] = "LISTEN_FDS=1";
        const argv = [_:null]?[*:0]const u8{"zui-painter"};
        _ = linux.execve(options.painter ++ "", &argv, &env);
        linux.exit(127);
    }

    fn stop(h: *House) void {
        _ = linux.kill(h.pid, .KILL);
        _ = os.spawn.wait(h.pid) catch {};
        h.folder.cleanup();
    }

    /// A line of the painter's `/proc/<pid>/status`, in kilobytes or whatever it counts in.
    fn status(h: *const House, name: []const u8) !u64 {
        var buf: [64]u8 = undefined;
        const at = try std.fmt.bufPrintSentinel(&buf, "/proc/{d}/status", .{h.pid}, 0);
        const fd = try sys.open(at, .{ .CLOEXEC = true }, 0);
        defer sys.close(fd);
        var all: [8192]u8 = undefined;
        const text = all[0..try sys.read(fd, &all)];
        var lines = std.mem.tokenizeScalar(u8, text, '\n');
        while (lines.next()) |line| if (std.mem.startsWith(u8, line, name) and line[name.len] == ':') {
            var words = std.mem.tokenizeAny(u8, line[name.len + 1 ..], " \t");
            return std.fmt.parseInt(u64, words.next().?, 10);
        };
        return error.NoSuchLine;
    }
};

/// An app: fonts, a maker and a line to the painter.
const App = struct {
    fonts: zui.text.Fonts,
    cache: zui.text.GlyphCache,
    words: zui.text.Renderer,
    maker: gpu.Maker,
    link: gpu.Link,

    fn open(h: *const House) !*App {
        const a = try gpa.create(App);
        errdefer gpa.destroy(a);
        a.* = .{ .fonts = zui.ui.fonts.inter(), .cache = try .init(gpa, .{}), .words = undefined, .maker = .init(gpa), .link = undefined };
        a.words = .{ .fonts = &a.fonts, .cache = &a.cache };
        errdefer a.cache.deinit();
        a.link = try .connect(h.path.slice());
        errdefer a.link.close();
        try testing.expectEqual(.ready, try a.next());
        return a;
    }

    fn close(a: *App) void {
        a.link.close();
        a.maker.deinit();
        a.cache.deinit();
        gpa.destroy(a);
    }

    fn next(a: *App) !gpu.Link.Event {
        while (true) {
            if (a.link.next()) |e| return e;
            var wait = [_]linux.pollfd{.{ .fd = a.link.fd, .events = linux.POLL.IN, .revents = 0 }};
            // The driver takes a few tenths of a second to start.
            try sys.poll(&wait, 10 * std.time.ns_per_s);
            if (wait[0].revents == 0) return error.NothingCame;
        }
    }

    fn window(a: *App, index: u32, size: [2]u32) !gpu.Link.Buffers {
        try testing.expect(a.link.window(index, size[0], size[1], 2, std.math.maxInt(u64)));
        return (try a.next()).buffers;
    }

    fn paint(a: *App, index: u32, buffer: u32, l: *const draw.List, scale: draw.Scale, size: [2]u32, background: draw.Color) !void {
        const whole: draw.DeviceRect = .whole(size[0], size[1]);
        try testing.expectEqual(.yes, try a.maker.make(a.link.room().?, l, &a.words, .{ .scale = scale, .size = size, .area = whole, .background = background }));
        try testing.expect(a.link.frame(index, buffer, &a.maker, whole));
        try common.finish((try a.next()).done.fence);
    }
};

test "a painter that is locked in paints for two apps, into windows they can hand on" {
    // Only to look at what the apps were given.
    var eyes = try common.openCard();
    defer eyes.close();
    const from = sys.monoNs();
    var h = try House.start();
    defer h.stop();
    const one = try App.open(&h);
    const ready = sys.monoNs() - from;
    defer one.close();
    const two = try App.open(&h);
    defer two.close();
    var l: draw.List = .init(gpa);
    defer l.deinit();

    for ([_]u32{ 120, 180, 150, 240 }, 0..) |per120, round| {
        const scale: draw.Scale = .{ .per120 = per120 };
        const size = scale.bufferSize(420, 300);
        const whole: draw.DeviceRect = .whole(size[0], size[1]);
        // Each app and each picture shows something else, so that a mix-up shows.
        for ([_]*App{ one, two }, 0..) |app, who| {
            const given = try app.window(@intCast(who), size);
            for (given.each[0..given.count], 0..) |handed, buffer| {
                l.reset();
                const scene = ([2][2]common.Scene{ .{ common.letters, common.others }, .{ common.moving, common.boxes } })[who][buffer % 2];
                try scene(&l, &app.fonts);
                const background: draw.Color = if (buffer == 0) .transparent else .hex(0x204060);
                try app.paint(@intCast(who), @intCast(buffer), &l, scale, size, background);
                var seen = try eyes.adopt(size[0], size[1], handed);
                defer eyes.dropSheet(&seen);
                const got = try gpa.alloc(u32, @as(usize, size[0]) * size[1]);
                defer gpa.free(got);
                try eyes.read(&seen, got);
                const wanted = try gpa.alloc(u32, got.len);
                defer gpa.free(wanted);
                var c: draw.Canvas = .init(wanted, size[0], size[1], .argb8888, scale);
                draw.replay(&c, &l, &.{whole}, .{ .background = background, .text = app.words.textRenderer() });
                const worst = common.apart(got, wanted);
                if (worst > 3) {
                    std.debug.print("app {d}, picture {d}, round {d}: {d} apart\n", .{ who, buffer, round, worst });
                    return error.Different;
                }
            }
        }
    }

    // How long a page of text takes from the app's shapes to the finished picture, there and back.
    const hd = [2]u32{ 1920, 1080 };
    (try one.window(0, hd)).close();
    l.reset();
    for (0..200) |i| {
        const x: f32 = @floatFromInt(10 + i % 4 * 475);
        const y: f32 = @floatFromInt(10 + i / 4 * 21);
        _ = try zui.text.addText(&l, &one.fonts, .{ .face = 0, .size = 13 }, x, y, .black, "Everything on the page is a line of text like this one, or a box", 460);
    }
    var times: [200]u64 = undefined;
    for (&times) |*t| {
        const start = sys.monoNs();
        try one.paint(0, 0, &l, .one, hd, .white);
        t.* = sys.monoNs() - start;
    }
    std.mem.sort(u64, &times, {}, std.sort.asc(u64));

    // Locked in: a filter on every call, no new rights, and its memory isn't for others of the same user.
    try testing.expectEqual(2, try h.status("Seccomp"));
    try testing.expectEqual(1, try h.status("NoNewPrivs"));
    var buf: [64]u8 = undefined;
    const memory = try std.fmt.bufPrintSentinel(&buf, "/proc/{d}/mem", .{h.pid}, 0);
    try testing.expectError(error.Failed, sys.open(memory, .{ .CLOEXEC = true }, 0));
    // What the driver needs to compile the shader, the first time, doesn't stay (tools/painter.zig).
    try testing.expect(try h.status("RssAnon") < 48 * 1024);
    std.debug.print("painter: ready after {d} ms; a 1080p page there and back in {d} µs, p95 {d}; {d} MB of its own, {d} MB with what it shares\n", .{
        ready / std.time.ns_per_ms, times[100] / 1000, times[190] / 1000, try h.status("RssAnon") / 1024, try h.status("VmRSS") / 1024,
    });
}

test "a hostile app loses its line, and an honest one doesn't notice" {
    var eyes = try common.openCard();
    eyes.close();
    var h = try House.start();
    defer h.stop();
    const honest = try App.open(&h);
    defer honest.close();
    const size = [2]u32{ 420, 300 };
    (try honest.window(0, size)).close();
    var l: draw.List = .init(gpa);
    defer l.deinit();
    try common.letters(&l, &honest.fonts);

    var rng: os.fuzz.Rng = .init(1224);
    var painted: usize = 0;
    var lines: usize = 0;
    var slowest: u64 = 0;
    const until = sys.monoNs() + 3 * std.time.ns_per_s;
    while (sys.monoNs() < until) : (lines += 1) {
        const bad = try App.open(&h);
        defer bad.close();
        (try bad.window(0, size)).close();
        const d = bad.link.desk.?;
        for (0..40) |_| {
            const count: u32 = @intCast(1 + rng.below(64));
            for (d.shapes()[0..count]) |*s| s.* = .{
                .rect = .{ rng.pick(f32, &.{ 0, 5.5, -300, 1e6 }), rng.pick(f32, &.{ 0, 5.5, -300, 1e6 }), rng.pick(f32, &.{ 0, 1e-30, 400, 1e6 }), rng.pick(f32, &.{ 0, 1e-30, 400, 1e6 }) },
                .clip = .{ 0, 0, 420, 300 },
                .fill = @bitCast(rng.random().int(u32)),
                .edge = @bitCast(rng.random().int(u32)),
                .own = .{ rng.pick(i16, &.{ -32768, 0, 77 }), 9, rng.pick(i16, &.{ 77, 32767 }), 14 },
                .radius = rng.pick(f32, &.{ 0, 1e-40, 8, 1e6 }),
                .exponent = rng.pick(f32, &.{ 1, 2, 20 }),
                .width = rng.pick(f32, &.{ 0, 1e-40, 3, 1e6 }),
                .kind = @intCast(rng.below(2)),
            };
            if (rng.chance(4)) rng.random().bytes(std.mem.asBytes(@volatileCast(&d.shapes()[rng.below(count)])));
            const ask: gpu.talk.Ask = .{ .kind = 3, .buffer = 0, .shapes = count, .area = .{ 0, 0, 420, 300 }, .afresh = 1 };
            bad.link.waiting = true;
            gpu.talk.ask(bad.link.fd, &ask) catch {};
            // It goes on writing while the painter reads: now and then something that isn't a kind at all.
            for (0..20) |i| for (d.shapes()[0..count]) |*s| {
                s.radius = @floatFromInt(i);
                if (rng.chance(1) and rng.chance(5)) s.kind = 200;
            };
            switch (try bad.next()) {
                .done => |x| {
                    sys.close(x.fence);
                    painted += 1;
                },
                .refused => {},
                .gone => break,
                else => return error.TestUnexpectedResult,
            }
            const from = sys.monoNs();
            try honest.paint(0, 0, &l, .one, size, .white);
            slowest = @max(slowest, sys.monoNs() - from);
        }
    }
    std.debug.print("hostile: {d} lines, {d} frames painted; the honest app's slowest frame {d} µs\n", .{ lines, painted, slowest / 1000 });
    try testing.expect(painted > 0);
    try testing.expect(slowest < 500 * std.time.ns_per_ms);
}

test "when the painter is killed the app is told, and another one takes its place" {
    var eyes = try common.openCard();
    eyes.close();
    var h = try House.start();
    const app = try App.open(&h);
    (try app.window(0, .{ 420, 300 })).close();
    var l: draw.List = .init(gpa);
    defer l.deinit();
    try common.letters(&l, &app.fonts);
    try app.paint(0, 0, &l, .one, .{ 420, 300 }, .white);
    h.stop();
    try testing.expectEqual(gpu.Link.Event{ .gone = null }, try app.next());
    try testing.expect(!app.link.free());
    // The next one has none of its marks.
    var again = try House.start();
    defer again.stop();
    app.link.close();
    app.link = try .connect(again.path.slice());
    defer app.close();
    try testing.expectEqual(.ready, try app.next());
    app.maker.forget();
    (try app.window(0, .{ 420, 300 })).close();
    try app.paint(0, 0, &l, .one, .{ 420, 300 }, .white);
    try testing.expect(app.maker.marks.items.len > 20);
}

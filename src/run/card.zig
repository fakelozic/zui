//! The graphics card paints the window of `zui.run`, for an app that asks for it:
//!
//! ```zig
//! try zui.run(init, State, &state, .{ .title = "Photos", .view = view, .card = &zui.runner.card.way });
//! ```
//!
//! The app itself never opens the card. It sends shapes to the painter (`gpu.Link`), gets pictures from it, and shows those. An app that
//! doesn't name this file carries nothing of it.
//!
//! **Who paints.** The processor, until the card has pictures of the window's size that the compositor takes: a window is there at once,
//! and nobody waits for a card to wake up. From then on the card paints everything, small things too: they cost no more there, and with
//! both of them painting a window would need memory for both. So the window's own buffers go once the card's first picture is shown.
//!
//! **When something goes wrong** the processor paints the very next picture, and the card is tried again after a while, each time
//! a longer one: a painter that is gone, or says nothing for `patience_ns`; a picture the compositor doesn't take; something on
//! the page that is too large to cross. What was on the screen stays there meanwhile, so nothing flickers.
//!
//! **Steps of a picture.** Everything here is one line of steps, and none of them waits: `asked` (the painter makes pictures of the
//! window's size), `making` (the compositor takes them), `painting` (the painter reads the shapes), `drawing` (the card is at it),
//! shown. The loop sleeps in between. Before a page with many new photos comes `bringing`, once or more: frames that only carry pictures.

const std = @import("std");
const os = @import("os");
const wl = @import("wl");
const draw = @import("draw");
const text = @import("text");
const surface = @import("surface");
const gpu = @import("gpu");

const sys = os.sys;
const linux = sys.linux;
const dmabuf = surface.dmabuf;

/// What `Runner` has to do with whoever paints beside the processor. Only a pointer to one of these is in every app.
pub const Way = struct {
    /// Makes one for a window. It isn't ready yet: `paint` says no until it is.
    open: *const fn (gpa: std.mem.Allocator, window: *surface.Toplevel, door: []const u8) Error!*anyopaque,
    close: *const fn (it: *anyopaque) void,
    /// Takes every message.
    handle: *const fn (it: *anyopaque, m: wl.Message) Error!void,
    /// Goes on with what is under way. True: a picture was shown.
    update: *const fn (it: *anyopaque, loop: *surface.Loop, now: u64) Error!bool,
    /// The window wants a frame. True: leave it to this one, now or soon. False: the processor paints it.
    paint: *const fn (it: *anyopaque, page: *const Page, now: u64) Error!bool,
    /// Last in an update: has the loop wait for what is still to come.
    wait: *const fn (it: *anyopaque, loop: *surface.Loop) Error!void,
    /// The window is hidden, and has been for a while: gives back what can be made again.
    rest: *const fn (it: *anyopaque) void,
};

/// What can go wrong for good. Trouble with the card isn't among it.
pub const Error = surface.loop.Error || surface.toplevel.Error || error{OutOfMemory};

/// What the window looks like now.
pub const Page = struct {
    list: *const draw.List,
    words: *text.Renderer,
    background: draw.Color,
    tone: draw.Tone,
    /// The corners and the outline, when the app draws them.
    chrome: ?*const surface.Chrome,
};

/// The card, through zui's painter.
pub const way: Way = .{
    .open = Card.open,
    .close = Card.close,
    .handle = Card.handle,
    .update = Card.update,
    .paint = Card.paint,
    .wait = Card.wait,
    .rest = Card.rest,
};

/// Where the painter of this login listens, if there is a place for that: `zui-painter` in the folder for sockets.
pub fn doorOf(environ: os.Environ) ?sys.Path {
    const folder = environ.folder("XDG_RUNTIME_DIR") orelse return null;
    return sys.Path.join(&.{ folder, "/zui-painter" }) catch null;
}

/// How long the painter, the compositor or the card may take over one step.
pub const patience_ns = 150 * std.time.ns_per_ms;

/// How many pictures a window has: one on the screen, one to paint.
const pictures = 2;

const Card = struct {
    gpa: std.mem.Allocator,
    window: *surface.Toplevel,
    door: sys.Path,
    /// What the compositor takes; null: nothing of this kind, so the processor paints for good.
    takes: ?dmabuf.Takes,
    link: ?gpu.Link = null,
    /// The painter has said hello, and which of its layouts the compositor takes.
    layouts: u64 = 0,
    format: draw.Format = .argb8888,
    maker: gpu.Maker,
    set: Set = .{},
    step: Step = .idle,
    /// When the step that is under way has taken too long.
    until: u64 = 0,
    /// The processor paints before this, and how often in a row that came to be.
    again_at: u64 = 0,
    troubles: u5 = 0,
    /// What the loop waits for, in `wait`.
    slots: [2]?usize = .{ null, null },

    /// A window's pictures on the card.
    const Set = struct {
        /// `wl_buffer`s; the first `count`.
        ids: [pictures]u32 = @splat(0),
        busy: [pictures]bool = @splat(false),
        count: u8 = 0,
        /// Their size. The window is the corner of it.
        room: [2]u32 = .{ 0, 0 },
        age: draw.BufferAge = .{},

        /// Whether the pictures do for a window of this size. `dragged`: a person has hold of its edge.
        fn holds(s: *const Set, size: [2]u32, roomy: bool, dragged: bool) bool {
            if (s.count == 0) return false;
            if (!roomy) return std.meta.eql(size, s.room);
            if (size[0] > s.room[0] or size[1] > s.room[1]) return false;
            // Nor when it has become much smaller. At most what `roomFor` gives, or it would ask for ever.
            const most = [2]u64{ sideFor(size[0], dragged), sideFor(size[1], dragged) };
            return @as(u64, s.room[0]) * s.room[1] <= most[0] * most[1];
        }

        /// A little larger than the window, and by a quarter of a side that grows while a person drags it: it does so at every
        /// picture, and new memory takes longer than painting.
        fn roomFor(s: *const Set, size: [2]u32, dragged: bool) [2]u32 {
            var out: [2]u32 = undefined;
            for (&out, size, s.room) |*to, side, had| {
                const most = sideFor(side, dragged);
                to.* = if (side > had) most else @min(had, most);
            }
            return out;
        }

        fn sideFor(side: u32, dragged: bool) u32 {
            return @min(std.mem.alignForward(u32, if (dragged) side + side / 4 else side, 64), gpu.Limits.window);
        }

        /// One the compositor doesn't have.
        fn free(s: *const Set) ?u8 {
            for (s.busy[0..s.count], 0..) |busy, i| if (!busy) return @intCast(i);
            return null;
        }

        /// What is on the screen stays there: the compositor has the memory, and nobody paints on it any more.
        fn drop(s: *Set, c: *wl.Conn) void {
            for (s.ids[0..s.count]) |id| wl.protocol.wl_buffer.destroy(c, id) catch {};
            s.* = .{};
        }
    };

    const Step = union(enum) {
        idle,
        /// The painter makes pictures of this size.
        asked: [2]u32,
        /// The compositor has been given the last of `handed`'s files, and says what it makes of it.
        making: struct { room: [2]u32, handed: gpu.Link.Buffers, of: dmabuf.Making },
        /// The painter takes in pictures for a frame that isn't made yet.
        bringing,
        painting: Job,
        drawing: struct { job: Job, fence: sys.fd_t },
    };

    const Job = struct { loan: surface.Loan, index: u8 };

    fn of(it: *anyopaque) *Card {
        return @ptrCast(@alignCast(it));
    }

    fn conn(c: *Card) *wl.Conn {
        return &c.window.surface.display.conn;
    }

    fn open(gpa: std.mem.Allocator, window: *surface.Toplevel, door: []const u8) Error!*anyopaque {
        const c = try gpa.create(Card);
        errdefer gpa.destroy(c);
        c.* = .{
            .gpa = gpa,
            .window = window,
            .door = try .from(door),
            .takes = try dmabuf.Takes.ask(window.surface.display),
            .maker = .init(gpa),
        };
        if (c.takes != null) c.connect(sys.monoNs());
        return c;
    }

    fn close(it: *anyopaque) void {
        const c = of(it);
        c.hangUp();
        c.maker.deinit();
        if (c.takes) |*t| t.deinit(c.conn());
        c.gpa.destroy(c);
    }

    fn connect(c: *Card, now: u64) void {
        c.link = gpu.Link.connect(c.door.slice()) catch return c.trouble(now);
    }

    /// Ends the conversation and everything that came of it. The window's next frame draws all of it.
    fn hangUp(c: *Card) void {
        switch (c.step) {
            .idle, .asked, .bringing => {},
            .making => |*k| {
                k.of.drop(c.conn());
                closeFrom(&k.handed, c.set.count + 1);
            },
            .painting => |*job| c.window.surface.takeBack(&job.loan),
            .drawing => |*d| {
                sys.close(d.fence);
                c.window.surface.takeBack(&d.job.loan);
            },
        }
        c.step = .idle;
        c.set.drop(c.conn());
        if (c.link) |*l| l.close();
        c.link = null;
        c.layouts = 0;
        c.maker.forget();
    }

    fn closeFrom(b: *const gpu.Link.Buffers, first: usize) void {
        for (b.each[@min(first, b.count)..b.count]) |h| sys.close(h.file);
    }

    /// The card is left alone for a second, then two, four, up to a minute.
    fn trouble(c: *Card, now: u64) void {
        // The last time is long past.
        if (now > c.again_at +| 2 * std.time.ns_per_min) c.troubles = 0;
        c.again_at = now + @min(@as(u64, std.time.ns_per_s) << c.troubles, std.time.ns_per_min);
        c.troubles +|= 1;
    }

    fn handle(it: *anyopaque, m: wl.Message) Error!void {
        const c = of(it);
        if (c.takes) |*t| try t.handle(c.conn(), m);
        if (m.is(wl.protocol.wl_buffer)) {
            for (c.set.ids[0..c.set.count], c.set.busy[0..c.set.count]) |id, *busy| if (id == m.id) {
                busy.* = false;
            };
            return;
        }
        const k = switch (c.step) {
            .making => |*k| k,
            else => return,
        };
        switch (try k.of.handle(c.conn(), m) orelse return) {
            .buffer => |id| {
                c.set.ids[c.set.count] = id;
                c.set.count += 1;
                if (c.set.count == k.handed.count) {
                    c.set.room = k.room;
                    c.step = .idle;
                } else {
                    // `give` writes where they lie.
                    const room = k.room;
                    const handed = k.handed;
                    try c.give(room, handed);
                }
            },
            .refused => {
                closeFrom(&k.handed, c.set.count + 1);
                c.step = .idle;
                c.hangUp();
                c.trouble(sys.monoNs());
            },
        }
    }

    /// Hands the next picture to the compositor.
    fn give(c: *Card, room: [2]u32, handed: gpu.Link.Buffers) Error!void {
        const h = handed.each[c.set.count];
        // The file is gone whatever happens, and so are those after it.
        errdefer closeFrom(&handed, c.set.count + 1);
        c.step = .idle;
        const making: dmabuf.Making = try .start(c.conn(), &c.takes.?, .{
            .file = h.file,
            .offset = h.offset,
            .stride = h.stride,
            .layout = h.layout,
            .width = room[0],
            .height = room[1],
            .format = c.format,
        });
        c.step = .{ .making = .{ .room = room, .handed = handed, .of = making } };
    }

    fn update(it: *anyopaque, loop: *surface.Loop, now: u64) Error!bool {
        const c = of(it);
        for (&c.slots) |*slot| if (slot.*) |i| {
            loop.remove(i);
            slot.* = null;
        };
        while (c.link) |*l| try c.hear(l.next() orelse break, now);
        const shown = try c.finish();
        if (c.step != .idle and now >= c.until) {
            c.hangUp();
            c.trouble(now);
        }
        return shown;
    }

    fn hear(c: *Card, event: gpu.Link.Event, now: u64) Error!void {
        switch (event) {
            .ready => {},
            .buffers => |b| {
                const room = switch (c.step) {
                    .asked => |room| room,
                    else => return b.close(),
                };
                c.step = .idle;
                c.set.drop(c.conn());
                // Nothing was asked for: they were given back.
                if (b.count == 0) return;
                c.until = now + patience_ns;
                try c.give(room, b);
            },
            .done => |d| switch (c.step) {
                .painting => |job| c.step = .{ .drawing = .{ .job = job, .fence = d.fence } },
                .bringing => {
                    sys.close(d.fence);
                    c.step = .idle;
                },
                else => sys.close(d.fence),
            },
            .refused => {
                switch (c.step) {
                    .painting => |*job| c.window.surface.takeBack(&job.loan),
                    else => {},
                }
                c.step = .idle;
                c.leave(now);
            },
            .gone => {
                c.hangUp();
                c.trouble(now);
            },
        }
    }

    /// The processor paints for a while, and the card's memory is free meanwhile.
    fn leave(c: *Card, now: u64) void {
        c.giveBack();
        c.trouble(now);
    }

    fn giveBack(c: *Card) void {
        // As a new one: it starts its marks afresh.
        c.maker.deinit();
        c.maker = .init(c.gpa);
        if (c.set.count == 0) return;
        c.set.drop(c.conn());
        const l = if (c.link) |*l| l else return;
        if (l.window(0, 0, 0, 0, 0)) {
            c.step = .{ .asked = .{ 0, 0 } };
            c.until = sys.monoNs() + patience_ns;
        }
    }

    /// Shows the picture, if the card is done with it.
    fn finish(c: *Card) Error!bool {
        const d = switch (c.step) {
            .drawing => |d| d,
            else => return false,
        };
        var fds = [_]linux.pollfd{.{ .fd = d.fence, .events = linux.POLL.IN, .revents = 0 }};
        try sys.poll(&fds, 0);
        if (fds[0].revents == 0) return false;
        sys.close(d.fence);
        c.step = .idle;
        if (!try c.window.show(&d.job.loan, c.set.ids[d.job.index], c.set.room)) return false;
        c.set.busy[d.job.index] = true;
        return true;
    }

    /// Whether the painter and the compositor can do with each other. What can't change is asked once.
    fn ready(c: *Card, now: u64) bool {
        const t = if (c.takes) |*t| t else return false;
        if (now < c.again_at) return false;
        if (c.link == null) c.connect(now);
        const l = if (c.link) |*l| l else return false;
        if (l.desk == null or !t.known) return false;
        if (c.layouts != 0) return true;
        // An opaque window says so, and what is behind it needn't be painted.
        const wanted = c.window.surface.options.format;
        for ([_]draw.Format{ wanted, .argb8888 }) |format| {
            c.format = format;
            c.layouts = if (t.sameCard(l.device)) t.mask(format, l.layouts()) else 0;
            if (c.layouts != 0) return true;
        }
        c.hangUp();
        t.deinit(c.conn());
        c.takes = null;
        return false;
    }

    fn paint(it: *anyopaque, page: *const Page, now: u64) Error!bool {
        const c = of(it);
        if (!c.ready(now)) return false;
        const s = &c.window.surface;
        switch (c.step) {
            .idle => {},
            .asked, .making, .bringing => return c.waits(),
            else => return true,
        }
        const size = try s.bufferSize();
        if (@max(size[0], size[1]) > gpu.Limits.window) return false;
        const l = &c.link.?;
        const roomy = s.fractionalMode();
        const dragged = c.window.states.resizing;
        if (!c.set.holds(size, roomy, dragged)) {
            const room = if (roomy) c.set.roomFor(size, dragged) else size;
            if (!l.window(0, room[0], room[1], pictures, c.layouts)) return false;
            c.step = .{ .asked = room };
            c.until = now + patience_ns;
            return c.waits();
        }
        // Both are with the compositor: it gives one back soon, and that wakes the loop.
        const index = c.set.free() orelse return true;
        const loan = try s.lend() orelse return true;
        if (loan.all) c.set.age.invalidate() else c.set.age.frame(&.{ .redraw = loan.changed });
        const area = c.set.age.take(index, size[0], size[1]).redraw.bounds();
        c.maker.tone = page.tone;
        const made = c.maker.make(l.room().?, page.list, page.words, .{
            .size = size,
            .scale = loan.scale,
            .area = area,
            .background = page.background,
            .edge = if (page.chrome) |chrome| c.edgeOf(chrome) else null,
            // While the processor paints as well, no picture of it may come late.
            .most = if (c.waits()) gpu.Limits.bytes else 1 << 20,
        }) catch |err| switch (err) {
            error.OutOfMemory => .cannot,
        };
        if (made == .cannot or !l.frame(0, index, &c.maker, if (made == .more) .{} else area)) {
            s.takeBack(&loan);
            c.leave(now);
            return false;
        }
        c.until = now + patience_ns;
        if (made == .more) {
            // By then the page may look different: it is asked for anew, and all of it, as this picture was taken for painted.
            s.takeBack(&loan);
            c.set.age.invalidate();
            c.step = .bringing;
            return c.waits();
        } else c.step = .{ .painting = .{ .loan = loan, .index = index } };
        return true;
    }

    /// While the card's pictures are on their way, or the photos on the page are, the processor goes on, if it has the window's own buffers
    /// still. That takes some 30 ms, with many photos 200, and a list that scrolls would stand still for it. Without them, both would have to be made.
    fn waits(c: *const Card) bool {
        return c.window.surface.pool.count == 0;
    }

    fn edgeOf(c: *const Card, chrome: *const surface.Chrome) ?gpu.maker.Edge {
        if (!surface.Chrome.rounded(c.window)) return null;
        const size = c.window.size();
        return .{
            .rect = .{ .x = 0, .y = 0, .w = @floatFromInt(size[0]), .h = @floatFromInt(size[1]) },
            .radius = chrome.radius,
            .exponent = chrome.exponent,
            .outline = chrome.outline,
        };
    }

    fn wait(it: *anyopaque, loop: *surface.Loop) Error!void {
        const c = of(it);
        if (c.link) |*l| c.slots[0] = try loop.add(l.fd, linux.POLL.IN);
        switch (c.step) {
            .idle => return,
            .drawing => |*d| c.slots[1] = try loop.add(d.fence, linux.POLL.IN),
            else => {},
        }
        loop.wakeAt(c.until);
    }

    fn rest(it: *anyopaque) void {
        const c = of(it);
        if (c.step == .idle) c.giveBack();
    }
};

test "the room for a window of any size holds it, whatever it had before, and goes when the window is much smaller" {
    const Set = Card.Set;
    var rng: os.fuzz.Rng = .init(7);
    for (0..20_000) |_| {
        const wide: u32 = if (rng.chance(50)) 300 else gpu.Limits.window;
        var set: Set = .{ .count = pictures, .room = .{ @intCast(64 * rng.below(wide / 64 + 1)), @intCast(64 * rng.below(wide / 64 + 1)) } };
        const size: [2]u32 = .{ @intCast(1 + rng.below(wide)), @intCast(1 + rng.below(wide)) };
        const dragged = rng.chance(50);
        set.room = set.roomFor(size, dragged);
        try std.testing.expect(set.holds(size, true, dragged));
        try std.testing.expect(set.room[0] % 64 == 0 and set.room[1] % 64 == 0);
    }
    const large: Set = .{ .count = pictures, .room = .{ 3840, 2176 } };
    try std.testing.expect(large.holds(.{ 3800, 2160 }, true, false) and !large.holds(.{ 3400, 2000 }, true, false));
    try std.testing.expect(large.holds(.{ 3400, 2000 }, true, true) and !large.holds(.{ 1920, 1080 }, true, true));
}

//! Pace by frame callbacks. Match asynchronous presentation reports by protocol object ID.
const std = @import("std");
const z = @import("zui");
const p = @import("presentation");
const m = @import("meter.zig");
const now = m.now;
const State = @import("main.zig").State;

pub fn run(init: std.process.Init, rows: []m.Sample, origin: u64, window: [2]u32, first_state: State, comptime view: fn (*z.Ui, *State) void) !void {
    const Runner = z.runner.Runner(State);
    const Handler = struct {
        /// `spare`: for a commit without a picture, which may follow or not. `went`: it did.
        const Pending = struct { id: u32, sample: *m.Sample, spare: bool = false, went: bool = false, stale: bool = false };
        runner: *Runner,
        display: *z.surface.Display,
        presentation: ?u32,
        /// Whose picture was committed last.
        last: ?*m.Sample = null,
        queue: [64]Pending = undefined,
        len: usize = 0,
        clock: ?u32 = null,

        callback: ?u64 = null,

        /// Asks for a receipt of the next commit. KWin keeps one for each window, and any commit replaces it: also
        /// zui's empty one, which answers "you are active now" a millisecond after the first picture. That picture
        /// was then reported as discarded, though it was shown (KWin 6.8.4, `SurfaceState::mergeInto`).
        fn ask(h: *@This(), sample: *m.Sample, spare: bool) !void {
            const id = h.presentation orelse return;
            if (h.len == h.queue.len) {
                if (!spare) m.count(.feedback_skipped, 1);
                return;
            }
            h.queue[h.len] = .{ .sample = sample, .spare = spare, .id = try p.wp_presentation.feedback(&h.display.conn, id, h.runner.window.surface.id) };
            h.len += 1;
        }
        /// Receipts still to come. A spare one counts only once its commit went out.
        fn owed(h: *const @This()) usize {
            var n: usize = 0;
            for (h.queue[0..h.len]) |q| n += @intFromBool(!q.spare or q.went);
            return n;
        }
        /// The next commit has a picture of its own: a spare receipt that no empty commit took is that one's.
        fn picture(h: *@This()) void {
            for (h.queue[0..h.len]) |*q| if (q.spare and !q.went) {
                q.stale = true;
            };
        }
        pub fn handle(h: *@This(), msg: z.wl.Message) !void {
            m.count(.messages, 1);
            if (msg.is(p.wp_presentation)) {
                h.clock = (try msg.decode(p.wp_presentation)).clock_id.clk_id;
                return;
            }
            if (msg.is(p.wp_presentation_feedback)) {
                const index = for (h.queue[0..h.len], 0..) |item, i| {
                    if (item.id == msg.id) break i;
                } else return error.UnknownFeedback;
                const current = m.active;
                defer m.active = current;
                const it = h.queue[index];
                m.active = it.sample;
                const known = it.sample.stamps[@backingInt(@as(m.Stamp, .presented))] != null;
                switch (try msg.decode(p.wp_presentation_feedback)) {
                    .sync_output => return,
                    .discarded => if (!it.spare) m.count(.discarded, 1),
                    .presented => |info| if (!it.stale and !(it.spare and known)) {
                        // Perhaps said of the commit with the picture, before this one's receipt came.
                        m.active.?.counts[@backingInt(@as(m.Count, .discarded))] = 0;
                        m.count(.presentation_flags, info.flags);
                        if (info.refresh > 0) m.active.?.put(.refresh_period, info.refresh);
                        // CLOCK_MONOTONIC is the only clock comparable with our local stamps.
                        if (h.clock == 1) {
                            const sec = (@as(u64, info.tv_sec_hi) << 32) | info.tv_sec_lo;
                            if (info.tv_nsec >= std.time.ns_per_s or sec >= std.math.maxInt(u64) / std.time.ns_per_s) return error.BadTimestamp;
                            m.active.?.stamp(.presented, sec * std.time.ns_per_s + info.tv_nsec);
                        }
                    },
                }
                if (!it.spare) m.active.?.stamp(.feedback, now());
                h.len -= 1;
                h.queue[index] = h.queue[h.len];
                return;
            }
            const s = &h.runner.window.surface;
            const was = s.frame_callback;
            try h.runner.handle(msg);
            if (was != 0 and s.frame_callback == 0) h.callback = now();
            // Toplevel.configure sets must_commit. Only Surface.answer clears
            // it during this handler, by queuing a commit with no new buffer.
            if (msg.id == h.runner.window.xdg_surface and msg.is(z.wl.protocol.xdg_surface)) {
                m.count(.configures, 1);
                if (!s.must_commit) {
                    m.count(.bare_commits, 1);
                    if (m.active) |row| row.stamp(.last_bare_commit, now());
                    if (h.last) |row| {
                        for (h.queue[0..h.len]) |*q| if (q.spare) {
                            q.went = true;
                        };
                        try h.ask(row, true);
                    }
                }
            }
        }
    };
    rows[0].activate(origin);
    const before = now();
    var display: z.surface.Display = undefined;
    try display.init(.of(init.minimal.environ));
    defer display.deinit();
    m.finish(.display, before);
    const presentation = try display.globals.bind(&display.conn, p.wp_presentation, 1);
    var state = first_state;
    var runner: Runner = undefined;
    const setup = now();
    try runner.init(init.gpa, &display, &state, .{ .size = window, .view = view, .title = "ZUI measurement", .motion = false }, &z.ui.Theme.dark);
    defer runner.deinit();
    m.finish(.runner, setup);
    var handler: Handler = .{ .runner = &runner, .display = &display, .presentation = presentation };
    var loop = z.surface.Loop.init(&display.conn);
    const s = &runner.window.surface;
    var previous_callback: ?u64 = null;
    var period: u64 = std.time.ns_per_s / 60;

    for (rows, 0..) |*row, i| {
        if (i != 0) row.* = .{};
        row.activate(if (i == 0) origin else now());
        m.count(.presentation_available, @intFromBool(presentation != null));

        handler.callback = null;
        var committed: ?u64 = null;
        var input: ?u64 = null;
        // A person clicks at any moment: here at each part of a refresh equally often (steps of the golden
        // ratio), a whole refresh after the last picture, when the app is at rest.
        const due = if (state.scene == .anytime and i > 0) now() + period + (i * 618_034 % 1_000_000) * period / 1_000_000 else 0;
        while (true) {
            const dispatch = now();
            try loop.dispatch(&handler);
            m.finish(.dispatch, dispatch);
            if (runner.closing) return error.WindowClosed;
            if (committed != null and handler.callback != null) break;
            if (committed == null and s.configured and now() >= due) {
                if (i == 0) row.stamp(.configure, now());
                const work = now();
                if (i > 0 and state.scene == .drag) {
                    // Fingers on a touchpad, 1200 pixels a second.
                    input = now();
                    try state.top.jump(@as(f64, @floatFromInt(input.? - origin)) * 1200 / std.time.ns_per_s);
                    runner.ui.refresh();
                } else if (i > 0) {
                    const c = (runner.ui.find(.button, "Change") orelse return error.MissingButton).center();
                    const pt: z.ui.event.Press = .{ .x = c[0], .y = c[1] };
                    input = now();
                    _ = runner.ui.input(.{ .pointer_move = .{ .x = pt.x, .y = pt.y } });
                    _ = runner.ui.input(.{ .pointer_press = pt });
                    _ = runner.ui.input(.{ .pointer_release = pt });
                }
                handler.picture();
                try handler.ask(row, false);
                const builds = runner.builds;
                try runner.update(&loop);
                committed = if (row.stamps[@backingInt(m.Stamp.committed)]) |elapsed| row.origin + elapsed else now();
                row.commit_at = committed.?;
                row.input_at = input;
                m.finish(.work, work);
                if (runner.presents != i + 1 or state.clicks != if (state.scene == .drag) 0 else i) return error.MissingCommit;
                handler.last = row;
                try handler.ask(row, true);
                const size = try s.bufferSize();
                m.describe(&runner.ui, size[0], size[1], runner.builds - builds);
                m.count(.click_count, state.clicks);
                const flush = now();
                try display.conn.flush();
                m.finish(.flush, flush);
            }
            const wait = now();
            if (wait - row.origin > 3 * std.time.ns_per_s) return error.FrameTimeout;
            loop.wakeAt(if (committed == null and due > wait) due else wait + 250 * std.time.ns_per_ms);
            try loop.wait();
            m.finish(.wait, wait);
        }
        if (handler.clock) |id| m.count(.clock_id, id);
        const cb = handler.callback.?;
        row.stamp(.callback, cb);
        if (previous_callback) |last| row.put(.callback_gap, cb - last);
        previous_callback = cb;
        if (row.stamps[@backingInt(@as(m.Stamp, .refresh_period))]) |p_ns| period = p_ns;
        if (input) |at| {
            row.put(.input_to_commit, committed.? - at);
            if (row.stamps[@backingInt(@as(m.Stamp, .pixels_ready))]) |v| row.put(.input_to_pixels, row.origin + v - at);
        }
    }
    // Only the trailing reports may need an extra wait. Keep it out of the frame timings.
    m.active = null;
    const until = now() + 250 * std.time.ns_per_ms;
    while (handler.owed() > 0 and now() < until) {
        loop.wakeAt(until);
        try loop.wait();
        try loop.dispatch(&handler);
    }
    for (handler.queue[0..handler.len]) |pending| if (!pending.spare) {
        m.active = pending.sample;
        m.count(.feedback_timeout, 1);
    };
    var previous_present: ?u64 = null;
    var first = true;
    for (rows, 0..) |*row, i| {
        const elapsed = row.stamps[@backingInt(m.Stamp.presented)] orelse continue;
        const at = row.origin + elapsed;
        if (first) {
            m.active = &rows[0];
            m.count(.first_presented_index, i);
            rows[0].stamp(.first_presented, at);
            first = false;
        }
        if (at >= row.commit_at) row.put(.commit_to_present, at - row.commit_at);
        if (row.input_at) |from| if (at >= from) {
            row.put(.input_to_present, at - from);
        };
        if (previous_present) |last| if (at >= last) {
            row.put(.presentation_gap, at - last);
        };
        previous_present = at;
    }
    m.active = null;
}

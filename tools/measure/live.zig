//! Pace by frame callbacks. Match asynchronous presentation reports by protocol object ID.
const std = @import("std");
const z = @import("zui");
const p = @import("presentation");
const m = @import("meter.zig");
const now = m.now;

pub fn run(init: std.process.Init, rows: []m.Sample, origin: u64, comptime State: type, comptime view: fn (*z.Ui, *State) void) !void {
    const Runner = z.runner.Runner(State);
    const Handler = struct {
        const Pending = struct { id: u32, sample: *m.Sample };
        runner: *Runner,
        queue: [32]Pending = undefined,
        len: usize = 0,
        clock: ?u32 = null,

        callback: ?u64 = null,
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
                m.active = h.queue[index].sample;
                switch (try msg.decode(p.wp_presentation_feedback)) {
                    .sync_output => return,
                    .discarded => m.count(.discarded, 1),
                    .presented => |info| {
                        m.count(.discarded, 0);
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
                m.active.?.stamp(.feedback, now());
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
    var state: State = .{ .scene = .live };
    var runner: Runner = undefined;
    const setup = now();
    try runner.init(init.gpa, &display, &state, .{ .size = .{ 480, 460 }, .view = view, .title = "ZUI measurement", .motion = false }, &z.ui.Theme.dark);
    defer runner.deinit();
    m.finish(.runner, setup);
    var handler: Handler = .{ .runner = &runner };
    var loop = z.surface.Loop.init(&display.conn);
    const s = &runner.window.surface;
    var previous_callback: ?u64 = null;

    for (rows, 0..) |*row, i| {
        if (i != 0) row.* = .{};
        row.activate(if (i == 0) origin else now());
        m.count(.presentation_available, @intFromBool(presentation != null));

        handler.callback = null;
        var committed: ?u64 = null;
        var input: ?u64 = null;
        while (true) {
            const dispatch = now();
            try loop.dispatch(&handler);
            m.finish(.dispatch, dispatch);
            if (runner.closing) return error.WindowClosed;
            if (committed != null and handler.callback != null) break;
            if (committed == null and s.configured) {
                if (i == 0) row.stamp(.configure, now());
                const work = now();
                if (i > 0) {
                    const c = (runner.ui.find(.button, "Change") orelse return error.MissingButton).center();
                    const pt: z.ui.event.Press = .{ .x = c[0], .y = c[1] };
                    input = now();
                    _ = runner.ui.input(.{ .pointer_move = .{ .x = pt.x, .y = pt.y } });
                    _ = runner.ui.input(.{ .pointer_press = pt });
                    _ = runner.ui.input(.{ .pointer_release = pt });
                }
                if (presentation) |id| {
                    if (handler.len == handler.queue.len) {
                        m.count(.feedback_skipped, 1);
                    } else {
                        handler.queue[handler.len] = .{ .sample = row, .id = try p.wp_presentation.feedback(&display.conn, id, s.id) };
                        handler.len += 1;
                    }
                }
                const builds = runner.builds;
                try runner.update(&loop);
                committed = if (row.stamps[@backingInt(m.Stamp.committed)]) |elapsed| row.origin + elapsed else now();
                row.commit_at = committed.?;
                row.input_at = input;
                m.finish(.work, work);
                if (runner.presents != i + 1 or state.clicks != i) return error.MissingCommit;
                const size = try s.bufferSize();
                m.describe(&runner.ui, size[0], size[1], runner.builds - builds);
                m.count(.click_count, state.clicks);
                const flush = now();
                try display.conn.flush();
                m.finish(.flush, flush);
            }
            const wait = now();
            if (wait - row.origin > 3 * std.time.ns_per_s) return error.FrameTimeout;
            loop.wakeAt(wait + 250 * std.time.ns_per_ms);
            try loop.wait();
            m.finish(.wait, wait);
        }
        if (handler.clock) |id| m.count(.clock_id, id);
        const cb = handler.callback.?;
        row.stamp(.callback, cb);
        if (previous_callback) |last| row.put(.callback_gap, cb - last);
        previous_callback = cb;
        if (input) |at| {
            row.put(.input_to_commit, committed.? - at);
            if (row.stamps[@backingInt(@as(m.Stamp, .pixels_ready))]) |v| row.put(.input_to_pixels, row.origin + v - at);
        }
    }
    // Only the trailing reports may need an extra wait. Keep it out of the frame timings.
    m.active = null;
    const until = now() + 250 * std.time.ns_per_ms;
    while (handler.len > 0 and now() < until) {
        loop.wakeAt(until);
        try loop.wait();
        try loop.dispatch(&handler);
    }
    for (handler.queue[0..handler.len]) |pending| {
        m.active = pending.sample;
        m.count(.feedback_timeout, 1);
    }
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

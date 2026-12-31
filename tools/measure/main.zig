//! Each invocation measures one scene in a fresh process.
const std = @import("std");
const z = @import("zui");
pub const zui_metrics = @import("meter.zig");
const m = zui_metrics;
const now = m.now;
const Case = enum { unchanged, click, motion, pictures, partial, full, text, icons, shadows, resize, scroll, long, blur, live, anytime, drag, gpu };
pub const State = struct {
    scene: Case,
    value: u32 = 0,
    clicks: u32 = 0,
    checked: bool = false,
    /// How far the list is scrolled.
    top: z.motion.Track = .{},
};

/// The list of `scroll`, `long` and `drag`: a file manager's rows.
const list_rows = 4096;
const row_high = 26;

/// `long` builds every row, the others only those that show.
fn files(ui: *z.Ui, s: *State) !void {
    const l = &ui.list;
    const size = ui.info.size;
    const area: z.draw.Rect = .{ .x = 12, .y = 150, .w = @as(f32, @floatFromInt(size[0])) - 24, .h = @as(f32, @floatFromInt(size[1])) - 162 };
    // In whole device pixels, as our apps do it. By parts of one, a row's boxes and letters go to the next
    // pixel in different frames, and then `draw.shift` finds nothing to move: all of it is drawn anew.
    const scale = ui.info.scale;
    const top = scale.snap(ui.follow(&s.top).value) / scale.factor();
    const first: usize = if (s.scene == .long) 0 else @trunc(top / row_high);
    const last: usize = if (s.scene == .long) list_rows else @min(list_rows, first + @as(usize, @trunc(area.h / row_high)) + 2);
    try l.pushClip(area);
    for (first..last) |i| {
        const y = area.y + @as(f32, @floatFromInt(i * row_high)) - top;
        try l.element(1000 + i);
        if (i % 2 == 0) try l.box(.{ .x = area.x, .y = y, .w = area.w, .h = row_high }, .{ .fill = .hexAlpha(0xffffff, 0.04), .radius = 5 }, null);
        try l.box(.{ .x = area.x + 8, .y = y + 5, .w = 16, .h = 16 }, .{ .fill = .hex(0x458fff), .radius = 4 }, null);
        var buf: [64]u8 = undefined;
        const name = std.fmt.bufPrint(&buf, "Holiday picture {d}.png", .{i * 7919 % 10007}) catch unreachable;
        _ = try z.text.addText(l, ui.fonts, .{ .face = 0, .size = 13 }, area.x + 34, y + 18, .white, name, area.w / 2);
        const much = std.fmt.bufPrint(&buf, "{d}.{d} MB", .{ i * 31 % 90, i % 10 }) catch unreachable;
        _ = try z.text.addText(l, ui.fonts, .{ .face = 0, .size = 13 }, area.x + area.w * 0.72, y + 18, .hex(0x9aa4b2), much, area.w / 4);
    }
    try l.popClip();
    try l.element(999);
    try l.box(.{ .x = area.right() - 6, .y = area.y + top * (area.h - 60) / (list_rows * row_high - area.h), .w = 5, .h = 60 }, .{ .fill = .hexAlpha(0xffffff, 0.4), .radius = 2.5 }, null);
}

/// Three rows for a step of the wheel, over 130 ms, as Buzz does it.
fn wheel(s: *State, at: u64) !void {
    try s.top.tween(s.top.target + 3 * row_high, 130 * std.time.ns_per_ms, .ease_out, at);
}

fn view(ui: *z.Ui, s: *State) void {
    ui.column(.{ .pad = 12, .gap = 6 });
    defer ui.end();
    ui.heading("ZUI measurements");
    ui.label("Updates {d}", .{s.value});
    if (ui.button("Change", .{ .kind = .primary })) s.clicks += 1;
    ui.label("Clicks {d}", .{s.clicks});
    // What fills a window of 480 x 460 fills a larger one as well.
    const w: f32 = @floatFromInt(ui.info.size[0]);
    const h: f32 = @floatFromInt(ui.info.size[1]);
    switch (s.scene) {
        .scroll, .long, .drag => files(ui, s) catch |e| return ui.fail(e),
        .pictures => {
            const pixels = struct {
                const data = [_]u32{ 0xff202060, 0xff998855, 0xff118877, 0xffbb2255 };
            };
            var g: z.draw.canvas.Gradient = .{ .rect = .{ .x = 12, .y = 164, .w = w - 32, .h = h - 200 }, .radius = 16, .angle = 40, .stop_count = 2 };
            g.stops[0..2].* = .{ .{ .at = 0, .color = .hex(0x1b4ca0) }, .{ .at = 1, .color = .hex(0xdb8a3b) } };
            ui.list.gradient(g) catch |e| return ui.fail(e);
            ui.list.image(.{ .rect = .{ .x = 50, .y = 185, .w = w - 300, .h = h - 300 }, .image = .{ .pixels = &pixels.data, .width = 2, .height = 2, .id = 9 }, .radius = 16 }) catch |e| return ui.fail(e);
        },
        .text => for (0..15 + @as(usize, @trunc((h - 460) / 24))) |i| {
            const words = "    Window manager and display settings    125%".*;
            const wide: [10]@TypeOf(words) = @splat(words);
            ui.label("Row {d}{s}", .{ i, std.mem.sliceAsBytes(wide[0 .. ui.info.size[0] / 400]) });
        },
        .icons, .shadows => {
            const arrow = [_][2]f32{ .{ 3, 2 }, .{ 13.5, 8 }, .{ 3, 14 }, .{ 6, 8 } };
            const across: usize = @trunc((w - 36) / 44);
            for (0..across * @as(usize, @trunc((h - 180) / 43))) |i| {
                const rect: z.draw.Rect = .{ .x = 18 + @as(f32, @floatFromInt(i % across)) * 44, .y = 161 + @as(f32, @floatFromInt(i / across)) * 43, .w = 26, .h = 26 };
                ui.list.element(1000 + i) catch |e| return ui.fail(e);
                if (s.scene == .icons) {
                    ui.list.path(rect, .{ 16, 16 }, &.{&arrow}, .{ .fill = .hex(0x458fff), .closed = true }) catch |e| return ui.fail(e);
                } else ui.list.box(rect, .{ .radius = 6, .fill = .hex(0x5584ad) }, .{ .dy = 3, .blur = 10, .color = .hexAlpha(0, 0.6) }) catch |e| return ui.fail(e);
            }
        },
        else => {
            ui.flex(.{ .w = .grow, .gap = 8 });
            defer ui.end();
            _ = ui.toggle("Show details", &s.checked);
            for (0..4) |_| ui.paragraph("A flexible row with enough words to wrap at the edge of this window.", .{});
        },
    }
}
const A = std.testing.FailingAllocator;
fn cpu(gpa: std.mem.Allocator, rows: []m.Sample, scene: Case, scale: u32, size: [2]u32, origin: u64) !void {
    var alloc = A.init(gpa, .{});
    var h: z.ui.testing.Harness = undefined;
    var state: State = .{ .scene = scene };
    for (rows, 0..) |*row, i| {
        const calls = alloc.alloc_index + alloc.resize_index;
        const bytes = alloc.allocated_bytes;
        const freed = alloc.freed_bytes;
        if (i != 0) row.* = .{};
        const t = now();
        row.activate(if (i == 0) origin else t);
        if (i == 0) {
            try h.init(alloc.allocator(), .{ .size = size, .scale = .{ .per120 = scale }, .check_every_frame = false });
            m.finish(.init, t);
        }
        errdefer h.deinit();
        h.advance(16 * std.time.ns_per_ms);
        if (i != 0) switch (scene) {
            .unchanged => {},
            .click => try h.click("Change"),
            .partial => state.value += 1,
            // A turn of the wheel now and then, then a quick spin.
            .scroll, .long => if (i % 8 == 1 or (i % 64 > 32 and i % 2 == 1)) try wheel(&state, h.now),
            .motion => if (i % 8 == 1) {
                const pos = (try h.button("Change")).center();
                if (i % 16 == 1) h.move(pos[0], pos[1]) else h.move(0, 0);
            },
            .resize => {
                const before = now();
                try h.resize(if (i % 2 == 1) .{ size[0] - 100, size[1] } else size);
                m.finish(.resize, before);
            },
            else => h.ui.invalidate(),
        };
        const builds = h.frames;
        for (0..h.ui.buildLimit()) |_| {
            const out = try h.frame(view, &state);
            m.count(.damage_pixels, out.damage.area());
            m.count(.redraw_pixels, out.change.todo.redraw.area());
            m.count(.redraw_rects, out.change.todo.redraw.items().len);
            m.count(.moves, @intFromBool(out.change.todo.move != null));
            if (!h.ui.needs) break;
        }
        m.finish(.work, t);
        if (scene == .click and i != 0) {
            if (state.clicks != i) return error.WrongClickCount;
            row.put(.input_to_pixels, now() - t);
        }
        m.describe(&h.ui, h.width, h.height, h.frames - builds);
        m.count(.click_count, state.clicks);
        m.count(.allocs_or_resizes, alloc.alloc_index + alloc.resize_index - calls);
        m.count(.allocated_bytes, alloc.allocated_bytes - bytes);
        m.count(.freed_bytes, alloc.freed_bytes - freed);
        m.count(.outstanding_bytes, alloc.allocated_bytes - alloc.freed_bytes);
        m.active = null;
        if (i + 1 == rows.len) {
            try h.expectFullRedraw();
            const before = now();
            h.deinit();
            m.active = row;
            m.finish(.teardown, before);
            m.active = null;
        }
    }
    if (alloc.allocated_bytes != alloc.freed_bytes) return error.UnbalancedAllocator;
}
fn blur(gpa: std.mem.Allocator, rows: []m.Sample, scale: u32) !void {
    const w = 240 * scale / 120;
    const n = w * w;
    const src = try gpa.alloc(u32, n);
    defer gpa.free(src);
    const dst = try gpa.alloc(u8, n);
    defer gpa.free(dst);
    const scratch = try gpa.alloc(u8, n);
    defer gpa.free(scratch);
    for (src, 0..) |*x, i| x.* = if (i % w < w / 2) 0xff000000 else 0;
    for (rows) |*row| {
        const t = now();
        row.* = .{};
        row.activate(t);
        z.draw.dither.blurAlpha(src, w, w, @as(f32, @floatFromInt(scale)) / 24, dst, scratch);
        m.finish(.blur_alpha, t);
        m.finish(.work, t);
        m.count(.width_px, w);
        m.count(.height_px, w);
        std.mem.doNotOptimizeAway(dst);
    }
}
pub fn main(init: std.process.Init) !void {
    const origin = now();
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len == 2 and std.mem.eql(u8, args[1], "mode")) return z.os.sys.writeAll(1, @tagName(@import("builtin").mode));
    if (args.len != 6 and args.len != 7) return error.ExpectedSceneSamplesScaleSize;
    const scene = std.meta.stringToEnum(Case, args[1]) orelse return error.BadScene;
    const n = try std.fmt.parseInt(usize, args[2], 10);
    const scale = try std.fmt.parseInt(u32, args[3], 10);
    const size = [2]u32{ try std.fmt.parseInt(u32, args[4], 10), try std.fmt.parseInt(u32, args[5], 10) };
    if (n == 0 or n > 10000 or scale < 120 or scale > 240) return error.BadRange;
    if (size[0] < 480 or size[1] < 460 or size[0] > 4096 or size[1] > 4096) return error.BadSize;
    const rows = try init.gpa.alloc(m.Sample, n);
    defer init.gpa.free(rows);
    rows[0] = .{};
    defer m.active = null;
    switch (scene) {
        .blur => try blur(init.gpa, rows, scale),
        .gpu => try @import("gpu.zig").run(init.gpa, rows, origin),
        .live, .anytime, .drag => try @import("live.zig").run(init, rows, origin, size, .{ .scene = scene }, view),
        else => try cpu(init.gpa, rows, scene, scale, size, origin),
    }
    m.active = &rows[0];
    m.count(.detail, @intFromBool(m.enabled));
    if (args.len == 7) {
        const exec = try std.fmt.parseInt(u64, args[6], 10);
        m.count(.launch_to_main_us, origin / 1000 - exec);
    }
    m.active = &rows[rows.len - 1];
    const linux = std.os.linux;
    var usage: linux.rusage = undefined;
    if (linux.getrusage(0, &usage) == 0) {
        m.count(.user_cpu_us, @intCast(usage.utime.sec * 1000000 + usage.utime.usec));
        m.count(.system_cpu_us, @intCast(usage.stime.sec * 1000000 + usage.stime.usec));

        m.count(.minor_faults, @intCast(usage.minflt));
        m.count(.major_faults, @intCast(usage.majflt));
        m.count(.voluntary_switches, @intCast(usage.nvcsw));
        m.count(.involuntary_switches, @intCast(usage.nivcsw));
    }
    memory();
    m.active = null;
    for (rows, 0..) |*row, i| try row.output(i, origin);
}

// VmHWM belongs to this executable. getrusage.maxrss can include the launcher before exec.
fn memory() void {
    const sys = z.os.sys;
    const fd = sys.open("/proc/self/status", .{ .CLOEXEC = true }, 0) catch return;
    defer sys.close(fd);
    var buf: [8192]u8 = undefined;
    const n = sys.read(fd, &buf) catch return;
    var lines = std.mem.tokenizeScalar(u8, buf[0..n], '\n');
    while (lines.next()) |line| {
        var parts = std.mem.tokenizeAny(u8, line, " \t:");
        const key = parts.next() orelse continue;
        const val = std.fmt.parseInt(u64, parts.next() orelse continue, 10) catch continue;
        if (std.mem.eql(u8, key, "VmHWM")) m.count(.peak_rss_kib, val);
        if (std.mem.eql(u8, key, "VmRSS")) m.count(.rss_kib, val);
        if (std.mem.eql(u8, key, "RssAnon")) m.count(.private_anon_kib, val);
    }
}

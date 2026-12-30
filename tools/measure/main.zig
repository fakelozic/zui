//! Each invocation measures one scene in a fresh process.
const std = @import("std");
const z = @import("zui");
pub const zui_metrics = @import("meter.zig");
const m = zui_metrics;
const now = m.now;
const Case = enum { unchanged, click, motion, pictures, partial, full, text, icons, shadows, resize, blur, live, gpu };
const State = struct { scene: Case, value: u32 = 0, clicks: u32 = 0, checked: bool = false };

fn view(ui: *z.Ui, s: *State) void {
    ui.column(.{ .pad = 12, .gap = 6 });
    defer ui.end();
    ui.heading("ZUI measurements");
    ui.label("Updates {d}", .{s.value});
    if (ui.button("Change", .{ .kind = .primary })) s.clicks += 1;
    ui.label("Clicks {d}", .{s.clicks});
    switch (s.scene) {
        .pictures => {
            const pixels = struct {
                const data = [_]u32{ 0xff202060, 0xff998855, 0xff118877, 0xffbb2255 };
            };
            var g: z.draw.canvas.Gradient = .{ .rect = .{ .x = 12, .y = 164, .w = 448, .h = 260 }, .radius = 16, .angle = 40, .stop_count = 2 };
            g.stops[0..2].* = .{ .{ .at = 0, .color = .hex(0x1b4ca0) }, .{ .at = 1, .color = .hex(0xdb8a3b) } };
            ui.list.gradient(g) catch |e| return ui.fail(e);
            ui.list.image(.{ .rect = .{ .x = 50, .y = 185, .w = 180, .h = 160 }, .image = .{ .pixels = &pixels.data, .width = 2, .height = 2, .id = 9 }, .radius = 16 }) catch |e| return ui.fail(e);
        },
        .text => for (0..15) |i| ui.label("Row {d}    Window manager and display settings    125%", .{i}),
        .icons, .shadows => {
            const arrow = [_][2]f32{ .{ 3, 2 }, .{ 13.5, 8 }, .{ 3, 14 }, .{ 6, 8 } };
            for (0..60) |i| {
                const rect: z.draw.Rect = .{ .x = 18 + @as(f32, @floatFromInt(i % 10)) * 44, .y = 161 + @as(f32, @floatFromInt(i / 10)) * 43, .w = 26, .h = 26 };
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
fn cpu(gpa: std.mem.Allocator, rows: []m.Sample, scene: Case, scale: u32, origin: u64) !void {
    var alloc = A.init(gpa, .{});
    var h: z.ui.testing.Harness = undefined;
    var state: State = .{ .scene = scene };
    const size = [2]u32{ 480, 460 };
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
            .motion => if (i % 8 == 1) {
                const pos = (try h.button("Change")).center();
                if (i % 16 == 1) h.move(pos[0], pos[1]) else h.move(0, 0);
            },
            .resize => {
                const before = now();
                try h.resize(if (i % 2 == 1) .{ 380, 460 } else size);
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
    if (args.len != 4 and args.len != 5) return error.ExpectedSceneSamplesScale;
    const scene = std.meta.stringToEnum(Case, args[1]) orelse return error.BadScene;
    const n = try std.fmt.parseInt(usize, args[2], 10);
    const scale = try std.fmt.parseInt(u32, args[3], 10);
    if (n == 0 or n > 10000 or scale < 120 or scale > 240) return error.BadRange;
    const rows = try init.gpa.alloc(m.Sample, n);
    defer init.gpa.free(rows);
    rows[0] = .{};
    defer m.active = null;
    switch (scene) {
        .blur => try blur(init.gpa, rows, scale),
        .gpu => try @import("gpu.zig").run(init.gpa, rows, origin),
        .live => try @import("live.zig").run(init, rows, origin, State, view),
        else => try cpu(init.gpa, rows, scene, scale, origin),
    }
    m.active = &rows[0];
    m.count(.detail, @intFromBool(m.enabled));
    if (args.len == 5) {
        const exec = try std.fmt.parseInt(u64, args[4], 10);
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

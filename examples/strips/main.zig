//! strips: a list of a million rows that the desktop scrolls (`strips.zig`), for large windows: at 4K
//! a picture of the whole window is 33 MB, and copying it for every step of a scroll takes longer
//! than a 120 Hz screen gives.
//!
//! Turn the wheel, click a row; F switches to one picture of the whole window and back.
//!
//! `strips --scroll 10 360` moves it 10 device pixels for each of 360 pictures, two thirds of them
//! down and the rest up, says how long each took this program, and stays open. `--flat` does it with one picture.
//! docs/research-2026-12-31-strips.md has what came of comparing the two.

const std = @import("std");
const zui = @import("zui");
const strips = @import("strips.zig");

/// Less memory in every thread (see `zui.os.signal_stack_size`).
pub const std_options: std.Options = .{ .signal_stack_size = zui.os.signal_stack_size };

const draw = zui.draw;
const text = zui.text;
const surface = zui.surface;
const input = zui.input;
const wl = zui.wl;

const rows: u64 = 1_000_000;
/// Logical pixels.
const row_high = 26;
const header_high = 56;
const bar_wide = 14;
const ground: draw.Color = .hex(0x1c1f26);
const accent: draw.Color = .hex(0x458fff);

/// What the window shows, and what draws it.
pub const App = struct {
    display: *surface.Display,
    fonts: *const text.Fonts,
    renderer: *text.Renderer,
    list: *draw.List,
    window: *surface.Toplevel,
    seat: *input.Seat,
    strips: strips.Strips,
    /// One picture of the whole window, whatever is possible.
    flat: bool = false,
    closing: bool = false,

    /// Where the content is, in logical pixels, and the device row on top in the last picture.
    scroll: zui.motion.Track,
    top: u64 = 0,
    /// The last picture was flat, with this on top.
    flat_top: ?u64 = null,
    pointer: ?[2]f32 = null,
    /// It moved since the last picture.
    pointed: bool = false,
    hover: ?u64 = null,
    selected: ?u64 = null,
    dirty: bool = true,

    script: ?Script = null,

    /// Scrolling by itself, to measure.
    const Script = struct {
        by: u64,
        /// How long each picture took this program, and how long after the one before it came, in µs.
        work: []u32,
        gaps: []u32,
        done: usize = 0,
        last: u64 = 0,
    };

    /// For `Conn.roundtrip`, which passes on the messages it reads.
    pub const HandleError = anyerror;

    /// Every Wayland message.
    pub fn handle(app: *App, m: wl.Message) HandleError!void {
        _ = try app.display.handle(m);
        if (app.strips.handle(m)) return;
        if (try app.window.handle(m)) |event| switch (event) {
            .close => app.closing = true,
            else => {},
        };
        if (try app.seat.handle(m)) |event| switch (event) {
            .pointer => |f| try app.point(f),
            .key => |k| if (k.state == .pressed and k.key == .f) {
                app.flat = !app.flat;
                app.dirty = true;
            },
            else => {},
        };
    }

    /// What the pointer did: where it is, a turn of the wheel, a click.
    pub fn point(app: *App, f: input.Frame) !void {
        if (f.left != 0) app.pointer = null else if (f.surface == app.window.surface.id) app.pointer = .{ f.x, f.y };
        app.pointed = app.pointed or f.moved or f.left != 0;
        const steps = f.scroll.steps120[1];
        const by: f64 = if (steps != 0) @as(f64, @floatFromInt(steps)) * 3 * row_high / 120 else f.scroll.dy;
        if (by != 0) {
            const to = std.math.clamp(app.scroll.target + by, 0, app.furthest());
            if (steps != 0) try app.scroll.to(to, zui.os.sys.monoNs()) else try app.scroll.jump(to);
        }
        for (f.buttons()) |b| if (b.pressed and b.code == input.pointer.button.left) {
            if (app.rowAt(.{ b.x, b.y })) |row| app.pick(row);
        };
    }

    /// Selects `row`.
    pub fn pick(app: *App, row: u64) void {
        app.look(app.selected);
        app.selected = row;
        app.look(row);
    }

    /// After the messages: where everything is now, and a picture if one is due.
    pub fn update(app: *App, loop: *surface.Loop) !void {
        if (app.closing) return loop.stop();
        const now = zui.os.sys.monoNs();
        const own = &app.window.surface;
        _ = own.check(now);
        app.strips.check(now);
        loop.wakeAt(own.deadline());
        loop.wakeAt(app.strips.deadline());
        if (!own.configured or own.waiting() or (app.window.states.suspended and !own.must_commit)) return;

        const place = app.scroll.state(now).value;
        const top = if (app.script) |sc| app.scripted(sc) else device(own.wanted(), @min(place, app.furthest()));
        const moved = top != app.top;
        if (moved) {
            const thumb = app.thumbTop();
            app.top = top;
            if (app.thumbTop() != thumb) app.strips.changedPiece(1);
            app.dirty = true;
        }
        // While the list runs under a pointer that stands still, the light stays on its row: going from row to row
        // it can't be made out, and would cost a new strip or two for nearly every picture.
        const runs = app.scroll.sample(now).next == .frame;
        if (runs) app.dirty = true; // also when this step was less than a pixel
        if (!moved and !runs and app.script == null or app.pointed) {
            app.pointed = false;
            const hover = if (app.pointer) |at| app.rowAt(at) else null;
            if (hover != app.hover) {
                app.look(app.hover);
                app.look(hover);
                app.hover = hover;
            }
        }
        if (!app.dirty and !app.window.wantsFrame()) return;
        if (!try app.picture()) return;
        app.dirty = false;
        if (app.script) |*sc| {
            try app.display.conn.flush();
            sc.work[sc.done] = @intCast((zui.os.sys.monoNs() - now) / 1000);
            sc.gaps[sc.done] = if (sc.done == 0) 0 else @intCast((now - sc.last) / 1000);
            sc.last = now;
            sc.done += 1;
            app.dirty = true;
            if (sc.done == sc.work.len) app.report(sc.work, sc.gaps);
        }
    }

    /// Row `row` looks different.
    fn look(app: *App, row: ?u64) void {
        const r = row orelse return;
        const scale = app.window.surface.wanted();
        app.strips.changed(rowTop(scale, r), rowTop(scale, r + 1));
        app.flat_top = null;
        app.dirty = true;
    }

    fn furthest(app: *const App) f64 {
        return @floatFromInt(rows * row_high -| (app.window.size()[1] -| header_high));
    }

    /// The row at `at`, in logical pixels of the window. Null beside the list.
    pub fn rowAt(app: *const App, at: [2]f32) ?u64 {
        const l = app.layout();
        if (at[1] < @as(f32, @floatFromInt(l.pane[1])) or at[0] >= @as(f32, @floatFromInt(l.pane[2]))) return null;
        const y = @as(f64, @floatFromInt(app.top)) / app.window.surface.wanted().factor() + at[1] - @as(f32, @floatFromInt(l.pane[1]));
        const row: u64 = @trunc(y / row_high);
        return if (row < rows) row else null;
    }

    const Places = struct { pane: strips.Area, pieces: [2]strips.Area };

    /// The list, the header above it and the scroll bar beside it.
    fn layout(app: *const App) Places {
        const size = app.window.size();
        const scale = app.window.surface.wanted();
        const grid = strips.grid(scale);
        const y = std.mem.alignForwardAnyAlign(u32, header_high, grid);
        const x = std.mem.alignBackwardAnyAlign(u32, size[0] -| bar_wide, grid);
        const high = size[1] -| y;
        return .{ .pane = .{ 0, y, x, high }, .pieces = .{ .{ 0, 0, size[0], y }, .{ x, y, size[0] - x, high } } };
    }

    /// Shows the window as it is now. False: the desktop isn't ready for it.
    fn picture(app: *App) !bool {
        if (!app.flat) {
            const l = app.layout();
            switch (try app.strips.present(.{ .pane = l.pane, .pieces = &l.pieces }, app.top, app)) {
                .shown => {
                    app.flat_top = null;
                    return true;
                },
                .later => return false,
                .flat => {},
            }
        }
        try app.strips.leave();
        return app.onePicture();
    }

    /// One picture of the whole window: what is there already moves, and the rows that come into view are drawn.
    fn onePicture(app: *App) !bool {
        const own = &app.window.surface;
        const scale = own.wanted();
        const size = try own.bufferSize();
        const l = app.layout();
        const y: i32 = @intCast(device(scale, @floatFromInt(l.pane[1])));
        const all: draw.DeviceRect = .whole(size[0], size[1]);
        const pane: draw.DeviceRect = .{ .x0 = 0, .y0 = y, .x1 = @intCast(device(scale, @floatFromInt(l.pane[2]))), .y1 = all.y1 };
        const bar: draw.DeviceRect = .{ .x0 = pane.x1, .y0 = y, .x1 = all.x1, .y1 = all.y1 };
        const by: i64 = if (app.flat_top) |was| @as(i64, @intCast(was)) - @as(i64, @intCast(app.top)) else all.y1;
        if (@abs(by) >= pane.height()) own.damageAll() else {
            var change: draw.Change = .{ .region = .of(pane), .todo = .{ .move = .{ .area = pane, .dy = @intCast(by) } } };
            change.region.add(bar);
            change.todo.redraw.add(bar);
            var new = pane;
            if (by < 0) new.y0 = pane.y1 + @as(i32, @intCast(by)) else new.y1 = y + @as(i32, @intCast(by));
            change.todo.redraw.add(new);
            own.damageChange(&change, .{});
        }
        app.flat_top = app.top;
        const frame = try app.window.begin() orelse return false;
        var canvas = frame.canvas();
        try app.paintWhole(&canvas, frame.redraw.items());
        try app.window.present(&frame);
        return true;
    }

    /// The `parts` of the whole window.
    pub fn paintWhole(app: *App, canvas: *draw.Canvas, parts: []const draw.DeviceRect) !void {
        const l = app.layout();
        const y: i32 = @intCast(device(canvas.scale, @floatFromInt(l.pane[1])));
        const x: i32 = @intCast(device(canvas.scale, @floatFromInt(l.pane[2])));
        const all = canvas.whole();
        for (parts) |r| {
            const list = r.meet(.{ .x0 = 0, .y0 = y, .x1 = x, .y1 = all.y1 });
            if (!list.isEmpty()) try app.paintRows(canvas, list, app.top + @as(u64, @intCast(list.y0 - y)));
            try app.paintAt(canvas, r.meet(.{ .x0 = 0, .y0 = 0, .x1 = all.x1, .y1 = y }), 0, 0, 0);
            try app.paintAt(canvas, r.meet(.{ .x0 = x, .y0 = y, .x1 = all.x1, .y1 = all.y1 }), 1, l.pieces[1][0], l.pieces[1][1]);
        }
    }

    /// The list's rows into `clip`, whose first line is line `line` of the content (device pixels).
    pub fn paintRows(app: *App, canvas: *draw.Canvas, clip: draw.DeviceRect, line: u64) !void {
        const l = app.list;
        l.reset();
        const scale = canvas.scale;
        const w: f32 = @floatFromInt(app.layout().pane[2]);
        const first: u64 = @trunc(@as(f64, @floatFromInt(line)) * 120 / scale.per120 / row_high);
        for (first..rows) |i| {
            // Each row begins on a whole pixel of the content, so that it looks the same wherever it is drawn.
            const from = rowTop(scale, i);
            if (from >= line + clip.height()) break;
            const y = scale.fromDevice(@intCast(@as(i64, @intCast(from)) - @as(i64, @intCast(line)) + clip.y0));
            const h = scale.fromDevice(@intCast(rowTop(scale, i + 1) - from));
            const fill: ?draw.Color = if (app.selected == i) accent else if (app.hover == i) .hexAlpha(0xffffff, 0.10) else if (i % 2 == 0) .hexAlpha(0xffffff, 0.04) else null;
            if (fill) |f| try l.box(.{ .x = 12, .y = y, .w = w - 24, .h = h }, .{ .fill = f, .radius = 5 }, null);
            try l.box(.{ .x = 20, .y = y + whole(scale, 5), .w = 16, .h = whole(scale, 16) }, .{ .fill = if (app.selected == i) .white else accent, .radius = 4 }, null);
            var buf: [64]u8 = undefined;
            const name = std.fmt.bufPrint(&buf, "Holiday picture {d}.png", .{i + 1}) catch unreachable;
            _ = try text.addText(l, app.fonts, .{ .size = 13 }, 46, y + 4, .white, name, w / 2);
            const much = std.fmt.bufPrint(&buf, "{d}.{d} MB", .{ i * 31 % 90, i % 10 }) catch unreachable;
            _ = try text.addText(l, app.fonts, .{ .size = 13 }, 12 + (w - 24) * 0.72, y + 4, if (app.selected == i) .white else .hex(0x9aa4b2), much, w / 4);
        }
        app.replay(canvas, clip);
    }

    /// The header (0) or the scroll bar (1), on a canvas of its size.
    pub fn paintPiece(app: *App, canvas: *draw.Canvas, i: usize) !void {
        try app.paintAt(canvas, canvas.whole(), i, 0, 0);
    }

    fn paintAt(app: *App, canvas: *draw.Canvas, clip: draw.DeviceRect, i: usize, left: u32, above: u32) !void {
        if (clip.isEmpty()) return;
        const l = app.list;
        l.reset();
        const x: f32 = @floatFromInt(left);
        const y: f32 = @floatFromInt(above);
        const area = app.layout().pieces[i];
        const w: f32 = @floatFromInt(area[2]);
        if (i == 0) {
            _ = try text.addText(l, app.fonts, .{ .size = 20 }, x + 20, y + 14, .white, "A million rows", w / 2);
        } else {
            try l.box(.{ .x = x + 3, .y = y + canvas.scale.fromDevice(app.thumbTop()), .w = 6, .h = app.thumbHigh() }, .{ .fill = .hexAlpha(0xffffff, 0.3), .radius = 3 }, null);
        }
        app.replay(canvas, clip);
    }

    fn thumbHigh(app: *const App) f32 {
        const h: f32 = @floatFromInt(app.layout().pane[3]);
        return @max(h * h / @as(f32, @floatFromInt(rows * row_high)), 32);
    }

    /// The device pixel of the scroll bar its thumb begins on.
    fn thumbTop(app: *const App) i32 {
        const scale = app.window.surface.wanted();
        const way = @as(f64, @floatFromInt(app.layout().pane[3])) - app.thumbHigh() - 6;
        const at = @as(f64, @floatFromInt(app.top)) / scale.factor() / @max(app.furthest(), 1);
        return @intCast(device(scale, 3 + at * way));
    }

    fn replay(app: *App, canvas: *draw.Canvas, clip: draw.DeviceRect) void {
        draw.replay(canvas, app.list, &.{clip}, .{ .background = ground, .text = app.renderer.textRenderer() });
    }

    fn scripted(app: *const App, sc: Script) u64 {
        const n = @min(sc.done, sc.work.len - 1);
        const down = @min(n, sc.work.len * 2 / 3);
        const start = device(app.window.surface.wanted(), 20_000);
        return start + down * sc.by - (n - down) * sc.by;
    }

    fn report(app: *App, work: []u32, gaps: []u32) void {
        for ([_][]u32{ work, gaps }) |list| std.mem.sort(u32, list, {}, std.sort.asc(u32));
        const n = work.len;
        const usual = gaps[n / 2];
        var late: usize = 0;
        for (gaps) |g| late += @intFromBool(g > usual + usual / 2);
        std.debug.print("{s}: {d} pictures, one every {d} µs, {d} late. This program's time: {d} µs, at most {d} in 95 of 100, {d} once\n", .{ if (app.strips.on) "strips" else "one picture", n, usual, late, work[n / 2], work[n * 95 / 100], work[n - 1] });
        const scale = app.window.surface.wanted().factor();
        app.scroll.jump(@as(f64, @floatFromInt(app.top)) / scale) catch {};
        app.script = null;
        app.dirty = false;
    }
};

fn device(scale: draw.Scale, logical: f64) u64 {
    return @round(@max(logical, 0) * scale.per120 / 120);
}

/// `logical`, rounded to whole device pixels.
fn whole(scale: draw.Scale, logical: f64) f32 {
    return scale.fromDevice(@intCast(device(scale, logical)));
}

/// The device pixel of the content that row `i` begins on.
fn rowTop(scale: draw.Scale, i: u64) u64 {
    return (i * row_high * scale.per120 + 60) / 120;
}

/// Opens the window and runs it until it is closed.
pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    var fonts: text.Fonts = .{};
    _ = try fonts.add(zui.ui.fonts.inter_medium);
    var cache: text.GlyphCache = try .init(init.gpa, .{});
    defer cache.deinit();
    var renderer: text.Renderer = .{ .fonts = &fonts, .cache = &cache };
    var list: draw.List = .init(init.gpa);
    defer list.deinit();
    var display: surface.Display = undefined;
    try display.init(.of(init.minimal.environ));
    defer display.deinit();
    var seat: input.Seat = undefined;
    try seat.init(&display.conn, &display.globals, .{ .xkb = false });
    defer seat.deinit();
    var window: surface.Toplevel = undefined;
    try window.init(&display, .{ .title = "Strips", .app_id = "org.zui.strips", .size = .{ 900, 640 }, .min_size = .{ 200, 200 } });
    var app: App = .{ .display = &display, .fonts = &fonts, .renderer = &renderer, .list = &list, .window = &window, .seat = &seat, .strips = .init(&window), .scroll = try .init(0, .{}) };
    defer app.strips.deinit();
    defer window.deinit();
    for (args[1..], 1..) |arg, i| {
        if (std.mem.eql(u8, arg, "--flat")) app.flat = true;
        if (std.mem.eql(u8, arg, "--scroll") and i + 2 < args.len) {
            const n = try std.fmt.parseInt(usize, args[i + 2], 10);
            app.script = .{ .by = try std.fmt.parseInt(u64, args[i + 1], 10), .work = try init.arena.allocator().alloc(u32, @max(n, 1)), .gaps = try init.arena.allocator().alloc(u32, @max(n, 1)) };
        }
        if (std.mem.eql(u8, arg, "--size") and i + 2 < args.len) _ = window.resizeTo(.{ try std.fmt.parseInt(u32, args[i + 1], 10), try std.fmt.parseInt(u32, args[i + 2], 10) });
    }
    var loop = surface.Loop.init(&display.conn);
    try loop.run(&app);
}

test {
    _ = @import("test.zig");
}

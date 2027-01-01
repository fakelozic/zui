//! Flexible regions (`Ui.flex`) through the public UI and the headless harness: sizes, wrapping,
//! alignment, stacks, clips, `custom` drawing, input matched to what is visible, failed frames,
//! resizes, fractional scales and memory. Every frame is also checked against a whole redraw.

const std = @import("std");
const draw = @import("draw");
const text = @import("text");
const motion = @import("motion");
const root = @import("root.zig");
const testing = std.testing;

const Ui = root.Ui;
const Area = root.Area;
const Harness = root.testing.Harness;
const helpers = @import("test_helpers.zig");
const max_depth = @import("types.zig").max_depth;
const ms = std.time.ns_per_ms;

const resize = helpers.resize;
const clickAt = helpers.clickAt;
const focusedId = helpers.focusedId;
const textCommand = helpers.textCommand;
const lineTop = helpers.lineTop;
const bodyLine = helpers.bodyLine;
const bodyWidth = helpers.bodyWidth;

// ── helpers ───────────────────────────────────────────────────────────────────────────────────

/// The text commands whose bytes are part of `whole`, in drawing order.
fn linesOf(h: *const Harness, whole: []const u8, out: []draw.list.Text) usize {
    var n: usize = 0;
    for (h.ui.list.commands.items) |*cmd| switch (cmd.*) {
        .text => |*t| {
            const words = h.ui.list.textOf(t);
            if (words.len == 0 or std.mem.indexOf(u8, whole, words) == null or n == out.len) continue;
            out[n] = t.*;
            n += 1;
        },
        else => {},
    };
    return n;
}

fn buttonLabelWidth(h: *const Harness, label: []const u8) f32 {
    return text.measure(h.ui.fonts, .{ .face = h.ui.faces.button, .size = h.ui.theme.button.size }, label);
}

/// A box the test draws itself, remembering where it went.
const Slot = struct {
    rect: draw.Rect = .{},
    painted: u32 = 0,
    fill: draw.Color = .hex(0x3a6ea5),

    fn paint(s: *Slot, ui: *Ui, area: Area) void {
        s.rect = area.rect;
        s.painted += 1;
        ui.list.element(area.key) catch |e| ui.fail(e);
        ui.list.box(area.rect, .{ .fill = s.fill }, null) catch |e| ui.fail(e);
    }
};

// ── a fixed button and a growing paragraph ────────────────────────────────────────────────────

const long_note = "Changes apply to every window of this app and are kept when it restarts. Pick a theme below.";

const Note = struct {
    note: []const u8 = long_note,
    saved: u32 = 0,
    builds: u64 = 0,
};

fn noteView(ui: *Ui, s: *Note) void {
    s.builds += 1;
    ui.column(.{ .pad = 12, .gap = 8 });
    defer ui.end();
    ui.heading("Notes");
    {
        ui.flex(.{ .dir = .row, .w = .grow, .gap = 8 });
        defer ui.end();
        if (ui.button("Save changes", .{ .kind = .primary })) s.saved += 1;
        ui.paragraph("{s}", .{s.note});
    }
    ui.label("Below", .{});
}

test "flex: a fixed button and a growing paragraph share a row, wrapped once at the width it leaves" {
    for ([_]u32{ 900, 420, 260 }) |width| {
        var h: Harness = undefined;
        try h.init(testing.allocator, .{ .size = .{ width, 400 }, .motion = false });
        defer h.deinit();
        var s: Note = .{};
        _ = try h.settle(noteView, &s);
        // The view ran once per build: nothing is built a second time to be measured.
        try testing.expectEqual(h.frames, s.builds);

        const t = h.ui.theme;
        const inner: f32 = @as(f32, @floatFromInt(width)) - 24;
        const heading_h = h.ui.fonts.get(h.ui.faces.heading).lineHeight(t.heading.size);
        const save = try h.button("Save changes");
        const bw = root.button.widthOf(&h.ui, "Save changes");
        // The button keeps its own width at every window width.
        try testing.expectEqual(bw, save.rect.w);
        try testing.expectEqual(@as(f32, 12), save.rect.x);
        try testing.expectApproxEqAbs(12 + heading_h + 8, save.rect.y, 0.001);

        // The paragraph takes the rest of the row and wraps in it.
        var lines: [16]draw.list.Text = undefined;
        const n = linesOf(&h, long_note, &lines);
        const para_x = 12 + bw + 8;
        const para_w = inner - bw - 8;
        try testing.expect(n >= 1);
        var joined: [256]u8 = undefined;
        var len: usize = 0;
        for (lines[0..n], 0..) |ln, k| {
            const words = textOf(&h, ln);
            try testing.expectEqual(para_x, ln.x);
            try testing.expectApproxEqAbs(save.rect.y + @as(f32, @floatFromInt(k)) * bodyLine(&h), lineTop(ln), 0.001);
            try testing.expect(bodyWidth(&h, words) <= para_w + 0.001);
            if (k > 0) {
                joined[len] = ' ';
                len += 1;
            }
            @memcpy(joined[len..][0..words.len], words);
            len += words.len;
        }
        // Every word is shown once, in order, none cut.
        try testing.expectEqualStrings(long_note, joined[0..len]);
        const want_lines: usize = if (width == 900) 1 else if (width == 420) 2 else 4;
        try testing.expect(if (width == 900) n == 1 else n >= want_lines);

        // The next line of the window goes under the taller of the two.
        const region_h = @max(t.control_height, @as(f32, @floatFromInt(n)) * bodyLine(&h));
        try testing.expectApproxEqAbs(save.rect.y + region_h + 8, lineTop(textCommand(&h, "Below").?), 0.001);

        // The button works where it is drawn.
        try h.click("Save changes");
        _ = try h.settle(noteView, &s);
        try testing.expectEqual(@as(u32, 1), s.saved);
        try testing.expectEqual(h.frames, s.builds);
    }
}

fn textOf(h: *const Harness, t: draw.list.Text) []const u8 {
    return h.ui.list.bytes.items[t.bytes.start..][0..t.bytes.len];
}

test "flex: below its widest word a paragraph stops shrinking and the row overflows; the button never shrinks" {
    var h: Harness = undefined;
    try h.init(testing.allocator, .{ .size = .{ 150, 400 }, .motion = false });
    defer h.deinit();
    var s: Note = .{ .note = "Unbreakable-hyphenated-word here" };
    _ = try h.settle(noteView, &s);
    const bw = root.button.widthOf(&h.ui, "Save changes");
    const save = try h.button("Save changes");
    try testing.expectEqual(bw, save.rect.w);
    // The widest word is whole on its own line, past the window's edge.
    const word = textCommand(&h, "Unbreakable-hyphenated-word").?;
    try testing.expectEqual(12 + bw + 8, word.x);
    try testing.expect(textCommand(&h, "here") != null);
    try testing.expect(word.x + bodyWidth(&h, "Unbreakable-hyphenated-word") > 150);
}

// ── the mixer row, as the compatibility tests build it, inside a region ───────────────────────

const Mixer = struct {
    volume: i32 = 9,
    downs: u32 = 0,
    ups: u32 = 0,
    flexible: bool = true,
    clip: bool = false,
};

fn mixerView(ui: *Ui, s: *Mixer) void {
    ui.column(.{ .pad = 12, .gap = 8 });
    defer ui.end();
    {
        if (s.flexible) ui.flex(.{ .dir = .row, .gap = 6, .clip = s.clip }) else ui.row(.{ .gap = 6 });
        defer ui.end();
        ui.label("Volume", .{});
        if (ui.button("Down", .{ .key = "down" })) {
            s.volume -= 1;
            s.downs += 1;
        }
        ui.label("{d} dB", .{s.volume});
        if (ui.button("Up", .{ .key = "up" })) {
            s.volume += 1;
            s.ups += 1;
        }
    }
    ui.label("Below the row", .{});
}

test "flex: with room, a flexible row of labels and buttons draws exactly what the immediate row draws" {
    for ([_]u32{ 120, 150, 180 }) |per120| {
        var a: Harness = undefined;
        try a.init(testing.allocator, .{ .size = .{ 420, 160 }, .scale = .{ .per120 = per120 }, .motion = false });
        defer a.deinit();
        var b: Harness = undefined;
        try b.init(testing.allocator, .{ .size = .{ 420, 160 }, .scale = .{ .per120 = per120 }, .motion = false });
        defer b.deinit();
        var sa: Mixer = .{ .flexible = false };
        var sb: Mixer = .{ .flexible = true };
        _ = try a.settle(mixerView, &sa);
        _ = try b.settle(mixerView, &sb);
        try testing.expectEqualSlices(u32, a.pixels, b.pixels);
        for ([_][]const u8{ "Down", "Up" }) |label| {
            try testing.expectEqual((try a.button(label)).rect, (try b.button(label)).rect);
        }
        // Clicks and their order are the same too.
        try b.click("Up");
        try b.click("Down");
        try b.click("Up");
        _ = try b.settle(mixerView, &sb);
        try testing.expectEqual(@as(i32, 10), sb.volume);
        try testing.expectEqual(@as(u32, 2), sb.ups);
        try a.click("Up");
        _ = try a.settle(mixerView, &sa);
        _ = try b.settle(mixerView, &sb);
        // "10 dB" moved Up in both the same way.
        try testing.expectEqual((try a.button("Up")).rect, (try b.button("Up")).rect);
        try testing.expectEqualSlices(u32, a.pixels, b.pixels);
    }
}

test "flex: a narrow mixer shrinks its labels to their floor, keeps button labels whole, and only the visible part takes input" {
    var h: Harness = undefined;
    try h.init(testing.allocator, .{ .size = .{ 150, 160 }, .motion = false });
    defer h.deinit();
    var s: Mixer = .{ .clip = true };
    _ = try h.settle(mixerView, &s);
    const t = h.ui.theme;
    const down = try h.button("Down");
    const up = try h.button("Up");
    // Buttons: never narrower than their label and padding, and the label is never cut.
    try testing.expect(down.rect.w >= buttonLabelWidth(&h, "Down") + 2 * t.control_pad - 0.001);
    try testing.expect(up.rect.w >= buttonLabelWidth(&h, "Up") + 2 * t.control_pad - 0.001);
    try testing.expect(textCommand(&h, "Down") != null and textCommand(&h, "Up") != null);
    // Labels: cut with "…" (never below the "…" itself), in order, left to right.
    var cut: usize = 0;
    for (h.ui.list.commands.items) |*cmd| switch (cmd.*) {
        .text => |*tx| if (std.mem.endsWith(u8, h.ui.list.textOf(tx), text.ellipsis)) {
            cut += 1;
        },
        else => {},
    };
    try testing.expect(cut >= 1);
    try testing.expect(down.rect.x < up.rect.x);
    // What can't fit overflows to the right, and the region's clip (its 126 px) cuts it.
    const edge: f32 = 12 + 126;
    try testing.expect(up.rect.right() > edge);
    try testing.expect(up.rect.x < edge);
    // The visible part of Up clicks it; the part past the clip, though inside the window, does not.
    clickAt(&h, .{ (up.rect.x + edge) / 2, up.rect.y + up.rect.h / 2 });
    _ = try h.settle(mixerView, &s);
    try testing.expectEqual(@as(u32, 1), s.ups);
    try testing.expect(h.pixel(@intFromFloat(edge + 2), @intFromFloat(up.rect.y + up.rect.h / 2)) == h.theme.background.pixel());
    clickAt(&h, .{ edge + 2, up.rect.y + up.rect.h / 2 });
    _ = try h.settle(mixerView, &s);
    try testing.expectEqual(@as(u32, 1), s.ups);

    // Widen it: everything fits again, nothing is cut, and Up is whole and clickable.
    try resize(&h, .{ 420, 160 }, mixerView, &s);
    try testing.expect(textCommand(&h, "Volume") != null);
    try h.click("Up");
    _ = try h.settle(mixerView, &s);
    try testing.expectEqual(@as(u32, 2), s.ups);
}

// ── sizes, alignment, stacks and baselines ─────────────────────────────────────────────────────

const Sizes = struct {
    slots: [6]Slot = @splat(.{}),
    w: f32 = 300,
};

fn sizesView(ui: *Ui, s: *Sizes) void {
    ui.column(.{ .pad = 12 });
    defer ui.end();
    ui.flex(.{ .w = .fixed(s.w), .h = .fixed(200), .pad = 10, .gap = 5 });
    defer ui.end();
    ui.custom(.{ .w = .percent(0.5), .h = .fixed(20) }, &s.slots[0], Slot.paint);
    ui.custom(.{ .w = .{ .rule = .grow, .max = 100 }, .h = .fixed(20) }, &s.slots[1], Slot.paint);
    {
        ui.flex(.{ .dir = .row, .w = .grow, .h = .fixed(30), .gap = 4, .align_x = .end, .align_y = .center });
        defer ui.end();
        ui.custom(.{ .w = .fixed(40), .h = .fixed(10) }, &s.slots[2], Slot.paint);
        ui.custom(.{ .w = .fixed(20), .h = .fixed(30) }, &s.slots[3], Slot.paint);
    }
    {
        ui.flex(.{ .dir = .stack, .w = .grow, .h = .grow, .align_x = .center, .align_y = .center });
        defer ui.end();
        ui.custom(.{ .w = .grow, .h = .grow }, &s.slots[4], Slot.paint);
        ui.label("Centred", .{});
    }
}

test "flex: percentages, capped growth, end and centre alignment, and a stack that centres over a filled box" {
    var h: Harness = undefined;
    try h.init(testing.allocator, .{ .size = .{ 340, 240 }, .motion = false });
    defer h.deinit();
    var s: Sizes = .{};
    _ = try h.settle(sizesView, &s);
    const r = s.slots;
    try testing.expectEqual(draw.Rect{ .x = 22, .y = 22, .w = 140, .h = 20 }, r[0].rect);
    try testing.expectEqual(draw.Rect{ .x = 22, .y = 47, .w = 100, .h = 20 }, r[1].rect);
    // A row aligned to its end: 40 + 4 + 20 at the right; each child centred across.
    try testing.expectEqual(draw.Rect{ .x = 22 + 280 - 64, .y = 72 + 10, .w = 40, .h = 10 }, r[2].rect);
    try testing.expectEqual(draw.Rect{ .x = 22 + 280 - 20, .y = 72, .w = 20, .h = 30 }, r[3].rect);
    // The stack takes the rest of the column's height; its box fills it; the label is centred.
    try testing.expectEqual(draw.Rect{ .x = 22, .y = 107, .w = 280, .h = 200 - 20 - 85 }, r[4].rect);
    const label = textCommand(&h, "Centred").?;
    try testing.expectApproxEqAbs(22 + (280 - bodyWidth(&h, "Centred")) / 2, label.x, 0.001);
    try testing.expectApproxEqAbs(107 + (95 - bodyLine(&h)) / 2, lineTop(label), 0.001);
    // Painted in tree order: the label is drawn over the stack's box.
    try testing.expectEqual(@as(u32, 1), r[4].painted);

    // A narrower region: the percentage follows, the capped one stays, nothing else moves.
    s.w = 200;
    h.ui.invalidate();
    _ = try h.settle(sizesView, &s);
    try testing.expectEqual(@as(f32, 90), s.slots[0].rect.w);
    try testing.expectEqual(@as(f32, 100), s.slots[1].rect.w);
    try testing.expectEqual(@as(f32, 22 + 180 - 20), s.slots[3].rect.x);
}

const Baseline = struct { clicks: u32 = 0 };

fn baselineView(ui: *Ui, s: *Baseline) void {
    ui.column(.{ .pad = 12 });
    defer ui.end();
    ui.flex(.{ .dir = .row, .gap = 8, .baseline = true });
    defer ui.end();
    ui.heading("Title");
    ui.label("note", .{});
    if (ui.button("Go", .{})) s.clicks += 1;
}

test "flex: a baseline row lines up a heading, a label and a button's label on one baseline" {
    var h: Harness = undefined;
    try h.init(testing.allocator, .{ .size = .{ 300, 120 }, .motion = false });
    defer h.deinit();
    var s: Baseline = .{};
    _ = try h.settle(baselineView, &s);
    const title = textCommand(&h, "Title").?;
    const note = textCommand(&h, "note").?;
    const go = textCommand(&h, "Go").?;
    try testing.expectApproxEqAbs(title.baseline, note.baseline, 0.001);
    try testing.expectApproxEqAbs(title.baseline, go.baseline, 0.001);
    try h.click("Go");
    _ = try h.settle(baselineView, &s);
    try testing.expectEqual(@as(u32, 1), s.clicks);
}

// ── the previous layout and a region in one window ────────────────────────────────────────────

/// What a view changed, with the build that changed it.
const Log = struct {
    what: [64][]const u8 = undefined,
    build: [64]u64 = undefined,
    len: usize = 0,

    fn add(l: *Log, builds: u64, what: []const u8) void {
        if (l.len == l.what.len) return;
        l.what[l.len] = what;
        l.build[l.len] = builds;
        l.len += 1;
    }

    fn count(l: *const Log, what: []const u8) usize {
        var n: usize = 0;
        for (l.what[0..l.len]) |w| n += @intFromBool(std.mem.eql(u8, w, what));
        return n;
    }

    fn expectOrder(l: *const Log, want: []const []const u8) !void {
        try testing.expectEqual(want.len, l.len);
        for (want, l.what[0..l.len]) |w, got| try testing.expectEqualStrings(w, got);
    }

    fn expectOneBuildEach(l: *const Log) !void {
        for (1..l.len) |i| try testing.expect(l.build[i] > l.build[i - 1]);
    }
};

const Settings = struct {
    note: []const u8 = long_note,
    volume: i32 = 9,
    knob: motion.Track = .{ .spring = .smooth, .tolerance = .pixels },
    held_from: f32 = 0,
    rail: draw.Rect = .{},
    field: [256]u8 = undefined,
    field_len: usize = 0,
    /// Something the region can't lay out (a negative size), to fail a frame.
    bad: bool = false,
    builds: u64 = 0,
    log: Log = .{},

    const puck = 24;

    fn add(s: *Settings, what: []const u8) void {
        s.log.add(s.builds, what);
    }
};

/// A heading and a label placed at once, a region with a button beside a paragraph, a mixer row
/// and two controls the view draws itself, then a button placed at once below the region.
fn settingsView(ui: *Ui, s: *Settings) void {
    s.builds += 1;
    ui.column(.{ .pad = 12, .gap = 8 });
    defer ui.end();
    ui.heading("Settings");
    ui.label("Window {d}", .{1});
    {
        ui.flex(.{ .w = .grow, .gap = 8 });
        defer ui.end();
        {
            ui.row(.{ .gap = 8 });
            defer ui.end();
            if (ui.button("Save changes", .{ .kind = .primary })) s.add("save");
            ui.paragraph("{s}", .{s.note});
        }
        {
            ui.row(.{ .gap = 6 });
            defer ui.end();
            ui.label("Volume", .{});
            if (ui.button("Down", .{ .key = "down" })) {
                s.volume -= 1;
                s.add("down");
            }
            ui.label("{d} dB", .{s.volume});
            if (ui.button("Up", .{ .key = "up" })) {
                s.volume += 1;
                s.add("up");
            }
        }
        ui.custom(.{ .w = .grow, .h = .fixed(Settings.puck) }, s, knobPaint);
        ui.custom(.{ .w = .{ .rule = .grow, .max = 240 }, .h = .fixed(28) }, s, fieldPaint);
        if (s.bad) ui.custom(.{ .w = .fixed(-1) }, s, knobPaint);
    }
    if (ui.button("Reset", .{})) s.add("reset");
}

/// The motion example's puck on a rail, unchanged, in the box the region gave it.
fn knobPaint(s: *Settings, ui: *Ui, area: Area) void {
    const rail = ui.place(ui.available(), Settings.puck);
    s.rail = rail;
    ui.list.element(area.key) catch |e| ui.fail(e);
    ui.list.box(.{ .x = rail.x, .y = rail.y + 10, .w = rail.w, .h = 4 }, .{ .radius = 2, .fill = ui.theme.normal.border }, null) catch |e| ui.fail(e);
    const knob = ui.handle("knob", .{ .x = rail.x + s.knob.value(ui.time()), .y = rail.y, .w = Settings.puck, .h = Settings.puck });
    while (ui.dragged(knob)) |d| switch (d.phase) {
        .grab => {
            s.knob.stop(ui.eventTime());
            s.held_from = s.knob.value(ui.eventTime());
            s.add("grab");
        },
        .move => {
            s.knob.jump(std.math.clamp(s.held_from + d.dx, 0, @max(rail.w - Settings.puck, 0))) catch unreachable;
            s.add("move");
        },
        .release => {
            s.knob.fling(d.velocity[0], .{}, ui.eventTime()) catch unreachable;
            s.add("release");
        },
        .cancel => {
            s.knob.to(s.held_from, ui.eventTime()) catch unreachable;
            s.add("cancel");
        },
    };
    const x = ui.followWithin(&s.knob, 0, @max(rail.w - Settings.puck, 0)).value;
    ui.list.box(.{ .x = rail.x + x, .y = rail.y, .w = Settings.puck, .h = Settings.puck }, .{
        .radius = Settings.puck / 2,
        .exponent = 2,
        .fill = if (knob.held) ui.theme.primary.pressed else ui.theme.primary.fill,
    }, .{ .dy = 3, .blur = 10, .color = .hexAlpha(0x000000, 0.4) }) catch |e| ui.fail(e);
}

/// A text field the view draws: a target, its box and its text.
fn fieldPaint(s: *Settings, ui: *Ui, area: Area) void {
    const field = ui.textTarget("field", area.rect);
    while (ui.typed(field)) |t| switch (t) {
        .text => |words| if (s.field_len + words.len <= s.field.len) {
            @memcpy(s.field[s.field_len..][0..words.len], words);
            s.field_len += words.len;
            s.add("text");
        },
        .key => |k| if (k.key == .backspace and s.field_len > 0) {
            s.field_len -= 1;
            s.add("backspace");
        },
    };
    ui.list.element(area.key) catch |e| ui.fail(e);
    ui.list.box(area.rect, .{ .radius = 6, .border = .{ .width = 1, .color = if (field.focused) ui.theme.focus else ui.theme.normal.border } }, null) catch |e| ui.fail(e);
    const style: text.Style = .{ .face = ui.faces.body, .size = ui.theme.body.size };
    _ = text.addText(&ui.list, ui.fonts, style, area.rect.x + 6, area.rect.y + 4, ui.theme.text, s.field[0..s.field_len], area.rect.w - 12) catch |e| ui.fail(e);
}

test "flex: immediate and flexible parts of one window take clicks in order, one build each, and Tab follows drawing order" {
    var h: Harness = undefined;
    try h.init(testing.allocator, .{ .size = .{ 420, 360 }, .motion = false });
    defer h.deinit();
    var s: Settings = .{};
    _ = try h.settle(settingsView, &s);
    try testing.expectEqual(h.frames, s.builds);

    // The region sits under the label placed at once, and the button placed at once under it.
    const save = try h.button("Save changes");
    const window = textCommand(&h, "Window 1").?;
    try testing.expectApproxEqAbs(lineTop(window) + bodyLine(&h) + 8, save.rect.y, 0.001);
    const field = try h.textTarget("field");
    const reset = try h.button("Reset");
    try testing.expectApproxEqAbs(field.rect.bottom() + 8, reset.rect.y, 0.001);

    // Up (in the region), Reset (placed at once) and Down (in the region), all before one frame.
    try h.click("Up");
    try h.click("Reset");
    try h.click("Down");
    _ = try h.settle(settingsView, &s);
    try s.log.expectOrder(&.{ "up", "reset", "down" });
    try s.log.expectOneBuildEach();
    try testing.expectEqual(@as(i32, 9), s.volume);

    // The last click focused Down. Tab goes on in drawing order: the region's buttons, its text
    // field, the button placed after the region, and round to the region's first button.
    try testing.expectEqual((try h.button("Down")).id, focusedId(&h).?);
    const order = [_]root.Id{ (try h.button("Up")).id, field.id, reset.id, save.id, (try h.button("Down")).id };
    for (order) |want| {
        h.tap(.tab, .{});
        _ = try h.settle(settingsView, &s);
        try testing.expectEqual(want, focusedId(&h).?);
    }
    // Back to Up, and Enter activates it once.
    h.tap(.tab, .{});
    h.tap(.enter, .{});
    _ = try h.settle(settingsView, &s);
    try testing.expectEqual(@as(usize, 2), s.log.count("up"));
    try testing.expectEqual(h.frames, s.builds);
}

test "flex: a press held through a resize clicks only if released over the button where the region now puts it" {
    var h: Harness = undefined;
    try h.init(testing.allocator, .{ .size = .{ 520, 400 }, .motion = false });
    defer h.deinit();
    var s: Settings = .{};
    _ = try h.settle(settingsView, &s);
    const wide = try h.button("Down");
    const c = wide.center();
    h.move(c[0], c[1]);
    h.press(c[0], c[1]);
    _ = try h.settle(settingsView, &s);
    // Narrower: the paragraph wraps onto more lines and pushes the mixer down.
    try resize(&h, .{ 300, 400 }, settingsView, &s);
    const narrow = try h.button("Down");
    try testing.expect(narrow.rect.y > wide.rect.y);
    try testing.expectEqual(wide.id, h.ui.held().?.id);
    h.release(c[0], c[1]);
    _ = try h.settle(settingsView, &s);
    try testing.expectEqual(@as(usize, 0), s.log.count("down"));
    // Pressed again, the window widens under it, and the release is over it where it is now.
    const n = narrow.center();
    h.move(n[0], n[1]);
    h.press(n[0], n[1]);
    _ = try h.settle(settingsView, &s);
    try resize(&h, .{ 520, 400 }, settingsView, &s);
    const back = (try h.button("Down")).center();
    h.move(back[0], back[1]);
    h.release(back[0], back[1]);
    _ = try h.settle(settingsView, &s);
    try testing.expectEqual(@as(usize, 1), s.log.count("down"));
    // Focus (from the click) survives a reflow too: narrow the window, then Enter.
    try testing.expectEqual(wide.id, focusedId(&h).?);
    try resize(&h, .{ 300, 400 }, settingsView, &s);
    h.tap(.enter, .{});
    _ = try h.settle(settingsView, &s);
    try testing.expectEqual(@as(usize, 2), s.log.count("down"));
    try s.log.expectOneBuildEach();
}

test "flex: a control the view draws in its box drags and types there, and follows the box through a resize" {
    var h: Harness = undefined;
    try h.init(testing.allocator, .{ .size = .{ 420, 360 }, .motion = false });
    defer h.deinit();
    var s: Settings = .{};
    _ = try h.settle(settingsView, &s);
    // `available` inside the box is the box's width: the rail spans it.
    try testing.expectEqual(@as(f32, 420 - 24), s.rail.w);
    const k = (try h.handle("knob")).center();
    h.move(k[0], k[1]);
    h.press(k[0], k[1]);
    h.move(k[0] + 40, k[1]);
    h.move(k[0] + 80, k[1]);
    h.release(k[0] + 80, k[1]);
    _ = try h.settle(settingsView, &s);
    try testing.expectEqual(@as(usize, 1), s.log.count("grab"));
    try testing.expectEqual(@as(usize, 1), s.log.count("release"));
    try testing.expect(s.log.count("move") >= 1);
    try testing.expect(s.knob.value(h.now) > 30);

    clickAt(&h, (try h.textTarget("field")).center());
    _ = try h.settle(settingsView, &s);
    try testing.expect(h.typeText("hé"));
    h.tap(.backspace, .{});
    try testing.expect(h.typeText("y"));
    _ = try h.settle(settingsView, &s);
    try testing.expectEqualStrings("h\xc3y", s.field[0..s.field_len]);

    try resize(&h, .{ 260, 400 }, settingsView, &s);
    try testing.expectEqual(@as(f32, 260 - 24), s.rail.w);
    const field = try h.textTarget("field");
    try testing.expectEqual(@as(f32, 236), field.rect.w);
    try testing.expect(h.typeText("!"));
    _ = try h.settle(settingsView, &s);
    try testing.expectEqualStrings("h\xc3y!", s.field[0..s.field_len]);
    try testing.expectEqual(h.frames, s.builds);
}

// ── input matches what clips leave visible ─────────────────────────────────────────────────────

const Clips = struct {
    /// Each region is this wide and clips: its right edge falls inside each control.
    w: f32 = 100.3,
    clicks: u32 = 0,
    grabs: u32 = 0,
    releases: u32 = 0,
    spacers: [3]Slot = @splat(.{}),
    grip: Slot = .{ .fill = .hex(0xd04a4a) },
    entry: Slot = .{ .fill = .hex(0x4ad07a) },
    moved: f32 = 0,

    fn gripPaint(s: *Clips, ui: *Ui, area: Area) void {
        const k = ui.handle("grip", area.rect);
        while (ui.dragged(k)) |d| switch (d.phase) {
            .grab => s.grabs += 1,
            .release => s.releases += 1,
            .move => s.moved = d.dx,
            .cancel => {},
        };
        s.grip.paint(ui, area);
    }

    fn entryPaint(s: *Clips, ui: *Ui, area: Area) void {
        _ = ui.textTarget("entry", area.rect);
        s.entry.paint(ui, area);
    }
};

fn clipsView(ui: *Ui, s: *Clips) void {
    ui.column(.{ .pad = 12, .gap = 6 });
    defer ui.end();
    {
        ui.flex(.{ .dir = .row, .w = .fixed(s.w), .clip = true, .gap = 10 });
        defer ui.end();
        ui.custom(.{ .w = .fixed(60), .h = .fixed(36) }, &s.spacers[0], Slot.paint);
        if (ui.button("Half", .{ .kind = .primary })) s.clicks += 1;
    }
    {
        ui.flex(.{ .dir = .row, .w = .fixed(s.w), .clip = true, .gap = 10 });
        defer ui.end();
        ui.custom(.{ .w = .fixed(60), .h = .fixed(30) }, &s.spacers[1], Slot.paint);
        ui.custom(.{ .w = .fixed(80), .h = .fixed(30) }, s, Clips.gripPaint);
    }
    {
        ui.flex(.{ .dir = .row, .w = .fixed(s.w), .clip = true, .gap = 10 });
        defer ui.end();
        ui.custom(.{ .w = .fixed(60), .h = .fixed(30) }, &s.spacers[2], Slot.paint);
        ui.custom(.{ .w = .fixed(80), .h = .fixed(30) }, s, Clips.entryPaint);
    }
}

test "flex: a button, a handle and a text target take input exactly where their clip lets them be painted, at 1x and fractional scales" {
    for ([_]u32{ 120, 150, 180 }) |per120| {
        var h: Harness = undefined;
        try h.init(testing.allocator, .{ .size = .{ 240, 160 }, .scale = .{ .per120 = per120 }, .motion = false });
        defer h.deinit();
        var s: Clips = .{};
        _ = try h.settle(clipsView, &s);
        const f = h.scale.factor();
        // The clip's logical right edge is 112.3; its device edge is where 112.3 rounds. The last
        // painted column holds the point 111.9 at every one of these scales, the first hidden one 112.1.
        const inside: f32 = 111.9;
        const outside: f32 = 112.1;
        const edge = @round(112.3 * f);
        try testing.expectEqual(edge - 1, @floor(inside * f));
        try testing.expectEqual(edge, @floor(outside * f));
        const half = try h.button("Half");
        const grip = try h.handle("grip");
        const entry = try h.textTarget("entry");
        for ([_]root.Node{ half, grip, entry }) |n| {
            // Each control's logical box goes past the clip; the hidden columns show background.
            try testing.expect(n.rect.x < inside and n.rect.right() > 130);
            const y: usize = @intFromFloat(@floor((n.rect.y + n.rect.h / 2) * f));
            try testing.expect(h.pixel(@intFromFloat(edge - 1), y) != h.theme.background.pixel());
            try testing.expectEqual(h.theme.background.pixel(), h.pixel(@intFromFloat(edge), y));
        }

        // The button: a click past the painted edge reaches nothing, one before it clicks.
        const by = half.center()[1];
        clickAt(&h, .{ outside, by });
        clickAt(&h, .{ 125, by });
        _ = try h.settle(clipsView, &s);
        try testing.expectEqual(@as(u32, 0), s.clicks);
        clickAt(&h, .{ inside, by });
        _ = try h.settle(clipsView, &s);
        try testing.expectEqual(@as(u32, 1), s.clicks);

        // The handle: no grab where hidden; a grab where visible keeps the pointer outside the clip.
        const gy = grip.center()[1];
        clickAt(&h, .{ outside, gy });
        _ = try h.settle(clipsView, &s);
        try testing.expectEqual(@as(u32, 0), s.grabs);
        h.move(inside, gy);
        h.press(inside, gy);
        _ = try h.settle(clipsView, &s);
        h.move(200, gy + 40);
        _ = try h.settle(clipsView, &s);
        try testing.expectEqual(grip.id, h.ui.held().?.id);
        h.release(200, gy + 40);
        _ = try h.settle(clipsView, &s);
        try testing.expectEqual(@as(u32, 1), s.grabs);
        try testing.expectEqual(@as(u32, 1), s.releases);
        try testing.expectApproxEqAbs(200 - inside, s.moved, 0.001);

        // The text target: a press where hidden gives it no focus; where visible, it does.
        clickAt(&h, .{ outside, entry.center()[1] });
        _ = try h.settle(clipsView, &s);
        try testing.expect(focusedId(&h) != entry.id);
        clickAt(&h, .{ inside, entry.center()[1] });
        _ = try h.settle(clipsView, &s);
        try testing.expectEqual(entry.id, focusedId(&h).?);
    }
}

test "flex: content that moves wholly inside a clip's hidden part damages nothing" {
    const Hidden = struct {
        x: f32 = 0,
        fn paint(s: *@This(), ui: *Ui, area: Area) void {
            ui.list.element(area.key) catch |e| ui.fail(e);
            ui.list.box(.{ .x = area.rect.x + 150 + s.x, .y = area.rect.y, .w = 20, .h = 20 }, .{ .fill = ui.theme.focus }, null) catch |e| ui.fail(e);
        }
        fn view(ui: *Ui, s: *@This()) void {
            ui.column(.{ .pad = 10 });
            defer ui.end();
            ui.flex(.{ .w = .fixed(60), .h = .fixed(40), .clip = true });
            defer ui.end();
            ui.custom(.{ .w = .grow, .h = .grow }, s, paint);
        }
    };
    var h: Harness = undefined;
    try h.init(testing.allocator, .{ .size = .{ 260, 80 }, .motion = false });
    defer h.deinit();
    var s: Hidden = .{};
    _ = try h.settle(Hidden.view, &s);
    s.x = 30;
    const out = try h.frame(Hidden.view, &s);
    try testing.expect(out.damage.isEmpty());
}

// ── failed frames ─────────────────────────────────────────────────────────────────────────────

test "flex: a frame that can't be laid out fails; the frame on screen keeps its hits, focus and capture, and the next frame is whole" {
    var h: Harness = undefined;
    try h.init(testing.allocator, .{ .size = .{ 420, 360 }, .motion = false });
    defer h.deinit();
    var s: Settings = .{};
    _ = try h.settle(settingsView, &s);
    const down = try h.button("Down");
    const knob = try h.handle("knob");
    // Focus on Down (by a click), the knob held (a handle takes no focus).
    clickAt(&h, down.center());
    _ = try h.settle(settingsView, &s);
    try testing.expectEqual(@as(usize, 1), s.log.count("down"));
    const k = knob.center();
    h.move(k[0], k[1]);
    h.press(k[0], k[1]);
    _ = try h.settle(settingsView, &s);

    // The next frame would move everything (a short note) but can't be laid out.
    s.bad = true;
    s.note = "Short.";
    try testing.expectError(error.BadLayout, h.frame(settingsView, &s));
    try testing.expectError(error.BadLayout, h.frame(settingsView, &s));
    // Input still finds what is on screen: Down focused, the knob held, both where they were drawn.
    try testing.expectEqual(down.id, focusedId(&h).?);
    try testing.expectEqual(knob.id, h.ui.held().?.id);
    try testing.expectEqual(knob.rect, h.ui.held().?.rect);
    try testing.expectEqual(down.rect, (try h.button("Down")).rect);
    // The knob is let go, Enter activates the focused Down, and a click on Up where it is shown
    // counts (it was lost once): each once, in order.
    h.release(k[0], k[1]);
    h.tap(.enter, .{});
    try h.click("Up");
    s.bad = false;
    const out = try h.frame(settingsView, &s);
    // The frame after a failure is drawn whole.
    try testing.expectEqual(@as(u64, h.width * h.height), out.damage.area());
    _ = try h.settle(settingsView, &s);
    try s.log.expectOrder(&.{ "down", "grab", "release", "down", "up" });
    try s.log.expectOneBuildEach();
    // Now everything is where the new frame put it.
    try testing.expect((try h.button("Down")).rect.y < down.rect.y);
}

test "flex: a frame whose damage can't be worked out keeps the hits of the frame on screen" {
    var failing = std.testing.FailingAllocator.init(testing.allocator, .{});
    var h: Harness = undefined;
    try h.init(failing.allocator(), .{ .size = .{ 420, 360 }, .motion = false, .check_every_frame = false });
    defer h.deinit();
    var s: Settings = .{};
    _ = try h.settle(settingsView, &s);
    const up = try h.button("Up");
    const Many = struct {
        fn view(ui: *Ui, st: *Settings) void {
            settingsView(ui, st);
            // Far more elements than before: the damage tracker must grow, and can't.
            for (0..300) |i| ui.label("{d}", .{i});
        }
    };
    h.ui.beginFrame(.{ .size = h.size, .scale = h.scale, .now = h.now });
    s.note = "Short.";
    Many.view(&h.ui, &s);
    failing.fail_index = failing.alloc_index;
    failing.resize_fail_index = failing.resize_index;
    try testing.expectError(error.OutOfMemory, h.ui.endFrame());
    failing.fail_index = std.math.maxInt(usize);
    failing.resize_fail_index = std.math.maxInt(usize);
    try testing.expectEqual(up.rect, (try h.button("Up")).rect);
    clickAt(&h, up.center());
    _ = try h.settle(settingsView, &s);
    try testing.expectEqual(@as(usize, 1), s.log.count("up"));
    try h.expectFullRedraw();
}

test "flex: a click a failed frame already handed to the view is not handed out again" {
    const Once = struct {
        saves: u32 = 0,
        fail: bool = false,
        fn view(ui: *Ui, s: *@This()) void {
            ui.column(.{ .pad = 12 });
            defer ui.end();
            ui.flex(.{ .w = .grow });
            defer ui.end();
            if (ui.button("Save", .{})) s.saves += 1;
            if (s.fail) ui.fail(error.OutOfMemory);
        }
    };
    var h: Harness = undefined;
    try h.init(testing.allocator, .{ .size = .{ 200, 120 }, .motion = false });
    defer h.deinit();
    var s: Once = .{};
    _ = try h.settle(Once.view, &s);
    try h.click("Save");
    s.fail = true;
    try testing.expectError(error.OutOfMemory, h.frame(Once.view, &s));
    try testing.expectEqual(@as(u32, 1), s.saves);
    s.fail = false;
    _ = try h.settle(Once.view, &s);
    try testing.expectEqual(@as(u32, 1), s.saves);
    try h.click("Save");
    _ = try h.settle(Once.view, &s);
    try testing.expectEqual(@as(u32, 2), s.saves);
}

// ── misuse ────────────────────────────────────────────────────────────────────────────────────

test "flex: place inside a region, a region inside a custom painting, and an extra end there each fail their frame only" {
    const Misuse = struct {
        how: enum { none, place, nested, extra_end, too_wide } = .none,
        clicks: u32 = 0,
        fn inner(s: *@This(), ui: *Ui, _: Area) void {
            switch (s.how) {
                .nested => {
                    ui.flex(.{});
                    ui.label("inside", .{});
                    ui.end();
                },
                .extra_end => ui.end(),
                else => {},
            }
        }
        fn view(ui: *Ui, s: *@This()) void {
            ui.column(.{ .pad = 12 });
            defer ui.end();
            ui.flex(.{ .w = .grow, .gap = 4 });
            defer ui.end();
            if (s.how == .place) _ = ui.place(10, 10);
            if (s.how == .too_wide) ui.custom(.{ .w = .fixed(std.math.inf(f32)) }, s, inner);
            ui.custom(.{ .w = .grow, .h = .fixed(10) }, s, inner);
            if (ui.button("Go", .{})) s.clicks += 1;
        }
    };
    var h: Harness = undefined;
    try h.init(testing.allocator, .{ .size = .{ 200, 120 }, .motion = false });
    defer h.deinit();
    var s: Misuse = .{};
    _ = try h.settle(Misuse.view, &s);
    for ([_]@TypeOf(s.how){ .place, .nested, .extra_end, .too_wide }, [_]root.Error{ error.BadLayout, error.BadLayout, error.Unbalanced, error.BadLayout }) |how, err| {
        s.how = how;
        try testing.expectError(err, h.frame(Misuse.view, &s));
        s.how = .none;
        try h.click("Go");
        _ = try h.settle(Misuse.view, &s);
    }
    try testing.expectEqual(@as(u32, 4), s.clicks);
}

test "flex: boxes nested too deep fail their frame only, and leave nothing open" {
    const Deep = struct {
        boxes: u32 = 0,
        cell: bool = false,
        clicks: u32 = 0,
        painted: u32 = 0,
        fn inner(s: *@This(), _: *Ui, _: Area) void {
            s.painted += 1;
        }
        fn view(ui: *Ui, s: *@This()) void {
            ui.column(.{ .pad = 12 });
            defer ui.end();
            for (0..s.boxes) |_| ui.flex(.{ .w = .grow });
            ui.label("inside", .{});
            for (0..s.boxes) |_| ui.end();
            // Full to the brim: the custom painting has no room for its own box.
            for (0..max_depth - 2) |i| if (s.cell) ui.scope(i);
            if (s.cell) ui.custom(.{ .w = .fixed(10), .h = .fixed(10) }, s, inner);
            for (0..max_depth - 2) |_| if (s.cell) ui.end();
            if (ui.button("Go", .{})) s.clicks += 1;
        }
    };
    var h: Harness = undefined;
    try h.init(testing.allocator, .{ .size = .{ 200, 200 }, .motion = false });
    defer h.deinit();
    var s: Deep = .{};
    _ = try h.settle(Deep.view, &s);
    var clicks: u32 = 0;
    for ([_]u32{ 30, 31, 32, 33, 60 }) |boxes| {
        s.boxes = boxes;
        // The window and the column take two of the places.
        if (boxes <= max_depth - 2) _ = try h.frame(Deep.view, &s) else try testing.expectError(error.TooDeep, h.frame(Deep.view, &s));
        s.boxes = 0;
        try h.click("Go");
        _ = try h.settle(Deep.view, &s);
        clicks += 1;
        try testing.expectEqual(clicks, s.clicks);
    }
    s.cell = true;
    try testing.expectError(error.TooDeep, h.frame(Deep.view, &s));
    try testing.expectEqual(@as(u32, 0), s.painted);
    try testing.expectEqual(@as(u32, 0), h.ui.overflow);
    s.cell = false;
    try h.click("Go");
    _ = try h.settle(Deep.view, &s);
    try testing.expectEqual(clicks + 1, s.clicks);
}

// ── text and custom drawing outside a region ──────────────────────────────────────────────────

test "flex: outside a region, a paragraph wraps at the width left and a custom leaf is placed and painted at once" {
    const Plain = struct {
        slot: Slot = .{},
        inner_avail: f32 = 0,
        clicks: u32 = 0,
        fn paint(s: *@This(), ui: *Ui, area: Area) void {
            s.inner_avail = ui.available();
            s.slot.paint(ui, area);
            // Widgets go inside the box, from its top-left.
            if (ui.button("Inside", .{})) s.clicks += 1;
        }
        fn view(ui: *Ui, s: *@This()) void {
            ui.column(.{ .pad = 10, .gap = 4 });
            defer ui.end();
            ui.paragraph("{s}", .{long_note});
            ui.custom(.{ .w = .grow, .h = .fixed(50), .natural = .{ 0, 0 } }, s, paint);
            ui.label("after", .{});
        }
    };
    var h: Harness = undefined;
    try h.init(testing.allocator, .{ .size = .{ 200, 400 }, .motion = false });
    defer h.deinit();
    var s: Plain = .{};
    _ = try h.settle(Plain.view, &s);
    var lines: [16]draw.list.Text = undefined;
    const n = linesOf(&h, long_note, &lines);
    try testing.expect(n >= 4);
    for (lines[0..n], 0..) |ln, k| {
        try testing.expectEqual(@as(f32, 10), ln.x);
        try testing.expectApproxEqAbs(10 + @as(f32, @floatFromInt(k)) * bodyLine(&h), lineTop(ln), 0.001);
        try testing.expect(bodyWidth(&h, textOf(&h, ln)) <= 180.001);
    }
    const top = 10 + @as(f32, @floatFromInt(n)) * bodyLine(&h) + 4;
    try testing.expectEqual(draw.Rect{ .x = 10, .y = top, .w = 180, .h = 50 }, s.slot.rect);
    try testing.expectEqual(@as(f32, 180), s.inner_avail);
    const inside = try h.button("Inside");
    try testing.expectEqual(@as(f32, 10), inside.rect.x);
    try testing.expectEqual(top, inside.rect.y);
    try testing.expectApproxEqAbs(top + 50 + 4, lineTop(textCommand(&h, "after").?), 0.001);
    try h.click("Inside");
    _ = try h.settle(Plain.view, &s);
    try testing.expectEqual(@as(u32, 1), s.clicks);
}

test "flex: scopes inside a region tell apart buttons with one label" {
    const Rows = struct {
        removed: [3]u32 = @splat(0),
        fn view(ui: *Ui, s: *@This()) void {
            ui.column(.{ .pad = 8 });
            defer ui.end();
            ui.flex(.{ .w = .grow, .gap = 4 });
            defer ui.end();
            for (0..3) |i| {
                ui.scope(i);
                defer ui.end();
                ui.row(.{ .gap = 6 });
                defer ui.end();
                ui.label("Item {d}", .{i});
                if (ui.button("Remove", .{ .kind = .plain })) s.removed[i] += 1;
            }
        }
    };
    var h: Harness = undefined;
    try h.init(testing.allocator, .{ .size = .{ 240, 200 }, .motion = false });
    defer h.deinit();
    var s: Rows = .{};
    _ = try h.settle(Rows.view, &s);
    // Three "Remove" buttons: `find` sees no single one.
    try testing.expectError(error.NotFound, h.button("Remove"));
    var centres: [3][2]f32 = undefined;
    var n: usize = 0;
    for (h.ui.states.items) |st| if (st.hit) |hit| {
        try testing.expect(n < 3);
        centres[n] = .{ hit.rect.x + hit.rect.w / 2, hit.rect.y + hit.rect.h / 2 };
        n += 1;
    };
    try testing.expectEqual(@as(usize, 3), n);
    // The middle one by height is row 1's.
    var middle = centres[0];
    for (centres) |c| if (c[1] > @min(centres[0][1], centres[1][1], centres[2][1]) and c[1] < @max(centres[0][1], centres[1][1], centres[2][1])) {
        middle = c;
    };
    clickAt(&h, middle);
    _ = try h.settle(Rows.view, &s);
    try testing.expectEqual([3]u32{ 0, 1, 0 }, s.removed);
}

// ── partial redraws and memory ─────────────────────────────────────────────────────────────────

test "flex: partial redraws equal whole ones at 1x, 1.25x and 1.5x, in both themes, as the text wraps differently and the window resizes" {
    for ([_]u32{ 120, 150, 180 }) |per120| for ([_]root.Theme{ .dark, .light }) |theme| {
        var h: Harness = undefined;
        // `check_every_frame` compares each partial redraw with a whole one, byte for byte.
        try h.init(testing.allocator, .{ .size = .{ 380, 360 }, .scale = .{ .per120 = per120 }, .theme = theme });
        defer h.deinit();
        var s: Settings = .{};
        _ = try h.settle(settingsView, &s);
        for (0..6) |i| {
            s.note = if (i % 2 == 0) "Short note." else long_note;
            s.volume += 1;
            h.advance(16 * ms);
            const out = try h.frame(settingsView, &s);
            try testing.expect(!out.damage.isEmpty());
            try testing.expect(out.damage.area() < h.width * h.height);
        }
        try h.click("Up");
        _ = try h.settle(settingsView, &s);
        try resize(&h, .{ 300, 360 }, settingsView, &s);
        const k = (try h.handle("knob")).center();
        h.move(k[0], k[1]);
        h.press(k[0], k[1]);
        h.move(k[0] + 60, k[1]);
        h.release(k[0] + 60, k[1]);
        _ = try h.settle(settingsView, &s);
    };
}

test "flex: steady frames of a region allocate nothing (frames 10 to 20), while its text rewraps and it is clicked, dragged and typed into" {
    var failing = std.testing.FailingAllocator.init(testing.allocator, .{});
    var h: Harness = undefined;
    try h.init(failing.allocator(), .{ .size = .{ 420, 360 }, .check_every_frame = false });
    defer h.deinit();
    var s: Settings = .{};
    _ = try h.settle(settingsView, &s);
    clickAt(&h, (try h.textTarget("field")).center());
    _ = try h.settle(settingsView, &s);
    var k: [2]f32 = undefined;
    var marks: [2]usize = undefined;
    for (0..21) |i| {
        if (i == 10) marks = .{ failing.alloc_index, failing.resize_index };
        switch (i % 5) {
            0 => {
                k = (try h.handle("knob")).center();
                h.move(k[0], k[1]);
                h.press(k[0], k[1]);
            },
            1 => h.move(k[0] + @as(f32, @floatFromInt(i)), k[1]),
            2 => h.release(k[0] + @as(f32, @floatFromInt(i)), k[1]),
            3 => {
                // Clicking Up took focus: a press on the field gives it back.
                const f = (try h.textTarget("field")).center();
                h.move(f[0], f[1]);
                h.press(f[0], f[1]);
                h.release(f[0], f[1]);
                try testing.expect(h.typeText("é"));
            },
            else => try h.click("Up"),
        }
        s.note = if (i % 2 == 0) "Short note." else long_note;
        h.advance(16 * ms);
        _ = try h.frame(settingsView, &s);
    }
    try testing.expect(s.log.count("grab") >= 4);
    try testing.expect(s.log.count("up") >= 3);
    try testing.expectEqual(marks[0], failing.alloc_index);
    try testing.expectEqual(marks[1], failing.resize_index);
}

test "paragraphs preserve explicit lines, including empty ones, in both layouts" {
    const Page = struct {
        flexible: bool,
        fn view(ui: *Ui, s: *@This()) void {
            if (s.flexible) ui.flex(.{ .w = .grow });
            ui.paragraph("first\r\n\nlast\n", .{});
            if (s.flexible) ui.end();
            ui.label("after", .{});
        }
    };
    var h: Harness = undefined;
    try h.init(testing.allocator, .{ .size = .{ 120, 180 }, .motion = false });
    defer h.deinit();
    for ([_]bool{ false, true }) |flexible| {
        var page: Page = .{ .flexible = flexible };
        _ = try h.frame(Page.view, &page);
        const first = textCommand(&h, "first") orelse return error.MissingFirstLine;
        const last = textCommand(&h, "last") orelse return error.MissingLastLine;
        const after = textCommand(&h, "after") orelse return error.MissingLabel;
        try testing.expectApproxEqAbs(lineTop(first) + 2 * bodyLine(&h), lineTop(last), 0.001);
        try testing.expectApproxEqAbs(lineTop(first) + 4 * bodyLine(&h), lineTop(after), 0.001);
    }
}

test "unplaced input targets cannot bypass a flexible region's clip" {
    const Page = struct {
        field: bool,
        fn view(ui: *Ui, s: *@This()) void {
            ui.flex(.{ .w = .fixed(10), .h = .fixed(10), .clip = true });
            defer ui.end();
            const outside: draw.Rect = .{ .x = 40, .y = 40, .w = 40, .h = 40 };
            if (s.field) {
                _ = ui.textTarget("field", outside);
            } else {
                _ = ui.handle("grip", outside);
            }
        }
    };
    var h: Harness = undefined;
    try h.init(testing.allocator, .{ .size = .{ 120, 100 }, .motion = false });
    defer h.deinit();
    for ([_]bool{ false, true }) |field| {
        var page: Page = .{ .field = field };
        try testing.expectError(error.BadLayout, h.frame(Page.view, &page));
        try testing.expect(h.ui.find(.handle, "grip") == null and h.ui.find(.text, "field") == null);
    }
}

test "Tab skips fully clipped controls and a hidden button loses its pending Space" {
    const Page = struct {
        hide: bool = true,
        clicks: u32 = 0,
        fn view(ui: *Ui, s: *@This()) void {
            ui.flex(.{ .w = .fixed(if (s.hide) 0 else 80), .clip = true });
            if (ui.button("First", .{})) s.clicks += 1;
            ui.end();
            _ = ui.button("Next", .{});
        }
    };
    var h: Harness = undefined;
    try h.init(testing.allocator, .{ .size = .{ 200, 120 }, .motion = false });
    defer h.deinit();
    var s: Page = .{};
    _ = try h.settle(Page.view, &s);
    h.tap(.tab, .{});
    _ = try h.settle(Page.view, &s);
    try testing.expect((try h.button("Next")).focused);

    s.hide = false;
    _ = try h.frame(Page.view, &s);
    h.tap(.tab, .{});
    _ = try h.settle(Page.view, &s);
    try testing.expect((try h.button("First")).focused);
    h.key(.space, true, .{});
    _ = try h.settle(Page.view, &s);
    s.hide = true;
    _ = try h.frame(Page.view, &s);
    _ = try h.settle(Page.view, &s);
    try testing.expect((try h.button("Next")).focused);
    h.key(.space, false, .{});
    _ = try h.settle(Page.view, &s);
    try testing.expectEqual(@as(u32, 0), s.clicks);
}

test "a failed frame disabling a held button cannot cancel the visible press" {
    const Page = struct {
        fail: bool = false,
        clicks: u32 = 0,
        fn view(ui: *Ui, s: *@This()) void {
            if (ui.button("Keep", .{ .enabled = !s.fail })) s.clicks += 1;
            if (s.fail) ui.fail(error.OutOfMemory);
        }
    };
    var h: Harness = undefined;
    try h.init(testing.allocator, .{ .size = .{ 160, 100 }, .motion = false });
    defer h.deinit();
    var s: Page = .{};
    _ = try h.settle(Page.view, &s);
    const p = (try h.button("Keep")).center();
    h.press(p[0], p[1]);
    _ = try h.settle(Page.view, &s);
    s.fail = true;
    try testing.expectError(error.OutOfMemory, h.frame(Page.view, &s));
    try testing.expect(h.ui.held() != null);
    s.fail = false;
    h.release(p[0], p[1]);
    _ = try h.settle(Page.view, &s);
    try testing.expectEqual(@as(u32, 1), s.clicks);
}

test "words with room to spare are never cut or wrapped, whatever the pads and the size" {
    // A box is as wide as its words and pads; taking the pads off again rounds, in the last bit of an f32.
    const Row = struct {
        words: []const u8 = "",
        pad: f32 = 0,
        paragraph: bool = false,
        fn view(ui: *Ui, s: *@This()) void {
            ui.flex(.{ .dir = .row, .gap = 8, .pad = s.pad });
            ui.flex(.{ .pad = s.pad });
            if (s.paragraph) ui.paragraph("{s}", .{s.words}) else ui.label("{s}", .{s.words});
            ui.end();
            ui.label("x", .{});
            ui.end();
        }
    };
    var varied: text.Fonts = .{};
    _ = try varied.addVariable(root.fonts.inter_variable, &.{ .{ .tag = "wght".*, .value = 450 }, .{ .tag = "opsz".*, .value = 15 } });
    for ([_]struct { ?*const text.Fonts, f32 }{ .{ null, 14 }, .{ null, 13.3 }, .{ &varied, 14 } }) |how| {
        var theme: root.Theme = .dark;
        theme.body.size = how[1];
        var h: Harness = undefined;
        try h.init(testing.allocator, .{ .size = .{ 600, 100 }, .theme = theme, .fonts = how[0], .check_every_frame = false });
        defer h.deinit();
        for ([_][]const u8{ "Save", "Volume", "Reset all", "Show the date", "12:45" }) |words|
            for ([_]f32{ 4, 5.3, 6.4, 7.1, 8, 9.6, 12.8, 16, 20 }) |pad| for ([_]bool{ false, true }) |paragraph| {
                var s: Row = .{ .words = words, .pad = pad, .paragraph = paragraph };
                _ = try h.frame(Row.view, &s);
                var lines: [4]draw.list.Text = undefined;
                try testing.expectEqual(1, linesOf(&h, words, &lines));
                for (h.ui.list.commands.items) |*cmd| if (cmd.* == .text) {
                    const shown = h.ui.list.textOf(&cmd.text);
                    try testing.expect(std.mem.eql(u8, shown, words) or std.mem.eql(u8, shown, "x"));
                };
            };
    }
}

test "flex: each text of a paragraph starts at its own side, and all its lines stay there" {
    // The second runs from the right, also on the line that starts with an English word.
    const note = "From the left\nשלום עולם שלום Google עולם שלום עולם\nand back";
    for ([_]bool{ true, false }) |flexible| {
        const Page = struct {
            flexible: bool,
            fn view(ui: *Ui, s: *@This()) void {
                ui.column(.{ .pad = 12 });
                defer ui.end();
                if (s.flexible) ui.flex(.{ .w = .grow });
                defer if (s.flexible) ui.end();
                ui.paragraph("{s}", .{note});
            }
        };
        var h: Harness = undefined;
        try h.init(testing.allocator, .{ .size = .{ 160, 300 }, .motion = false });
        defer h.deinit();
        var s: Page = .{ .flexible = flexible };
        _ = try h.settle(Page.view, &s);
        var right: f32 = 0;
        var turned: usize = 0;
        for (h.ui.list.commands.items) |*cmd| switch (cmd.*) {
            .text => |t| {
                const words = textOf(&h, t);
                const end = t.x + bodyWidth(&h, words);
                if (std.mem.find(u8, note, words).? < 14 or std.mem.find(u8, "and back", words) != null) {
                    try testing.expectEqual(.ltr, t.direction);
                    try testing.expectEqual(@as(f32, 12), t.x);
                } else {
                    try testing.expectEqual(.rtl, t.direction);
                    // They end at one place.
                    if (turned > 0) try testing.expectApproxEqAbs(right, end, 0.01);
                    right = end;
                    turned += 1;
                }
            },
            else => {},
        };
        try testing.expect(turned >= 2 and right <= 148.01);
    }
}

const Lined = struct {
    dir: root.Flex.Dir = .column,
    n: usize = 3,

    fn view(ui: *Ui, l: *Lined) void {
        ui.flex(.{ .dir = l.dir, .w = .fixed(200), .h = .fixed(100), .pad_x = 10, .pad_y = 4, .gap = 6, .lines = true });
        defer ui.end();
        for (0..l.n) |i| {
            ui.scope(i);
            defer ui.end();
            // Boxes and plain children alike; what is in a child isn't parted.
            if (i == 1) ui.flex(.{ .pad = 1 });
            defer if (i == 1) ui.end();
            ui.label("a", .{});
            if (i == 1) ui.label("b", .{});
        }
    }
};

test "thin lines part a box's children in the middle of the gap, and nothing else" {
    for ([_]root.Flex.Dir{ .column, .row, .stack }) |dir| for ([_]u32{ 120, 150, 240 }) |scale| for (0..4) |n| {
        var l: Lined = .{ .dir = dir, .n = n };
        var h: Harness = undefined;
        try h.init(testing.allocator, .{ .size = .{ 300, 200 }, .scale = .{ .per120 = scale } });
        defer h.deinit();
        const out = try h.frame(Lined.view, &l);
        const f = @as(f32, @floatFromInt(scale)) / 120;
        var words: [8]draw.Rect = undefined;
        var seen: usize = 0;
        var lines: [8]draw.Rect = undefined;
        var count: usize = 0;
        for (out.list.commands.items) |*c| switch (c.*) {
            .box => |b| {
                lines[count] = b.rect;
                count += 1;
            },
            .text => |*t| {
                words[seen] = .{ .x = t.x, .y = t.baseline, .w = 0, .h = 0 };
                seen += 1;
            },
            else => {},
        };
        try testing.expectEqual(if (dir == .stack) 0 else n -| 1, count);
        for (lines[0..count], 0..) |r, i| {
            const along = if (dir == .column) r.y else r.x;
            // On whole device pixels, and one of them thick.
            try testing.expectApproxEqAbs(@round(along * f), along * f, 0.01);
            try testing.expectApproxEqAbs(@max(@round(f), 1), (if (dir == .column) r.h else r.w) * f, 0.01);
            if (dir == .column) {
                try testing.expectEqual([2]f32{ 10, 180 }, .{ r.x, r.w });
                const after = words[if (i == 0) 1 else 3];
                try testing.expect(words[if (i == 0) 0 else 2].y < r.y and r.y < after.y);
            } else {
                try testing.expectEqual([2]f32{ 4, 92 }, .{ r.y, r.h });
                try testing.expect(words[if (i == 0) 0 else 1].x < r.x and r.x < words[if (i == 0) 1 else 3].x);
            }
        }
    };
}

test "a picture as big as it is lies on whole pixels, in a region and outside of one" {
    const Page = struct {
        in_flex: bool,
        fn view(ui: *Ui, p: *@This()) void {
            const pixels = struct {
                const all: [30 * 30]u32 = @splat(0xff102030);
            };
            if (p.in_flex) ui.flex(.{ .pad = 7.3 }) else ui.column(.{ .pad = 7.3 });
            defer ui.end();
            std.debug.assert(ui.px(24) == 30);
            ui.image(.{ .pixels = &pixels.all, .width = 30, .height = 30, .id = 1 }, .{});
            ui.image(.{ .pixels = &pixels.all, .width = 30, .height = 30, .id = 1 }, .{ .w = .fixed(50), .h = .fixed(10), .radius = 3, .opacity = 0.5 });
            ui.image(.{ .pixels = &.{}, .width = 0, .height = 0 }, .{});
        }
    };
    for ([_]bool{ false, true }) |in_flex| {
        var p: Page = .{ .in_flex = in_flex };
        var h: Harness = undefined;
        try h.init(testing.allocator, .{ .scale = .{ .per120 = 150 } });
        defer h.deinit();
        _ = try h.frame(Page.view, &p);
        var seen: usize = 0;
        for (h.ui.list.commands.items) |c| if (c == .image) {
            const r = c.image.rect;
            if (seen == 0) {
                const d = r.snap(.{ .per120 = 150 });
                try testing.expectEqual(30, d.width());
                try testing.expectEqual(30, d.height());
                // 7.3 is 9.125 pixels: it goes to 9.
                try testing.expectApproxEqAbs(9, r.x * 1.25, 1e-4);
            } else {
                try testing.expectApproxEqAbs(50, r.w, 1e-4);
                try testing.expectEqual(0.5, c.image.opacity);
            }
            seen += 1;
        };
        try testing.expectEqual(2, seen);
    }
}

test "a button with a symbol: before its words in their colour, and square when it is alone" {
    const Page = struct {
        in_flex: bool,
        enabled: bool = true,
        fn view(ui: *Ui, p: *@This()) void {
            const pixels = struct {
                const all: [20 * 20]u32 = @splat(0xff000000);
            };
            const one: draw.canvas.Image = .{ .pixels = &pixels.all, .width = 20, .height = 20, .id = 1 };
            if (p.in_flex) ui.flex(.{ .pad = 7.3, .gap = 4 }) else ui.column(.{ .pad = 7.3, .gap = 4 });
            defer ui.end();
            std.debug.assert(ui.px(16) == 20);
            _ = ui.button("Plain words", .{});
            _ = ui.button("Words", .{ .key = "both", .symbol = one, .shows = "Plain words", .enabled = p.enabled });
            _ = ui.button("Close", .{ .symbol = one, .shows = "", .enabled = p.enabled });
        }
    };
    for ([_]bool{ false, true }) |in_flex| for ([_]bool{ true, false }) |enabled| {
        var p: Page = .{ .in_flex = in_flex, .enabled = enabled };
        var h: Harness = undefined;
        try h.init(testing.allocator, .{ .scale = .{ .per120 = 150 } });
        defer h.deinit();
        _ = try h.frame(Page.view, &p);
        const t = h.ui.theme;
        const plain = h.ui.find(.button, "Plain words").?.rect;
        const both = h.ui.find(.button, "Words").?.rect;
        const alone = h.ui.find(.button, "Close").?.rect;
        try testing.expectApproxEqAbs(plain.w + 16 + 8, both.w, 1e-3);
        try testing.expectApproxEqAbs(t.control_height, alone.w, 1e-3);
        var seen: usize = 0;
        var letters: f32 = 0;
        for (h.ui.list.commands.items) |c| switch (c) {
            .text => |w| letters = w.x,
            .image => |i| {
                const in = if (seen == 0) both else alone;
                const d = i.rect.snap(.{ .per120 = 150 });
                try testing.expectEqual([2]i32{ 20, 20 }, [2]i32{ @intCast(d.width()), @intCast(d.height()) });
                try testing.expect(i.image.ink.?.eql(if (enabled) t.normal.text else t.disabled_text));
                try testing.expectApproxEqAbs(in.y + in.h / 2, i.rect.y + i.rect.h / 2, 0.5);
                if (seen == 1) try testing.expectApproxEqAbs(in.x + in.w / 2, i.rect.x + i.rect.w / 2, 0.5);
                seen += 1;
            },
            else => {},
        };
        try testing.expectEqual(2, seen);
        // The words of the second: a gap after the picture.
        try testing.expectApproxEqAbs(both.x + (both.w - (plain.w - 2 * t.control_pad) - 24) / 2 + 24, letters, 0.6);
    };
}

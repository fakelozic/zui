//! typography: a small specimen of one variable font, Inter Variable. Four buttons move the big
//! word and the paragraph along the font's two axes, weight and optical size; around them, fixed
//! instances of the same file set the window's own text.
//!
//! `zig build examples` builds it into zig-out/bin/typography; run it inside a Wayland session.
//! `ZUI_THEME=light` picks the light theme. Its tests drive the same view headless and keep its
//! pictures in tests/golden/.

const std = @import("std");
const zui = @import("zui");

const draw = zui.draw;
const text = zui.text;

/// std's per-thread signal stack is 256 KiB of resident memory by default; 128 KiB still prints
/// a whole stack trace (examples/hello says how this was measured).
pub const std_options: std.Options = .{ .signal_stack_size = 1 << 17 };

/// The whole family, in the program once: every face below is an instance of these bytes.
const inter = zui.ui.fonts.inter_variable;

/// Where the specimen opens: between the named weights, and at an optical size for big text.
const start_weight = 437;
const start_optical = 28;
const weight_step = 23;
const optical_step = 1.5;

/// The specimen's state: where the two axes stand, and the fonts that follow them.
pub const State = struct {
    weight: f32 = start_weight,
    optical: f32 = start_optical,
    fonts: text.Fonts,
    /// The face the buttons move.
    sample: text.FaceId,
    /// The window's own text: ordinary, and what stands out from it.
    quiet: text.FaceId,
    strong: text.FaceId,
    /// "variation", a letter at each weight from 100 to 900.
    ramp: [ramp_word.len]text.FaceId,

    const ramp_word = "variation";

    /// Makes the instances. They hold no font data: 13 faces, one file.
    pub fn init() !State {
        // snippet: instances
        var fonts: text.Fonts = .{};
        // What the theme's text styles find by weight: see `themed`.
        const body = try fonts.addVariable(inter, &.{ .wght(450), .opsz(14) });
        const strong = try fonts.addVariable(inter, &.{ .wght(560), .opsz(14) });
        _ = try fonts.addVariable(inter, &.{ .wght(640), .opsz(20) });
        // What the buttons move.
        const sample = try fonts.addVariable(inter, &.{ .wght(start_weight), .opsz(start_optical) });
        // end-snippet
        var ramp: [ramp_word.len]text.FaceId = undefined;
        for (&ramp, 0..) |*face, i| {
            const step: f32 = @floatFromInt(i);
            // A hair off the named weights, so `byWeight` never takes one for the window's own.
            face.* = try fonts.addVariable(inter, &.{ .wght(101 + step * 99.75), .opsz(32) });
        }
        return .{ .fonts = fonts, .sample = sample, .quiet = body, .strong = strong, .ramp = ramp };
    }
};

/// `base` with text styles that ask for the weights `State.init` made.
pub fn themed(base: zui.ui.Theme) zui.ui.Theme {
    var t = base;
    t.body = .{ .size = 14, .weight = 450 };
    t.button = .{ .size = 14, .weight = 560 };
    t.heading = .{ .size = 20, .weight = 640 };
    return t;
}

/// Opens the specimen's window; returns when it is closed.
pub fn main(init: std.process.Init) !void {
    var state: State = try .init();
    const theme = themed(zui.runner.themeFrom(.of(init.minimal.environ)).*);
    try zui.run(init, State, &state, .{
        .app_id = "io.github.fakelozic.typography",
        .title = "Typography",
        .size = size,
        .min_size = .{ 640, 420 },
        .theme = &theme,
        .fonts = &state.fonts,
        .view = view,
    });
}

/// The window's size to start with.
pub const size: [2]u32 = .{ 1000, 548 };
const pad = 44;
const card_width = 300;
const word = "Ångström";
const word_size = 108;

// snippet: vary
/// Draws the specimen for where the axes stand now.
pub fn view(ui: *zui.Ui, s: *State) void {
    // Before any text: this frame is laid out and drawn with the face as it is from here on.
    s.fonts.vary(s.sample, &.{ .wght(s.weight), .opsz(s.optical) }) catch |err| switch (err) {
        error.BadFont, error.NotVariable, error.UnsupportedFont, error.UnknownAxis => unreachable, // `State.init` made it
        error.BadCoordinate => {}, // not a number: the face stays as it was
    };
    // end-snippet
    ui.row(.{ .pad = pad, .gap = pad });
    defer ui.end();
    const width = ui.available();
    const left = @max(width - card_width - pad, 320);
    specimen(ui, s, left);
    if (width - left - pad >= card_width) departures(ui, s);
}

/// The left side: the word, the controls, the paragraph and the ramp.
fn specimen(ui: *zui.Ui, s: *State, width: f32) void {
    ui.column(.{});
    defer ui.end();
    // As wide as it may be, whatever the axes do to the text: the card beside it stays put.
    _ = ui.place(width, 0);
    ui.heading("Inter Variable");
    space(ui, 2);
    line(ui, .{ .face = s.quiet, .size = 14 }, ui.theme.dim, width, "Every weight and optical size, from one file");
    space(ui, 22);
    // Big letters want to sit closer than their advances say, the more so the bigger they are.
    line(ui, .{ .face = s.sample, .size = word_size, .spacing = -1.5 }, ui.theme.text, width, word);
    space(ui, 14);

    {
        ui.row(.{ .gap = 8 });
        defer ui.end();
        if (ui.button("Lighter", .{ .enabled = s.weight > 100 })) s.weight = @max(s.weight - weight_step, 100);
        if (ui.button("Heavier", .{ .enabled = s.weight < 900 })) s.weight = @min(s.weight + weight_step, 900);
        _ = ui.place(8, 0);
        if (ui.button("For text", .{ .enabled = s.optical > 14 })) s.optical = @max(s.optical - optical_step, 14);
        if (ui.button("For display", .{ .enabled = s.optical < 32 })) s.optical = @min(s.optical + optical_step, 32);
        if (ui.button("Reset", .{ .kind = .plain })) {
            s.weight = start_weight;
            s.optical = start_optical;
        }
    }
    space(ui, 14);
    var buf: [64]u8 = undefined;
    const at = std.fmt.bufPrint(&buf, "Weight {d}   Optical size {d:.1}", .{ s.weight, s.optical }) catch unreachable; // 64 bytes hold both
    line(ui, .{ .face = s.strong, .size = 13, .tabular = true }, ui.theme.focus, width, at);
    space(ui, 20);

    const body: text.Style = .{ .face = s.sample, .size = 16 };
    const words = "Small text wants open letters and room between them. Large text wants fine joins and a tight fit. " ++
        "An optical size axis draws each as it should be, instead of scaling one into the other.";
    var lines: [4][]const u8 = undefined;
    for (lines[0..text.wrap(ui.fonts, body, words, width, &lines)]) |l| {
        line(ui, body, ui.theme.text, width, l);
        space(ui, 4);
    }
    space(ui, 14);
    lightToHeavy(ui, s);
}

/// "variation", lightest to heaviest. Its letters are nine instances in one line.
fn lightToHeavy(ui: *zui.Ui, s: *const State) void {
    const px = 72;
    const key = ui.placeKey();
    const r = ui.place(0, ui.fonts.get(s.ramp[0]).lineHeight(px));
    ui.list.element(key) catch |err| return ui.fail(err);
    var x = r.x;
    for (State.ramp_word, s.ramp) |letter, face| {
        x += text.addText(&ui.list, ui.fonts, .{ .face = face, .size = px }, x, r.y, ui.theme.text, &.{letter}, null) catch |err| return ui.fail(err);
    }
}

/// The right side: the kind of text an app is full of, in three fixed weights.
fn departures(ui: *zui.Ui, s: *const State) void {
    const t = ui.theme;
    const key = ui.placeKey();
    const rows = [_][4][]const u8{
        .{ "07:42", "Göteborg", "10", "On time" },
        .{ "07:51", "Malmö, Köpenhamn", "11", "+ 7 min" },
        .{ "08:05", "Östersund", "3", "On time" },
        .{ "08:17", "Ängelholm", "1", "On time" },
        .{ "08:31", "Uppsala, Gävle", "14", "On time" },
        .{ "08:40", "Linköping", "12", "+ 2 min" },
    };
    const row_height = 56; // whole device pixels at 1.25x and 1.5x, so the rules are all one weight
    const rows_at = 76;
    const foot_at = rows_at + rows.len * row_height;
    const r = ui.place(card_width, foot_at + 48);
    const paint: Painter = .{ .ui = ui };
    ui.list.element(key) catch |err| return ui.fail(err);
    ui.list.box(r, .{ .radius = 16, .fill = t.normal.fill, .border = .{ .width = 1, .color = t.normal.border } }, null) catch |err| return ui.fail(err);
    const x = r.x + 20;
    const inner = card_width - 40;
    paint.left(.{ .face = ui.faces.heading, .size = 18 }, x, r.y + 18, t.text, "Departures");
    paint.left(.{ .face = s.quiet, .size = 12 }, x, r.y + 42, t.dim, "Stockholm C, from 07:40");
    for (rows, 0..) |row, i| {
        const top = r.y + rows_at + @as(f32, @floatFromInt(i)) * row_height;
        ui.list.box(.{ .x = x, .y = top, .w = inner, .h = 1 }, .{ .fill = t.normal.border }, null) catch |err| return ui.fail(err);
        const late = row[3][0] == '+';
        paint.left(.{ .face = s.strong, .size = 15, .tabular = true }, x, top + 10, t.text, row[0]);
        paint.left(.{ .face = s.quiet, .size = 15 }, x + 60, top + 10, t.text, row[1]);
        paint.right(.{ .face = s.strong, .size = 15, .tabular = true }, x + inner, top + 10, t.text, row[2]);
        paint.left(.{ .face = if (late) s.strong else s.quiet, .size = 12 }, x + 60, top + 30, if (late) t.focus else t.dim, row[3]);
    }
    const foot = r.y + foot_at;
    ui.list.box(.{ .x = x, .y = foot, .w = inner, .h = 1 }, .{ .fill = t.normal.border }, null) catch |err| return ui.fail(err);
    paint.left(.{ .face = s.quiet, .size = 12 }, x, foot + 16, t.dim, "Adult, one way");
    paint.right(.{ .face = s.strong, .size = 15, .tabular = true }, x + inner, foot + 13, t.text, "1,117.40 kr");
}

/// Adds lines of text to the element being drawn.
const Painter = struct {
    ui: *zui.Ui,

    fn left(p: Painter, style: text.Style, x: f32, top: f32, color: draw.Color, words: []const u8) void {
        _ = text.addText(&p.ui.list, p.ui.fonts, style, x, top, color, words, null) catch |err| p.ui.fail(err);
    }

    fn right(p: Painter, style: text.Style, x: f32, top: f32, color: draw.Color, words: []const u8) void {
        p.left(style, x - text.measure(p.ui.fonts, style, words), top, color, words);
    }
};

// snippet: line
/// One line of text in any style, as the next child of the column; cut with "…" at `most`.
fn line(ui: *zui.Ui, style: text.Style, color: draw.Color, most: f32, words: []const u8) void {
    const key = ui.placeKey();
    const width = @min(text.measure(ui.fonts, style, words), most);
    const r = ui.place(width, ui.fonts.get(style.face).lineHeight(style.size));
    ui.list.element(key) catch |err| return ui.fail(err);
    _ = text.addText(&ui.list, ui.fonts, style, r.x, r.y, color, words, most) catch |err| ui.fail(err);
}
// end-snippet

fn space(ui: *zui.Ui, height: f32) void {
    _ = ui.place(0, height);
}

const Harness = zui.ui.testing.Harness;

fn start(h: *Harness, state: *State, scale: draw.Scale, base: zui.ui.Theme) !void {
    try h.init(std.testing.allocator, .{ .size = size, .scale = scale, .theme = themed(base), .fonts = &state.fonts });
    _ = try h.settle(view, state);
}

test "the buttons move the word along both axes, and stop at the ends" {
    var state: State = try .init();
    var h: Harness = undefined;
    try start(&h, &state, .one, .dark);
    defer h.deinit();
    const key = state.fonts.get(state.sample).variationKey();
    try h.click("Heavier");
    _ = try h.settle(view, &state); // each frame is checked against a whole redraw
    try std.testing.expectEqual(@as(f32, start_weight + weight_step), state.weight);
    try std.testing.expect(state.fonts.get(state.sample).variationKey() != key);
    for (0..4) |_| {
        try h.click("For display");
        _ = try h.settle(view, &state);
    }
    try std.testing.expectEqual(@as(f32, 32), state.optical);
    try std.testing.expect(!(try h.button("For display")).enabled);
    while (state.weight > 100) {
        try h.click("Lighter");
        _ = try h.settle(view, &state);
    }
    try std.testing.expect(!(try h.button("Lighter")).enabled);
    // The window's own text never moves: the theme finds the same faces at every weight.
    try std.testing.expectEqual(state.quiet, h.ui.faces.body);
    try std.testing.expectEqual(state.strong, h.ui.faces.button);
    // Back where it started, it is the same picture: nothing of the other instances is left.
    try h.click("Reset");
    h.move(1, 1);
    _ = try h.settle(view, &state);
    try std.testing.expectEqual(key, state.fonts.get(state.sample).variationKey());
}

test "golden: the specimen as it opens, dark at 1x and 1.5x, and light at 1.25x" {
    const shots = [_]struct { draw.Scale, zui.ui.Theme, []const u8 }{
        .{ .one, .dark, "typography-dark-1x" },
        .{ .{ .per120 = 180 }, .dark, "typography-dark-1.5x" },
        .{ .{ .per120 = 150 }, .light, "typography-light-1.25x" },
    };
    for (shots) |shot| {
        var state: State = try .init();
        var h: Harness = undefined;
        try start(&h, &state, shot[0], shot[1]);
        defer h.deinit();
        try h.expectGolden(shot[2]);
    }
}

test "golden: the specimen at its heaviest and most open" {
    var state: State = try .init();
    state.weight = 900;
    state.optical = 14;
    var h: Harness = undefined;
    try start(&h, &state, .one, .dark);
    defer h.deinit();
    try h.expectGolden("typography-heavy-1x");
    // The word fits even at its widest.
    const face: text.Style = .{ .face = state.sample, .size = word_size, .spacing = -1.5 };
    try std.testing.expect(text.measure(&state.fonts, face, word) <= size[0] - 3 * pad - card_width);
}

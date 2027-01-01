//! The storage behind `Ui.flex`: one flexible region at a time, recorded while the view builds it,
//! then sized, wrapped and placed at its `end` (docs/concepts/layout.md).
//!
//! The region keeps what each box will paint until it has a place: text copied in (formatted bytes
//! are gone once the view's call returns), a button's look, or the view's own paint function. At
//! the region's `end`, `solve` gives every box its width, wraps each paragraph once at the width it
//! got (keeping the lines as spans of `bytes`, each with its measured width), measures heights and
//! places everything. `Ui` then paints the items in tree order with those spans, so text is never
//! measured or wrapped again.
//!
//! Everything is kept between frames and only grows to the largest region seen: a steady frame
//! allocates nothing. Not part of zui's public API: `Ui.flex`, `Ui.custom` and `Ui.paragraph` are.

const meter = @import("metrics");
const std = @import("std");
const draw = @import("draw");
const text = @import("text");
const layout = @import("layout.zig");
const ui_mod = @import("ui.zig");
const id_mod = @import("id.zig");
const feel_mod = @import("feel.zig");
const button_mod = @import("button.zig");

const Ui = ui_mod.Ui;

/// The maximum number of lines a paragraph can display.
pub const max_lines = 256;

/// A part of `Region.bytes`.
pub const Span = struct {
    start: u32 = 0,
    len: u32 = 0,
};

/// One wrapped line of a paragraph: its bytes and how wide they measured.
pub const Line = struct {
    bytes: Span,
    width: f32,
    /// The text it is of runs from the right: then it starts at its box's right edge.
    rtl: bool,
};

/// Whether `line`, a part of `words`, is of a text that runs from the right: as the first letter of its explicit line
/// does, so that all its wrapped lines do the same.
pub fn runsLeft(words: []const u8, line: []const u8) bool {
    if (!text.bidi.any(words)) return false;
    const at = line.ptr - words.ptr;
    const start = if (std.mem.findScalarLast(u8, words[0..at], '\n')) |n| n + 1 else 0;
    const end = std.mem.findScalarPos(u8, words, at, '\n') orelse words.len;
    return text.direction(words[start..end]) == .rtl;
}

/// Adds a wrapped line to the draw list, `width` wide, in a box at `rect` and with its top at `top`.
pub fn addLine(ui: *Ui, style: text.Style, rect: draw.Rect, top: f32, color: draw.Color, words: []const u8, width: f32, rtl: bool) void {
    var as = style;
    as.direction = if (rtl) .rtl else .ltr;
    const x = if (rtl) rect.x + @max(rect.w - width, 0) else rect.x;
    _ = text.render.addMeasured(&ui.list, ui.fonts, as, x, top, color, words, width, Region.most(width, rect.w)) catch ui.fail(error.OutOfMemory);
}

/// What a button keeps until its region is placed. `paint` is the button's own (button.zig).
pub const Button = struct {
    paint: *const fn (*Ui, draw.Rect, *const Button) void,
    /// Its element key in the draw list.
    key: u64,
    label: Span,
    label_w: f32,
    kind: button_mod.Kind,
    enabled: bool,
    arrow: bool,
    symbol: ?draw.canvas.Image,
    shown: feel_mod.Shown,
    ring: bool,
    /// Its index in `Ui.states`, or null when it is drawn without state.
    state: ?u32,
};

/// What a toggle keeps until its region is placed. `paint` is the toggle's own (toggle.zig).
pub const Toggle = struct {
    paint: *const fn (*Ui, draw.Rect, *const Toggle) void,
    /// Its element key in the draw list.
    key: u64,
    label: Span,
    label_w: f32,
    /// Where its knob is, 0 (off) to 1 (on), in this frame.
    knob: f32,
    enabled: bool,
    shown: feel_mod.Shown,
    ring: bool,
    /// Its index in `Ui.states`, or null when it is drawn without state.
    state: ?u32,
};

/// One choice of a segmented control, kept in `Region.segments` until it is painted.
pub const Segment = struct {
    label: Span,
    label_w: f32,
    enabled: bool,
    /// It is the picked choice.
    picked: bool,
    shown: feel_mod.Shown,
    ring: bool,
    /// Its index in `Ui.states`, or null when it is drawn without state.
    state: ?u32,
};

/// What a segmented control keeps until it is painted. `paint` is its own (segmented.zig).
pub const Segmented = struct {
    paint: *const fn (*Ui, draw.Rect, *const Segmented) void,
    look: @import("segmented.zig").Look = .track,
    /// Its element key in the draw list.
    key: u64,
    /// Its own label, empty when it isn't shown.
    label: Span,
    label_w: f32,
    /// The least its label is cut to: "…", or the label if it is narrower.
    label_min: f32,
    /// Its choices: a part of `Region.segments`.
    choices: Span,
    /// The widest choice's label.
    widest: f32,
    /// Where the selection is in this frame, in choices from the first; null for none.
    pill: ?f32,
    enabled: bool,
    /// Its index in `Ui.states`, or null when it is drawn without state.
    state: ?u32,
};

/// What a slider keeps until its region is placed. `paint` is the slider's own (slider.zig).
pub const Slider = struct {
    paint: *const fn (*Ui, draw.Rect, *const Slider) void,
    /// Its element key in the draw list.
    key: u64,
    label: Span,
    label_w: f32,
    /// The value in words, how wide they are, and the room kept for them.
    words: Span,
    words_w: f32,
    words_room: f32,
    /// Where its thumb is, 0 to 1.
    fraction: f32,
    enabled: bool,
    shown: feel_mod.Shown,
    ring: bool,
    /// Its index in `Ui.states`, or null when it is drawn without state.
    state: ?u32,
};

/// What a progress bar keeps until its region is placed. `paint` is its own (progress.zig).
pub const Progress = struct {
    paint: *const fn (*Ui, draw.Rect, *const Progress) void,
    /// Its element key in the draw list.
    key: u64,
    /// The part that is done: where it begins and ends, 0 to 1.
    from: f32,
    to: f32,
    enabled: bool,
    /// Its index in `Ui.states`, or null when it is drawn without state.
    state: ?u32,
};

/// Pixels the app has, for `Ui.image`.
pub const Picture = struct { pixels: draw.canvas.Image, style: ui_mod.Image };

/// The view's own paint function and what it paints from, for `Ui.custom`.
pub const Custom = struct {
    ctx: *anyopaque,
    paint: *const fn (*anyopaque, *Ui, ui_mod.Area) void,
    /// The id scope it was made in: widgets it makes get their ids there.
    scope: id_mod.Id,
};

/// What one box of the tree paints, in tree order.
pub const Item = struct {
    /// Its element key in the draw list: its place in its parent, as for text.
    key: u64,
    what: union(enum) {
        /// A row, column or stack: paints its surface and thin lines between its children (`lines`), and may clip them.
        box: struct { clip: bool, lines: bool = false, surface: ?ui_mod.Surface = null },
        /// One line of text (a label or heading), cut with "…" if its box is narrower.
        line: struct { style: text.Style, color: draw.Color, bytes: Span, width: f32 },
        /// Text wrapped at its box's width: `lines` is a part of `Region.lines` once solved.
        paragraph: struct { style: text.Style, color: draw.Color, bytes: Span, lines: Span = .{} },
        button: Button,
        toggle: Toggle,
        segmented: Segmented,
        slider: Slider,
        progress: Progress,
        image: Picture,
        custom: Custom,
    },
};

/// The region being recorded or painted, and the storage every region of every frame reuses.
pub const Region = struct {
    tree: layout.Tree = .{},
    solver: layout.Layout = .{},
    /// One per tree node.
    items: std.ArrayList(Item) = .empty,
    /// Text the items show, copied in as they were made.
    bytes: std.ArrayList(u8) = .empty,
    /// Every paragraph's wrapped lines.
    lines: std.ArrayList(Line) = .empty,
    /// Every segmented control's choices.
    segments: std.ArrayList(Segment) = .empty,
    /// Scratch for `text.wrap`.
    wrapped: [max_lines][]const u8 = undefined,
    /// A region is open: boxes and leaves go into it.
    recording: bool = false,
    /// Its items are being painted: no other region can start until they are.
    painting: bool = false,
    /// Something could not be recorded (out of memory): the region is skipped, the frame fails.
    broken: bool = false,
    /// What the region's root is sized in and placed at: the place its parent gave it, the width
    /// left there and the height down to the window's bottom.
    area: layout.Rect = .{},

    /// Frees the storage.
    pub fn deinit(r: *Region, gpa: std.mem.Allocator) void {
        r.tree.deinit(gpa);
        r.solver.deinit(gpa);
        r.items.deinit(gpa);
        r.bytes.deinit(gpa);
        r.lines.deinit(gpa);
        r.segments.deinit(gpa);
        r.* = undefined;
    }

    /// Forgets the last region, keeping the storage.
    pub fn reset(r: *Region) void {
        r.tree.clear();
        r.items.clearRetainingCapacity();
        r.bytes.clearRetainingCapacity();
        r.lines.clearRetainingCapacity();
        r.segments.clearRetainingCapacity();
        r.recording = false;
        r.painting = false;
        r.broken = false;
    }

    /// Adds a node with its item; children go into it until `close`. Null when it can't be had.
    pub fn open(r: *Region, gpa: std.mem.Allocator, node: layout.Node, item: Item) ?u32 {
        if (r.broken) return null;
        r.items.ensureUnusedCapacity(gpa, 1) catch return r.breaks();
        const i = r.tree.open(gpa, node) catch return r.breaks();
        r.items.appendAssumeCapacity(item);
        return i;
    }

    /// Ends node `i`'s children.
    pub fn close(r: *Region, i: u32) void {
        if (r.broken) return;
        r.tree.close(i);
    }

    /// Adds a node without children.
    pub fn leaf(r: *Region, gpa: std.mem.Allocator, node: layout.Node, item: Item) void {
        const i = r.open(gpa, node, item) orelse return;
        r.close(i);
    }

    fn breaks(r: *Region) ?u32 {
        r.broken = true;
        return null;
    }

    /// Copies `words` in; null when out of memory.
    pub fn copy(r: *Region, gpa: std.mem.Allocator, words: []const u8) ?Span {
        const start = r.bytes.items.len;
        r.bytes.appendSlice(gpa, words) catch {
            r.broken = true;
            return null;
        };
        return .{ .start = @intCast(start), .len = @intCast(words.len) };
    }

    /// The bytes of a span. Valid until `bytes` next grows.
    pub fn bytesOf(r: *const Region, s: Span) []const u8 {
        return r.bytes.items[s.start..][0..s.len];
    }

    /// Room for rounding. A box is as wide as its words and its pads, and taking the pads off again may
    /// come out a hair (one step of an f32) under the words. Far less than any pixel.
    pub const slack: f32 = 0.01;

    /// The most a line `width` wide may take in a box `room` wide, for `text.render.addMeasured`: null
    /// when it fits.
    pub fn most(width: f32, room: f32) ?f32 {
        return if (width <= room + slack) null else room;
    }

    /// Sizes and places the recorded tree in `area`: widths, then each paragraph wrapped once at
    /// the width it got, then heights and places. Read `solver.boxes()` after.
    pub fn solve(r: *Region, gpa: std.mem.Allocator, fonts: *const text.Fonts) layout.Error!void {
        const timer = meter.start();
        defer meter.finish(.flex, timer);
        try r.solver.widths(gpa, r.tree.nodes.items, r.area);
        r.lines.clearRetainingCapacity();
        for (r.items.items, 0..) |*item, iu| switch (item.what) {
            .paragraph => |*p| {
                const i: u32 = @intCast(iu);
                const words = r.bytesOf(p.bytes);
                const n = wrapParagraph(fonts, p.style, words, r.solver.innerWidth(i) + slack, &r.wrapped);
                const first = r.lines.items.len;
                try r.lines.ensureUnusedCapacity(gpa, n);
                for (r.wrapped[0..n]) |line| {
                    const at: u32 = @intCast(line.ptr - words.ptr);
                    r.lines.appendAssumeCapacity(.{
                        .bytes = .{ .start = p.bytes.start + at, .len = @intCast(line.len) },
                        .width = text.measure(fonts, p.style, line),
                        .rtl = runsLeft(words, line),
                    });
                }
                p.lines = .{ .start = @intCast(first), .len = @intCast(n) };
                const face = fonts.get(p.style.face);
                const lines: f32 = @floatFromInt(@max(n, 1));
                try r.solver.measured(i, lines * face.lineHeight(p.style.size), face.ascent(p.style.size));
            },
            else => {},
        };
        try r.solver.place();
    }
};

/// Adds a leaf to the region being recorded, known by its place in its parent (`Ui.placeKey`).
pub fn record(ui: *Ui, node: layout.Node, what: @FieldType(Item, "what")) void {
    const key = ui.placeKey();
    var d = ui.depth;
    while (d > 1 and ui.stack[d - 1].kind == .scope) d -= 1;
    ui.stack[d - 1].count += 1;
    ui.region.leaf(ui.gpa, node, .{ .key = key, .what = what });
    if (ui.region.broken) ui.fail(error.OutOfMemory);
}

/// Wrap each explicit line independently. Even an empty line takes one line height.
/// Every slice, including an empty one, must point into the recorded paragraph.
pub fn wrapParagraph(fonts: *const text.Fonts, style: text.Style, words: []const u8, width: f32, lines: [][]const u8) usize {
    var n: usize = 0;
    var it = std.mem.splitScalar(u8, words, '\n');
    while (it.next()) |raw| {
        if (n == lines.len) break;
        const line = std.mem.trimEnd(u8, raw, "\r");
        const count = text.wrap(fonts, style, line, width, lines[n..]);
        if (count == 0) lines[n] = line[0..0];
        n += @max(count, 1);
    }
    return n;
}

/// Preferred width of the longest explicit line and the widest unbroken word.
pub fn extent(fonts: *const text.Fonts, style: text.Style, words: []const u8) [2]f32 {
    var widest: f32 = 0;
    var full: f32 = 0;
    var it = std.mem.splitScalar(u8, words, '\n');
    while (it.next()) |raw| {
        const line = std.mem.trimEnd(u8, raw, "\r");
        const width = text.measure(fonts, style, line);
        full = @max(full, width);
        if (std.mem.indexOfScalar(u8, line, ' ') == null) {
            widest = @max(widest, width);
        } else {
            var tokens = std.mem.tokenizeScalar(u8, line, ' ');
            while (tokens.next()) |word| widest = @max(widest, text.measure(fonts, style, word));
        }
    }
    return .{ full, @min(widest, full) };
}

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
const Ui = @import("ui.zig").Ui;
const image_mod = @import("image.zig");
const flow_mod = @import("flow.zig");
const types = @import("types.zig");
const id_mod = @import("id.zig");
const feel_mod = @import("feel.zig");
const button_mod = @import("button.zig");

/// Draw-list keys of a flexible box's clip are its place key mixed with this.
const clip_domain: u64 = 0x636c_6970_0000_0001;

/// The same for the lines between a box's children, mixed with the key of the child after it.
const line_domain: u64 = 0x6c69_6e65_0000_0001;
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
pub const Picture = struct { pixels: draw.canvas.Image, style: types.Image };

/// The view's own paint function and what it paints from, for `Ui.custom`.
pub const Custom = struct {
    ctx: *anyopaque,
    paint: *const fn (*anyopaque, *Ui, types.Area) void,
    /// The id scope it was made in: widgets it makes get their ids there.
    scope: id_mod.Id,
};

/// What one box of the tree paints, in tree order.
pub const Item = struct {
    /// Its element key in the draw list: its place in its parent, as for text.
    key: u64,
    what: union(enum) {
        /// A row, column or stack: paints its surface and thin lines between its children (`lines`), and may clip them.
        box: struct { clip: bool, lines: bool = false, surface: ?types.Surface = null, opacity: f32 = 1 },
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

    /// Room for rounding, the one place for it. A box is as wide as its words and its pads, and taking the pads off again may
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

/// A box as the solver takes it.
fn nodeOf(f: types.Flex) layout.Node {
    return .{
        .dir = f.dir,
        .w = f.w,
        .h = f.h,
        .pad = .{ .left = f.pad_x orelse f.pad, .right = f.pad_x orelse f.pad, .top = f.pad_y orelse f.pad, .bottom = f.pad_y orelse f.pad },
        .gap = f.gap,
        .align_x = axisAlign(f.align_x),
        .align_y = if (f.baseline and f.dir == .row) .baseline else axisAlign(f.align_y),
        .overflow_x = if (f.clip) .clip else .visible,
        .overflow_y = if (f.clip) .clip else .visible,
    };
}

fn axisAlign(a: types.Align) layout.Align {
    return switch (a) {
        .start => .start,
        .center => .center,
        .end => .end,
    };
}

/// See `Ui.flex`.
pub fn flex(ui: *Ui, style: types.Flex) void {
    const r = &ui.region;
    const what: @FieldType(Item, "what") = .{ .box = .{ .clip = style.clip, .lines = style.lines, .surface = style.surface, .opacity = style.opacity } };
    if (ui.flexible()) {
        const parent = ui.container();
        const key = flow_mod.childKey(ui, parent);
        parent.count += 1;
        // No room, no box: `end` closes only what has a place on the stack.
        if (!flow_mod.push(ui)) return;
        const index = r.open(ui.gpa, nodeOf(style), .{ .key = key, .what = what });
        ui.stack[ui.depth - 1] = .{ .kind = .flex, .scope = ui.stack[ui.depth - 2].scope, .key = key, .node = index orelse 0 };
        return;
    }
    if (r.painting) {
        // Another region's `custom` is painting: its storage is in use. A scope keeps `end` balanced.
        ui.fail(error.BadLayout);
        return ui.scope(@as(u8, 0));
    }
    const parent = ui.container();
    const at = flow_mod.peek(ui, parent);
    const key = std.hash.Wyhash.hash(parent.key, std.mem.asBytes(&parent.count));
    if (!flow_mod.push(ui)) return;
    r.reset();
    r.recording = true;
    r.area = .{ .x = at[0], .y = at[1], .w = at[2], .h = @max((parent.bottom orelse @as(f32, @floatFromInt(ui.info.size[1]))) - at[1], 0) };
    _ = r.open(ui.gpa, nodeOf(style), .{ .key = key, .what = what });
    ui.stack[ui.depth - 1] = .{ .kind = .flex, .scope = ui.stack[ui.depth - 2].scope, .key = key, .node = 0, .root = true };
}

/// See `Ui.custom`.
pub fn custom(ui: *Ui, leaf: types.Leaf, ctx: anytype, comptime paint: fn (@TypeOf(ctx), *Ui, types.Area) void) void {
    const Ctx = @TypeOf(ctx);
    if (@typeInfo(Ctx) != .pointer) @compileError("custom: ctx must be a pointer, such as the app's state");
    const Paint = struct {
        fn call(p: *anyopaque, u: *Ui, a: types.Area) void {
            paint(@ptrCast(@alignCast(p)), u, a);
        }
    };
    const c: Custom = .{ .ctx = @ptrCast(@constCast(ctx)), .paint = &Paint.call, .scope = ui.scopeId() };
    if (ui.flexible()) {
        const box: layout.Node = .{ .w = leaf.w, .h = leaf.h, .content = .{
            .w = leaf.natural[0],
            .h = leaf.natural[1],
            .baseline = leaf.baseline,
        } };
        return record(ui, box, .{ .custom = c });
    }
    const most = ui.available();
    const w = types.immediateSize(leaf.w, leaf.natural[0], most);
    const h = types.immediateSize(leaf.h, leaf.natural[1], null);
    const key = ui.placeKey();
    paintCell(ui, ui.place(w, h), key, c);
}

/// The outermost `flex` ended: size and place its tree, give it its place in its parent, and
/// draw it.
pub fn finishRegion(ui: *Ui) void {
    const r = &ui.region;
    r.recording = false;
    if (r.broken) return ui.fail(error.OutOfMemory);
    r.solve(ui.gpa, ui.fonts) catch |e| return ui.fail(switch (e) {
        error.OutOfMemory => error.OutOfMemory,
        else => error.BadLayout,
    });
    const root = r.solver.boxes()[0].rect;
    const placed = flow_mod.advance(ui, ui.container(), root.w, root.h, true);
    r.painting = true;
    defer r.painting = false;
    paintRegion(ui, placed.x - root.x, placed.y - root.y);
}

/// Draws the region's items in tree order, each in its box moved by (`dx`, `dy`), with a clip
/// around the children of each box that clips.
fn paintRegion(ui: *Ui, dx: f32, dy: f32) void {
    const r = &ui.region;
    const nodes = r.tree.nodes.items;
    const boxes = r.solver.boxes();
    // Where each open clip ends: one past its box's last descendant.
    var ends: [types.max_depth]u32 = undefined;
    var clips: usize = 0;
    // The same for the opacity of each box that has one, and what it was before.
    var fades: [types.max_depth]struct { u32, f32 } = undefined;
    var faded: usize = 0;
    for (r.items.items, boxes, 0..) |*item, b, iu| {
        const i: u32 = @intCast(iu);
        while (clips > 0 and ends[clips - 1] <= i) : (clips -= 1) ui.list.popClip() catch ui.fail(error.OutOfMemory);
        while (faded > 0 and fades[faded - 1][0] <= i) : (faded -= 1) ui.list.opacity = fades[faded - 1][1];
        const rect: draw.Rect = .{ .x = b.rect.x + dx, .y = b.rect.y + dy, .w = b.rect.w, .h = b.rect.h };
        switch (item.what) {
            .box => |*bx| {
                if (bx.opacity != 1 and faded < fades.len) {
                    fades[faded] = .{ nodes[i].end, ui.list.fade(bx.opacity) };
                    faded += 1;
                }
                if (bx.surface) |*sf| {
                    ui.list.element(item.key) catch ui.fail(error.OutOfMemory);
                    ui.list.box(rect, sf.style, sf.shadow) catch ui.fail(error.OutOfMemory);
                }
                if (bx.lines) linesBetween(ui, i, dx, dy);
                if (bx.clip and clips < ends.len) {
                    ui.list.element(item.key ^ clip_domain) catch ui.fail(error.OutOfMemory);
                    ui.list.pushClip(rect) catch ui.fail(error.OutOfMemory);
                    ends[clips] = nodes[i].end;
                    clips += 1;
                }
            },
            .line => |ln| {
                ui.list.element(item.key) catch ui.fail(error.OutOfMemory);
                _ = text.render.addMeasured(&ui.list, ui.fonts, ln.style, rect.x, rect.y, ln.color, r.bytesOf(ln.bytes), ln.width, Region.most(ln.width, rect.w)) catch
                    ui.fail(error.OutOfMemory);
            },
            .paragraph => |p| {
                ui.list.element(item.key) catch ui.fail(error.OutOfMemory);
                const lh = ui.fonts.get(p.style.face).lineHeight(p.style.size);
                for (r.lines.items[p.lines.start..][0..p.lines.len], 0..) |ln, k| {
                    const top = rect.y + @as(f32, @floatFromInt(k)) * lh;
                    addLine(ui, p.style, rect, top, p.color, r.bytesOf(ln.bytes), ln.width, ln.rtl);
                }
            },
            .button => |*bt| bt.paint(ui, rect, bt),
            .toggle => |*tg| tg.paint(ui, rect, tg),
            .segmented => |*sg| sg.paint(ui, rect, sg),
            .slider => |*sl| sl.paint(ui, rect, sl),
            .progress => |*pb| pb.paint(ui, rect, pb),
            .image => |*p| image_mod.paintImage(ui, rect, item.key, p),
            .custom => |c| paintCell(ui, rect, item.key, c),
        }
    }
    while (clips > 0) : (clips -= 1) ui.list.popClip() catch ui.fail(error.OutOfMemory);
    if (faded > 0) ui.list.opacity = fades[0][1];
}

/// A thin line between each two children of the box `of`, one device pixel or more and on whole ones.
fn linesBetween(ui: *Ui, of: u32, dx: f32, dy: f32) void {
    const nodes = ui.region.tree.nodes.items;
    const n = &nodes[of];
    if (n.dir == .stack) return;
    const boxes = ui.region.solver.boxes();
    const s = ui.info.scale;
    const thin = s.line(1) / s.factor();
    const r = boxes[of].rect;
    var before = of + 1;
    if (before >= n.end) return;
    while (nodes[before].end < n.end) {
        const next = nodes[before].end;
        const a = boxes[before].rect;
        const b = boxes[next].rect;
        const at: draw.Rect = if (n.dir == .column)
            .{ .x = r.x + n.pad.left + dx, .y = s.onPixel((a.y + a.h + b.y) / 2 + dy), .w = @max(r.w - n.pad.left - n.pad.right, 0), .h = thin }
        else
            .{ .x = s.onPixel((a.x + a.w + b.x) / 2 + dx), .y = r.y + n.pad.top + dy, .w = thin, .h = @max(r.h - n.pad.top - n.pad.bottom, 0) };
        ui.list.element(ui.region.items.items[next].key ^ line_domain) catch return ui.fail(error.OutOfMemory);
        ui.list.box(at, .{ .fill = ui.theme.rule }, null) catch return ui.fail(error.OutOfMemory);
        before = next;
    }
}

/// Runs a `custom` paint function in `rect`, with a column there for what it places.
fn paintCell(ui: *Ui, rect: draw.Rect, key: u64, c: Custom) void {
    if (!flow_mod.push(ui)) {
        // The app writes no `end` for this one.
        ui.overflow -= 1;
        return;
    }
    const depth = ui.depth;
    const overflow = ui.overflow;
    ui.stack[depth - 1] = .{ .kind = .cell, .scope = c.scope, .key = key, .x = rect.x, .y = rect.y, .avail = rect.w };
    c.paint(c.ctx, ui, .{ .rect = rect, .key = key });
    if (ui.depth != depth or ui.overflow != overflow) {
        ui.fail(error.Unbalanced);
        ui.overflow = overflow;
    }
    ui.depth = depth - 1;
}

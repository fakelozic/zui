//! The draw list: what a frame draws, as plain data.
//!
//! `zui.ui` doesn't draw pixels; it fills a `List` with commands (boxes, gradients, text runs, images,
//! icon paths, dithered light, clip push and pop, and the blur-region shape). The CPU canvas replays it
//! (replay.zig), the damage tracker compares it with the last frame's (damage.zig), and the GPU
//! painter (experimental, `src/gpu`) reads the same list.
//!
//! Commands are grouped into **elements** (`element`): an element is what the damage tracker
//! compares between frames, by its key. A widget with an id uses its id; text that only shows
//! something uses its place in its parent.
//!
//! Memory comes from the caller's allocator. `reset` keeps every buffer's capacity, so once a frame
//! has reached its high-water mark, the next frames allocate nothing.

const std = @import("std");
const color_mod = @import("color.zig");
const geom = @import("geom.zig");
const pen_mod = @import("pen.zig");
const canvas = @import("canvas.zig");
const dither = @import("dither.zig");

const Color = color_mod.Color;
const Rect = geom.Rect;
const DeviceRect = geom.DeviceRect;
const Scale = geom.Scale;

/// A part of one of the list's own buffers (text bytes, path points, contour ends).
pub const Span = struct {
    start: u32 = 0,
    len: u32 = 0,

    fn of(comptime T: type, items: []const T, s: Span) []const T {
        return items[s.start..][0..s.len];
    }
};

/// A box: optional shadow, then fill, then border.
pub const Box = struct {
    rect: Rect,
    style: canvas.BoxStyle,
    shadow: ?canvas.Shadow = null,
    /// Its edges are drawn between pixels, where they are, and not on the nearest whole ones: it moves (`Glide` sets it),
    /// or it is a dot (`List.circle`).
    moving: bool = false,
};

/// Which way a line of text runs: where it starts, and where the signs and blanks in it go.
pub const Direction = enum(u8) {
    /// As its first letter does. From the left without one.
    auto,
    /// From the left, as English.
    ltr,
    /// From the right, as Arabic and Hebrew.
    rtl,
};

/// A line of text, already laid out by `zui.text`: the run is drawn from `x` along `baseline` in
/// face `face` of the text renderer's fonts. `bounds` is where its ink can reach (for damage).
pub const Text = struct {
    /// Where the ink can reach, in logical pixels. `zui.text` works it out; drawing is cut to it.
    bounds: Rect,
    x: f32,
    baseline: f32,
    face: u8,
    /// Which instance of a variable font the face was when the run was laid out (`zui.text` sets
    /// it), so the damage tracker sees a face that has moved to another. 0 for a static font.
    variation: u32 = 0,
    /// The em size in logical pixels.
    size: f32,
    /// Extra space after each character, in logical pixels.
    spacing: f32 = 0,
    /// Every digit as wide as the widest, so counting numbers don't shift.
    tabular: bool = false,
    /// Which way the line runs.
    direction: Direction = .auto,
    color: Color,
    /// It moves: drawn between two pixel rows, where it is, and a little softer. `Glide` sets it.
    moving: bool = false,
    bytes: Span = .{},
};

/// A picture in a box, with its corners cut by the box's shape.
pub const Image = struct {
    rect: Rect,
    radius: f32 = 0,
    exponent: f32 = canvas.g2_exponent,
    image: canvas.Image,
    opacity: f32 = 1,
};

/// How a path is painted: filled, stroked, or both, and how sharp.
pub const PathStyle = canvas.PathStyle;

/// An icon or other shape made of straight-line contours in a `view` box drawn into `rect` (`List.svg` cuts curves
/// into them).
pub const Path = struct {
    rect: Rect,
    view: [2]f32,
    style: PathStyle,
    points: Span = .{},
    /// For each contour, the index in `points` where it ends.
    ends: Span = .{},
};

/// The shape behind which the compositor blurs (`ext-background-effect`). Draws no pixels.
pub const BlurRegion = struct {
    rect: Rect,
    radius: f32 = 0,
    exponent: f32 = canvas.g2_exponent,
};

/// Light drawn as dots in the Bayer order, over what is drawn before it (dither.zig): a press's
/// burst, the glow round a label, or a clearing wipe. Each is a function of its `t`, so an app
/// animates it by adding it again each frame with the next `t`.
pub const Dither = struct {
    /// Where it is, logical pixels: the burst's box, the wipe's rectangle, or the glow's area (its
    /// top-left corner snapped to a device pixel).
    rect: Rect,
    effect: Effect,

    /// Which light.
    pub const Effect = union(enum) {
        /// A press inside the box `rect` with corners `radius` and `exponent` (as a box's).
        burst: struct { radius: f32 = 0, exponent: f32 = canvas.g2_exponent, light: dither.Burst },
        /// Dots round a label: `near` is `w` × `h` bytes, one per device pixel from `rect`'s
        /// top-left corner (`dither.blurAlpha` makes them). It fits the scale it was made for: make
        /// it again when that changes.
        glow: struct { light: dither.Glow, w: u32, h: u32, near: Span = .{} },
        /// A clearing sweep down `rect`.
        wipe: dither.Wipe,
    };

    /// The device pixels of a glow's `near`.
    pub fn glowArea(d: *const Dither, scale: Scale) DeviceRect {
        const g = d.effect.glow;
        const x0 = geom.toInt(scale.snap(d.rect.x));
        const y0 = geom.toInt(scale.snap(d.rect.y));
        return .{ .x0 = x0, .y0 = y0, .x1 = x0 + @as(i32, @intCast(g.w)), .y1 = y0 + @as(i32, @intCast(g.h)) };
    }
};

/// One drawing command.
pub const Command = union(enum) {
    box: Box,
    gradient: canvas.Gradient,
    text: Text,
    image: Image,
    path: Path,
    dither: Dither,
    /// Clips what follows to this rectangle (snapped to device pixels), within any outer clip.
    clip_push: Rect,
    /// Ends the last `clip_push`.
    clip_pop,
    blur_region: BlurRegion,
};

/// `cmd` with `part` of its opacity.
fn faded(cmd: Command, part: f32) Command {
    var c = cmd;
    switch (c) {
        .box => |*b| {
            b.style.fill = b.style.fill.fade(part);
            b.style.border.color = b.style.border.color.fade(part);
            if (b.style.border.bottom) |*last| last.* = last.fade(part);
            if (b.shadow) |*s| s.color = s.color.fade(part);
        },
        .gradient => |*g| for (g.stops[0..g.stop_count]) |*s| {
            s.color = s.color.fade(part);
        },
        .text => |*t| t.color = t.color.fade(part),
        .image => |*i| i.opacity *= part,
        .path => |*p| {
            p.style.fill = p.style.fill.fade(part);
            p.style.stroke = p.style.stroke.fade(part);
        },
        .dither => |*d| switch (d.effect) {
            .burst => |*b| b.light.alpha *= part,
            .glow => |*g| g.light.alpha *= part,
            .wipe => |*w| {
                w.under = w.under.fade(part);
                w.edge = w.edge.fade(part);
            },
        },
        .clip_push, .clip_pop, .blur_region => {},
    }
    return c;
}

/// Where an element starts in the command list, and how it is known from frame to frame.
pub const Element = struct {
    key: u64,
    first: u32,
};

/// A frame's commands and the data they point into.
pub const List = struct {
    gpa: std.mem.Allocator,
    commands: std.ArrayList(Command) = .empty,
    elements: std.ArrayList(Element) = .empty,
    bytes: std.ArrayList(u8) = .empty,
    points: std.ArrayList([2]f32) = .empty,
    ends: std.ArrayList(u32) = .empty,
    /// How much of what is added from now on is seen, 0 to 1. Change it with `fade`.
    opacity: f32 = 1,

    /// An empty list whose buffers come from `gpa`.
    pub fn init(gpa: std.mem.Allocator) List {
        return .{ .gpa = gpa };
    }

    /// Frees the buffers.
    pub fn deinit(l: *List) void {
        l.commands.deinit(l.gpa);
        l.elements.deinit(l.gpa);
        l.bytes.deinit(l.gpa);
        l.points.deinit(l.gpa);
        l.ends.deinit(l.gpa);
        l.* = undefined;
    }

    /// Empties the list for the next frame, keeping its memory.
    pub fn reset(l: *List) void {
        l.commands.clearRetainingCapacity();
        l.elements.clearRetainingCapacity();
        l.bytes.clearRetainingCapacity();
        l.points.clearRetainingCapacity();
        l.ends.clearRetainingCapacity();
        l.opacity = 1;
    }

    /// Starts a new element: the commands added after this, until the next `element`, are
    /// compared with last frame's element of the same `key` to find what changed. Commands added
    /// before the first `element` form one element keyed by its place.
    pub fn element(l: *List, key: u64) error{OutOfMemory}!void {
        try l.elements.append(l.gpa, .{ .key = key, .first = @intCast(l.commands.items.len) });
    }

    /// Adds any command. Prefer the helpers below, which also store the data a command points to.
    pub fn add(l: *List, cmd: Command) error{OutOfMemory}!void {
        if (l.opacity == 1) return l.commands.append(l.gpa, cmd);
        switch (cmd) {
            .clip_push, .clip_pop, .blur_region => {},
            else => if (l.opacity == 0) return,
        }
        try l.commands.append(l.gpa, faded(cmd, l.opacity));
    }

    /// From now on everything added is seen `part` as much, 0 to 1: a whole view that comes or goes. Gives what `opacity` was,
    /// to set it back to. Each thing fades by itself: where two lie on each other, the lower one shows through a little.
    pub fn fade(l: *List, part: f32) f32 {
        const before = l.opacity;
        l.opacity = if (part > 0) before * @min(part, 1) else 0;
        return before;
    }

    /// A box with an optional shadow.
    pub fn box(l: *List, rect: Rect, style: canvas.BoxStyle, shadow: ?canvas.Shadow) error{OutOfMemory}!void {
        try l.add(.{ .box = .{ .rect = rect, .style = style, .shadow = shadow } });
    }

    /// A dot of `radius` logical pixels around (`cx`, `cy`), drawn exactly there: circles around one point fit into one
    /// another. A round button is a `box`, whose edges lie on whole pixels as its label does.
    pub fn circle(l: *List, cx: f32, cy: f32, radius: f32, fill: Color) error{OutOfMemory}!void {
        try l.add(.{ .box = .{
            .rect = .{ .x = cx - radius, .y = cy - radius, .w = 2 * radius, .h = 2 * radius },
            .style = .{ .radius = radius, .exponent = canvas.circle_exponent, .fill = fill },
            .moving = true,
        } });
    }

    /// A linear gradient inside a box shape.
    pub fn gradient(l: *List, g: canvas.Gradient) error{OutOfMemory}!void {
        try l.add(.{ .gradient = g });
    }

    /// A run of text. `words` is copied into the list; `run.bytes` is set here.
    pub fn text(l: *List, run: Text, words: []const u8) error{OutOfMemory}!void {
        return l.textParts(run, &.{words});
    }

    /// A run of text made of several pieces drawn as one (a cut text and its "…"), copied into the
    /// list one after another.
    pub fn textParts(l: *List, run: Text, parts: []const []const u8) error{OutOfMemory}!void {
        var t = run;
        const start: u32 = @intCast(l.bytes.items.len);
        for (parts) |p| try l.bytes.appendSlice(l.gpa, p);
        t.bytes = .{ .start = start, .len = @intCast(l.bytes.items.len - start) };
        try l.add(.{ .text = t });
    }

    /// A picture. Its pixels are not copied: keep them alive and unchanged while the list is used,
    /// and change `image.id` when they change.
    pub fn image(l: *List, img: Image) error{OutOfMemory}!void {
        try l.add(.{ .image = img });
    }

    /// An icon or other shape as an SVG has it in `<path d="…">`, in a `view` box drawn into `rect`. Its curves are
    /// cut to the size they are drawn at, so it is as smooth at 400 pixels as at 24. A mistake in `d` ends it there,
    /// as in a browser; `draw.svgOk` finds one while compiling.
    pub fn svg(l: *List, rect: Rect, view: [2]f32, d: []const u8, style: PathStyle) error{OutOfMemory}!void {
        var p = l.pen(rect, view);
        pen_mod.svg(&p, d) catch {};
        try p.finish(style);
    }

    /// A shape with curves, drawn from code: move, line, curve, `finish`.
    pub fn pen(l: *List, rect: Rect, view: [2]f32) pen_mod.Pen {
        return .init(l, rect, view);
    }

    /// A path of straight-line contours, copied into the list. For curves use `svg` or `pen`: lines cut for one size
    /// show their corners at a bigger one.
    pub fn path(l: *List, rect: Rect, view: [2]f32, contours: []const []const [2]f32, style: PathStyle) error{OutOfMemory}!void {
        const points_start: u32 = @intCast(l.points.items.len);
        const ends_start: u32 = @intCast(l.ends.items.len);
        var total: u32 = 0;
        for (contours) |c| {
            try l.points.appendSlice(l.gpa, c);
            total += @intCast(c.len);
            try l.ends.append(l.gpa, total);
        }
        try l.add(.{ .path = .{
            .rect = rect,
            .view = view,
            .style = style,
            .points = .{ .start = points_start, .len = total },
            .ends = .{ .start = ends_start, .len = @intCast(contours.len) },
        } });
    }

    /// Dithered light: a burst or a wipe (`glow` stores a label's mask too).
    pub fn dithered(l: *List, rect: Rect, effect: Dither.Effect) error{OutOfMemory}!void {
        try l.add(.{ .dither = .{ .rect = rect, .effect = effect } });
    }

    /// The glow round a label whose blurred coverage `near` (`w` × `h` device pixels, from
    /// `rect`'s top-left corner) was made at the scale the list is drawn at. `near` is copied.
    pub fn glow(l: *List, rect: Rect, light: dither.Glow, w: u32, h: u32, near: []const u8) error{OutOfMemory}!void {
        const start: u32 = @intCast(l.bytes.items.len);
        const n = @min(near.len, @as(usize, w) * h);
        try l.bytes.appendSlice(l.gpa, near[0..n]);
        try l.add(.{ .dither = .{ .rect = rect, .effect = .{ .glow = .{ .light = light, .w = w, .h = h, .near = .{ .start = start, .len = @intCast(n) } } } } });
    }

    /// Clips what follows to `rect` until `popClip`.
    pub fn pushClip(l: *List, rect: Rect) error{OutOfMemory}!void {
        try l.add(.{ .clip_push = rect });
    }

    /// Ends the last `pushClip`.
    pub fn popClip(l: *List) error{OutOfMemory}!void {
        try l.add(.clip_pop);
    }

    /// The shape the compositor should blur behind.
    pub fn blurRegion(l: *List, region: BlurRegion) error{OutOfMemory}!void {
        try l.add(.{ .blur_region = region });
    }

    /// A glow's mask.
    pub fn nearOf(l: *const List, d: *const Dither) []const u8 {
        return Span.of(u8, l.bytes.items, d.effect.glow.near);
    }

    /// A text command's bytes.
    pub fn textOf(l: *const List, t: *const Text) []const u8 {
        return Span.of(u8, l.bytes.items, t.bytes);
    }

    /// A path command's points.
    pub fn pointsOf(l: *const List, p: *const Path) []const [2]f32 {
        return Span.of([2]f32, l.points.items, p.points);
    }

    /// A path command's contour ends, relative to its points.
    pub fn endsOf(l: *const List, p: *const Path) []const u32 {
        return Span.of(u32, l.ends.items, p.ends);
    }

    /// The elements, with an implicit first one when commands came before the first `element`.
    pub fn groups(l: *const List) Groups {
        return .{ .list = l };
    }
};

/// Walks a list's elements: each is a key and a range of commands.
pub const Groups = struct {
    list: *const List,
    next_index: usize = 0,
    started: bool = false,

    /// One element: its key and its commands' range.
    pub const Group = struct { key: u64, first: usize, end: usize };

    /// The key the implicit first element gets.
    pub const lead_key: u64 = 0x5a55_1ead_0000_0000;

    /// The next element, or null at the end.
    pub fn next(g: *Groups) ?Group {
        const l = g.list;
        const total = l.commands.items.len;
        if (!g.started) {
            g.started = true;
            const first_keyed: usize = if (l.elements.items.len > 0) l.elements.items[0].first else total;
            if (first_keyed > 0) return .{ .key = lead_key, .first = 0, .end = first_keyed };
        }
        if (g.next_index >= l.elements.items.len) return null;
        const e = l.elements.items[g.next_index];
        g.next_index += 1;
        const end: usize = if (g.next_index < l.elements.items.len) l.elements.items[g.next_index].first else total;
        return .{ .key = e.key, .first = e.first, .end = end };
    }
};

/// The clip in force while walking a list: each `clip_push` meets the clip around it. Replay and
/// damage walk clips the same way, so they always agree on what is visible.
pub const ClipStack = struct {
    /// How deep clips nest before the stack stops remembering the outer ones. Deeper pushes still
    /// clip; their pops then keep the inner clip (drawing less, never outside a clip).
    pub const max_depth = 32;
    saved: [max_depth]DeviceRect = undefined,
    depth: usize = 0,
    /// The clip now in force.
    top: DeviceRect,

    /// A stack whose outermost clip is `outer`.
    pub fn init(outer: DeviceRect) ClipStack {
        return .{ .top = outer };
    }

    /// Applies a clip command: `clip_push` narrows, `clip_pop` restores. Other commands are ignored.
    pub fn apply(s: *ClipStack, cmd: *const Command, scale: Scale) void {
        switch (cmd.*) {
            .clip_push => |r| {
                if (s.depth < max_depth) s.saved[s.depth] = s.top;
                s.depth += 1;
                s.top = s.top.meet(r.snap(scale));
            },
            .clip_pop => {
                if (s.depth == 0) return;
                s.depth -= 1;
                if (s.depth < max_depth) s.top = s.saved[s.depth];
            },
            else => {},
        }
    }
};

/// The device pixels a command can change: its paint bounds (a shadow's spill included), not
/// its layout rect. Clips and blur regions change none.
pub fn paintBounds(cmd: *const Command, scale: Scale) DeviceRect {
    const probe: canvas.Canvas = .{ .pixels = &.{}, .width = 0, .height = 0, .stride = 0, .format = .argb8888, .scale = scale, .clip = .{} };
    return switch (cmd.*) {
        .box => |b| blk: {
            var r = if (b.moving) b.rect.cover(scale, 1) else b.rect.snap(scale);
            if (b.shadow) |s| {
                if (!s.color.isClear()) r = r.join(probe.shadowBounds(b.rect, s));
            }
            break :blk r;
        },
        .gradient => |g| g.rect.snap(scale),
        .text => |t| t.bounds.cover(scale, 1),
        .image => |i| i.image.place(i.rect, scale),
        .path => |p| p.rect.cover(scale, p.style.reach(scale)),
        .dither => |*d| switch (d.effect) {
            .glow => d.glowArea(scale),
            else => d.rect.snap(scale),
        },
        .clip_push, .clip_pop, .blur_region => .{},
    };
}

/// A command's look as a number, with `seed` in it: everything that changes its pixels, including the bytes
/// and points it refers to (not where they sit in the list's buffers).
pub fn hashCommand(l: *const List, cmd: *const Command, seed: u64) u64 {
    // Or the buffer below is filled first, which takes longer than hashing it. `pack` checks where it writes.
    @setRuntimeSafety(false);
    const hash = std.hash.Wyhash.hash;
    // Its values side by side, then hashed at once: a call per value took twice as long, and was
    // the most of a frame in which little changed.
    var bytes: [@sizeOf(Command) * 2]u8 = undefined;
    var n: usize = 0;
    pack(&bytes, &n, std.meta.activeTag(cmd.*));
    switch (cmd.*) {
        inline else => |*payload| pack(&bytes, &n, payload.*),
    }
    const look = hash(seed, bytes[0..n]);
    return switch (cmd.*) {
        .text => |*t| hash(look, l.textOf(t)),
        .path => |*p| hash(hash(look, std.mem.sliceAsBytes(l.pointsOf(p))), std.mem.sliceAsBytes(l.endsOf(p))),
        .dither => |*d| if (d.effect == .glow) hash(look, l.nearOf(d)) else look,
        else => look,
    };
}

/// Puts a plain value into `out` field by field, never its padding: floats by their bits, slices by
/// address and length, list spans not at all (their contents are hashed by `hashCommand`).
fn pack(out: []u8, n: *usize, v: anytype) void {
    const T = @TypeOf(v);
    if (T == Span) return;
    switch (@typeInfo(T)) {
        .void => {},
        .bool => pack(out, n, @as(u8, @intFromBool(v))),
        .int, .float => {
            const size = @sizeOf(T);
            out[n.*..][0..size].* = std.mem.toBytes(v);
            n.* += size;
        },
        .@"enum" => pack(out, n, @backingInt(v)),
        .optional => if (v) |inner| {
            pack(out, n, @as(u8, 1));
            pack(out, n, inner);
        } else pack(out, n, @as(u8, 0)),
        .array => for (v) |item| pack(out, n, item),
        .@"struct" => |info| inline for (info.field_names) |name| pack(out, n, @field(v, name)),
        .@"union" => switch (v) {
            inline else => |payload, tag| {
                pack(out, n, tag);
                pack(out, n, payload);
            },
        },
        .pointer => |info| switch (info.size) {
            .slice => {
                pack(out, n, @intFromPtr(v.ptr));
                pack(out, n, v.len);
            },
            else => pack(out, n, @intFromPtr(v)),
        },
        else => @compileError("can't hash " ++ @typeName(T)),
    }
}

const testing = std.testing;

test "a list keeps its memory across frames" {
    var l: List = .init(testing.allocator);
    defer l.deinit();
    for (0..3) |_| {
        l.reset();
        try l.element(1);
        try l.box(.{ .x = 1, .y = 1, .w = 10, .h = 10 }, .{ .fill = .white }, null);
        try l.text(.{ .bounds = .{ .w = 40, .h = 12 }, .x = 0, .baseline = 10, .face = 0, .size = 12, .color = .white }, "hello");
        try l.path(.{ .w = 8, .h = 8 }, .{ 24, 24 }, &.{&.{ .{ 0, 0 }, .{ 24, 0 }, .{ 12, 24 } }}, .{ .fill = .white });
    }
    try testing.expectEqual(@as(usize, 3), l.commands.items.len);
    try testing.expectEqualStrings("hello", l.textOf(&l.commands.items[1].text));
    try testing.expectEqual(@as(usize, 3), l.pointsOf(&l.commands.items[2].path).len);
}

test "groups: commands before the first element form their own" {
    var l: List = .init(testing.allocator);
    defer l.deinit();
    try l.box(.{ .w = 1, .h = 1 }, .{}, null);
    try l.element(7);
    try l.box(.{ .w = 1, .h = 1 }, .{}, null);
    try l.box(.{ .w = 1, .h = 1 }, .{}, null);
    try l.element(9);
    var g = l.groups();
    const a = g.next().?;
    try testing.expectEqual(Groups.lead_key, a.key);
    try testing.expectEqual(@as(usize, 1), a.end);
    const b = g.next().?;
    try testing.expectEqual(@as(u64, 7), b.key);
    try testing.expectEqual(@as(usize, 3), b.end);
    const c = g.next().?;
    try testing.expectEqual(@as(usize, 3), c.first);
    try testing.expectEqual(@as(usize, 3), c.end);
    try testing.expect(g.next() == null);
}

test "a command's hash follows its text, not where the text sits" {
    var a: List = .init(testing.allocator);
    defer a.deinit();
    var b: List = .init(testing.allocator);
    defer b.deinit();
    const run: Text = .{ .bounds = .{ .w = 40, .h = 12 }, .x = 0, .baseline = 10, .face = 0, .size = 12, .color = .white };
    try a.text(run, "first");
    try a.text(run, "same");
    try b.text(run, "another");
    try b.text(run, "same");
    const same = hashCommand(&a, &a.commands.items[1], 0);
    try testing.expectEqual(same, hashCommand(&b, &b.commands.items[1], 0));
    try testing.expect(same != hashCommand(&a, &a.commands.items[0], 0));
    try testing.expect(same != hashCommand(&a, &a.commands.items[1], 1));
}

test "paint bounds include the shadow's spill" {
    const cmd: Command = .{ .box = .{
        .rect = .{ .x = 10, .y = 10, .w = 20, .h = 20 },
        .style = .{ .fill = .white },
        .shadow = .{ .dy = 4, .blur = 8, .color = Color.black.withAlpha(0.3) },
    } };
    const b = paintBounds(&cmd, .one);
    try testing.expect(b.x0 < 10 and b.y1 > 34 and b.x1 > 30);
    const plain: Command = .{ .box = .{ .rect = .{ .x = 10, .y = 10, .w = 20, .h = 20 }, .style = .{ .fill = .white } } };
    try testing.expectEqual(DeviceRect{ .x0 = 10, .y0 = 10, .x1 = 30, .y1 = 30 }, paintBounds(&plain, .one));
}

test "a picture as big as its box is copied pixel for pixel, wherever the box begins" {
    var from: [32 * 20]u32 = undefined;
    for (&from, 0..) |*p, i| p.* = 0xff000000 | @as(u32, @intCast(i * 7919 % 0xffffff));
    var prng: std.Random.DefaultPrng = .init(testing.random_seed);
    const r = prng.random();
    var px: [80 * 60]u32 = undefined;
    for (0..3000) |_| {
        const scale: geom.Scale = .{ .per120 = r.intRangeAtMost(u32, 120, 360) };
        // A box as an app has it, in whole logical pixels: 17 are 21.25 of the screen at 125 %, and a picture for it has 21.
        const k = scale.factor();
        const rect: geom.Rect = .{ .x = r.float(f32) * 20 / k, .y = r.float(f32) * 20 / k, .w = @ceil(r.float(f32) * @floor(32 / k)), .h = @ceil(r.float(f32) * @floor(20 / k)) };
        const size = scale.bufferSize(@trunc(rect.w), @trunc(rect.h));
        if (size[0] == 0 or size[1] == 0) continue;
        const picture: canvas.Image = .{ .pixels = &from, .width = size[0], .height = size[1], .stride = 32 };
        var l: List = .init(testing.allocator);
        defer l.deinit();
        try l.image(.{ .rect = rect, .image = picture });
        const at = paintBounds(&l.commands.items[0], scale);
        try testing.expectEqual([2]u32{ picture.width, picture.height }, .{ at.width(), at.height() });
        try testing.expect(@abs(@as(f64, @floatFromInt(at.x0)) - scale.device(rect.x)) <= 0.5 + 1.0 / 128.0 and @abs(@as(f64, @floatFromInt(at.y0)) - scale.device(rect.y)) <= 0.5 + 1.0 / 128.0);
        @memset(&px, 0);
        var c: canvas.Canvas = .init(&px, 80, 60, .argb8888, scale);
        @import("replay.zig").replayAll(&c, &l, .{});
        for (0..60) |y| for (0..80) |x| {
            const inside = at.holds(.sized(@intCast(x), @intCast(y), 1, 1));
            const want = if (inside) from[(y - @as(usize, @intCast(at.y0))) * 32 + x - @as(usize, @intCast(at.x0))] else 0;
            try testing.expectEqual(want, px[y * 80 + x]);
        };
    }
    // Of another size it fills its box, as ever.
    const picture: canvas.Image = .{ .pixels = &from, .width = 32, .height = 20, .stride = 32 };
    for ([_]geom.Rect{ .{ .x = 0.5, .y = 0, .w = 33, .h = 20 }, .{ .x = 0.5, .y = 0.5, .w = 32, .h = 40 } }) |rect| {
        try testing.expectEqual(rect.snap(.one), picture.place(rect, .one));
    }
}

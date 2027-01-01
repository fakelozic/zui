//! The app's half: a draw list as shapes, and the marks they need that the painter hasn't got.
//!
//! Boxes, shadows, borders and letters become shapes the card fills. An icon is a letter too: the canvas works out once
//! which part of each pixel it covers, and the card gives it its colour. Whatever else there is (gradients, emoji,
//! pictures, dithered light) the canvas paints once, in a corner of its own, and it crosses as a picture, a large one in tiles. So it
//! looks as it does without a card, and the card's program stays small. Pictures that are more than one frame may bring cross in
//! several (`Made.more`). A frame with too much for that says so (`Made.cannot`), and the app paints it on the processor.
//!
//! Edges mix by light, for which the shader has to know what they lie on. It can't read that, so the maker keeps track
//! of what it has drawn (`Grounds`).
//!
//! A line of text keeps its shapes from frame to frame. While a page scrolls they only get another height, which is
//! most of the work saved (docs/research-2026-12-24-gpu-ui.md, section 3).

const std = @import("std");
const draw = @import("draw");
const text = @import("text");
const shape_mod = @import("shape.zig");
const Shape = shape_mod.Shape;
const Kind = shape_mod.Kind;
const Mark = shape_mod.Mark;
const Limits = shape_mod.Limits;

/// Where a frame is written: straight into the memory the painter reads (`Link.room`), so an app keeps no second copy.
/// Nothing is read back from it.
pub const Room = struct {
    shapes: []Shape,
    marks: []Mark,
    bytes: []u8,
};

/// What a frame is to be.
pub const Frame = struct {
    /// The window's size in device pixels, and its scale.
    size: [2]u32,
    scale: draw.Scale,
    /// The part of it to paint.
    area: draw.DeviceRect,
    /// What everything lies on.
    background: draw.Color,
    /// The window's own round corners and outline, where no desktop draws them.
    edge: ?Edge = null,
    /// How many bytes of new pictures it may bring, before `make` says `more`. Always one tile, though.
    most: usize = Limits.bytes,
};

/// How a window ends at its corners and sides (`surface.Chrome`): what lies outside of this box goes.
pub const Edge = struct {
    /// The window, in logical pixels.
    rect: draw.Rect,
    radius: f32,
    exponent: f32,
    /// The faint line along it.
    outline: ?draw.Color = null,
};

/// Makes shapes from draw lists, for one window or for all of an app's.
pub const Maker = struct {
    gpa: std.mem.Allocator,
    /// The last frame's shapes, in the room `make` was given.
    shapes: std.ArrayList(Shape) = .empty,
    /// The marks that frame brought, in the order their numbers were given out.
    marks: std.ArrayList(Mark) = .empty,
    /// Those marks' pixels, one after another.
    bytes: std.ArrayList(u8) = .empty,
    /// The painter has to drop every mark it has before it takes these.
    afresh: bool = true,
    /// What the last frame's shapes lie on. Goes with them.
    base: shape_mod.Base = .{},
    /// How edges are mixed, as `Canvas.tone`.
    tone: draw.Tone = .{},
    grounds: Grounds = .{},

    numbers: Numbers = .empty,
    /// The lowest number never given out, and those that are free again.
    next: u16 = 0,
    free: std.ArrayList(u16) = .empty,
    letters: shape_mod.Shelves = .{},
    pages: Pages = .{},
    /// Bytes of pictures that the frames since the last whole one brought (`Made.more`), and the most for each.
    brought: usize = 0,
    most: usize = Limits.bytes,
    /// Pixels of large pictures that this frame shows, and those that it had to bring.
    large: struct { shown: u64 = 0, new: u64 = 0 } = .{},
    /// How many frames in a row brought most of what they showed.
    restless: u8 = 0,

    /// Text runs' letters, as if their baseline were at 0. `seen` is the last frame that drew it.
    runs: std.HashMapUnmanaged(u128, Run, Mix, 80) = .empty,
    kept: std.ArrayList(Letter) = .empty,
    frame: u32 = 0,

    /// One command painted aside.
    aside: draw.List,
    canvas: std.ArrayList(u32) = .empty,
    /// The last frame that needed `canvas`.
    painted: u32 = 0,

    const Numbers = std.HashMapUnmanaged(u128, Known, Mix, 80);

    /// The keys are hashes, or a glyph's number and size: one multiplication spreads them well enough.
    const Mix = struct {
        pub fn hash(_: Mix, k: u128) u64 {
            const low: u64 = @truncate(k);
            const high: u64 = @truncate(k >> 64);
            const both = @as(u128, low ^ 0x9e3779b97f4a7c15) * (high ^ 0xd1b54a32d192ed03);
            return @as(u64, @truncate(both)) ^ @as(u64, @truncate(both >> 64));
        }
        pub fn eql(_: Mix, a: u128, b: u128) bool {
            return a == b;
        }
    };

    /// A letter of a kept line. The painter knows its size.
    const Letter = struct {
        x: i32,
        y: i16,
        what: packed struct(u16) { mark: u15, picture: bool },
    };

    /// The pages of pictures. Small ones go into the first, which fills up and starts afresh as the letters do: kept lines name its
    /// emoji. What goes into the others is looked up at each frame, so one that no frame shows any more can be emptied by itself.
    const Pages = struct {
        shelves: [Limits.pages]shape_mod.Shelves = @splat(.{}),
        /// The last frame that showed something of it.
        used: [Limits.pages]u32 = @splat(0),
        /// How many have been begun.
        count: u8 = 1,
        /// Those the painter has to empty before it takes this frame's marks, a bit each.
        emptied: u32 = 0,
        /// Before a page that isn't shown is emptied, a new one is begun, for this many frames: what was scrolled away comes back.
        const patience = 120;
    };

    const Known = struct {
        mark: u16,
        page: u8 = 0,
        left: i32 = 0,
        top: i32 = 0,
        width: u16,
        height: u16,
    };
    const Run = struct { start: u32, len: u32, seen: u32 };

    /// Whether a frame can go to the card.
    pub const Made = enum {
        yes,
        /// It needs more new pictures than one frame may bring. Hand this one over (`Link.frame`, with an empty area): it paints nothing
        /// and brings a part of them. Then make the frame again.
        more,
        /// It has something too big to cross, or too much of it, or pictures that are others at every frame (one that is
        /// being zoomed, a film). Paint it on the processor.
        cannot,
    };

    /// Nothing is allocated until the first `make`.
    pub fn init(gpa: std.mem.Allocator) Maker {
        return .{ .gpa = gpa, .aside = .init(gpa) };
    }

    /// Frees everything.
    pub fn deinit(m: *Maker) void {
        m.numbers.deinit(m.gpa);
        m.free.deinit(m.gpa);
        m.runs.deinit(m.gpa);
        m.kept.deinit(m.gpa);
        m.aside.deinit();
        m.canvas.deinit(m.gpa);
        m.* = undefined;
    }

    /// Call when the painter is another one than before, or lost its marks: the next frame sends all of them.
    pub fn forget(m: *Maker) void {
        m.numbers.clearRetainingCapacity();
        m.runs.clearRetainingCapacity();
        m.kept.clearRetainingCapacity();
        m.next = 0;
        m.free.clearRetainingCapacity();
        m.letters = .{};
        m.pages = .{};
        m.brought = 0;
        m.restless = 0;
        m.afresh = true;
    }

    /// Writes what `l` draws in the frame `f` into `into`: `shapes`, `marks` and `bytes` then say how much of it.
    pub fn make(m: *Maker, into: Room, l: *const draw.List, words: *text.Renderer, f: Frame) error{OutOfMemory}!Made {
        if (f.size[0] > Limits.window or f.size[1] > Limits.window or f.scale.per120 == 0) return .cannot;
        m.shapes = .initBuffer(into.shapes[0..@min(into.shapes.len, Limits.shapes)]);
        m.marks = .initBuffer(into.marks[0..@min(into.marks.len, Limits.marks)]);
        m.bytes = .initBuffer(into.bytes[0..@min(into.bytes.len, Limits.bytes)]);
        m.base = .of(f.background, m.tone);
        // What the last frame sent, the painter has.
        m.afresh = m.next == 0;
        m.pages.emptied = 0;
        m.most = f.most;
        // All parts of a frame are one: what an earlier part brought is in use.
        m.large.shown = 0;
        if (m.brought == 0) {
            m.frame +%= 1;
            m.large.new = 0;
            m.tidy();
        }
        // What a frame that never crosses would have sent, the painter doesn't get.
        errdefer m.forget();
        m.list(l, words, &f) catch |first| {
            var err = first;
            // An atlas is full of what earlier frames drew: once more, with nothing in it.
            if (err == error.Full) {
                const brought, const restless = .{ m.brought, m.restless };
                m.forget();
                m.brought, m.restless = .{ brought, restless };
                m.large = .{};
                if (m.list(l, words, &f)) |_| return m.calm() else |again| err = again;
            }
            switch (err) {
                error.OutOfMemory => |e| return e,
                // That much fills every page twice.
                error.More => if (m.bytes.items.len > 0 and m.brought < 2 * 4 * Limits.pages * Limits.atlas * Limits.atlas) {
                    m.brought += m.bytes.items.len;
                    m.shapes.clearRetainingCapacity();
                    return .more;
                },
                error.TooBig, error.Full => {},
            }
            m.forget();
            return .cannot;
        };
        return m.calm();
    }

    /// Ends a frame that is whole. Not if it is one of several whose large pictures were mostly new: what crosses only to be shown once the
    /// processor had better paint itself.
    fn calm(m: *Maker) Made {
        m.brought = 0;
        const new = m.large.new >= 1 << 20 and m.large.new * 2 >= m.large.shown;
        m.restless = if (new) m.restless + 1 else 0;
        if (m.restless < 4) return .yes;
        m.forget();
        return .cannot;
    }

    const Trouble = error{ OutOfMemory, Full, TooBig, More };

    fn list(m: *Maker, l: *const draw.List, words: *text.Renderer, f: *const Frame) Trouble!void {
        const scale = f.scale;
        const area = f.area;
        m.shapes.clearRetainingCapacity();
        m.marks.clearRetainingCapacity();
        m.bytes.clearRetainingCapacity();
        const window: draw.DeviceRect = .whole(f.size[0], f.size[1]);
        m.grounds = .{ .window = window, .base = premulOf(m.base.color) };
        const here = area.meet(window);
        var clips: draw.list.ClipStack = .init(window);
        for (l.commands.items) |*cmd| {
            switch (cmd.*) {
                .clip_push, .clip_pop => {
                    clips.apply(cmd, scale);
                    continue;
                },
                .blur_region => continue,
                else => {},
            }
            const all = draw.list.paintBounds(cmd, scale).meet(clips.top).meet(window);
            if (all.isEmpty()) continue;
            // `Grounds` takes in also what isn't painted this time: what lies on something doesn't change with the part
            // that is painted.
            const seen = all.meet(area);
            const shows = !seen.isEmpty();
            if (shows and seen.eql(here) and draw.covers(cmd, here, scale)) {
                // Nothing before it shows, and here a box is one colour: the card clears to that.
                m.shapes.clearRetainingCapacity();
                if (cmd.* == .box) {
                    const fill = cmd.box.style.fill.premultiplied();
                    m.base.color = rgba(fill);
                    m.grounds.lay(cmd.box.rect.snap(scale).meet(all), fill);
                    continue;
                }
            }
            switch (cmd.*) {
                .box => |*b| {
                    const outer = b.rect.snap(scale);
                    if (shows) try m.box(b, outer, scale, all, seen);
                    m.grounds.lay(outer.meet(all), b.style.fill.premultiplied());
                },
                .text => |*t| if (shows) try m.line(l, t, scale, all, seen, words),
                .path => |*p| if (shows) try m.symbol(l, p, scale, all, seen),
                else => {
                    if (shows) try m.asPicture(l, cmd, scale, all, seen, words);
                    m.grounds.lay(all, mean(cmd));
                },
            }
        }
        if (f.edge) |*e| try m.finish(e, scale, window, here);
    }

    /// As `surface.Chrome.cutCorners`: takes away what lies outside the corners, then draws the outline.
    fn finish(m: *Maker, e: *const Edge, scale: draw.Scale, window: draw.DeviceRect, seen: draw.DeviceRect) Trouble!void {
        const outer = e.rect.snap(scale);
        const s: draw.canvas.Shape = .init(outer, scale.px(e.radius), e.exponent);
        // How far a corner reaches, and where two of them meet in a small window.
        const reach: i32 = @intFromFloat(@min(@ceil(s.r) + 1, shape_mod.far));
        const x0 = @min(reach, @divFloor(window.x1, 2));
        const x1 = @max(window.x1 - reach, x0);
        const y0 = @min(reach, @divFloor(window.y1, 2));
        const y1 = @max(window.y1 - reach, y0);
        for ([4]draw.DeviceRect{
            .{ .x0 = 0, .y0 = 0, .x1 = x0, .y1 = y0 },
            .{ .x0 = x1, .y0 = 0, .x1 = window.x1, .y1 = y0 },
            .{ .x0 = 0, .y0 = y1, .x1 = x0, .y1 = window.y1 },
            .{ .x0 = x1, .y0 = y1, .x1 = window.x1, .y1 = window.y1 },
        }) |corner| {
            const part_ = corner.meet(seen);
            if (!part_.isEmpty()) try m.put(.{
                .rect = .{ s.cx - s.hw, s.cy - s.hh, 2 * s.hw, 2 * s.hh },
                .clip = clipOf(part_),
                .radius = s.r,
                .exponent = s.e,
                .kind = @backingInt(Kind.cut),
            });
        }
        const color = e.outline orelse return;
        const line_: draw.list.Box = .{ .rect = e.rect, .style = .{ .radius = e.radius, .exponent = e.exponent, .border = .{ .width = 1, .color = color } } };
        // Only where it is: the card needn't try every pixel of the window.
        const thin: i32 = @as(i32, @intFromFloat(@ceil(scale.line(1)))) + 1;
        const left = @min(thin, x0);
        const right = @max(window.x1 - thin, x1);
        for ([4]draw.DeviceRect{
            .{ .x0 = 0, .y0 = 0, .x1 = window.x1, .y1 = y0 },
            .{ .x0 = 0, .y0 = y1, .x1 = window.x1, .y1 = window.y1 },
            .{ .x0 = 0, .y0 = y0, .x1 = left, .y1 = y1 },
            .{ .x0 = right, .y0 = y0, .x1 = window.x1, .y1 = y1 },
        }) |strip| {
            const part_ = strip.meet(seen);
            if (!part_.isEmpty()) try m.box(&line_, outer, scale, part_, part_);
        }
    }

    fn box(m: *Maker, b: *const draw.list.Box, outer: draw.DeviceRect, scale: draw.Scale, all: draw.DeviceRect, seen: draw.DeviceRect) Trouble!void {
        const s: draw.canvas.Shape = if (b.moving)
            .between(b.rect, scale, b.style.radius, b.style.exponent)
        else
            .init(outer, scale.px(b.style.radius), b.style.exponent);
        var shade: draw.Premul = .zero;
        if (b.shadow) |sh| if (!b.rect.isEmpty()) {
            const cast: draw.canvas.Cast = .of(sh, scale);
            if (!cast.hidden()) {
                try m.shadow(sh, cast, b.style.solid(), outer, &s, seen);
                // Half of the shadow at the box's edge, of which a clear box keeps half off.
                shade = sh.color.premultiplied().scale(64 + 21 * @as(u8, b.style.solid()));
            }
        };
        const fill = b.style.fill.premultiplied();
        const width = @max(@min(scale.line(b.style.border.width), @min(s.hw, s.hh)), 0);
        const top = if (width > 0) edge(&b.style.border, fill, b.style.border.color) else fill;
        const bottom = if (width > 0) if (b.style.border.bottom) |last| edge(&b.style.border, fill, last) else top else fill;
        if (fill.a == 0 and !(width > 0 and (top.a > 0 or bottom.a > 0))) return;
        const whole_box: Shape = .{
            .rect = .{ s.cx - s.hw, s.cy - s.hh, 2 * s.hw, 2 * s.hh },
            .clip = undefined,
            .fill = rgba(fill),
            .edge = rgba(top),
            .low = rgba(bottom),
            .radius = s.r,
            .exponent = s.e,
            .width = width,
            .kind = @backingInt(Kind.box),
        };
        // One that moves reaches into the next pixel. What lies under its middle doesn't show at its edges.
        const reach = if (b.moving) outer.grow(1) else outer;
        const middle = outer.grow(-@as(i32, @intFromFloat(@ceil(@min(@max(s.r, width), shape_mod.far)))) - 2);
        var room: Grounds.Split = undefined;
        for (m.grounds.split(all.meet(reach), middle, &room)) |piece| {
            const part_ = piece.area.meet(seen);
            if (part_.isEmpty()) continue;
            var one = whole_box;
            one.clip = clipOf(part_);
            one.ground = rgba(Grounds.over(shade, piece.color));
            try m.put(one);
        }
    }

    fn clipOf(r: draw.DeviceRect) [4]i16 {
        return .{ @intCast(r.x0), @intCast(r.y0), @intCast(r.x1), @intCast(r.y1) };
    }

    /// A border's colour over the box's own fill, or beside it (`Border.over`).
    fn edge(b: *const draw.canvas.Border, fill: draw.Premul, color: draw.Color) draw.Premul {
        const p = color.premultiplied();
        return if (b.over) fill.scale(255 - p.a).plus(p) else p;
    }

    /// As `Canvas.shadowOf`: the blurred box, and where from it the box itself lies, under which nothing is drawn.
    fn shadow(m: *Maker, sh: draw.canvas.Shadow, cast: draw.canvas.Cast, solid: u2, outer: draw.DeviceRect, own: *const draw.canvas.Shape, seen: draw.DeviceRect) Trouble!void {
        const color = sh.color.premultiplied();
        if (color.a == 0) return;
        const s = cast.shape(own.*);
        if (!(s.hw > 0 and s.hh > 0)) return;
        const one: Shape = .{
            .rect = .{ s.cx - s.hw, s.cy - s.hh, 2 * s.hw, 2 * s.hh },
            .clip = clipOf(seen),
            .fill = rgba(color),
            .edge = shape_mod.radiusBytes(own.r),
            .own = .{ try fine(cast.dx), try fine(cast.dy), try fine(cast.spread), solid },
            .radius = s.r,
            .exponent = own.e,
            .width = cast.sigma,
            .kind = @backingInt(Kind.shadow),
        };
        // A large box has nothing of it under its middle: four strips around that, not a pixel of it for the card to try.
        // One that moves lies up to a pixel further in.
        const middle = outer.grow(-@as(i32, @intFromFloat(@ceil(own.r))) - 2).meet(seen);
        if (middle.isEmpty() or middle.area() < 64 * 64) return m.put(one);
        for ([4]draw.DeviceRect{
            .{ .x0 = seen.x0, .y0 = seen.y0, .x1 = seen.x1, .y1 = middle.y0 },
            .{ .x0 = seen.x0, .y0 = middle.y1, .x1 = seen.x1, .y1 = seen.y1 },
            .{ .x0 = seen.x0, .y0 = middle.y0, .x1 = middle.x0, .y1 = middle.y1 },
            .{ .x0 = middle.x1, .y0 = middle.y0, .x1 = seen.x1, .y1 = middle.y1 },
        }) |strip| if (!strip.isEmpty()) {
            var part_ = one;
            part_.clip = clipOf(strip);
            try m.put(part_);
        };
    }

    /// In 64ths of a pixel, as `Cast` keeps it. A shadow thrown farther than 511 pixels is the app's own to paint.
    fn fine(v: f32) Trouble!i16 {
        const at = v * draw.canvas.Cast.fine;
        if (@abs(at) > std.math.maxInt(i16)) return error.TooBig;
        return @intFromFloat(at);
    }

    fn put(m: *Maker, s: Shape) Trouble!void {
        // What the gate would refuse, the app paints itself.
        if (!s.sane()) return error.TooBig;
        (try m.more(1))[0] = s;
    }

    /// Room for `count` shapes more.
    fn more(m: *Maker, count: usize) error{TooBig}![]Shape {
        const at = m.shapes.items.len;
        if (count > m.shapes.capacity - at) return error.TooBig;
        m.shapes.items.len = at + count;
        return m.shapes.items[at..];
    }

    /// A line of text, from the last frame if it was there.
    fn line(m: *Maker, l: *const draw.List, t: *const draw.list.Text, scale: draw.Scale, all: draw.DeviceRect, seen: draw.DeviceRect, words: *text.Renderer) Trouble!void {
        const color = t.color.premultiplied();
        if (color.a == 0) return;
        const face = words.fonts.get(t.face);
        // On a whole pixel, or where it is while it moves: then each letter lies a part of a pixel lower.
        const exact: f32 = @floatCast(scale.device(t.baseline));
        const baseline = if (t.moving) @floor(exact) else scale.snap(t.baseline);
        const lower: f32 = if (t.moving) @floor((exact - baseline) * 256) / 256 else 0;
        // With room for how far a letter lies from it.
        if (!(@abs(baseline) <= shape_mod.far + std.math.minInt(i16))) return error.TooBig;
        // A line lies on one thing, as a rule: then all of it does, with what little reaches out of its box.
        var room: Grounds.Split = undefined;
        const box_: draw.Rect = .{ .x = t.x, .y = t.baseline - face.ascent(t.size), .w = t.bounds.right() - t.size * 0.25 - t.x, .h = face.lineHeight(t.size) };
        var on = m.grounds.split(all.meet(box_.snap(scale)), .{}, &room);
        if (on.len == 1) on[0].area = all else on = m.grounds.split(all, .{}, &room);
        const at: Shape = .{ .rect = .{ 0, baseline, 0, 0 }, .clip = @splat(0), .fill = rgba(color), .width = lower, .kind = 0 };
        const said = l.textOf(t);
        const Look = extern struct { x: f32, size: f32, spacing: f32, per120: u32, variation: u32, color: u32, face: u32, tabular: u16, direction: u16 };
        const look: Look = .{ .x = t.x, .size = t.size, .spacing = t.spacing, .per120 = scale.per120, .variation = face.variationKey(), .color = color.pixel(), .face = t.face, .tabular = @intFromBool(t.tabular), .direction = @backingInt(t.direction) };
        const key = hash(1, std.mem.asBytes(&look), said);
        if (m.runs.getPtr(key)) |run| {
            run.seen = m.frame;
            return m.putDown(m.kept.items[run.start..][0..run.len], &at, on, seen);
        }
        const start = m.kept.items.len;
        errdefer m.kept.shrinkRetainingCapacity(start);
        const k = scale.factor();
        const px = t.size * k;
        const sized: text.GlyphCache.Sized = .of(t.face, face, px);
        var turned: text.Line = undefined;
        turned.start(words.fonts, .{ .face = t.face, .size = t.size, .spacing = t.spacing, .tabular = t.tabular, .direction = t.direction }, said);
        const pen = &turned.pen;
        while (turned.next()) |p| {
            // Where it goes, in quarters of a pixel, as `text.Renderer` has it.
            const quarters = draw.geom.toInt(@floor((t.x + p.x) * k * 4));
            var x: f32 = @floatFromInt(quarters >> 2);
            var y: f32 = 0;
            const which = if (p.emoji) blk: {
                const font = pen.emoji.?.open().?;
                const place = font.place(face, t.size, p.glyph);
                x = @round((t.x + p.x + place.left) * k);
                y = @round(place.down * k);
                break :blk try m.emoji(font, place.size * k, p.glyph, t.color, words) orelse continue;
            } else if (p.other != 0) blk: {
                const its: text.GlyphCache.Sized = .of(pen.idOf(p.other), pen.faceOf(p.other), px);
                y = -@round(p.y * k);
                break :blk try m.letter(&its, p.glyph, @truncate(@as(u32, @bitCast(quarters))), words) orelse continue;
            } else try m.letter(&sized, p.glyph, @truncate(@as(u32, @bitCast(quarters))), words) orelse continue;
            x += @floatFromInt(which.left);
            y += @floatFromInt(which.top);
            if (!(@abs(x) <= shape_mod.far and @abs(y) <= std.math.maxInt(i16))) return error.TooBig;
            try m.kept.ensureUnusedCapacity(m.gpa, 1);
            m.kept.appendAssumeCapacity(.{ .x = @intFromFloat(x), .y = @intFromFloat(y), .what = .{ .mark = @intCast(which.mark), .picture = p.emoji } });
        }
        const made = m.kept.items[start..];
        try m.runs.put(m.gpa, key, .{ .start = @intCast(start), .len = @intCast(made.len), .seen = m.frame });
        errdefer _ = m.runs.remove(key);
        try m.putDown(made, &at, on, seen);
    }

    /// Kept letters where their line is now, once for each thing it lies on.
    fn putDown(m: *Maker, kept: []const Letter, at: *const Shape, on: []const Grounds.Piece, seen: draw.DeviceRect) error{TooBig}!void {
        for (on) |piece| {
            const part_ = piece.area.meet(seen);
            if (part_.isEmpty()) continue;
            var all = at.*;
            all.clip = clipOf(part_);
            all.ground = rgba(piece.color);
            const same = all.halves().*;
            for (try m.more(kept.len), kept) |*s, one| {
                var top = same[0];
                top[0] = @bitCast(@as(f32, @floatFromInt(one.x)));
                top[1] = @bitCast(all.rect[1] + @as(f32, @floatFromInt(one.y)));
                var end = same[1];
                end[7] = @bitCast(End{ .kind = @backingInt(if (one.what.picture) Kind.picture else Kind.letter), .mark = one.what.mark });
                s.halves().* = .{ top, end };
            }
        }
    }

    /// A shape's last four bytes.
    const End = packed struct(u32) {
        kind: u8,
        spare: u8 = 0,
        mark: u16,
        comptime {
            std.debug.assert(@offsetOf(Shape, "kind") == 60 and @offsetOf(Shape, "mark") == 62);
        }
    };

    /// A glyph's mark, sent now if it is new. Null when it has no ink.
    fn letter(m: *Maker, sized: *const text.GlyphCache.Sized, glyph: u16, quarter: u2, words: *text.Renderer) Trouble!?Known {
        const key = @as(u128, sized.key(glyph, quarter)) << 64 | @as(u128, sized.variation) << 32 | 2;
        if (m.numbers.get(key)) |known| return if (known.width == 0) null else known;
        const g = words.cache.getIn(sized, glyph, quarter) orelse return null;
        if (g.w == 0 or g.h == 0) {
            try m.numbers.put(m.gpa, key, .{ .mark = 0, .width = 0, .height = 0 });
            return null;
        }
        return try m.sendLetter(key, .{ .mark = 0, .width = @intCast(g.w), .height = @intCast(g.h), .left = g.left, .top = g.top }, g.coverage);
    }

    /// An emoji's picture, likewise.
    fn emoji(m: *Maker, font: *const text.EmojiFont, size: f32, glyph: u16, ink: draw.Color, words: *text.Renderer) Trouble!?Known {
        const Which = extern struct { font: u64, size: f32, ink: u32, glyph: u32, pad: u32 = 0 };
        const key = hash(5, std.mem.asBytes(&Which{ .font = @intFromPtr(font), .size = size, .ink = ink.premultiplied().pixel(), .glyph = glyph }), "");
        if (m.numbers.get(key)) |known| return if (known.width == 0) null else known;
        const p = words.cache.picture(font, size, glyph, ink) orelse return null;
        if (p.w == 0 or p.h == 0) return null;
        const alpha = ink.premultiplied().a;
        m.painted = m.frame;
        try m.canvas.resize(m.gpa, p.pixels.len);
        for (m.canvas.items, p.pixels) |*to, from| to.* = forCard(draw.Premul.fromPixel(from).scale(alpha).pixel());
        if (p.w > Limits.atlas or p.h > Limits.atlas) return error.TooBig;
        if (!m.fits(p.pixels.len * 4)) return error.More;
        if (m.pages.shelves[0].place(p.w, p.h) == null) return error.Full;
        return try m.send(key, 4, .{ .mark = 0, .width = @intCast(p.w), .height = @intCast(p.h), .left = p.left, .top = p.top }, std.mem.sliceAsBytes(m.canvas.items));
    }

    /// A pixel's bytes in the order the card has them.
    fn forCard(v: u32) u32 {
        return (v & 0xff00ff00) | ((v & 0xff) << 16) | ((v >> 16) & 0xff);
    }

    fn sendLetter(m: *Maker, key: u128, what: Known, pixels: []const u8) Trouble!Known {
        if (what.width > Limits.atlas or what.height > Limits.atlas) return error.TooBig;
        if (!m.fits(pixels.len)) return error.More;
        if (m.letters.place(what.width, what.height) == null) return error.Full;
        return m.send(key, 1, what, pixels);
    }

    /// Gives `pixels` a number; `what` is all else about it. It has its place already: the painter finds the same one.
    fn send(m: *Maker, key: u128, depth: u8, what: Known, pixels: []const u8) Trouble!Known {
        std.debug.assert(m.fits(pixels.len));
        if (m.free.items.len == 0 and m.next >= Limits.marks) return error.Full;
        var known = what;
        known.mark = m.free.getLastOrNull() orelse m.next;
        try m.numbers.put(m.gpa, key, known);
        if (m.free.pop() == null) m.next += 1;
        m.bytes.appendSliceAssumeCapacity(pixels);
        m.marks.appendAssumeCapacity(.{ .mark = known.mark, .depth = depth, .page = known.page, .width = known.width, .height = known.height });
        return known;
    }

    /// Whether this frame may bring one more mark, of so many bytes.
    fn fits(m: *const Maker, count: usize) bool {
        const had = m.bytes.items.len;
        return count <= m.bytes.capacity - had and (had == 0 or had + count <= m.most) and m.marks.items.len < m.marks.capacity;
    }

    /// A page with room for a large picture.
    fn pageFor(m: *Maker, width: u32, height: u32) Trouble!u8 {
        const p = &m.pages;
        for (p.shelves[1..p.count], 1..) |*shelves, i| if (shelves.place(width, height) != null) return @intCast(i);
        // The one that hasn't been shown for longest.
        var oldest: usize = 0;
        var age: u32 = 0;
        for (p.used[1..p.count], 1..) |used, i| if (m.frame -% used > age) {
            oldest = i;
            age = m.frame -% used;
        };
        const at = if (p.count < Limits.pages and age <= Pages.patience) blk: {
            p.count += 1;
            break :blk p.count - 1;
        } else if (age > 0) oldest else return error.TooBig;
        if (at == oldest) try m.emptyPage(@intCast(at));
        _ = p.shelves[at].place(width, height).?;
        return @intCast(at);
    }

    fn emptyPage(m: *Maker, page: u8) error{OutOfMemory}!void {
        try m.free.ensureUnusedCapacity(m.gpa, m.numbers.count());
        var it = m.numbers.iterator();
        while (it.next()) |entry| if (entry.value_ptr.page == page) {
            m.free.appendAssumeCapacity(entry.value_ptr.mark);
            m.numbers.removeByPtr(entry.key_ptr);
        };
        m.pages.shelves[page] = .{};
        m.pages.emptied |= @as(u32, 1) << @intCast(page);
    }

    /// A command near the window's corner, where it looks the same.
    const Near = struct {
        /// The most pixels of a canvas for one: 16 MB.
        const most_canvas = 4 << 20;

        /// Where it is and where it is moved to, in device pixels.
        all: draw.DeviceRect,
        near: draw.DeviceRect,
        /// How far, in logical ones.
        by: [2]f32,

        /// Moved by whole logical pixels that are whole device pixels too. A gradient's and a dither's pattern repeats
        /// every eight pixels, so those (`pattern`) move by eights.
        fn of(all: draw.DeviceRect, scale: draw.Scale, pattern: bool) Trouble!Near {
            if (all.width() > Limits.atlas or all.height() > Limits.atlas) return error.TooBig;
            const same: i32 = @intCast(120 / std.math.gcd(scale.per120, 120) * @as(u32, if (pattern) 8 else 1));
            const steps: [2]i32 = .{ stepsTo(all.x0, same, scale), stepsTo(all.y0, same, scale) };
            const device: i32 = @divExact(same * @as(i32, @intCast(scale.per120)), 120);
            const near: draw.DeviceRect = .{
                .x0 = all.x0 - steps[0] * device,
                .y0 = all.y0 - steps[1] * device,
                .x1 = all.x1 - steps[0] * device,
                .y1 = all.y1 - steps[1] * device,
            };
            // At an odd scale that is far from the corner still, and the canvas reaches from there: 94 MB at 479/120.
            if (@as(i64, near.x1) * near.y1 > most_canvas) return error.TooBig;
            return .{ .all = all, .near = near, .by = .{ @floatFromInt(-steps[0] * same), @floatFromInt(-steps[1] * same) } };
        }
    };

    /// `aside`'s one command as the canvas is to draw it at `n.near`, clear all around.
    fn canvasFor(m: *Maker, n: *const Near, scale: draw.Scale) error{OutOfMemory}!draw.Canvas {
        const w: usize = @intCast(n.near.x1);
        const h: usize = @intCast(n.near.y1);
        m.painted = m.frame;
        try m.canvas.resize(m.gpa, w * h);
        @memset(m.canvas.items, 0);
        var c: draw.Canvas = .init(m.canvas.items, w, h, .argb8888, scale);
        c.clip = n.near;
        return c;
    }

    /// An icon: which part of each pixel its fill covers, and which its lines.
    fn symbol(m: *Maker, l: *const draw.List, p: *const draw.list.Path, scale: draw.Scale, shown: draw.DeviceRect, seen: draw.DeviceRect) Trouble!void {
        const cmd: draw.Command = .{ .path = p.* };
        const all = draw.list.paintBounds(&cmd, scale);
        const n: Near = try .of(all, scale, false);
        try m.alone(l, &cmd, n.by);
        const one = &m.aside.commands.items[0].path;
        const stroked = !p.style.stroke.isClear() and p.style.stroke_width > 0;
        // The colour isn't in the mark.
        one.style.fill = if (p.style.fill.isClear()) .transparent else .white;
        one.style.stroke = if (stroked) .white else .transparent;
        var room: Grounds.Split = undefined;
        const on = m.grounds.split(shown, .{}, &room);
        for ([_]draw.Canvas.SymbolPart{ .fill, .stroke }, [_]draw.Color{ p.style.fill, p.style.stroke }) |which, color| {
            if (color.isClear() or (which == .stroke and !stroked)) continue;
            const key = m.lookOf(scale, 6 + @as(u8, @intFromBool(which == .stroke)));
            const known = m.numbers.get(key) orelse blk: {
                var c = try m.canvasFor(&n, scale);
                c.tone = .plain;
                c.symbolPart(one.rect, one.view, m.aside.pointsOf(one), m.aside.endsOf(one), one.style, which);
                // White on nothing: its alpha is what it covers.
                const pixels = m.packed_(&n, u8);
                break :blk try m.sendLetter(key, .{ .mark = 0, .width = @intCast(all.width()), .height = @intCast(all.height()) }, pixels);
            };
            for (on) |*piece| {
                const part_ = piece.area.meet(seen);
                if (!part_.isEmpty()) try m.put(.{
                    .rect = .{ @floatFromInt(all.x0), @floatFromInt(all.y0), @floatFromInt(known.width), @floatFromInt(known.height) },
                    .clip = clipOf(part_),
                    .fill = rgba(color.premultiplied()),
                    .ground = rgba(piece.color),
                    .kind = @backingInt(Kind.letter),
                    .mark = known.mark,
                });
                // The lines lie half on the fill.
                piece.color = Grounds.over(color.premultiplied().scale(128), piece.color);
            }
        }
    }

    /// What `aside`'s command looks like at `scale`.
    fn lookOf(m: *const Maker, scale: draw.Scale, kind: u8) u128 {
        const cmd = &m.aside.commands.items[0];
        const seed = @as(u64, scale.per120) << 9 | kind;
        return @as(u128, draw.list.hashCommand(&m.aside, cmd, seed)) << 64 | draw.list.hashCommand(&m.aside, cmd, seed | 256);
    }

    /// `n.near` of what the canvas has, rows close together: whole pixels as the card has them, or their alpha.
    fn packed_(m: *Maker, n: *const Near, comptime T: type) []const u8 {
        const w: usize = @intCast(n.near.x1);
        const out = std.mem.bytesAsSlice(T, std.mem.sliceAsBytes(m.canvas.items));
        var i: usize = 0;
        for (@intCast(n.near.y0)..@as(usize, @intCast(n.near.y1))) |y| for (m.canvas.items[y * w ..][@intCast(n.near.x0)..w]) |v| {
            out[i] = if (T == u8) @intCast(v >> 24) else forCard(v);
            i += 1;
        };
        return std.mem.sliceAsBytes(out[0..i]);
    }

    /// Paints one command with the canvas, on nothing, and sends that: a large one in tiles, and of those only what shows. Round corners
    /// are left for the card to cut.
    fn asPicture(m: *Maker, l: *const draw.List, cmd: *const draw.Command, scale: draw.Scale, shown: draw.DeviceRect, seen: draw.DeviceRect, words: *text.Renderer) Trouble!void {
        const all = draw.list.paintBounds(cmd, scale);
        const round: draw.canvas.Shape = switch (cmd.*) {
            inline .gradient, .image => |*one| .init(all, scale.px(one.radius), one.exponent),
            else => .init(all, 0, 2),
        };
        const most = std.math.maxInt(u16);
        if (all.width() > most or all.height() > most) return error.TooBig;
        const small = all.width() <= Limits.small and all.height() <= Limits.small;
        // More than all pages hold: known before a tile of it is painted.
        if (!small and seen.area() > Limits.pages * Limits.atlas * Limits.atlas) return error.TooBig;
        const side = Limits.atlas;
        var y = all.y0 + @divFloor(seen.y0 - all.y0, side) * side;
        while (y < seen.y1) : (y += side) {
            var x = all.x0 + @divFloor(seen.x0 - all.x0, side) * side;
            while (x < seen.x1) : (x += side) {
                const tile: draw.DeviceRect = .{ .x0 = x, .y0 = y, .x1 = @min(x + side, all.x1), .y1 = @min(y + side, all.y1) };
                const known = try m.tileOf(l, cmd, all, tile, scale, small, words);
                var room: Grounds.Split = undefined;
                room[0] = .{ .area = shown.meet(tile), .color = .zero };
                // Only what is cut round mixes with what it lies on.
                const on = if (round.r > 0) m.grounds.split(room[0].area, .{}, &room) else room[0..1];
                for (on) |piece| {
                    const part_ = piece.area.meet(seen);
                    if (part_.isEmpty()) continue;
                    try m.put(.{
                        .rect = .{ @floatFromInt(tile.x0), @floatFromInt(tile.y0), @floatFromInt(known.width), @floatFromInt(known.height) },
                        .clip = clipOf(part_),
                        .ground = rgba(piece.color),
                        .edge = shape_mod.pairBytes(@intCast(tile.x0 - all.x0), @intCast(tile.y0 - all.y0)),
                        .low = shape_mod.pairBytes(@intCast(all.width()), @intCast(all.height())),
                        .radius = round.r,
                        .exponent = round.e,
                        .kind = @backingInt(Kind.picture),
                        .mark = known.mark,
                    });
                }
            }
        }
    }

    /// `tile` of what `cmd` paints in `all`, sent now if it is new.
    fn tileOf(m: *Maker, l: *const draw.List, cmd: *const draw.Command, all: draw.DeviceRect, tile: draw.DeviceRect, scale: draw.Scale, small: bool, words: *text.Renderer) Trouble!Known {
        // An image looks the same wherever it is: it is placed in the screen's pixels here, so that one that scrolls crosses once.
        const placed = cmd.* == .image;
        const n: Near = if (placed)
            .{ .all = tile, .near = .{ .x0 = 0, .y0 = 0, .x1 = @intCast(tile.width()), .y1 = @intCast(tile.height()) }, .by = .{ 0, 0 } }
        else
            try .of(tile, scale, cmd.* == .gradient or cmd.* == .dither);
        try m.alone(l, cmd, n.by);
        switch (m.aside.commands.items[0]) {
            .gradient => |*one| one.radius = 0,
            .image => |*one| {
                one.radius = 0;
                one.rect = .{ .x = @floatFromInt(all.x0 - tile.x0), .y = @floatFromInt(all.y0 - tile.y0), .w = @floatFromInt(all.width()), .h = @floatFromInt(all.height()) };
            },
            else => {},
        }
        const its: draw.Scale = if (placed) .one else scale;
        const key = m.lookOf(its, 3);
        if (!small) m.large.shown += tile.area();
        if (m.numbers.get(key)) |known| {
            m.pages.used[known.page] = m.frame;
            return known;
        }
        if (!m.fits(tile.area() * 4)) return error.More;
        var what: Known = .{ .mark = 0, .width = @intCast(tile.width()), .height = @intCast(tile.height()) };
        if (small) {
            if (m.pages.shelves[0].place(what.width, what.height) == null) return error.Full;
        } else {
            what.page = try m.pageFor(what.width, what.height);
            m.large.new += tile.area();
        }
        m.pages.used[what.page] = m.frame;
        var c = try m.canvasFor(&n, its);
        draw.replay(&c, &m.aside, &.{n.near}, .{ .text = words.textRenderer() });
        return m.send(key, 4, what, m.packed_(&n, u32));
    }

    /// How many steps of `same` logical pixels lie between the corner and `at`, a device pixel.
    fn stepsTo(at: i32, same: i32, scale: draw.Scale) i32 {
        return @divFloor(at, @divExact(same * @as(i32, @intCast(scale.per120)), 120));
    }

    /// `aside` with nothing but `cmd` in it, moved.
    fn alone(m: *Maker, l: *const draw.List, cmd: *const draw.Command, by: [2]f32) error{OutOfMemory}!void {
        const a = &m.aside;
        a.reset();
        var one = cmd.*;
        switch (one) {
            .box => |*b| b.rect = b.rect.offset(by[0], by[1]),
            .gradient => |*g| g.rect = g.rect.offset(by[0], by[1]),
            .image => |*i| i.rect = i.rect.offset(by[0], by[1]),
            .text => |*t| {
                const said = l.textOf(t);
                try a.bytes.appendSlice(a.gpa, said);
                t.bytes = .{ .start = 0, .len = @intCast(said.len) };
                t.bounds = t.bounds.offset(by[0], by[1]);
                t.x += by[0];
                t.baseline += by[1];
            },
            .path => |*p| {
                const points = l.pointsOf(p);
                const ends = l.endsOf(p);
                try a.points.appendSlice(a.gpa, points);
                try a.ends.appendSlice(a.gpa, ends);
                p.points = .{ .start = 0, .len = @intCast(points.len) };
                p.ends = .{ .start = 0, .len = @intCast(ends.len) };
                p.rect = p.rect.offset(by[0], by[1]);
            },
            .dither => |*d| {
                if (d.effect == .glow) {
                    const near = l.nearOf(d);
                    try a.bytes.appendSlice(a.gpa, near);
                    d.effect.glow.near = .{ .start = 0, .len = @intCast(near.len) };
                }
                d.rect = d.rect.offset(by[0], by[1]);
            },
            .clip_push, .clip_pop, .blur_region => unreachable,
        }
        try a.add(one);
    }

    /// Lets go of a large canvas that the last frame did without, and of lines that weren't in it, once they are most of
    /// what is kept.
    fn tidy(m: *Maker) void {
        if (m.canvas.capacity > 1 << 16 and m.frame -% m.painted > 1) m.canvas.clearAndFree(m.gpa);
        if (m.kept.items.len < 4096) return;
        var live: usize = 0;
        var it = m.runs.valueIterator();
        while (it.next()) |run| if (run.seen == m.frame -% 1) {
            live += run.len;
        };
        if (m.kept.items.len < 4 * live + 4096) return;
        // Making them again takes under a millisecond, and only the lines on screen are.
        m.runs.clearRetainingCapacity();
        m.kept.clearRetainingCapacity();
    }

    fn hash(kind: u64, look: []const u8, said: []const u8) u128 {
        var halves: [2]u64 = undefined;
        for (&halves, 0..) |*half, i| {
            var h: std.hash.Wyhash = .init(kind << 8 | i);
            h.update(look);
            h.update(said);
            half.* = h.final();
        }
        return @as(u128, halves[0]) << 64 | halves[1];
    }

    inline fn rgba(p: draw.Premul) [4]u8 {
        return .{ p.r, p.g, p.b, p.a };
    }

    fn premulOf(c: [4]u8) draw.Premul {
        return .{ .r = c[0], .g = c[1], .b = c[2], .a = c[3] };
    }
};

/// A command's colour on the whole, if it is a gradient or an image.
fn mean(cmd: *const draw.Command) draw.Premul {
    switch (cmd.*) {
        .gradient => |*of| {
            const count = @min(of.stop_count, of.stops.len);
            if (count == 0) return .zero;
            var sums: [4]f32 = @splat(0);
            for (of.stops[0..count]) |stop| {
                const p = stop.color.premultiplied();
                for (&sums, [4]u8{ p.r, p.g, p.b, p.a }) |*sum, v| sum.* += @as(f32, @floatFromInt(v)) / @as(f32, @floatFromInt(count));
            }
            return .{ .r = @round(sums[0]), .g = @round(sums[1]), .b = @round(sums[2]), .a = @round(sums[3]) };
        },
        .image => |*i| {
            const p = &i.image;
            const row = if (p.stride == 0) p.width else p.stride;
            if (p.width == 0 or p.height == 0 or p.pixels.len < @as(usize, row) * (p.height - 1) + p.width) return .zero;
            // Sixteen of its pixels.
            var sums: [4]u32 = @splat(0);
            for (0..16) |n| {
                const x = (n % 4 * 2 + 1) * p.width / 8;
                const y = (n / 4 * 2 + 1) * p.height / 8;
                for (&sums, @as([4]u8, @bitCast(p.pixels[y * row + x]))) |*sum, v| sum.* += v;
            }
            for (&sums) |*sum| sum.* /= 16;
            const all: draw.Premul = .{ .b = @intCast(sums[0]), .g = @intCast(sums[1]), .r = @intCast(sums[2]), .a = @intCast(sums[3]) };
            return (if (p.ink) |ink| ink.premultiplied().scale(all.a) else all).scale(draw.color.byte(i.opacity));
        },
        else => return .zero,
    }
}

/// What a frame has drawn so far, where it is one colour all over: enough to say what something else lies on.
const Grounds = struct {
    window: draw.DeviceRect = .{},
    /// What is under all the layers.
    base: draw.Premul = .zero,
    /// The layers' areas, from the lowest to the highest, a side at a time so that many can be compared at once.
    x0: [most]i32 = undefined,
    y0: [most]i32 = undefined,
    x1: [most]i32 = undefined,
    y1: [most]i32 = undefined,
    colors: [most]draw.Premul = undefined,
    count: usize = 0,

    const most = 64;
    /// Of a full list these stay: the last ones, as what comes next most likely lies on them, and the largest.
    const last = 16;
    const largest = 16;

    /// A part of something, and what that part lies on.
    const Piece = struct { area: draw.DeviceRect, color: draw.Premul };
    /// The most parts one thing is cut into. Past that, what covers most of a part counts for all of it.
    const pieces = 12;
    const Split = [pieces]Piece;

    fn over(top: draw.Premul, below: draw.Premul) draw.Premul {
        return top.plus(below.scale(255 - top.a));
    }

    fn areaOf(g: *const Grounds, i: usize) draw.DeviceRect {
        return .{ .x0 = g.x0[i], .y0 = g.y0[i], .x1 = g.x1[i], .y1 = g.y1[i] };
    }

    fn set(g: *Grounds, i: usize, area: draw.DeviceRect, color: draw.Premul) void {
        g.x0[i] = area.x0;
        g.y0[i] = area.y0;
        g.x1[i] = area.x1;
        g.y1[i] = area.y1;
        g.colors[i] = color;
    }

    /// Takes in that `area` is now `color`.
    fn lay(g: *Grounds, area: draw.DeviceRect, color: draw.Premul) void {
        if (color.a == 0 or area.isEmpty()) return;
        if (area.holds(g.window)) {
            // It is under everything that follows, and over everything before.
            g.base = over(color, g.base);
            if (color.a == 255) g.count = 0;
            for (g.colors[0..g.count]) |*c| c.* = over(color, c.*);
            return;
        }
        if (g.count == most) g.thin();
        g.set(g.count, area, color);
        g.count += 1;
    }

    /// Makes room in a full list.
    fn thin(g: *Grounds) void {
        const old = most - last;
        var areas: [old]u64 = undefined;
        for (&areas, 0..) |*a, i| a.* = g.areaOf(i).area();
        var stays: [old]bool = @splat(false);
        for (0..largest) |_| {
            var best: usize = 0;
            for (areas, 0..) |a, i| if (a >= areas[best]) {
                best = i;
            };
            stays[best] = true;
            areas[best] = 0;
        }
        var n: usize = 0;
        for (0..most) |i| if (i >= old or stays[i]) {
            g.set(n, g.areaOf(i), g.colors[i]);
            n += 1;
        };
        g.count = n;
    }

    /// The layers `area` touches, a bit each.
    fn touching(g: *const Grounds, area: draw.DeviceRect) u64 {
        const lanes = 8;
        const V = @Vector(lanes, i32);
        var out: u64 = 0;
        var i: usize = 0;
        while (i < g.count) : (i += lanes) {
            const across = @select(bool, @as(V, g.x0[i..][0..lanes].*) < @as(V, @splat(area.x1)), @as(V, g.x1[i..][0..lanes].*) > @as(V, @splat(area.x0)), @as(@Vector(lanes, bool), @splat(false)));
            const down = @select(bool, @as(V, g.y0[i..][0..lanes].*) < @as(V, @splat(area.y1)), @as(V, g.y1[i..][0..lanes].*) > @as(V, @splat(area.y0)), @as(@Vector(lanes, bool), @splat(false)));
            const both: u8 = @bitCast(@select(bool, across, down, @as(@Vector(lanes, bool), @splat(false))));
            out |= @as(u64, both) << @intCast(i);
        }
        // Past the last one there is only what was there before.
        return if (g.count == most) out else out & ((@as(u64, 1) << @intCast(g.count)) - 1);
    }

    /// Cuts `area` where what is under it changes. What lies within `but` is left out.
    fn split(g: *const Grounds, area: draw.DeviceRect, but: draw.DeviceRect, room: *Split) []Piece {
        room[0] = .{ .area = area, .color = .zero };
        var n: usize = 1;
        var left = g.touching(area);
        while (left != 0) {
            const i = 63 - @clz(left);
            left &= ~(@as(u64, 1) << @intCast(i));
            const under = g.areaOf(i);
            if (!but.isEmpty() and but.holds(under)) continue;
            var open = false;
            for (0..n) |k| {
                const piece = &room[k];
                if (piece.color.a == 255) continue;
                const in = piece.area.meet(under);
                if (in.isEmpty()) {
                    open = true;
                    continue;
                }
                if (!in.eql(piece.area)) {
                    open = true;
                    if (n + 4 > pieces) {
                        if (in.area() * 2 < piece.area.area()) continue;
                    } else {
                        const p = piece.area;
                        for ([4]draw.DeviceRect{
                            .{ .x0 = p.x0, .y0 = p.y0, .x1 = p.x1, .y1 = in.y0 },
                            .{ .x0 = p.x0, .y0 = in.y1, .x1 = p.x1, .y1 = p.y1 },
                            .{ .x0 = p.x0, .y0 = in.y0, .x1 = in.x0, .y1 = in.y1 },
                            .{ .x0 = in.x1, .y0 = in.y0, .x1 = p.x1, .y1 = in.y1 },
                        }) |rest| if (!rest.isEmpty()) {
                            room[n] = .{ .area = rest, .color = piece.color };
                            n += 1;
                        };
                        piece.area = in;
                    }
                }
                piece.color = over(piece.color, g.colors[i]);
                open = open or piece.color.a < 255;
            }
            if (!open) break;
        }
        for (room[0..n]) |*piece| if (piece.color.a < 255) {
            piece.color = over(piece.color, g.base);
        };
        return room[0..n];
    }
};

//! The app's half: a draw list as shapes, and the marks they need that the painter hasn't got.
//!
//! Boxes, shadows, borders and letters become shapes the card fills. Whatever else there is (icons, gradients, emoji,
//! pictures, dithered light) zui's own canvas paints once, in a corner of its own, and it crosses as a small picture.
//! So it looks as it does without a card, and the card's program stays small. A frame with something too big for that
//! says so (`Made.cannot`), and the app paints it on the processor.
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

/// Makes shapes from draw lists, for one window or for all of an app's.
pub const Maker = struct {
    gpa: std.mem.Allocator,
    /// The last frame's shapes, to hand over.
    shapes: std.ArrayList(Shape) = .empty,
    /// The marks this frame brings, in the order their numbers were given out. Send them first.
    marks: std.ArrayList(Mark) = .empty,
    /// Those marks' pixels, one after another.
    bytes: std.ArrayList(u8) = .empty,
    /// The painter has to drop every mark it has before it takes these.
    afresh: bool = true,

    numbers: std.AutoHashMapUnmanaged(u128, Known) = .empty,
    letters: shape_mod.Shelves = .{},
    pictures: shape_mod.Shelves = .{},

    /// Text runs' shapes, as if their baseline were at 0. `seen` is the last frame that drew it.
    runs: std.AutoHashMapUnmanaged(u128, Run) = .empty,
    kept: std.ArrayList(Shape) = .empty,
    frame: u32 = 0,

    /// One command painted aside.
    aside: draw.List,
    canvas: std.ArrayList(u32) = .empty,

    const Known = struct { mark: u16, left: i32 = 0, top: i32 = 0, width: u16, height: u16 };
    const Run = struct { start: u32, len: u32, seen: u32 };

    /// Whether a frame can go to the card.
    pub const Made = enum {
        yes,
        /// It has something too big to cross, or too much of it. Paint it on the processor.
        cannot,
    };

    /// Nothing is allocated until the first `make`.
    pub fn init(gpa: std.mem.Allocator) Maker {
        return .{ .gpa = gpa, .aside = .init(gpa) };
    }

    /// Frees everything.
    pub fn deinit(m: *Maker) void {
        m.shapes.deinit(m.gpa);
        m.marks.deinit(m.gpa);
        m.bytes.deinit(m.gpa);
        m.numbers.deinit(m.gpa);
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
        m.letters = .{};
        m.pictures = .{};
        m.afresh = true;
    }

    /// Fills `shapes`, `marks` and `bytes` with what `l` draws inside `area` of a window of `size` device pixels.
    pub fn make(m: *Maker, l: *const draw.List, scale: draw.Scale, size: [2]u32, area: draw.DeviceRect, words: *text.Renderer) error{OutOfMemory}!Made {
        if (size[0] > Limits.window or size[1] > Limits.window) return .cannot;
        // What the last frame sent, the painter has.
        m.afresh = m.numbers.count() == 0;
        m.frame +%= 1;
        m.tidy();
        return m.list(l, scale, size, area, words) catch |err| switch (err) {
            error.OutOfMemory => |e| e,
            error.TooBig => {
                m.forget();
                return .cannot;
            },
            // An atlas is full of what earlier frames drew: once more, with nothing in it.
            error.Full => {
                m.forget();
                return m.list(l, scale, size, area, words) catch |again| switch (again) {
                    error.OutOfMemory => |e| e,
                    error.Full, error.TooBig => {
                        m.forget();
                        return .cannot;
                    },
                };
            },
        };
    }

    const Trouble = error{ OutOfMemory, Full, TooBig };

    fn list(m: *Maker, l: *const draw.List, scale: draw.Scale, size: [2]u32, area: draw.DeviceRect, words: *text.Renderer) Trouble!Made {
        m.shapes.clearRetainingCapacity();
        m.marks.clearRetainingCapacity();
        m.bytes.clearRetainingCapacity();
        const window: draw.DeviceRect = .whole(size[0], size[1]);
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
            const seen = draw.list.paintBounds(cmd, scale).meet(clips.top).meet(area).meet(window);
            if (seen.isEmpty()) continue;
            const clip: [4]i16 = .{ @intCast(seen.x0), @intCast(seen.y0), @intCast(seen.x1), @intCast(seen.y1) };
            switch (cmd.*) {
                .box => |*b| if (b.moving) try m.asPicture(l, cmd, scale, clip, words) else try m.box(b, scale, clip),
                .text => |*t| if (!try m.line(l, t, scale, clip, words)) try m.asPicture(l, cmd, scale, clip, words),
                else => try m.asPicture(l, cmd, scale, clip, words),
            }
            if (m.shapes.items.len > Limits.shapes) return error.TooBig;
        }
        return .yes;
    }

    fn box(m: *Maker, b: *const draw.list.Box, scale: draw.Scale, clip: [4]i16) Trouble!void {
        const outer = b.rect.snap(scale);
        const s: draw.canvas.Shape = .init(outer, scale.px(b.style.radius), b.style.exponent);
        if (b.shadow) |sh| if (!b.rect.isEmpty()) try m.shadow(b, sh, s, scale, clip);
        const fill = b.style.fill.premultiplied();
        const width = @min(scale.line(b.style.border.width), @min(s.hw, s.hh));
        const top = edge(&b.style.border, fill, b.style.border.color);
        const bottom = edge(&b.style.border, fill, b.style.border.bottom orelse b.style.border.color);
        if (fill.a == 0 and !(width > 0 and (top.a > 0 or bottom.a > 0))) return;
        try m.put(.{
            .rect = .{ @floatFromInt(outer.x0), @floatFromInt(outer.y0), @floatFromInt(outer.width()), @floatFromInt(outer.height()) },
            .clip = clip,
            .fill = rgba(fill),
            .edge = rgba(top),
            .more = .{ part(bottom.r), part(bottom.g), part(bottom.b), part(bottom.a) },
            .radius = s.r,
            .exponent = s.e,
            .width = @max(width, 0),
            .kind = @backingInt(Kind.box),
        });
    }

    /// A border's colour over the box's own fill, or beside it (`Border.over`).
    fn edge(b: *const draw.canvas.Border, fill: draw.Premul, color: draw.Color) draw.Premul {
        const p = color.premultiplied();
        return if (b.over) fill.scale(255 - p.a).plus(p) else p;
    }

    /// As `Canvas.shadow`: the blurred box, and the box itself, under which nothing is drawn.
    fn shadow(m: *Maker, b: *const draw.list.Box, sh: draw.canvas.Shadow, own: draw.canvas.Shape, scale: draw.Scale, clip: [4]i16) Trouble!void {
        const color = sh.color.premultiplied();
        if (color.a == 0) return;
        const k = scale.factor();
        const spread = sh.spread * k;
        const w = b.rect.w * k + 2 * spread;
        const h = b.rect.h * k + 2 * spread;
        if (!(w > 0 and h > 0)) return;
        try m.put(.{
            .rect = .{ (b.rect.x + sh.dx) * k - spread, (b.rect.y + sh.dy) * k - spread, w, h },
            .clip = clip,
            .fill = rgba(color),
            .edge = shape_mod.radiusBytes(own.r),
            .more = .{ own.cx, own.cy, own.hw, own.hh },
            .radius = std.math.clamp((b.style.radius + sh.spread) * k, 0, @min(w, h) / 2),
            .exponent = own.e,
            .width = @max(sh.blur, 0) * k / 2,
            .kind = @backingInt(Kind.shadow),
        });
    }

    fn put(m: *Maker, s: Shape) Trouble!void {
        // What the gate would refuse, the app paints itself.
        for (s.rect ++ s.more ++ [3]f32{ s.radius, s.exponent, s.width }) |v| if (!(@abs(v) <= shape_mod.far)) return error.TooBig;
        try m.shapes.append(m.gpa, s);
    }

    /// A line of text, from the last frame if it was there. False when it has to be painted aside: it moves, or has
    /// emoji.
    fn line(m: *Maker, l: *const draw.List, t: *const draw.list.Text, scale: draw.Scale, clip: [4]i16, words: *text.Renderer) Trouble!bool {
        if (t.moving) return false;
        const color = t.color.premultiplied();
        if (color.a == 0) return true;
        const face = words.fonts.get(t.face);
        const baseline = scale.snap(t.baseline);
        if (!(@abs(baseline) <= shape_mod.far)) return error.TooBig;
        const said = l.textOf(t);
        const Look = extern struct { x: f32, size: f32, spacing: f32, per120: u32, variation: u32, color: u32, face: u32, tabular: u32 };
        const look: Look = .{ .x = t.x, .size = t.size, .spacing = t.spacing, .per120 = scale.per120, .variation = face.variationKey(), .color = color.pixel(), .face = t.face, .tabular = @intFromBool(t.tabular) };
        const key = hash(1, std.mem.asBytes(&look), said);
        if (m.runs.getPtr(key)) |run| {
            run.seen = m.frame;
            const from = m.kept.items[run.start..][0..run.len];
            const to = try m.shapes.addManyAsSlice(m.gpa, from.len);
            for (to, from) |*s, *k| {
                s.* = k.*;
                s.rect[1] += baseline;
                s.clip = clip;
            }
            return true;
        }
        const first = m.shapes.items.len;
        const k = scale.factor();
        const px = t.size * k;
        var pen: text.Pen = .init(words.fonts, .{ .face = t.face, .size = t.size, .spacing = t.spacing, .tabular = t.tabular }, said);
        while (pen.next()) |p| {
            if (p.emoji) {
                m.shapes.shrinkRetainingCapacity(first);
                return false;
            }
            const at = (t.x + p.x) * k;
            const whole = @floor(at);
            const quarter: u2 = @intFromFloat(std.math.clamp(@floor((at - whole) * 4), 0, 3));
            const which = try m.letter(t.face, face, px, p.glyph, quarter, words) orelse continue;
            try m.put(.{
                .rect = .{ whole + @as(f32, @floatFromInt(which.left)), @floatFromInt(which.top), @floatFromInt(which.width), @floatFromInt(which.height) },
                .clip = clip,
                .fill = rgba(color),
                .kind = @backingInt(Kind.letter),
                .mark = which.mark,
            });
        }
        const made = m.shapes.items[first..];
        try m.runs.put(m.gpa, key, .{ .start = @intCast(m.kept.items.len), .len = @intCast(made.len), .seen = m.frame });
        errdefer _ = m.runs.remove(key);
        try m.kept.appendSlice(m.gpa, made);
        for (made) |*s| s.rect[1] += baseline;
        return true;
    }

    /// A glyph's mark, sent now if it is new. Null when it has no ink.
    fn letter(m: *Maker, face_id: u8, face: *const text.Face, px: f32, glyph: u16, quarter: u2, words: *text.Renderer) Trouble!?Known {
        const Which = extern struct { px: f32, variation: u32, glyph: u16, face: u8, quarter: u8 };
        const which: Which = .{ .px = px, .variation = face.variationKey(), .glyph = glyph, .face = face_id, .quarter = quarter };
        const key = hash(2, std.mem.asBytes(&which), "");
        if (m.numbers.get(key)) |known| return if (known.width == 0) null else known;
        const g = words.cache.get(face_id, face, px, glyph, quarter) orelse return null;
        if (g.w == 0 or g.h == 0) {
            try m.numbers.put(m.gpa, key, .{ .mark = 0, .width = 0, .height = 0 });
            return null;
        }
        return try m.send(key, 1, g.w, g.h, g.left, g.top, g.coverage);
    }

    fn send(m: *Maker, key: u128, depth: u16, w: u32, h: u32, left: i32, top: i32, pixels: []const u8) Trouble!Known {
        if (w > Limits.atlas or h > Limits.atlas) return error.TooBig;
        const number = m.numbers.count();
        if (number >= Limits.marks) return error.Full;
        if (m.bytes.items.len + pixels.len > Limits.bytes) return error.TooBig;
        if ((if (depth == 4) &m.pictures else &m.letters).place(w, h) == null) return error.Full;
        const known: Known = .{ .mark = @intCast(number), .left = left, .top = top, .width = @intCast(w), .height = @intCast(h) };
        try m.marks.ensureUnusedCapacity(m.gpa, 1);
        try m.bytes.appendSlice(m.gpa, pixels);
        try m.numbers.put(m.gpa, key, known);
        m.marks.appendAssumeCapacity(.{ .mark = known.mark, .depth = depth, .width = known.width, .height = known.height });
        return known;
    }

    /// Paints one command with the canvas, on nothing, and sends that.
    fn asPicture(m: *Maker, l: *const draw.List, cmd: *const draw.Command, scale: draw.Scale, clip: [4]i16, words: *text.Renderer) Trouble!void {
        const all = draw.list.paintBounds(cmd, scale);
        if (all.isEmpty()) return;
        if (all.width() > Limits.atlas or all.height() > Limits.atlas) return error.TooBig;
        // Moved near the corner by whole logical pixels that are whole device pixels too, so it is drawn the same
        // there. A gradient's and a dither's pattern repeats every eight pixels, so those move by eights.
        const pattern = cmd.* == .gradient or cmd.* == .dither;
        const same: i32 = @intCast(120 / std.math.gcd(scale.per120, 120) * @as(u32, if (pattern) 8 else 1));
        const steps: [2]i32 = .{ stepsTo(all.x0, same, scale), stepsTo(all.y0, same, scale) };
        const moved: [2]f32 = .{ @floatFromInt(-steps[0] * same), @floatFromInt(-steps[1] * same) };
        const device: i32 = @divExact(same * @as(i32, @intCast(scale.per120)), 120);
        const near: draw.DeviceRect = .{
            .x0 = all.x0 - steps[0] * device,
            .y0 = all.y0 - steps[1] * device,
            .x1 = all.x1 - steps[0] * device,
            .y1 = all.y1 - steps[1] * device,
        };
        try m.alone(l, cmd, moved);
        var h: [2]std.hash.Wyhash = .{ .init(3), .init(4) };
        for (&h) |*half| {
            draw.list.hashCommand(&m.aside, &m.aside.commands.items[0], half);
            half.update(std.mem.asBytes(&scale.per120));
        }
        const key = @as(u128, h[0].final()) << 64 | h[1].final();
        const known = m.numbers.get(key) orelse blk: {
            const w: usize = @intCast(near.x1);
            const tall: usize = @intCast(near.y1);
            try m.canvas.resize(m.gpa, w * tall);
            var c: draw.Canvas = .init(m.canvas.items, w, tall, .argb8888, scale);
            draw.replay(&c, &m.aside, &.{near}, .{ .text = words.textRenderer() });
            // Close together, and in the order the card has them.
            var out: usize = 0;
            for (@intCast(near.y0)..tall) |y| for (m.canvas.items[y * w ..][@intCast(near.x0)..w]) |v| {
                m.canvas.items[out] = (v & 0xff00ff00) | ((v & 0xff) << 16) | ((v >> 16) & 0xff);
                out += 1;
            };
            break :blk try m.send(key, 4, near.width(), near.height(), 0, 0, std.mem.sliceAsBytes(m.canvas.items[0..out]));
        };
        try m.put(.{
            .rect = .{ @floatFromInt(all.x0), @floatFromInt(all.y0), @floatFromInt(known.width), @floatFromInt(known.height) },
            .clip = clip,
            .kind = @backingInt(Kind.picture),
            .mark = known.mark,
        });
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

    /// Lets go of lines that weren't in the last frame, once they are most of what is kept.
    fn tidy(m: *Maker) void {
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

    fn rgba(p: draw.Premul) [4]u8 {
        return .{ p.r, p.g, p.b, p.a };
    }

    fn part(v: u8) f32 {
        return @as(f32, @floatFromInt(v)) / 255;
    }
};

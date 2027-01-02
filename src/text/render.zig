//! Drawing text: putting a run into a draw list, and drawing runs onto the CPU canvas.
//!
//! `addText` lays out a line (cut with "…" when it doesn't fit), works out where its ink can reach,
//! and adds a text command to a `draw.List`. `Renderer` draws those commands during a replay: it
//! snaps the baseline to a whole device pixel, places each glyph at a quarter-pixel position, and
//! copies its coverage from the glyph cache.

const meter = @import("metrics");
const std = @import("std");
const draw = @import("draw");
const bidi = @import("bidi.zig");
const layout = @import("layout.zig");
const emoji_mod = @import("emoji.zig");
const face_mod = @import("face.zig");
const fonts_mod = @import("fonts.zig");
const line_mod = @import("line.zig");
const pen_mod = @import("pen.zig");
const cache_mod = @import("cache.zig");
const Picture = @import("pictures.zig").Picture;

/// Adds one line of text whose line box's top-left is (`x`, `top`), in logical pixels. With
/// `max_width`, text that doesn't fit is cut and ends in "…". Returns the width drawn.
pub fn addText(l: *draw.List, fonts: *const fonts_mod.Fonts, style: face_mod.Style, x: f32, top: f32, color: draw.Color, words: []const u8, max_width: ?f32) error{OutOfMemory}!f32 {
    return addShown(l, fonts, style, x, top, color, if (max_width) |most| layout.fit(fonts, style, words, most) else uncut(words, layout.measure(fonts, style, words)));
}

/// Like `addText`, reusing the width measured for layout. Pass the result of `layout.measure`
/// for these exact fonts, style and words. Measure again after changing a face with `Fonts.vary`.
/// Only overflowing lines need a second pass through `layout.fit`. Returns the width drawn.
pub fn addMeasured(l: *draw.List, fonts: *const fonts_mod.Fonts, style: face_mod.Style, x: f32, top: f32, color: draw.Color, words: []const u8, width: f32, max_width: ?f32) error{OutOfMemory}!f32 {
    // The question `layout.fit` asks, the same way round: a NaN doesn't fit.
    const fits = if (max_width) |most| width <= most else true;
    return addShown(l, fonts, style, x, top, color, if (fits) uncut(words, width) else layout.fit(fonts, style, words, max_width.?));
}

/// Adds the command for a line that has been laid out: the one place its bounds are worked out.
fn addShown(l: *draw.List, fonts: *const fonts_mod.Fonts, style: face_mod.Style, x: f32, top: f32, color: draw.Color, shown: layout.Fit) error{OutOfMemory}!f32 {
    const face = fonts.get(style.face);
    const width = shown.total;
    // Too narrow for even "…": nothing to draw.
    if (shown.cut and !shown.dots) return 0;
    var bounds = inkBounds(face, style, x, top, width);
    if (layout.reachesFar(shown.text)) {
        // Letters of scripts that stack their marks, and hang lower than English ones.
        const more = style.size * 0.5;
        bounds.y -= more;
        bounds.h += 2 * more;
    }
    const run: draw.list.Text = .{
        .bounds = bounds,
        .x = x,
        .baseline = top + face.ascent(style.size),
        .face = style.face,
        .variation = face.variationKey(),
        .size = style.size,
        .spacing = style.spacing,
        .tabular = style.tabular,
        .direction = style.direction,
        .color = color,
    };
    if (shown.dots) {
        try l.textParts(run, &.{ shown.text, layout.ellipsis });
    } else try l.text(run, shown.text);
    return width;
}

/// A line that isn't cut, `width` wide.
fn uncut(words: []const u8, width: f32) layout.Fit {
    return .{ .text = words, .cut = false, .dots = false, .width = width, .total = width };
}

/// Where a line's ink can reach: its line box, with room for overhangs (italic tails, accents above
/// the ascender) of a quarter em each side. Drawing is cut to this, so it must be generous.
pub fn inkBounds(face: *const face_mod.Face, style: face_mod.Style, x: f32, top: f32, width: f32) draw.Rect {
    const pad = style.size * 0.25;
    return .{ .x = x - pad, .y = top - pad, .w = @max(width, 0) + 2 * pad, .h = face.lineHeight(style.size) + 2 * pad };
}

/// Draws text runs from fonts and a glyph cache. One per thread that draws.
pub const Renderer = struct {
    fonts: *const fonts_mod.Fonts,
    cache: *cache_mod.GlyphCache,

    /// This renderer as what `draw.replay` takes.
    pub fn textRenderer(r: *Renderer) draw.TextRenderer {
        return .{ .ctx = r, .drawRun = drawRunOpaque, .drawKnown = drawKnownOpaque };
    }

    fn drawRunOpaque(ctx: *anyopaque, canvas: *draw.Canvas, run: *const draw.list.Text, words: []const u8) void {
        const r: *Renderer = @ptrCast(@alignCast(ctx));
        r.drawRun(canvas, run, words);
    }

    fn drawKnownOpaque(ctx: *const anyopaque, canvas: *draw.Canvas, run: *const draw.list.Text, words: []const u8) bool {
        const r: *const Renderer = @ptrCast(@alignCast(ctx));
        return r.drawKnown(canvas, run, words);
    }

    /// `drawRun` from the glyphs the cache already has, changing nothing, so that several threads
    /// may do it at once. False, with part of the run drawn, when one is missing.
    pub fn drawKnown(r: *const Renderer, canvas: *draw.Canvas, run: *const draw.list.Text, words: []const u8) bool {
        return paint(r.fonts, @as(*const cache_mod.GlyphCache, r.cache), canvas, run, words) != null;
    }

    /// Draws one line of text straight onto `canvas`, within its clip, without a draw list: for an
    /// app that paints imperatively (lull's window, ryos's panel) rather than replaying a scene.
    /// Placed and cut exactly as `addText` places and cuts it (its line box's top-left at (`x`,
    /// `top`), "…" when `max_width` is too small). Returns the width drawn.
    pub fn drawText(r: *Renderer, canvas: *draw.Canvas, style: face_mod.Style, x: f32, top: f32, color: draw.Color, words: []const u8, max_width: ?f32) f32 {
        const face = r.fonts.get(style.face);
        var run: draw.list.Text = .{
            .bounds = .{},
            .x = x,
            .baseline = top + face.ascent(style.size),
            .face = style.face,
            .size = style.size,
            .spacing = style.spacing,
            .tabular = style.tabular,
            .direction = style.direction,
            .color = color,
        };
        // One pass over the line when it isn't cut: the pen that draws it measures it too.
        const most = max_width orelse return r.runWidth(canvas, &run, words);
        const shown = layout.fit(r.fonts, style, words, most);
        if (!shown.cut) {
            _ = r.runWidth(canvas, &run, shown.text);
            return shown.width;
        }
        // Too narrow for even "…": nothing to draw.
        if (!shown.dots) return 0;
        const width = shown.total;
        // `addText` keeps text and "…" as one run, kerned across the join; so does this, for any
        // line that fits the buffer (every line that fits a window does).
        var joined: [1024]u8 = undefined;
        if (shown.text.len + layout.ellipsis.len <= joined.len) {
            @memcpy(joined[0..shown.text.len], shown.text);
            @memcpy(joined[shown.text.len..][0..layout.ellipsis.len], layout.ellipsis);
            r.drawRun(canvas, &run, joined[0 .. shown.text.len + layout.ellipsis.len]);
        } else {
            r.drawRun(canvas, &run, shown.text);
            run.x = x + width - layout.measure(r.fonts, style, layout.ellipsis);
            r.drawRun(canvas, &run, layout.ellipsis);
        }
        return width;
    }

    /// Draws one run onto `canvas`, within its clip.
    pub fn drawRun(r: *Renderer, canvas: *draw.Canvas, run: *const draw.list.Text, words: []const u8) void {
        _ = r.runWidth(canvas, run, words);
    }

    /// `drawRun`, returning how far the pen moved: what `layout.measure` gives for `words`.
    fn runWidth(r: *Renderer, canvas: *draw.Canvas, run: *const draw.list.Text, words: []const u8) f32 {
        return paint(r.fonts, r.cache, canvas, run, words).?;
    }

    /// Draws a run and returns how far the pen moved. From a `*const GlyphCache` it only looks
    /// glyphs up, and gives null at the first one that isn't there.
    fn paint(fonts: *const fonts_mod.Fonts, cache: anytype, canvas: *draw.Canvas, run: *const draw.list.Text, words: []const u8) ?f32 {
        // Apart, so that a line that runs from the left doesn't pay for the others.
        const turned = run.direction == .rtl or bidi.any(words);
        return if (turned) paintLine(line_mod.Line, fonts, cache, canvas, run, words) else paintLine(pen_mod.Pen, fonts, cache, canvas, run, words);
    }

    fn paintLine(comptime Walk: type, fonts: *const fonts_mod.Fonts, cache: anytype, canvas: *draw.Canvas, run: *const draw.list.Text, words: []const u8) ?f32 {
        const timer = meter.start();
        defer meter.finish(.text_paint, timer);
        const style: face_mod.Style = .{ .face = run.face, .size = run.size, .spacing = run.spacing, .tabular = run.tabular, .direction = run.direction };
        const ink: draw.canvas.Ink = .init(run.color.premultiplied(), canvas.tone);
        if (ink.color.a == 0) return layout.measure(fonts, style, words);
        const s = canvas.scale.factor();
        const px_size = run.size * s;
        // The baseline on a whole device pixel: text stays sharp at 1.25× and 1.5×.
        // Moving, it is where it is: on the row above, and by `part` / 256 on the one below.
        const exact: f32 = @floatCast(canvas.scale.device(run.baseline));
        const baseline: i32 = draw.geom.toInt(if (run.moving) @floor(exact) else canvas.scale.snap(run.baseline));
        const part: u8 = if (run.moving) @trunc(std.math.clamp((exact - @floor(exact)) * 256, 0, 255)) else 0;
        const face = fonts.get(run.face);
        const sized: cache_mod.GlyphCache.Sized = .of(run.face, face, px_size);
        const turned = Walk == line_mod.Line;
        var walk: Walk = if (turned) undefined else .init(fonts, style, words);
        if (turned) walk.start(fonts, style, words);
        const pen = if (turned) &walk.pen else &walk;
        while (true) {
            // Never by its address: then the compiler keeps the step in registers. In memory it was written in
            // pieces and read back whole, which a processor waits for (7 % of drawing text, measured 2027-01-01).
            const p = if (turned) walk.next() orelse break else (walk.move() orelse break).placed;
            if (p.emoji) {
                if (!paintEmoji(pen.emoji.?.open().?, cache, face, canvas, run, p.glyph, p.x, baseline, part)) return null;
                continue;
            }
            if (p.other != 0) {
                if (!paintOther(pen.faceOf(p.other), pen.idOf(p.other), cache, canvas, run, p.glyph, .{ p.x, p.y }, baseline, part, &ink)) return null;
                continue;
            }
            // Where it goes, in quarters of a pixel: a whole pixel, and which of its quarters.
            const at = draw.geom.quarters((run.x + p.x) * s);
            const whole = at >> 2;
            const quarter: u2 = @truncate(@as(u32, @bitCast(at)));
            const g = if (@TypeOf(cache) == *const cache_mod.GlyphCache)
                cache.findIn(&sized, p.glyph, quarter) orelse return null
            else
                cache.getIn(&sized, p.glyph, quarter) orelse continue;
            if (g.w == 0) continue;
            if (part != 0) {
                const held = g; // its own, so that `g` has no address either
                drawBetween(canvas, whole + g.left, baseline + g.top, &held, part, &ink);
                continue;
            }
            canvas.letter(whole + g.left, baseline + g.top, g.w, g.h, g.coverage, g.w, &ink);
        }
        return pen.x;
    }

    /// Draws `glyph` of `face`, which is another font or that of a joined word, at `place` of a run: along it, and up.
    /// Up is in whole pixels, as the glyphs kept are at one height. As `paintEmoji` in all else.
    noinline fn paintOther(face: *const face_mod.Face, id: face_mod.FaceId, cache: anytype, canvas: *draw.Canvas, run: *const draw.list.Text, glyph: u16, place: [2]f32, line: i32, part: u8, ink: *const draw.canvas.Ink) bool {
        const s = canvas.scale.factor();
        const sized: cache_mod.GlyphCache.Sized = .of(id, face, run.size * s);
        const baseline = line -| draw.geom.toInt(@round(place[1] * s));
        const at = draw.geom.quarters((run.x + place[0]) * s);
        const quarter: u2 = @truncate(@as(u32, @bitCast(at)));
        const g = if (@TypeOf(cache) == *const cache_mod.GlyphCache)
            cache.findIn(&sized, glyph, quarter) orelse return false
        else
            cache.getIn(&sized, glyph, quarter) orelse return true;
        if (g.w == 0) return true;
        const left = (at >> 2) + g.left;
        if (part != 0) drawBetween(canvas, left, baseline + g.top, &g, part, ink) else canvas.letter(left, baseline + g.top, g.w, g.h, g.coverage, g.w, ink);
        return true;
    }

    /// Draws the emoji `glyph` at `x` of a run. False when the cache is one that is only looked at and hasn't got
    /// it. Apart from `paint`, so that letters don't pay for it.
    noinline fn paintEmoji(font: *const emoji_mod.EmojiFont, cache: anytype, face: *const face_mod.Face, canvas: *draw.Canvas, run: *const draw.list.Text, glyph: u16, x: f32, baseline: i32, part: u8) bool {
        const s = canvas.scale.factor();
        const place = font.place(face, run.size, glyph);
        const picture = if (@TypeOf(cache) == *const cache_mod.GlyphCache)
            cache.pictures.find(font, place.size * s, glyph, run.color) orelse return false
        else
            // One that can't be painted is left out.
            cache.picture(font, place.size * s, glyph, run.color) orelse return true;
        // On whole pixels both ways, so it is the same picture everywhere.
        const left = draw.geom.toInt(canvas.scale.snap(run.x + x + place.left));
        const down = draw.geom.toInt(@round(place.down * s));
        drawPicture(canvas, left + picture.left, baseline + down + picture.top, &picture, part, run.color.premultiplied().a);
        return true;
    }
};

/// Draws a glyph `part` / 256 of a pixel lower than `y`: each row takes that much from the row
/// above it. A few rows at a time, so it needs no memory of its own.
fn drawBetween(canvas: *draw.Canvas, x: i32, y: i32, g: *const cache_mod.Glyph, part: u8, ink: *const draw.canvas.Ink) void {
    @setRuntimeSafety(false); // or `buf` is filled for every letter
    var buf: [4096]u8 = undefined;
    drawBetweenIn(&buf, canvas, x, y, g, part, ink);
}

/// A row above or below a glyph.
const none: [2048]u8 = @splat(0);

fn drawBetweenIn(buf: *[4096]u8, canvas: *draw.Canvas, x: i32, y: i32, g: *const cache_mod.Glyph, part: u8, ink: *const draw.canvas.Ink) void {
    const V = @Vector(16, u16);
    const w: usize = g.w;
    // Wider than any letter on a screen.
    if (w > none.len) return canvas.letter(x, y, g.w, g.h, g.coverage, g.w, ink);
    const up: u16 = part;
    const stay: u16 = 256 - up;
    const rows = buf.len / w;
    var top: usize = 0;
    while (top < g.h + 1) : (top += rows) {
        const n = @min(rows, g.h + 1 - top);
        for (top..top + n, 0..) |row, i| {
            const here = if (row < g.h) g.coverage[row * w ..][0..w] else none[0..w];
            const above = if (row > 0) g.coverage[(row - 1) * w ..][0..w] else none[0..w];
            const out = buf[i * w ..][0..w];
            var k: usize = 0;
            while (k + 16 <= w) : (k += 16) {
                const a: V = @as(@Vector(16, u8), here[k..][0..16].*);
                const b: V = @as(@Vector(16, u8), above[k..][0..16].*);
                out[k..][0..16].* = @as(@Vector(16, u8), @truncate((a *% @as(V, @splat(stay)) +% b *% @as(V, @splat(up)) +% @as(V, @splat(128))) >> @splat(8)));
            }
            while (k < w) : (k += 1) out[k] = @intCast((here[k] * stay + above[k] * up + 128) >> 8);
        }
        canvas.letter(x, y + @as(i32, @intCast(top)), g.w, @intCast(n), buf[0 .. n * w], w, ink);
    }
}

/// Draws an emoji at `alpha` / 255, and `part` / 256 of a pixel lower than `y` as `drawBetween` does.
fn drawPicture(canvas: *draw.Canvas, x: i32, y: i32, p: *const Picture, part: u8, alpha: u8) void {
    const dest: draw.DeviceRect = .sized(x, y, @intCast(p.w), @intCast(p.h + @intFromBool(part != 0)));
    const area = canvas.bounds(dest);
    if (area.isEmpty()) return;
    const n: usize = area.width();
    const from: usize = @intCast(area.x0 - x);
    var row: usize = @intCast(area.y0 - y);
    for (@intCast(area.y0)..@as(usize, @intCast(area.y1))) |py| {
        const dst = canvas.pixels[py * canvas.stride + @as(usize, @intCast(area.x0)) ..][0..n];
        const here: ?[]const u32 = if (row < p.h) p.pixels[row * p.w + from ..][0..n] else null;
        const above: ?[]const u32 = if (part != 0 and row > 0) p.pixels[(row - 1) * p.w + from ..][0..n] else null;
        row += 1;
        if (part == 0 and alpha == 255) {
            draw.canvas.overRow(canvas.format, dst, here.?);
            continue;
        }
        for (dst, 0..) |*d, i| {
            var px = if (here) |r| r[i] else 0;
            if (part != 0) px = between(px, if (above) |r| r[i] else 0, part);
            if (px != 0) d.* = draw.canvas.over(canvas.format, d.*, draw.Premul.fromPixel(px).scale(alpha));
        }
    }
}

/// `up` / 256 of the pixel above and the rest of the one here, in each channel.
fn between(here: u32, above: u32, up: u8) u32 {
    const V = @Vector(4, u16);
    const a: V = @as(@Vector(4, u8), @bitCast(here));
    const b: V = @as(@Vector(4, u8), @bitCast(above));
    const k: u16 = up;
    return @bitCast(@as(@Vector(4, u8), @truncate((a *% @as(V, @splat(256 - k)) +% b *% @as(V, @splat(k)) +% @as(V, @splat(128))) >> @splat(8))));
}

test "a glyph drawn between two rows keeps its ink, and its middle is where it should be" {
    const testing = std.testing;
    var fonts: fonts_mod.Fonts = .{};
    _ = try fonts.add(@embedFile("inter_medium"));
    var cache: cache_mod.GlyphCache = try .init(testing.allocator, .{});
    defer cache.deinit();
    var r: Renderer = .{ .fonts = &fonts, .cache = &cache };
    const side = 120;
    var px: [side * side]u32 = undefined;
    // A letter of a few rows, and one drawn in more than one go.
    for ([_]f32{ 14, 90 }) |size| {
        var first: ?[2]f64 = null;
        for ([_]f32{ 0, 0.25, 0.5, 0.9 }) |part| {
            @memset(&px, 0);
            var c: draw.Canvas = .init(&px, side, side, .argb8888, .one);
            const run: draw.list.Text = .{ .bounds = .{}, .x = 10, .baseline = 90 + part, .face = 0, .size = size, .color = .white, .moving = true };
            r.drawRun(&c, &run, "g");
            var ink: f64 = 0;
            var middle: f64 = 0;
            for (px, 0..) |v, i| {
                ink += @floatFromInt(v >> 24);
                middle += @as(f64, @floatFromInt(v >> 24)) * @as(f64, @floatFromInt(i / side));
            }
            middle /= ink;
            const from = first orelse {
                first = .{ ink, middle };
                continue;
            };
            try testing.expectApproxEqRel(from[0], ink, 0.01);
            try testing.expectApproxEqAbs(from[1] + part, middle, 0.02);
        }
    }
}

test "addMeasured adds exactly what addText adds: whole, cut, too narrow, and at a varied weight" {
    const testing = std.testing;
    var fonts: fonts_mod.Fonts = .{};
    _ = try fonts.add(@embedFile("inter_medium"));
    const varied = try fonts.addVariable(@embedFile("inter_variable"), &.{.wght(400)});
    var a: draw.List = .init(testing.allocator);
    defer a.deinit();
    var b: draw.List = .init(testing.allocator);
    defer b.deinit();
    const lines = [_][]const u8{ "", "i", "Notification settings", "AVATAR To 12:07 “Wävy” Tế", "Ha\u{323} Long Bay", "❤\u{fe0f} Rain", "bad \xff\xc3 bytes" };
    var cuts: usize = 0;
    var nothings: usize = 0;
    for ([_]f32{ 400, 800, 437 }) |weight| {
        // The same face id, other widths: nothing may be kept from the last weight.
        try fonts.vary(varied, &.{.wght(weight)});
        for ([_]face_mod.Style{
            .{ .size = 14 },
            .{ .face = varied, .size = 15 },
            .{ .face = varied, .size = 13.3, .spacing = 0.4, .tabular = true },
            .{ .size = 14, .spacing = -0.7 },
            .{ .size = 14, .spacing = std.math.nan(f32) },
        }) |style| for (lines) |words| {
            const full = layout.measure(&fonts, style, words);
            for ([_]?f32{
                null,                                             full,              std.math.nextAfter(f32, full, 0),
                std.math.nextAfter(f32, full, std.math.inf(f32)), full * 0.9,        full * 0.4,
                3,                                                0,                 -5,
                std.math.inf(f32),                                std.math.nan(f32),
            }) |most| {
                a.reset();
                b.reset();
                const want = try addText(&a, &fonts, style, 4.3, 5.6, .white, words, most);
                const got = try addMeasured(&b, &fonts, style, 4.3, 5.6, .white, words, full, most);
                try testing.expectEqual(@as(u32, @bitCast(want)), @as(u32, @bitCast(got)));
                try testing.expectEqual(a.commands.items.len, b.commands.items.len);
                if (a.commands.items.len == 0) {
                    nothings += 1;
                    continue;
                }
                const run = &a.commands.items[0].text;
                const other = &b.commands.items[0].text;
                inline for (@typeInfo(draw.list.Text).@"struct".field_names) |name|
                    try testing.expect(std.mem.eql(u8, std.mem.asBytes(&@field(run, name)), std.mem.asBytes(&@field(other, name))));
                try testing.expectEqualStrings(a.textOf(run), b.textOf(other));
                if (a.textOf(run).len != words.len or !std.mem.eql(u8, a.textOf(run), words)) cuts += 1;
            }
        };
    }
    // All three answers came up.
    try testing.expect(cuts > 50 and nothings > 50);
}

test "numbers that make no sense never stop a text: size, place, width, spacing, scale" {
    const testing = std.testing;
    var fonts: fonts_mod.Fonts = .{};
    _ = try fonts.add(@embedFile("inter_medium"));
    var cache: cache_mod.GlyphCache = try .init(testing.allocator, .{});
    defer cache.deinit();
    var r: Renderer = .{ .fonts = &fonts, .cache = &cache };
    var l: draw.List = .init(testing.allocator);
    defer l.deinit();
    var px: [160 * 60]u32 = undefined;
    const odd = [_]f32{ std.math.nan(f32), std.math.inf(f32), -std.math.inf(f32), 0, -1, 1e-30, 0.01, 3000, 3e9, -3e9, 1e30, -1e30, 2147483648 };
    var prng: std.Random.DefaultPrng = .init(testing.random_seed);
    const rnd = prng.random();
    const Pick = struct {
        fn one(q: std.Random, usual: f32) f32 {
            return if (q.uintLessThan(u8, 4) == 0) odd[q.uintLessThan(usize, odd.len)] else usual * q.float(f32);
        }
    };
    const words = "Sæt 12:07 \u{2764} a\u{301}b";
    for (0..600) |_| {
        const style: face_mod.Style = .{ .size = Pick.one(rnd, 30), .spacing = Pick.one(rnd, 1), .tabular = rnd.boolean() };
        const most: ?f32 = if (rnd.boolean()) Pick.one(rnd, 100) else null;
        const x = Pick.one(rnd, 40);
        const y = Pick.one(rnd, 30);
        const scale: draw.Scale = .{ .per120 = ([_]u32{ 120, 150, 360 })[rnd.uintLessThan(usize, 3)] };
        var c: draw.Canvas = .init(&px, 160, 60, .argb8888, scale);
        _ = r.drawText(&c, style, x, y, .white, words, most);
        l.reset();
        _ = try addText(&l, &fonts, style, x, y, .white, words, most);
        for (l.commands.items) |*cmd| cmd.text.moving = rnd.boolean();
        draw.replayAll(&c, &l, .{ .text = r.textRenderer() });
        _ = layout.measure(&fonts, style, words);
        _ = layout.ink(&fonts, style, words);
        _ = layout.fit(&fonts, style, words, most orelse 10);
        var lines: [8][]const u8 = undefined;
        _ = layout.wrap(&fonts, style, words, most orelse 10, &lines);
    }
}

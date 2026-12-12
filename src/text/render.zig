//! Drawing text: putting a run into a draw list, and drawing runs onto the CPU canvas.
//!
//! `addText` lays out a line (cut with "…" when it doesn't fit), works out where its ink can reach,
//! and adds a text command to a `draw.List`. `Renderer` draws those commands during a replay: it
//! snaps the baseline to a whole device pixel, places each glyph at a quarter-pixel position, and
//! copies its coverage from the glyph cache.

const std = @import("std");
const draw = @import("draw");
const layout = @import("layout.zig");
const cache_mod = @import("cache.zig");

/// Adds one line of text whose line box's top-left is (`x`, `top`), in logical pixels. With
/// `max_width`, text that doesn't fit is cut and ends in "…". Returns the width drawn.
pub fn addText(l: *draw.List, fonts: *const layout.Fonts, style: layout.Style, x: f32, top: f32, color: draw.Color, words: []const u8, max_width: ?f32) error{OutOfMemory}!f32 {
    const shown: layout.Fit = if (max_width) |most| layout.fit(fonts, style, words, most) else uncut(fonts, style, words);
    const face = fonts.get(style.face);
    const width = shown.total;
    // Too narrow for even "…": nothing to draw.
    if (shown.cut and !shown.dots) return 0;
    const run: draw.list.Text = .{
        .bounds = inkBounds(face, style, x, top, width),
        .x = x,
        .baseline = top + face.ascent(style.size),
        .face = style.face,
        .variation = face.variationKey(),
        .size = style.size,
        .spacing = style.spacing,
        .tabular = style.tabular,
        .color = color,
    };
    if (shown.dots) {
        try l.textParts(run, &.{ shown.text, layout.ellipsis });
    } else try l.text(run, shown.text);
    return width;
}

fn uncut(fonts: *const layout.Fonts, style: layout.Style, words: []const u8) layout.Fit {
    const width = layout.measure(fonts, style, words);
    return .{ .text = words, .cut = false, .dots = false, .width = width, .total = width };
}

/// Where a line's ink can reach: its line box, with room for overhangs (italic tails, accents above
/// the ascender) of a quarter em each side. Drawing is cut to this, so it must be generous.
pub fn inkBounds(face: *const layout.Face, style: layout.Style, x: f32, top: f32, width: f32) draw.Rect {
    const pad = style.size * 0.25;
    return .{ .x = x - pad, .y = top - pad, .w = @max(width, 0) + 2 * pad, .h = face.lineHeight(style.size) + 2 * pad };
}

/// Draws text runs from fonts and a glyph cache. One per thread that draws.
pub const Renderer = struct {
    fonts: *const layout.Fonts,
    cache: *cache_mod.GlyphCache,

    /// This renderer as what `draw.replay` takes.
    pub fn textRenderer(r: *Renderer) draw.TextRenderer {
        return .{ .ctx = r, .drawRun = drawRunOpaque };
    }

    fn drawRunOpaque(ctx: *anyopaque, canvas: *draw.Canvas, run: *const draw.list.Text, words: []const u8) void {
        const r: *Renderer = @ptrCast(@alignCast(ctx));
        r.drawRun(canvas, run, words);
    }

    /// Draws one line of text straight onto `canvas`, within its clip, without a draw list: for an
    /// app that paints imperatively (lull's window, ryos's panel) rather than replaying a scene.
    /// Placed and cut exactly as `addText` places and cuts it (its line box's top-left at (`x`,
    /// `top`), "…" when `max_width` is too small). Returns the width drawn.
    pub fn drawText(r: *Renderer, canvas: *draw.Canvas, style: layout.Style, x: f32, top: f32, color: draw.Color, words: []const u8, max_width: ?f32) f32 {
        const face = r.fonts.get(style.face);
        var run: draw.list.Text = .{
            .bounds = .{},
            .x = x,
            .baseline = top + face.ascent(style.size),
            .face = style.face,
            .size = style.size,
            .spacing = style.spacing,
            .tabular = style.tabular,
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
        const style: layout.Style = .{ .face = run.face, .size = run.size, .spacing = run.spacing, .tabular = run.tabular };
        const color = run.color.premultiplied();
        if (color.a == 0) return layout.measure(r.fonts, style, words);
        const s = canvas.scale.factor();
        const px_size = run.size * s;
        // The baseline on a whole device pixel: text stays sharp at 1.25× and 1.5×.
        const baseline: i32 = draw.geom.toInt(@round(run.baseline * s));
        const face = r.fonts.get(run.face);
        var pen: layout.Pen = .init(r.fonts, style, words);
        while (pen.next()) |p| {
            const at = (run.x + p.x) * s;
            const whole = @floor(at);
            const quarter: u2 = @intFromFloat(std.math.clamp(@floor((at - whole) * 4), 0, 3));
            const g = r.cache.get(run.face, face, px_size, p.glyph, quarter) orelse continue;
            if (g.w == 0) continue;
            canvas.mask(draw.geom.toInt(whole) + g.left, baseline + g.top, g.w, g.h, g.coverage, g.w, color);
        }
        return pen.x;
    }
};

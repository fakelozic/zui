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
    var shown: layout.Fit = .{ .text = words, .cut = false };
    if (max_width) |most| shown = layout.fit(fonts, style, words, most);
    const face = fonts.get(style.face);
    var width = layout.measure(fonts, style, shown.text);
    if (shown.cut) width += layout.measure(fonts, style, layout.ellipsis);
    const run: draw.list.Text = .{
        .bounds = inkBounds(face, style, x, top, width),
        .x = x,
        .baseline = top + face.ascent(style.size),
        .face = style.face,
        .size = style.size,
        .spacing = style.spacing,
        .tabular = style.tabular,
        .color = color,
    };
    if (shown.cut) {
        try l.textParts(run, &.{ shown.text, layout.ellipsis });
    } else try l.text(run, shown.text);
    return width;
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

    /// Draws one run onto `canvas`, within its clip.
    pub fn drawRun(r: *Renderer, canvas: *draw.Canvas, run: *const draw.list.Text, words: []const u8) void {
        const style: layout.Style = .{ .face = run.face, .size = run.size, .spacing = run.spacing, .tabular = run.tabular };
        const color = run.color.premultiplied();
        if (color.a == 0) return;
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
    }
};

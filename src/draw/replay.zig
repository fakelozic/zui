//! Replays a draw list onto the CPU canvas, only inside the dirty rectangles.
//!
//! Each dirty rectangle starts with the background, usually transparent on ARGB. An opaque first
//! gradient covering the rectangle can replace that clear. Commands draw clipped to it. Since every pixel
//! depends only on the commands that touch it, this gives the same pixels as drawing the whole frame,
//! and drawing the same rectangle twice gives the same pixels as once (no alpha build-up).

const std = @import("std");
const color_mod = @import("color.zig");
const geom = @import("geom.zig");
const canvas_mod = @import("canvas.zig");
const list_mod = @import("list.zig");

const Color = color_mod.Color;
const DeviceRect = geom.DeviceRect;
const Canvas = canvas_mod.Canvas;
const List = list_mod.List;

/// Draws text runs. `zui.draw` doesn't know fonts; `zui.text` provides this (its `Renderer`). The
/// run is drawn onto `canvas`, whose clip is already set.
pub const TextRenderer = struct {
    ctx: *anyopaque,
    drawRun: *const fn (ctx: *anyopaque, canvas: *Canvas, run: *const list_mod.Text, words: []const u8) void,
};

/// How a replay starts each dirty rectangle, and who draws text.
pub const Options = struct {
    /// What each dirty rectangle is cleared to first: the window colour on XRGB (made opaque),
    /// usually transparent on ARGB.
    background: Color = .transparent,
    /// Text runs are skipped without one.
    text: ?TextRenderer = null,
};

/// A first, opaque rectangular gradient replaces the background. Its paint
/// covers the entire dirty rectangle, so the initial clear would be wasted.
fn covers(cmd: *const list_mod.Command, area: DeviceRect, scale: geom.Scale) bool {
    switch (cmd.*) {
        .gradient => |g| {
            if (g.radius != 0 or g.stop_count == 0 or !std.math.isFinite(g.angle * std.math.pi)) return false;
            for (g.stops[0..@min(g.stop_count, g.stops.len)]) |s| {
                if (s.color.a != 1 or !(s.at >= 0 and s.at <= 1)) return false;
            }
            const r = g.rect.snap(scale);
            // Half-pixel centres must still be exact in f32.
            return r.holds(area) and r.x0 >= -1048576 and r.y0 >= -1048576 and r.x1 <= 1048576 and r.y1 <= 1048576;
        },
        else => return false,
    }
}

/// Redraws `dirty` (device rectangles) from `l`. The canvas's own clip still applies and is left as
/// it was.
pub fn replay(c: *Canvas, l: *const List, dirty: []const DeviceRect, opts: Options) void {
    const saved = c.clip;
    defer c.clip = saved;
    for (dirty) |raw| {
        const area = raw.meet(saved).meet(c.whole());
        if (area.isEmpty()) continue;
        c.clip = area;
        if (l.commands.items.len == 0 or !covers(&l.commands.items[0], area, c.scale)) c.clear(area, opts.background);
        var clips: list_mod.ClipStack = .init(c.whole());
        for (l.commands.items) |*cmd| {
            switch (cmd.*) {
                .clip_push, .clip_pop => {
                    clips.apply(cmd, c.scale);
                    continue;
                },
                .blur_region => continue,
                else => {},
            }
            const reach = list_mod.paintBounds(cmd, c.scale).meet(clips.top).meet(area);
            if (reach.isEmpty()) continue;
            c.clip = reach;
            draw(c, l, cmd, opts);
        }
        c.clip = area;
    }
}

/// Redraws the whole buffer from `l`.
pub fn replayAll(c: *Canvas, l: *const List, opts: Options) void {
    const all = [_]DeviceRect{c.whole()};
    replay(c, l, &all, opts);
}

fn draw(c: *Canvas, l: *const List, cmd: *const list_mod.Command, opts: Options) void {
    switch (cmd.*) {
        .box => |b| {
            if (b.shadow) |s| c.shadow(b.rect, b.style.radius, b.style.exponent, s);
            c.box(b.rect, b.style);
        },
        .gradient => |g| c.gradient(g),
        .text => |*t| if (opts.text) |r| r.drawRun(r.ctx, c, t, l.textOf(t)),
        .image => |i| c.image(i.rect, i.radius, i.exponent, i.image, i.opacity),
        .path => |*p| {
            const pts = l.pointsOf(p);
            const ends = l.endsOf(p);
            if (!p.style.fill.isClear()) c.path(p.rect, p.view, pts, ends, p.style.fill);
            if (!p.style.stroke.isClear()) c.stroke(p.rect, p.view, pts, ends, p.style.closed, p.style.stroke_width, p.style.stroke);
        },
        .clip_push, .clip_pop, .blur_region => {},
    }
}

/// The blur region's rectangles (in logical surface coordinates, for `ext-background-effect`) from
/// every `blur_region` command in `l`. Returns the part of `out` used.
pub fn blurRegion(l: *const List, out: []DeviceRect) []DeviceRect {
    var n: usize = 0;
    for (l.commands.items) |cmd| switch (cmd) {
        .blur_region => |b| n += canvas_mod.shapeRegion(b.rect, b.radius, b.exponent, out[n..]).len,
        else => {},
    };
    return out[0..n];
}

test "an opaque background replaces the clear only when it covers the whole dirty rectangle" {
    const testing = std.testing;
    var l = List.init(testing.allocator);
    defer l.deinit();
    var g: canvas_mod.Gradient = .{ .rect = .{ .w = 192, .h = 56 }, .angle = 134, .stop_count = 2 };
    g.stops[0] = .{ .at = 0, .color = .hex(0x182739) };
    g.stops[1] = .{ .at = 1, .color = .hex(0x142833) };
    var a: [192 * 56]u32 = undefined;
    var b: [192 * 56]u32 = undefined;
    for ([_]canvas_mod.Format{ .argb8888, .xrgb8888 }) |format| {
        var fast = Canvas.init(&a, 192, 56, format, .one);
        var plain = Canvas.init(&b, 192, 56, format, .one);
        for (0..6) |i| {
            var grad = g;
            switch (i) {
                1 => grad.radius = 12,
                2 => grad.stops[1].color.a = 0.7,
                3 => grad.rect.w = 180,
                4 => grad.stop_count = 0,
                5 => {
                    // A high-contrast gradient takes the vector and scalar paths.
                    grad.stops[0].at = 0.1;
                    grad.stops[1] = .{ .at = 0.9, .color = .white };
                },
                else => {},
            }
            l.reset();
            try l.gradient(grad);
            try testing.expectEqual(i == 0 or i == 5, covers(&l.commands.items[0], fast.whole(), fast.scale));
            @memset(&a, 0xee997733);
            const bg = Color.hexAlpha(0x214379, 0.5);
            plain.clear(plain.whole(), bg);
            plain.gradient(grad);
            replayAll(&fast, &l, .{ .background = bg });
            try testing.expectEqualSlices(u32, &b, &a);
        }
    }
}

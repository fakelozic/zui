//! `Ui.image`: a picture the app has, pixel on pixel unless it says another size.

const draw = @import("draw");
const Ui = @import("ui.zig").Ui;
const types = @import("types.zig");
const flex_mod = @import("flex.zig");

const Image = types.Image;

/// See `Ui.image`.
pub fn image(ui: *Ui, pixels: draw.canvas.Image, style: Image) void {
    const f = ui.info.scale.factor();
    const natural = [2]f32{ @as(f32, @floatFromInt(pixels.width)) / f, @as(f32, @floatFromInt(pixels.height)) / f };
    const p: flex_mod.Picture = .{ .pixels = pixels, .style = style };
    if (ui.flexible()) {
        return flex_mod.record(ui, .{ .w = style.w, .h = style.h, .content = .{ .w = natural[0], .h = natural[1] } }, .{ .image = p });
    }
    const key = ui.placeKey();
    paintImage(ui, ui.place(types.immediateSize(style.w, natural[0], ui.available()), types.immediateSize(style.h, natural[1], null)), key, &p);
}

/// See `Ui.onPixels`.
pub fn onPixels(ui: *const Ui, picture: draw.canvas.Image, x: f32, y: f32) draw.Rect {
    const s = ui.info.scale;
    const f = s.factor();
    return .{ .x = s.snap(x) / f, .y = s.snap(y) / f, .w = @as(f32, @floatFromInt(picture.width)) / f, .h = @as(f32, @floatFromInt(picture.height)) / f };
}

/// Draws it in `rect`: pixel on pixel where it is as big as that.
pub fn paintImage(ui: *Ui, rect: draw.Rect, key: u64, p: *const flex_mod.Picture) void {
    if (p.pixels.width == 0 or p.pixels.height == 0 or !(p.style.opacity > 0)) return;
    const s = ui.info.scale;
    const f = s.factor();
    var at = rect;
    if (@abs(rect.w * f - @as(f32, @floatFromInt(p.pixels.width))) < 0.51 and @abs(rect.h * f - @as(f32, @floatFromInt(p.pixels.height))) < 0.51) at = ui.onPixels(p.pixels, rect.x, rect.y);
    ui.list.element(key) catch return ui.fail(error.OutOfMemory);
    var pixels = p.pixels;
    if (p.style.ink) |ink| pixels.ink = ink;
    ui.list.image(.{ .rect = at, .radius = p.style.radius, .image = pixels, .opacity = p.style.opacity }) catch ui.fail(error.OutOfMemory);
}

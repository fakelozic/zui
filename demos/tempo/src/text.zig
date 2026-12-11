//! Text: TrueType fonts read and rasterised in Zig (zui's `font.zig` and font-rs's coverage
//! rasteriser), each style baked once at startup into one R8 atlas, with a kerning table per face.
//! Drawing a string afterwards is lookups and glyph instances: no allocation, no rasterising.
//!
//! Fonts (subset to Latin, SIL OFL, see fonts/LICENSE-*): Inter for the interface, Inter Display
//! Light for the big numbers, Noto Serif Italic for the voice.

const std = @import("std");
const font_mod = @import("font.zig");
const Font = font_mod.Font;
const Kerning = font_mod.Kerning;
const Raster = @import("raster.zig").Raster;
const gpu = @import("gpu.zig");
const Color = @import("color.zig").Color;
const log = @import("log.zig");
const icons = @import("icons.zig");
pub const IconId = icons.Id;

pub const FaceId = enum { regular, medium, semibold, display, serif };

const font_files = [_][]const u8{
    @embedFile("fonts/Inter-Regular.ttf"),
    @embedFile("fonts/Inter-Medium.ttf"),
    @embedFile("fonts/Inter-SemiBold.ttf"),
    @embedFile("fonts/InterDisplay-Light.ttf"),
    @embedFile("fonts/NotoSerif-Italic.ttf"),
};

/// Beyond ASCII 32..126.
const extras = [_]u21{ 0xB7, 0x2013, 0x2014, 0x2026, 0x2022, 0xD7, 0x2192, 0x2019, 0x201C, 0x201D, 0xB0 };
const ascii_count = 95;
pub const glyph_count = ascii_count + extras.len;

pub const Style = enum {
    wordmark,
    headline,
    timer,
    stat,
    body,
    body_med,
    label,
    small,
    caps,
    button,
    mono,
    tiny,
};

const Spec = struct { face: FaceId, size: f32, tracking: f32 = 0, tabular: bool = false, digits_only: bool = false, subpixel: bool = false };

const specs = std.enums.EnumArray(Style, Spec).init(.{
    .wordmark = .{ .face = .serif, .size = 27 },
    .headline = .{ .face = .serif, .size = 21 },
    .timer = .{ .face = .display, .size = 78, .tabular = true, .digits_only = true, .tracking = -0.01 },
    .stat = .{ .face = .display, .size = 38, .tabular = true, .tracking = -0.005 },
    .body = .{ .face = .regular, .size = 16, .subpixel = true },
    .body_med = .{ .face = .medium, .size = 16, .subpixel = true },
    .label = .{ .face = .medium, .size = 14, .subpixel = true },
    .small = .{ .face = .regular, .size = 13.5, .subpixel = true },
    .caps = .{ .face = .semibold, .size = 11, .tracking = 0.09, .subpixel = true },
    .button = .{ .face = .semibold, .size = 17, .subpixel = true },
    .mono = .{ .face = .medium, .size = 12.5, .tabular = true, .subpixel = true },
    .tiny = .{ .face = .medium, .size = 11, .tabular = true, .subpixel = true },
});

const subpixel_phases = 4;

/// The atlas is one R8 texture this wide; its height is what the bake uses.
const atlas_w: u32 = 2048;
/// The most rows the atlas may take, if the GPU allows that many. GLES 3 promises only 2048.
const atlas_cap_h: u32 = 8192;

const Glyph = struct {
    /// Atlas box in texels (with a 1-texel clear gutter).
    uv: [4]f32 = @splat(0),
    w: f32 = 0,
    h: f32 = 0,
    /// From the pen on the baseline to the box's top-left, pixels.
    left: f32 = 0,
    top: f32 = 0,
    advance: f32 = 0,
    id: u16 = 0,
};

const Baked = struct {
    face: FaceId,
    px: f32,
    ascent: f32,
    descent: f32,
    cap: f32,
    tracking: f32,
    tabular: bool,
    subpixel: bool,
    digit_advance: f32,
    glyphs: [subpixel_phases][glyph_count]Glyph,
};

const BakedIcon = struct {
    uv: [4]f32 = @splat(0),
    w: f32 = 0,
    h: f32 = 0,
};

const Face = struct {
    font: Font,
    /// Kerning between ASCII glyphs, font units.
    kern: [ascii_count][ascii_count]i16,
    cap_units: f32,
};

pub const Text = struct {
    faces: [font_files.len]Face = undefined,
    baked: std.enums.EnumArray(Style, Baked) = undefined,
    icons_baked: [icons.count]BakedIcon = @splat(.{}),

    /// Reads the fonts, rasterises every style (with 4× horizontal subpixel phases for UI sizes)
    /// and every vector icon at `dp` pixels per dp, and uploads the single shared R8 atlas.
    pub fn init(t: *Text, gpa: std.mem.Allocator, g: *gpu.Gpu, dp: f32) !void {
        const start = @import("log.zig").now();
        // The atlas grows down to the GPU's limit: a 2048-row cap overflowed on dense screens
        // (a Galaxy S24 Ultra drew no text or icons at all).
        const max_h = @min(g.maxTextureSize(), atlas_cap_h);
        const atlas = try gpa.alloc(u8, atlas_w * max_h);
        defer gpa.free(atlas);
        const used_h = try t.bake(gpa, dp, atlas);
        g.uploadAtlas(atlas[0 .. atlas_w * used_h], atlas_w, used_h);
        log.info("text: atlas {d}x{d} for {d} styles (4x subpixel) + {d} vector icons in {d:.1} ms", .{ atlas_w, used_h, specs.values.len, icons.count, log.ms(start, log.now()) });
    }

    /// Rasterises every style and icon at `dp` into `atlas` (`atlas_w` wide, as many rows as
    /// fit) and returns the rows used. Needs no GPU, so the PC tests it.
    pub fn bake(t: *Text, gpa: std.mem.Allocator, dp: f32, atlas: []u8) !u32 {
        for (&t.faces, font_files) |*f, data| {
            f.font = try Font.init(data);
            const k = Kerning.init(data);
            for (0..ascii_count) |a| for (0..ascii_count) |b| {
                f.kern[a][b] = if (k) |kk| kk.pair(f.font.glyphIndex(@intCast(a + 32)), f.font.glyphIndex(@intCast(b + 32))) else 0;
            };
            f.cap_units = capHeight(data) orelse f.font.units_per_em * 0.7;
        }

        const atlas_max_h: u32 = @intCast(atlas.len / atlas_w);
        @memset(atlas, 0);
        const side = 640;
        const acc = try gpa.alloc(f32, (side + 2) * side);
        defer gpa.free(acc);
        const mask = try gpa.alloc(f32, side * side);
        defer gpa.free(mask);

        var pen_x: u32 = 0;
        var pen_y: u32 = 0;
        var row_h: u32 = 0;
        for (std.enums.values(Style)) |style| {
            const spec = specs.get(style);
            const face = &t.faces[@intFromEnum(spec.face)];
            const f = &face.font;
            const px = spec.size * dp;
            const per_unit = px / f.units_per_em;
            var b: Baked = .{
                .face = spec.face,
                .px = px,
                .ascent = f.ascender * per_unit,
                .descent = -f.descender * per_unit,
                .cap = face.cap_units * per_unit,
                .tracking = spec.tracking * px,
                .tabular = spec.tabular,
                .subpixel = spec.subpixel,
                .digit_advance = 0,
                .glyphs = @splat(@splat(.{})),
            };
            const phases: usize = if (spec.subpixel) subpixel_phases else 1;
            for (0..glyph_count) |i| {
                const ch = codepoint(i);
                if (spec.digits_only and !(ch >= '0' and ch <= '9') and ch != ':' and ch != ' ') continue;
                const id = f.glyphIndex(ch);
                const adv = f.advance(id) * per_unit;
                if (ch >= '0' and ch <= '9') b.digit_advance = @max(b.digit_advance, adv);
                const above: usize = @intFromFloat(@ceil(f.ascender * per_unit * 1.3) + 2);
                const below: usize = @intFromFloat(@ceil(-f.descender * per_unit * 1.3) + 2);
                const box_w: usize = @intFromFloat(@ceil(adv * 1.6 + px * 0.5) + 5);
                const box_h = above + below;
                for (0..phases) |ph| {
                    var gl: Glyph = .{ .id = id, .advance = adv };
                    if (ch != ' ' and box_w <= side and box_h <= side) {
                        const m = mask[0 .. box_w * box_h];
                        @memset(m, 0);
                        const lead = box_w / 4;
                        var r: Raster = .init(acc, box_w, box_h);
                        r.scale = per_unit;
                        r.origin_x = @as(f32, @floatFromInt(lead)) + @as(f32, @floatFromInt(ph)) * 0.25;
                        r.origin_y = @floatFromInt(above);
                        f.outline(id, &r, .identity) catch {};
                        r.finish(m);
                        var x0 = box_w;
                        var x1: usize = 0;
                        var y0 = box_h;
                        var y1: usize = 0;
                        for (0..box_h) |y| for (0..box_w) |x| if (m[y * box_w + x] >= 0.5 / 255.0) {
                            x0 = @min(x0, x);
                            x1 = @max(x1, x + 1);
                            y0 = @min(y0, y);
                            y1 = @max(y1, y + 1);
                        };
                        if (x1 > x0) {
                            const w: u32 = @intCast(x1 - x0 + 2);
                            const h: u32 = @intCast(y1 - y0 + 2);
                            if (pen_x + w > atlas_w) {
                                pen_x = 0;
                                pen_y += row_h;
                                row_h = 0;
                            }
                            if (pen_y + h > atlas_max_h) return error.AtlasFull;
                            for (0..y1 - y0) |yy| for (0..x1 - x0) |xx| {
                                const cov = @min(m[(y0 + yy) * box_w + x0 + xx], 1);
                                atlas[(pen_y + 1 + yy) * atlas_w + pen_x + 1 + xx] = @intFromFloat(@round(cov * 255));
                            };
                            const fx: f32 = @floatFromInt(pen_x);
                            const fy: f32 = @floatFromInt(pen_y);
                            gl.w = @floatFromInt(w);
                            gl.h = @floatFromInt(h);
                            gl.uv = .{ fx, fy, fx + gl.w, fy + gl.h };
                            gl.left = @as(f32, @floatFromInt(x0)) - @as(f32, @floatFromInt(lead)) - 1;
                            gl.top = @as(f32, @floatFromInt(y0)) - @as(f32, @floatFromInt(above)) - 1;
                            pen_x += w;
                            row_h = @max(row_h, h);
                        }
                    }
                    b.glyphs[ph][i] = gl;
                }
            }
            t.baked.set(style, b);
        }

        // Bake all optically centered vector icons at exact device pixels into the same R8 atlas.
        for (std.enums.values(IconId)) |icon_id| {
            const sz: usize = @intFromFloat(@round(icons.defaultDp(icon_id) * dp));
            const clamped = std.math.clamp(sz, 16, 128);
            icons.rasterize(icon_id, clamped, acc, mask);
            const w: u32 = @intCast(clamped + 2);
            const h: u32 = @intCast(clamped + 2);
            if (pen_x + w > atlas_w) {
                pen_x = 0;
                pen_y += row_h;
                row_h = 0;
            }
            if (pen_y + h > atlas_max_h) return error.AtlasFull;
            for (0..clamped) |yy| for (0..clamped) |xx| {
                const cov = @min(mask[yy * clamped + xx], 1);
                atlas[(pen_y + 1 + yy) * atlas_w + pen_x + 1 + xx] = @intFromFloat(@round(cov * 255));
            };
            const fx: f32 = @floatFromInt(pen_x);
            const fy: f32 = @floatFromInt(pen_y);
            const fw: f32 = @floatFromInt(w);
            const fh: f32 = @floatFromInt(h);
            t.icons_baked[@intFromEnum(icon_id)] = .{
                .uv = .{ fx, fy, fx + fw, fy + fh },
                .w = fw,
                .h = fh,
            };
            pen_x += w;
            row_h = @max(row_h, h);
        }

        return pen_y + row_h;
    }

    pub fn metrics(t: *const Text, style: Style) struct { ascent: f32, descent: f32, cap: f32, px: f32 } {
        const b = t.baked.getPtrConst(style);
        return .{ .ascent = b.ascent, .descent = b.descent, .cap = b.cap, .px = b.px };
    }

    fn advanceOf(b: *const Baked, gl: *const Glyph, ch: u21) f32 {
        if (b.tabular and ch >= '0' and ch <= '9') return b.digit_advance;
        return gl.advance;
    }

    fn kernOf(t: *const Text, b: *const Baked, prev: u21, ch: u21) f32 {
        if (prev < 32 or prev > 126 or ch < 32 or ch > 126) return 0;
        if (b.tabular and isDigit(prev) and isDigit(ch)) return 0;
        const face = &t.faces[@intFromEnum(b.face)];
        return @as(f32, @floatFromInt(face.kern[prev - 32][ch - 32])) * b.px / face.font.units_per_em;
    }

    /// Draws an optically centered vector icon from the shared R8 atlas at (`cx`, `cy`).
    /// Keeps `batch.text_gamma` (linear-light sRGB AA on dark themes) when the icon is bright.
    pub fn drawIcon(t: *const Text, batch: *gpu.Batch, id: IconId, cx: f32, cy: f32, k: Color) void {
        const ic = &t.icons_baked[@intFromEnum(id)];
        if (ic.w <= 0) return;
        const saved = batch.text_gamma;
        const fg = 0.2126 * k[0] + 0.7152 * k[1] + 0.0722 * k[2];
        batch.text_gamma = if (fg > 0.45) @min(saved, 0.68) else 1.45;
        batch.glyph(.{ @round(cx - ic.w * 0.5), @round(cy - ic.h * 0.5), ic.w, ic.h }, ic.uv, k);
        batch.text_gamma = saved;
    }

    /// Draws an optically centered vector icon scaled by `s` about (`cx`, `cy`).
    pub fn drawIconScaled(t: *const Text, batch: *gpu.Batch, id: IconId, cx: f32, cy: f32, s: f32, k: Color) void {
        const ic = &t.icons_baked[@intFromEnum(id)];
        if (ic.w <= 0 or s <= 0.01) return;
        const saved = batch.text_gamma;
        const fg = 0.2126 * k[0] + 0.7152 * k[1] + 0.0722 * k[2];
        batch.text_gamma = if (fg > 0.45) @min(saved, 0.68) else 1.45;
        const w = ic.w * s;
        const h = ic.h * s;
        batch.glyph(.{ cx - w * 0.5, cy - h * 0.5, w, h }, ic.uv, k);
        batch.text_gamma = saved;
    }

    /// How wide `s` is set in `style`, pixels.
    pub fn width(t: *const Text, style: Style, s: []const u8) f32 {
        const b = t.baked.getPtrConst(style);
        var w: f32 = 0;
        var prev: u21 = 0;
        var it = Utf8{ .s = s };
        var n: usize = 0;
        while (it.next()) |ch| : (n += 1) {
            const gl = &b.glyphs[0][indexOf(ch)];
            w += t.kernOf(b, prev, ch) + advanceOf(b, gl, ch);
            if (n > 0) w += b.tracking;
            prev = ch;
        }
        return w;
    }

    /// Draws `s` with its baseline at `y` starting at `x`; returns the width drawn.
    /// Uses 4× horizontal subpixel glyph phases on UI styles to eliminate letter-spacing jitter.
    pub fn draw(t: *const Text, batch: *gpu.Batch, style: Style, x: f32, y: f32, k: Color, s: []const u8) f32 {
        const b = t.baked.getPtrConst(style);
        const fg = 0.2126 * k[0] + 0.7152 * k[1] + 0.0722 * k[2];
        const saved_gamma = batch.text_gamma;
        // True linear-light sRGB edge compensation: light-on-dark lifts (0.58), dark-on-bright softens (1.45).
        batch.text_gamma = if (fg > 0.45) @min(saved_gamma, 0.58) else 1.45;
        defer batch.text_gamma = saved_gamma;
        var pen: f32 = x;
        var prev: u21 = 0;
        var it = Utf8{ .s = s };
        var n: usize = 0;
        const base = @round(y);
        while (it.next()) |ch| : (n += 1) {
            const idx = indexOf(ch);
            const g0 = &b.glyphs[0][idx];
            pen += t.kernOf(b, prev, ch);
            if (n > 0) pen += b.tracking;
            var adv = advanceOf(b, g0, ch);
            var ox: f32 = 0;
            if (b.tabular and isDigit(ch)) ox = (adv - g0.advance) / 2;
            const x_pos = pen + ox;
            const x_floor = @floor(x_pos);
            const phase: usize = if (b.subpixel) @min(@as(usize, @intFromFloat((x_pos - x_floor) * subpixel_phases)), subpixel_phases - 1) else 0;
            const gl = &b.glyphs[phase][idx];
            const gx = if (b.subpixel) x_floor else @round(x_pos);
            if (gl.w > 0) batch.glyph(.{ gx + gl.left, base + gl.top, gl.w, gl.h }, gl.uv, k);
            if (adv == 0) adv = g0.advance;
            pen += adv;
            prev = ch;
        }
        return pen - x;
    }

    /// Like `draw`, but cut with "…" to fit `most` pixels.
    pub fn drawFit(t: *const Text, batch: *gpu.Batch, style: Style, x: f32, y: f32, k: Color, s: []const u8, most: f32) f32 {
        if (t.width(style, s) <= most) return t.draw(batch, style, x, y, k, s);
        const ell = "\u{2026}";
        const room = most - t.width(style, ell);
        var end: usize = s.len;
        while (end > 0) {
            end -= 1;
            while (end > 0 and (s[end] & 0xC0) == 0x80) end -= 1;
            const cut = std.mem.trimEnd(u8, s[0..end], " ");
            if (t.width(style, cut) <= room) {
                const w = t.draw(batch, style, x, y, k, cut);
                return w + t.draw(batch, style, x + w, y, k, ell);
            }
        }
        return t.draw(batch, style, x, y, k, ell);
    }

    /// Draws `s` centred on `cx`.
    pub fn drawCentered(t: *const Text, batch: *gpu.Batch, style: Style, cx: f32, y: f32, k: Color, s: []const u8) void {
        _ = t.draw(batch, style, cx - t.width(style, s) / 2, y, k, s);
    }

    /// The baseline that centres capital letters vertically on `cy`.
    pub fn baselineFor(t: *const Text, style: Style, cy: f32) f32 {
        return cy + t.baked.getPtrConst(style).cap / 2;
    }
};

fn isDigit(ch: u21) bool {
    return ch >= '0' and ch <= '9';
}

fn codepoint(i: usize) u21 {
    return if (i < ascii_count) @intCast(i + 32) else extras[i - ascii_count];
}

fn indexOf(ch: u21) usize {
    if (ch >= 32 and ch <= 126) return ch - 32;
    for (extras, 0..) |e, i| if (e == ch) return ascii_count + i;
    return '?' - 32;
}

/// OS/2 sCapHeight (version 2 and later), font units.
fn capHeight(data: []const u8) ?f32 {
    const num = std.mem.readInt(u16, data[4..6], .big);
    for (0..num) |i| {
        const rec = 12 + i * 16;
        if (rec + 16 > data.len) return null;
        if (!std.mem.eql(u8, data[rec..][0..4], "OS/2")) continue;
        const off = std.mem.readInt(u32, data[rec + 8 ..][0..4], .big);
        if (off + 90 > data.len) return null;
        const version = std.mem.readInt(u16, data[off..][0..2], .big);
        if (version < 2) return null;
        return @floatFromInt(std.mem.readInt(i16, data[off + 88 ..][0..2], .big));
    }
    return null;
}

const Utf8 = struct {
    s: []const u8,
    i: usize = 0,

    fn next(u: *Utf8) ?u21 {
        if (u.i >= u.s.len) return null;
        const n = std.unicode.utf8ByteSequenceLength(u.s[u.i]) catch {
            u.i += 1;
            return '?';
        };
        if (u.i + n > u.s.len) {
            u.i = u.s.len;
            return '?';
        }
        const ch = std.unicode.utf8Decode(u.s[u.i .. u.i + n]) catch '?';
        u.i += n;
        return ch;
    }
};

test "the atlas fits at every screen density Android ships" {
    const gpa = std.testing.allocator;
    const atlas = try gpa.alloc(u8, atlas_w * atlas_cap_h);
    defer gpa.free(atlas);
    // ldpi to xxxhdpi, plus the user's largest display size on a QHD+ phone (640 dpi × 1.3).
    for ([_]f32{ 0.75, 1, 1.5, 2, 2.625, 2.8125, 3, 3.5, 3.75, 4, 5.2 }) |dp| {
        var t: Text = .{};
        const h = try t.bake(gpa, dp, atlas);
        std.debug.print("dp {d:.4}: atlas rows {d}\n", .{ dp, h });
        try std.testing.expect(h > 0 and h <= atlas_cap_h);
    }
}

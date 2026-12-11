//! Drawing with EGL and OpenGL ES 3.2: the whole UI is one instanced draw call. Each instance is
//! a 112-byte box that one "uber" shader turns into pixels by its kind: a rounded or continuous-
//! corner rectangle with fill, border or gradient; an analytic Gaussian shadow (Evan Wallace's
//! erf integral, no blur passes); a glyph from the R8 text atlas; a dial arc with round caps; a
//! capsule line; a rounded triangle. Quads are clipped in the vertex shader (nothing outside the
//! clip is ever shaded) and the fragment shader works from `gl_FragCoord`, the exact pixel centre.

const std = @import("std");
const c = @import("c");
const log = @import("log.zig");
const color = @import("color.zig");
const Color = color.Color;
const gu = @import("glass_upgrade.zig");

/// `fill` is the flat inside of a big `rect` (see `Batch.pushRect`): fill, gradient or glass
/// with no edge, drawn by a minimal program.
pub const Kind = enum(u8) { rect = 0, shadow = 1, glyph = 2, arc = 3, line = 4, triangle = 5, fill = 6 };

pub const flag_squircle: f32 = gu.flag_squircle;
pub const flag_fade: f32 = gu.flag_fade;
pub const flag_gradient: f32 = gu.flag_gradient;
pub const flag_glass: f32 = gu.flag_glass;
pub const flag_chrome: f32 = gu.flag_chrome;

pub const Instance = extern struct {
    /// x, y, w, h in device pixels.
    rect: [4]f32,
    /// Corner radii: top-left, top-right, bottom-right, bottom-left.
    radii: [4]f32,
    /// Premultiplied.
    fill: [4]f32,
    border: [4]f32,
    /// Border width, kind, sigma / half width / text gamma, flags.
    params: [4]f32,
    /// Glyph atlas box, arc (start, end, radius, width), line ends, triangle box.
    extra: [4]f32,
    /// x0, y0, x1, y1.
    clip: [4]f32,
};

pub const max_instances = 4096;
/// The instance buffer is a ring of this many frames' parts, each fenced: a frame writes its
/// part straight into the buffer (unsynchronised map) once the GPU is done with it.
const ring_parts = 3;

/// Experiments for measuring (`adb shell setprop debug.tempo.exp N`, then restart): 1 no
/// shadows, 2 a trivial fragment shader, 3 no background glow. 0 normally.
pub var exp: i32 = 0;
/// `debug.tempo.spin` = 1: redraw every vsync (to measure a still screen) and log the
/// biggest instances.
pub var spin = false;

pub fn readExperiment() void {
    var buf: [92]u8 = undefined;
    const n = c.__system_property_get("debug.tempo.exp", &buf);
    if (n > 0) exp = std.fmt.parseInt(i32, buf[0..@intCast(n)], 10) catch 0;
    if (exp != 0) log.warn("gpu: experiment {d}", .{exp});
    const m = c.__system_property_get("debug.tempo.spin", &buf);
    spin = m > 0 and buf[0] == '1';
    if (spin) log.warn("gpu: redrawing every vsync (debug.tempo.spin)", .{});
}

/// What is drawn this frame: filled by the app, uploaded and drawn in one call.
pub const Batch = struct {
    items: [max_instances]Instance = undefined,
    len: usize = 0,
    /// Up to two blur-snapshot split indices: the GPU blurs everything drawn before each split
    /// into `u_blur` so subsequent `flag_glass` instances sample the live frosted backdrop.
    splits: [2]usize = .{ 0, 0 },
    split_len: usize = 0,
    /// Instances before this index are drawn only into the blur source, never on screen: a
    /// soft backdrop that the screen then shows through its own blur (`backdrop`).
    low_only: usize = 0,
    /// When above 0, the screen pass starts with the analytical ambient room at this opacity.
    backdrop: f32 = 0,
    /// Analytical architectural backdrop uniforms for the Frosted theme (no blur chain needed).
    ambient: ?gu.Ambient = null,
    /// Instances before this index are covered on screen by an opaque full-screen pane (a
    /// scrim at full strength): the screen pass skips them and the backdrop, while the blurs
    /// still see them.
    hidden: usize = 0,
    clip: [4]f32 = .{ -1e6, -1e6, 1e6, 1e6 },
    /// Instances added now fade near the scroll viewport's ends.
    fade: bool = false,
    /// Multiplies every colour's alpha.
    opacity: f32 = 1,
    /// Scale about a point, then move (for press feedback and sliding sheets).
    sx: f32 = 1,
    px: f32 = 0,
    py: f32 = 0,
    dx: f32 = 0,
    dy: f32 = 0,
    /// Text gamma (coverage exponent): below 1 thickens dark text on light paper.
    text_gamma: f32 = 1,

    pub fn reset(b: *Batch) void {
        b.len = 0;
        b.split_len = 0;
        b.low_only = 0;
        b.backdrop = 0;
        b.ambient = null;
        b.hidden = 0;
        b.clip = .{ -1e6, -1e6, 1e6, 1e6 };
        b.fade = false;
        b.opacity = 1;
        b.resetTransform();
    }

    /// Pixels the screen pass shades for instances [from, to), per kind (as the vertex shader
    /// pads and clips them): where the GPU's time goes.
    pub fn shaded(b: *const Batch, from: usize, to: usize) [7]f64 {
        var out: [7]f64 = @splat(0);
        for (b.items[from..@min(to, b.len)]) |it| {
            const kind: usize = @intFromFloat(it.params[1] + 0.5);
            const pad: f32 = if (kind == 1) it.params[2] * 2.5 + 1 else if (kind == 2 or kind == 6) 0 else 1;
            const x0 = @max(it.rect[0] - pad, it.clip[0]);
            const y0 = @max(it.rect[1] - pad, it.clip[1]);
            const x1 = @min(it.rect[0] + it.rect[2] + pad, it.clip[2]);
            const y1 = @min(it.rect[1] + it.rect[3] + pad, it.clip[3]);
            if (x1 > x0 and y1 > y0) out[@min(kind, 6)] += (x1 - x0) * (y1 - y0);
        }
        return out;
    }

    /// Marks a frosted-glass backdrop boundary: everything drawn so far will be blurred into
    /// `u_blur` before any subsequent instances are drawn.
    pub fn snapshotBlur(b: *Batch) void {
        if (b.split_len >= b.splits.len) return;
        if (b.split_len > 0 and b.splits[b.split_len - 1] == b.len) return;
        b.splits[b.split_len] = b.len;
        b.split_len += 1;
    }

    /// Everything drawn so far appears only through the blur (see `low_only`).
    pub fn markLowOnly(b: *Batch) void {
        b.low_only = b.len;
    }

    pub fn resetTransform(b: *Batch) void {
        b.sx = 1;
        b.px = 0;
        b.py = 0;
        b.dx = 0;
        b.dy = 0;
    }

    pub fn scaleAbout(b: *Batch, s: f32, x: f32, y: f32) void {
        b.sx = s;
        b.px = x;
        b.py = y;
    }

    fn tx(b: *const Batch, x: f32) f32 {
        return (x - b.px) * b.sx + b.px + b.dx;
    }

    fn ty(b: *const Batch, y: f32) f32 {
        return (y - b.py) * b.sx + b.py + b.dy;
    }

    fn mapRect(b: *const Batch, r: [4]f32) [4]f32 {
        return .{ b.tx(r[0]), b.ty(r[1]), r[2] * b.sx, r[3] * b.sx };
    }

    fn col(b: *const Batch, k: Color) [4]f32 {
        return color.premul(color.alpha(k, b.opacity));
    }

    fn push(b: *Batch, inst: Instance) void {
        if (b.len == max_instances) return;
        b.items[b.len] = inst;
        b.len += 1;
    }

    /// Pushes a `rect` instance. A big one is drawn as a nine-patch: its flat cross (`fill`:
    /// every pixel fully inside the shape and off its border, so no distance maths, drawn by
    /// a minimal program) and, through the full shader, only the four corner squares and the
    /// thin strips along the straight edges. Past a corner's reach (1.53 r for continuous
    /// corners) the edge is exactly straight, so the split is exact. Cards are mostly cross.
    fn pushRect(b: *Batch, inst: Instance) void {
        const r = inst.rect;
        const hs_min = @min(r[2], r[3]) / 2;
        const rmax = @max(@max(inst.radii[0], inst.radii[1]), @max(inst.radii[2], inst.radii[3]));
        const reach = @min(rmax * 1.5287, hs_min) + 1;
        const edge = inst.params[0] + 2;
        // A hollow box (a border, no fill, no glass, no gradient): its middle shades nothing,
        // so only the edge pieces are drawn.
        const fl: u32 = @intFromFloat(inst.params[3] + 0.5);
        const hollow = inst.fill[3] < 0.5 / 255.0 and fl & 12 == 0;
        const x0 = r[0];
        const y0 = r[1];
        const x1 = r[0] + r[2];
        const y1 = r[1] + r[3];
        if (exp != 13 and @abs(r[2] - r[3]) < 1 and rmax >= hs_min - 0.5 and hs_min > 48) {
            // A disc: a flat inner disc and the ring around it, in slabs.
            const c0 = .{ x0 + r[2] / 2, y0 + r[3] / 2 };
            var fill = inst;
            fill.params[1] = @floatFromInt(@intFromEnum(Kind.fill));
            return b.slabs(inst, c0, hs_min + 2, c0, hs_min - edge, if (hollow) null else fill);
        }
        const cross_area = (r[2] - 2 * reach) * (r[3] - 2 * edge) + 2 * (reach - edge) * (r[3] - 2 * reach);
        if (exp == 13 or r[2] - 2 * reach < 16 or r[3] - 2 * reach < 0 or cross_area < 12000 or b.len + 11 > max_instances)
            return b.push(inst);
        // Columns and rows of the nine-patch: outer (shader pad), edge strip, corner reach.
        const xs = [6]f32{ x0 - 2, x0 + edge, x0 + reach, x1 - reach, x1 - edge, x1 + 2 };
        const ys = [6]f32{ y0 - 2, y0 + edge, y0 + reach, y1 - reach, y1 - edge, y1 + 2 };
        var fill = inst;
        fill.params[1] = @floatFromInt(@intFromEnum(Kind.fill));
        const fills = [3][4]f32{
            .{ xs[2], ys[1], xs[3], ys[4] },
            .{ xs[1], ys[2], xs[2], ys[3] },
            .{ xs[3], ys[2], xs[4], ys[3] },
        };
        if (!hollow) for (fills) |f| b.pushClipped(fill, f);
        const edges = [8][4]f32{
            .{ xs[0], ys[0], xs[2], ys[2] }, // corners
            .{ xs[3], ys[0], xs[5], ys[2] },
            .{ xs[0], ys[3], xs[2], ys[5] },
            .{ xs[3], ys[3], xs[5], ys[5] },
            .{ xs[2], ys[0], xs[3], ys[1] }, // top, bottom, left, right strips
            .{ xs[2], ys[4], xs[3], ys[5] },
            .{ xs[0], ys[2], xs[1], ys[3] },
            .{ xs[4], ys[2], xs[5], ys[3] },
        };
        for (edges) |e| b.pushClipped(inst, e);
    }

    /// Draws `inst` only over the ring between the circle (`co`, `ro`) and the hole (`ci`, `ri`)
    /// in device pixels, as horizontal slabs: each slab's widest chord of the outer circle less
    /// the narrowest chord of the hole. With `fill`, the hole is drawn by it (same chords, so
    /// the two tile exactly). The hole must lie inside the outer circle.
    fn slabs(b: *Batch, inst: Instance, co: [2]f32, ro: f32, ci: [2]f32, ri: f32, fill: ?Instance) void {
        const n: usize = @intFromFloat(std.math.clamp(@ceil(2 * ro / 26), 4, 48));
        if (b.len + 3 * n > max_instances) return b.push(inst);
        const top = co[1] - ro;
        const step = 2 * ro / @as(f32, @floatFromInt(n));
        // Edges first, then the fill: the same program runs on, so few draw calls.
        for (0..2) |pass| for (0..n) |i| {
            const ya = top + step * @as(f32, @floatFromInt(i));
            const yb = ya + step;
            // The outer circle's widest chord within the slab.
            const oa = ya - co[1];
            const ob = yb - co[1];
            const onear = if (oa < 0 and ob > 0) 0 else @min(@abs(oa), @abs(ob));
            const xo = @sqrt(@max(ro * ro - onear * onear, 0));
            // The hole's narrowest chord within the slab (none when the slab leaves the hole).
            const ia = ya - ci[1];
            const ib = yb - ci[1];
            const ifar = @max(@abs(ia), @abs(ib));
            const xi = if (ri > ifar) @sqrt(ri * ri - ifar * ifar) else 0;
            if (xi > 1) {
                const l = @max(ci[0] - xi, co[0] - xo);
                const r = @min(ci[0] + xi, co[0] + xo);
                if (pass == 0) {
                    b.pushClipped(inst, .{ co[0] - xo, ya, l, yb });
                    b.pushClipped(inst, .{ r, ya, co[0] + xo, yb });
                } else if (fill) |f| b.pushClipped(f, .{ l, ya, r, yb });
            } else if (pass == 0) b.pushClipped(inst, .{ co[0] - xo, ya, co[0] + xo, yb });
        };
    }

    /// `inst` with its clip narrowed to `area` (nothing when that leaves nothing).
    fn pushClipped(b: *Batch, inst: Instance, area: [4]f32) void {
        var e = inst;
        const cl = inst.clip;
        e.clip = .{ @max(area[0], cl[0]), @max(area[1], cl[1]), @min(area[2], cl[2]), @min(area[3], cl[3]) };
        if (e.clip[2] <= e.clip[0] or e.clip[3] <= e.clip[1]) return;
        b.push(e);
    }

    fn flags(b: *const Batch, extra: f32) f32 {
        return extra + (if (b.fade) flag_fade else 0);
    }

    /// A rounded rectangle; `squircle` gives Apple-style continuous corners.
    pub fn rect(b: *Batch, r: [4]f32, radius: f32, fill: Color, squircle: bool) void {
        b.box(r, @splat(radius), fill, .{ 0, 0, 0, 0 }, 0, squircle);
    }

    pub fn box(b: *Batch, r: [4]f32, radii: [4]f32, fill: Color, border: Color, border_w: f32, squircle: bool) void {
        b.pushRect(.{
            .rect = b.mapRect(r),
            .radii = .{ radii[0] * b.sx, radii[1] * b.sx, radii[2] * b.sx, radii[3] * b.sx },
            .fill = b.col(fill),
            .border = b.col(border),
            .params = .{ border_w * b.sx, @floatFromInt(@intFromEnum(Kind.rect)), 0, b.flags(if (squircle) flag_squircle else 0) },
            .extra = @splat(0),
            .clip = b.clip,
        });
    }

    /// Frosted glass card/pill: samples the live Dual-Kawase blurred backdrop with vibrancy,
    /// subtle specular sheen, Apple G2 continuous corners, and a directional top-bevel rim.
    /// `b.opacity` fades the whole pane (the blurred backdrop too), not only the tint.
    pub fn glass(b: *Batch, r: [4]f32, radii: [4]f32, tint: Color, rim: Color, rim_w: f32, squircle: bool) void {
        if (b.opacity < 0.004) return;
        b.pushRect(.{
            .rect = b.mapRect(r),
            .radii = .{ radii[0] * b.sx, radii[1] * b.sx, radii[2] * b.sx, radii[3] * b.sx },
            .fill = color.premul(tint),
            .border = color.premul(color.alpha(rim, std.math.clamp(b.opacity, 0, 1))),
            .params = .{ rim_w * b.sx, @floatFromInt(@intFromEnum(Kind.rect)), std.math.clamp(b.opacity, 0, 1), b.flags(flag_glass + (if (squircle) flag_squircle else 0)) },
            .extra = @splat(0),
            .clip = b.clip,
        });
    }

    /// Floating chrome glass (nav pill, 3D Touch menu, Quick-Add sheet, perf HUD, banner):
    /// denser velvet frost over the deeper 1/32 blur, flagged with `flag_chrome`.
    pub fn glassChrome(b: *Batch, r: [4]f32, radii: [4]f32, tint: Color, rim: Color, rim_w: f32, squircle: bool) void {
        if (b.opacity < 0.004) return;
        b.pushRect(.{
            .rect = b.mapRect(r),
            .radii = .{ radii[0] * b.sx, radii[1] * b.sx, radii[2] * b.sx, radii[3] * b.sx },
            .fill = color.premul(tint),
            .border = color.premul(color.alpha(rim, std.math.clamp(b.opacity, 0, 1))),
            .params = .{ rim_w * b.sx, @floatFromInt(@intFromEnum(Kind.rect)), std.math.clamp(b.opacity, 0, 1), b.flags(flag_chrome + (if (squircle) flag_squircle else 0)) },
            .extra = @splat(0),
            .clip = b.clip,
        });
    }

    /// A frosted scrim over `r` (square corners, so flat glass with no edge maths), drawn
    /// around `hole` (x0, y0, x1, y1): an opaque pane drawn over the hole later hides it anyway.
    pub fn scrim(b: *Batch, r: [4]f32, tint: Color, hole: ?[4]f32) void {
        if (b.opacity < 0.004) return;
        const inst: Instance = .{
            .rect = b.mapRect(r),
            .radii = @splat(0),
            .fill = color.premul(tint),
            .border = @splat(0),
            .params = .{ 0, @floatFromInt(@intFromEnum(Kind.fill)), std.math.clamp(b.opacity, 0, 1), b.flags(flag_glass) },
            .extra = @splat(0),
            .clip = b.clip,
        };
        const h = hole orelse return b.push(inst);
        const far = 1e6;
        b.pushClipped(inst, .{ -far, -far, far, h[1] });
        b.pushClipped(inst, .{ -far, h[3], far, far });
        b.pushClipped(inst, .{ -far, h[1], h[0], h[3] });
        b.pushClipped(inst, .{ h[2], h[1], far, h[3] });
    }

    /// Top colour to bottom colour.
    pub fn gradient(b: *Batch, r: [4]f32, radius: f32, top: Color, bottom: Color) void {
        b.pushRect(.{
            .rect = b.mapRect(r),
            .radii = @splat(radius * b.sx),
            .fill = b.col(top),
            .border = b.col(bottom),
            .params = .{ 0, @floatFromInt(@intFromEnum(Kind.rect)), 0, b.flags(flag_gradient) },
            .extra = @splat(0),
            .clip = b.clip,
        });
    }

    /// The soft shadow a box `r` with corner `radius` casts, blurred by `sigma` pixels.
    pub fn shadow(b: *Batch, r: [4]f32, radius: f32, sigma: f32, k: Color) void {
        if (exp == 1) return;
        b.push(.{
            .rect = b.mapRect(r),
            .radii = @splat(radius * b.sx),
            .fill = b.col(k),
            .border = @splat(0),
            .params = .{ 0, @floatFromInt(@intFromEnum(Kind.shadow)), sigma * b.sx, b.flags(0) },
            .extra = @splat(0),
            .clip = b.clip,
        });
    }

    /// The shadow of an opaque shape `cover` (corner `cover_radius`) that will be drawn on top
    /// of it: only the bands around it are rasterised, never the interior it hides (band
    /// splitting, as rune does). Falls back to the whole shadow while things are translucent.
    pub fn shadowUnder(b: *Batch, r: [4]f32, radius: f32, sigma: f32, k: Color, cover: [4]f32, cover_radius: f32) void {
        if (b.opacity < 0.99) return b.shadow(r, radius, sigma, k);
        if (exp == 1) return;
        // A round shadow under a round cover: slabs of the ring between them.
        if (@abs(cover[2] - cover[3]) < 1 and cover_radius >= cover[2] / 2 - 0.5 and @abs(r[2] - r[3]) < 1 and radius >= r[2] / 2 - 0.5 and cover_radius * b.sx > 40) {
            b.shadow(r, radius, sigma, k);
            if (b.len == 0) return;
            const inst = b.items[b.len - 1];
            b.len -= 1;
            const pad = sigma * b.sx * 2.5 + 1;
            b.slabs(inst, .{ b.tx(r[0] + r[2] / 2), b.ty(r[1] + r[3] / 2) }, radius * b.sx + pad, .{ b.tx(cover[0] + cover[2] / 2), b.ty(cover[1] + cover[3] / 2) }, cover_radius * b.sx - 1, null);
            return;
        }
        // The largest box inside a rounded (or continuous) corner of radius r: in by ~0.36 r.
        const inset = cover_radius * 0.36 + 1;
        const hid = b.mapRect(.{ cover[0] + inset, cover[1] + inset, cover[2] - 2 * inset, cover[3] - 2 * inset });
        if (hid[2] <= 0 or hid[3] <= 0) return b.shadow(r, radius, sigma, k);
        const m = b.mapRect(r);
        const pad = sigma * b.sx * 2.5 + 1;
        const o: [4]f32 = .{ m[0] - pad, m[1] - pad, m[0] + m[2] + pad, m[1] + m[3] + pad };
        const h: [4]f32 = .{ hid[0], hid[1], hid[0] + hid[2], hid[1] + hid[3] };
        const bands = [4][4]f32{
            .{ o[0], o[1], o[2], h[1] },
            .{ o[0], h[3], o[2], o[3] },
            .{ o[0], h[1], h[0], h[3] },
            .{ h[2], h[1], o[2], h[3] },
        };
        const saved = b.clip;
        for (bands) |band| {
            const cl: [4]f32 = .{ @max(band[0], saved[0]), @max(band[1], saved[1]), @min(band[2], saved[2]), @min(band[3], saved[3]) };
            if (cl[2] <= cl[0] or cl[3] <= cl[1]) continue;
            b.clip = cl;
            b.shadow(r, radius, sigma, k);
        }
        b.clip = saved;
    }

    /// A glyph: atlas box `uv` (texels) drawn at `r`, snapped to whole pixels at scale 1 so
    /// fractional scroll or tab-slide offsets never smear atlas texels across pixels.
    pub fn glyph(b: *Batch, r: [4]f32, uv: [4]f32, k: Color) void {
        b.push(.{
            .rect = gu.snapGlyphRect(b.mapRect(r), b.sx),
            .radii = @splat(0),
            .fill = b.col(k),
            .border = @splat(0),
            .params = .{ 0, @floatFromInt(@intFromEnum(Kind.glyph)), b.text_gamma, b.flags(0) },
            .extra = uv,
            .clip = b.clip,
        });
    }

    /// An arc around (`cx`, `cy`) of `radius` (its centre line), `width` wide, from `a0` to `a1`
    /// radians clockwise from twelve o'clock, with round ends.
    pub fn arc(b: *Batch, cx: f32, cy: f32, radius: f32, width: f32, a0: f32, a1: f32, k: Color) void {
        const reach = radius + width / 2 + 1;
        b.arcOne(cx, cy, radius, width, a0, a1, k, reach);
        // A big ring's quad is mostly its empty middle and corners: shade only slabs that
        // hold the ring itself.
        const hole = radius - width / 2 - 1;
        if (hole * b.sx > 40 and b.len > 0) {
            const inst = b.items[b.len - 1];
            b.len -= 1;
            const c0 = .{ b.tx(cx), b.ty(cy) };
            b.slabs(inst, c0, reach * b.sx + 1, c0, hole * b.sx, null);
        }
    }

    fn arcOne(b: *Batch, cx: f32, cy: f32, radius: f32, width: f32, a0: f32, a1: f32, k: Color, reach: f32) void {
        b.push(.{
            .rect = b.mapRect(.{ cx - reach, cy - reach, reach * 2, reach * 2 }),
            .radii = @splat(0),
            .fill = b.col(k),
            .border = @splat(0),
            .params = .{ 0, @floatFromInt(@intFromEnum(Kind.arc)), 0, b.flags(0) },
            .extra = .{ a0, a1, radius * b.sx, width * b.sx },
            .clip = b.clip,
        });
    }

    /// A line from (x0, y0) to (x1, y1), `width` wide, with round ends.
    /// Axis-aligned strokes at scale 1 snap to crisp pixel centers/widths so small icons stay sharp.
    pub fn line(b: *Batch, x0: f32, y0: f32, x1: f32, y1: f32, width: f32, k: Color) void {
        var ax0 = b.tx(x0);
        var ay0 = b.ty(y0);
        var ax1 = b.tx(x1);
        var ay1 = b.ty(y1);
        var w = width * b.sx;
        if (b.sx == 1) {
            const horiz = @abs(ay0 - ay1) < 0.01;
            const vert = @abs(ax0 - ax1) < 0.01;
            if (horiz or vert) {
                w = @max(1.0, @round(w));
                const odd = @mod(@as(i32, @intFromFloat(w)), 2) != 0;
                const half: f32 = if (odd) 0.5 else 0.0;
                if (horiz) {
                    const sy = @round(ay0 - half) + half;
                    ay0 = sy;
                    ay1 = sy;
                }
                if (vert) {
                    const sx = @round(ax0 - half) + half;
                    ax0 = sx;
                    ax1 = sx;
                }
            }
        }
        const hw = w / 2;
        const lo_x = @min(ax0, ax1) - hw - 1;
        const lo_y = @min(ay0, ay1) - hw - 1;
        b.push(.{
            .rect = .{ lo_x, lo_y, @abs(ax1 - ax0) + w + 2, @abs(ay1 - ay0) + w + 2 },
            .radii = @splat(0),
            .fill = b.col(k),
            .border = @splat(0),
            .params = .{ 0, @floatFromInt(@intFromEnum(Kind.line)), hw, b.flags(0) },
            .extra = .{ ax0, ay0, ax1, ay1 },
            .clip = b.clip,
        });
    }

    /// A triangle pointing right, filling box `r`, corners rounded by `radius`.
    pub fn triangle(b: *Batch, r: [4]f32, radius: f32, k: Color) void {
        const m = b.mapRect(r);
        b.push(.{
            .rect = .{ m[0] - 1, m[1] - 1, m[2] + 2, m[3] + 2 },
            .radii = @splat(radius * b.sx),
            .fill = b.col(k),
            .border = @splat(0),
            .params = .{ 0, @floatFromInt(@intFromEnum(Kind.triangle)), 0, b.flags(0) },
            .extra = .{ m[0], m[1], m[0] + m[2], m[1] + m[3] },
            .clip = b.clip,
        });
    }
};

// The shaders keep what passes from vertex to fragment small: on a tiled mobile GPU (Adreno
// 610 here) fetching per-pixel inputs dominated, measured: reading six flat vec4s cost 9.5 ms
// a frame by itself. So the vertex shader works out each kind's numbers once per corner and
// hands over ten components: a local position, four kind-specific floats, and packed colours.
const vertex_src =
    \\#version 320 es
    \\precision highp float;
    \\precision highp int;
    \\layout(location=0) in vec2 a_corner;
    \\layout(location=1) in vec4 i_rect;
    \\layout(location=2) in vec4 i_radii;
    \\layout(location=3) in vec4 i_fill;
    \\layout(location=4) in vec4 i_border;
    \\layout(location=5) in vec4 i_params;
    \\layout(location=6) in vec4 i_extra;
    \\layout(location=7) in vec4 i_clip;
    \\uniform vec2 u_screen;
    \\out vec2 v_q;
    \\flat out vec4 v_a;
    \\flat out uvec4 v_b;
    \\void main() {
    \\  int kind = int(i_params.y + 0.5);
    \\  float pad = kind == 1 ? i_params.z * 2.5 + 1.0 : (kind == 2 || kind == 6 ? 0.0 : 1.0);
    \\  // Clipped here, so nothing outside the clip is ever shaded.
    \\  vec2 lo = max(i_rect.xy - pad, i_clip.xy);
    \\  vec2 hi = min(i_rect.xy + i_rect.zw + pad, i_clip.zw);
    \\  hi = max(hi, lo);
    \\  vec2 p = mix(lo, hi, a_corner);
    \\  gl_Position = vec4(p / u_screen * vec2(2.0, -2.0) + vec2(-1.0, 1.0), 0.0, 1.0);
    \\  vec2 hs = i_rect.zw * 0.5;
    \\  vec2 center = i_rect.xy + hs;
    \\  v_q = p - center;
    \\  float rmax = max(min(hs.x, hs.y), 1e-3);
    \\  v_b = uvec4(packUnorm4x8(i_fill), packUnorm4x8(i_border),
    \\              packUnorm4x8(clamp(i_radii / rmax, 0.0, 1.0)),
    \\              uint(kind) | (uint(i_params.w + 0.5) << 4) |
    \\              (kind == 0 || kind == 6 ? uint(clamp(i_params.z, 0.0, 1.0) * 255.0 + 0.5) << 8 : 0u));
    \\  if (kind == 0 || kind == 6) v_a = vec4(hs, i_params.x, rmax);
    \\  else if (kind == 1) v_a = vec4(hs, i_params.z, min(i_radii.x, rmax));
    \\  else if (kind == 2) {
    \\    v_q = mix(i_extra.xy, i_extra.zw, (p - i_rect.xy) / i_rect.zw);
    \\    v_a = vec4(i_params.z, 0.0, 0.0, 0.0);
    \\  } else if (kind == 3) v_a = vec4(i_extra.x, i_extra.y, i_extra.z, i_extra.w * 0.5);
    \\  else if (kind == 4) {
    \\    v_q = p - i_extra.xy;
    \\    v_a = vec4(i_extra.zw - i_extra.xy, i_params.z, 0.0);
    \\  } else {
    \\    // Triangle: its box relative to the quad's centre, and the corner radius.
    \\    v_a = vec4(i_extra.xy - center, i_extra.z - center.x, i_radii.x);
    \\  }
    \\}
;

const fragment_head =
    \\#version 320 es
    \\
;
const fragment_body =
    \\precision highp float;
    \\precision highp int;
    \\uniform vec2 u_screen;
    \\uniform vec4 u_fade;
    \\// gl_FragCoord to full-resolution pixels: 1, or 4 in the quarter-size blur source pass.
    \\uniform float u_fc;
    \\uniform mediump sampler2D u_atlas;
    \\uniform mediump sampler2D u_blur;
    \\in vec2 v_q;
    \\flat in vec4 v_a;
    \\flat in highp uvec4 v_b;
    \\out mediump vec4 o;
    \\
    \\mediump vec2 erf2(mediump vec2 x) {
    \\  mediump vec2 s = sign(x), a = abs(x);
    \\  x = 1.0 + (0.278393 + (0.230389 + 0.078108 * (a * a)) * a) * a;
    \\  x *= x;
    \\  return s - s / (x * x);
    \\}
    \\
    \\const float CONTINUOUS_K = 1.52866483;
    \\float sd_continuous(vec2 p, vec2 hs, float r) {
    \\  float e = CONTINUOUS_K * r;
    \\  vec2 q = hs - abs(p);
    \\  vec2 v = vec2(e) - q;
    \\  if (v.x <= 0.0 || v.y <= 0.0) return max(-q.x, -q.y);
    \\  float u = atan(v.y, v.x) * (4.0 / 3.14159265) - 1.0;
    \\  float u2 = u * u;
    \\  return length(v) - e * (1.14602295 + u2 * (-0.37573161 + u2 * (0.30796609 - 0.07724354 * u2)));
    \\}
    \\
    \\void main() {
    \\  uint kind = v_b.w & 15u;
    \\  uint flags = (v_b.w >> 4) & 15u;
    \\  vec2 fc = gl_FragCoord.xy * u_fc;
    \\  mediump vec4 col = unpackUnorm4x8(v_b.x);
    \\  mediump float cov = 1.0;
    \\  vec2 q = v_q;
    \\  if (kind == 6u) {
    \\    // A big rect's flat core (see Batch.pushRect): no edge, no distance.
    \\    if ((flags & 4u) != 0u) col = mix(col, unpackUnorm4x8(v_b.y), clamp(q.y / (2.0 * v_a.y) + 0.5, 0.0, 1.0));
    \\    if ((flags & 8u) != 0u) {
    \\      mediump vec3 bg = texture(u_blur, fc / u_screen).rgb;
    \\      mediump float luma = dot(bg, vec3(0.299, 0.587, 0.114));
    \\      bg = clamp(mix(vec3(luma), bg, 1.3), 0.0, 1.0);
    \\      mediump float sheen = clamp(0.5 - q.y / max(2.0 * v_a.y, 1.0), 0.0, 1.0);
    \\      bg += vec3(0.045) * sheen * sheen;
    \\      col = vec4(col.rgb + bg * (1.0 - col.a), 1.0) * (float(v_b.w >> 8) / 255.0);
    \\    }
    \\  } else if (kind == 0u) {
    \\    vec2 hs = v_a.xy;
    \\    float bw = v_a.z;
    \\    if ((flags & 4u) != 0u) col = mix(col, unpackUnorm4x8(v_b.y), clamp(q.y / (2.0 * hs.y) + 0.5, 0.0, 1.0));
    \\#ifdef NO_GLASS
    \\    if (false) {
    \\#else
    \\    if ((flags & 8u) != 0u) {
    \\#endif
    \\      // Frosted glass: the blurred backdrop, a touch more saturated (vibrancy), a soft
    \\      // sheen from the top, then the tint over it; the pane's opacity fades it all.
    \\      mediump vec3 bg = texture(u_blur, fc / u_screen).rgb;
    \\      mediump float luma = dot(bg, vec3(0.299, 0.587, 0.114));
    \\      bg = clamp(mix(vec3(luma), bg, 1.3), 0.0, 1.0);
    \\      mediump float sheen = clamp(0.5 - q.y / max(2.0 * hs.y, 1.0), 0.0, 1.0);
    \\      bg += vec3(0.045) * sheen * sheen;
    \\      col = vec4(col.rgb + bg * (1.0 - col.a), 1.0) * (float(v_b.w >> 8) / 255.0);
    \\    }
    \\    vec4 radii = unpackUnorm4x8(v_b.z) * v_a.w;
    \\    float rr = q.x > 0.0 ? (q.y > 0.0 ? radii.z : radii.y) : (q.y > 0.0 ? radii.w : radii.x);
    \\    // Circles and capsules stay round: continuous corners only where a corner has room.
    \\    bool squircle = (flags & 1u) != 0u && rr < min(hs.x, hs.y) - 0.5;
    \\#ifdef NO_SQUIRCLE
    \\    squircle = false;
    \\#endif
    \\    float r_eff = squircle ? min(rr, min(hs.x, hs.y) / CONTINUOUS_K) : min(rr, min(hs.x, hs.y));
    \\    float reach = squircle ? CONTINUOUS_K * r_eff : r_eff;
    \\    vec2 e = abs(q) - hs + reach;
    \\    // Deep inside (past the corners and the border): covered, no distance needed.
    \\    if (max(e.x, e.y) > -bw - 1.0) {
    \\      // Apple G2 continuous corner (Core Animation polynomial, within 0.32% of CA) or circular corner.
    \\      float d = (squircle && r_eff > 0.0)
    \\        ? sd_continuous(q, hs, r_eff)
    \\        : (min(max(e.x, e.y), 0.0) + length(max(e, 0.0)) - r_eff);
    \\      if (bw > 0.0) {
    \\        mediump vec4 bc = unpackUnorm4x8(v_b.y);
    \\        mediump float inside = clamp(0.5 - (d + bw), 0.0, 1.0);
    \\        mediump vec4 over_border = vec4(bc.rgb + col.rgb * (1.0 - bc.a), bc.a + col.a * (1.0 - bc.a));
    \\        col = mix(over_border, col, inside);
    \\      }
    \\      cov = clamp(0.5 - d, 0.0, 1.0);
    \\    }
    \\  } else if (kind == 1u) {
    \\    // Blur maths in half precision (double rate on mobile GPUs, ample for a soft edge).
    \\    mediump vec2 hs = v_a.xy;
    \\    mediump float sigma = v_a.z;
    \\    mediump float corner = v_a.w;
    \\    mediump float k = 0.70710678 / sigma;
    \\    mediump vec2 mq = q;
    \\    if (abs(hs.x - hs.y) < 0.5 && corner >= hs.x - 0.5) {
    \\      // A circle: its blurred edge along the radius, one erf.
    \\      // (The distance in full precision: squared, it overflows half floats.)
    \\      mediump float dd = length(q) - v_a.x;
    \\      if (dd > -2.5 * sigma) cov = 0.5 - 0.5 * erf2(vec2(dd * k)).x;
    \\    } else if (any(greaterThan(abs(mq), hs - corner - 2.5 * sigma))) {
    \\      // Evan Wallace's rounded-box shadow: the Gaussian integral across x is exact for the
    \\      // row's corner-curved width; along y it is sampled once (exact on straight edges).
    \\      mediump float delta = min(hs.y - corner - abs(mq.y), 0.0);
    \\      mediump float curved = hs.x - corner + sqrt(max(0.0, corner * corner - delta * delta));
    \\      mediump vec4 e = vec4(mq.x + curved, mq.x - curved, mq.y + hs.y, mq.y - hs.y) * k;
    \\      mediump vec2 ex = erf2(e.xy);
    \\      mediump vec2 ey = erf2(e.zw);
    \\      cov = 0.25 * (ex.x - ex.y) * (ey.x - ey.y);
    \\    }
    \\  } else if (kind == 2u) {
    \\#ifdef NO_POW
    \\    cov = texture(u_atlas, q / vec2(textureSize(u_atlas, 0))).r;
    \\#else
    \\    cov = pow(texture(u_atlas, q / vec2(textureSize(u_atlas, 0))).r, v_a.x);
    \\#endif
    \\  } else if (kind == 3u) {
    \\#ifdef NO_ARC
    \\    cov = 0.5;
    \\  } else if (false) {
    \\#endif
    \\    float R = v_a.z, hw = v_a.w;
    \\    float d = abs(length(q) - R) - hw;
    \\    // On the ring's band (where the round ends lie too) the angle decides; off it, nothing.
    \\    if (d < 1.0 && v_a.y - v_a.x < 6.2831) {
    \\      float rel = mod(atan(q.x, -q.y) - v_a.x, 6.2831853);
    \\      if (rel > v_a.y - v_a.x) {
    \\        vec2 c0 = R * vec2(sin(v_a.x), -cos(v_a.x));
    \\        vec2 c1 = R * vec2(sin(v_a.y), -cos(v_a.y));
    \\        d = min(length(q - c0), length(q - c1)) - hw;
    \\      }
    \\    }
    \\    cov = clamp(0.5 - d, 0.0, 1.0);
    \\  } else if (kind == 4u) {
    \\    vec2 ba = v_a.xy;
    \\    float h = clamp(dot(q, ba) / max(dot(ba, ba), 1e-6), 0.0, 1.0);
    \\    cov = clamp(0.5 - (length(q - ba * h) - v_a.z), 0.0, 1.0);
    \\  } else {
    \\    // A triangle pointing right: three half-planes, inset then grown by the corner radius.
    \\    float r = v_a.w;
    \\    float cy = 0.0;
    \\    vec2 a = vec2(v_a.x + r, v_a.y + r * 1.8);
    \\    vec2 c = vec2(v_a.z - r * 1.8, cy);
    \\    vec2 n1 = normalize(vec2(c.y - a.y, a.x - c.x));
    \\    vec2 pm = vec2(q.x, cy - abs(q.y - cy));
    \\    float d = max(a.x - q.x, dot(pm - a, n1));
    \\    cov = clamp(0.5 - (d - r), 0.0, 1.0);
    \\  }
    \\  if ((flags & 2u) != 0u) {
    \\    float y = u_screen.y - fc.y;
    \\    cov *= smoothstep(u_fade.x, u_fade.x + u_fade.y, y) * (1.0 - smoothstep(u_fade.z - u_fade.w, u_fade.z, y));
    \\  }
    \\  o = col * cov;
    \\}
;
const fragment_src = fragment_head ++ fragment_body;

/// Shadows alone: a lean program (few registers, so many more pixels in flight on a small GPU)
/// for runs of shadow instances. The uber-shader's register count is set by its heaviest
/// branch (glass, borders, continuous corners) and every shadow pixel would pay for it.
const shadow_fs =
    \\#version 320 es
    \\precision highp float;
    \\precision highp int;
    \\uniform vec2 u_screen;
    \\uniform vec4 u_fade;
    \\uniform float u_fc;
    \\in vec2 v_q;
    \\flat in vec4 v_a;
    \\flat in highp uvec4 v_b;
    \\out mediump vec4 o;
    \\
    \\mediump vec2 erf2(mediump vec2 x) {
    \\  mediump vec2 s = sign(x), a = abs(x);
    \\  x = 1.0 + (0.278393 + (0.230389 + 0.078108 * (a * a)) * a) * a;
    \\  x *= x;
    \\  return s - s / (x * x);
    \\}
    \\
    \\void main() {
    \\  mediump vec2 hs = v_a.xy;
    \\  mediump float sigma = v_a.z;
    \\  mediump float corner = v_a.w;
    \\  mediump float k = 0.70710678 / sigma;
    \\  mediump vec2 mq = v_q;
    \\  mediump float cov = 1.0;
    \\  if (abs(hs.x - hs.y) < 0.5 && corner >= hs.x - 0.5) {
    \\    mediump float dd = length(v_q) - v_a.x;
    \\    if (dd > -2.5 * sigma) cov = 0.5 - 0.5 * erf2(vec2(dd * k)).x;
    \\  } else if (any(greaterThan(abs(mq), hs - corner - 2.5 * sigma))) {
    \\    mediump float delta = min(hs.y - corner - abs(mq.y), 0.0);
    \\    mediump float curved = hs.x - corner + sqrt(max(0.0, corner * corner - delta * delta));
    \\    mediump vec4 e = vec4(mq.x + curved, mq.x - curved, mq.y + hs.y, mq.y - hs.y) * k;
    \\    mediump vec2 ex = erf2(e.xy);
    \\    mediump vec2 ey = erf2(e.zw);
    \\    cov = 0.25 * (ex.x - ex.y) * (ey.x - ey.y);
    \\  }
    \\  if (((v_b.w >> 4) & 2u) != 0u) {
    \\    float y = u_screen.y - gl_FragCoord.y * u_fc;
    \\    cov *= smoothstep(u_fade.x, u_fade.x + u_fade.y, y) * (1.0 - smoothstep(u_fade.z - u_fade.w, u_fade.z, y));
    \\  }
    \\  o = unpackUnorm4x8(v_b.x) * cov;
    \\}
;
const fragment_nosq = fragment_head ++ "#define NO_SQUIRCLE 1\n" ++ fragment_body;
const fragment_noglass = fragment_head ++ "#define NO_GLASS 1\n" ++ fragment_body;
const fragment_nopow = fragment_head ++ "#define NO_POW 1\n" ++ fragment_body;
const fragment_noarc = fragment_head ++ "#define NO_ARC 1\n" ++ fragment_body;

const trivial_src =
    \\#version 320 es
    \\precision highp float;
    \\precision highp int;
    \\uniform vec2 u_screen;
    \\uniform vec4 u_fade;
    \\uniform sampler2D u_atlas;
    \\flat in highp uvec4 v_b;
    \\out vec4 o;
    \\void main() { o = unpackUnorm4x8(v_b.x) * 0.5; }
;

const varyings_src =
    \\#version 320 es
    \\precision highp float;
    \\precision highp int;
    \\uniform vec2 u_screen;
    \\in vec2 v_q; flat in vec4 v_a; flat in highp uvec4 v_b;
    \\out vec4 o;
    \\void main() { o = unpackUnorm4x8(v_b.x) * 0.5 + (v_a + vec4(v_b)) * 1e-9 + v_q.x * 1e-9; }
;

const fs_tri_vs =
    \\#version 320 es
    \\out vec2 v_uv;
    \\void main() {
    \\  vec2 p = vec2(float((gl_VertexID & 1) * 2), float(gl_VertexID & 2));
    \\  v_uv = p;
    \\  gl_Position = vec4(p * 2.0 - 1.0, 0.0, 1.0);
    \\}
;

const kawase_down_fs =
    \\#version 320 es
    \\precision mediump float;
    \\uniform sampler2D u_tex;
    \\uniform vec2 u_hp;
    \\in vec2 v_uv;
    \\out vec4 o;
    \\void main() {
    \\  vec4 s = texture(u_tex, v_uv) * 4.0;
    \\  s += texture(u_tex, v_uv - u_hp);
    \\  s += texture(u_tex, v_uv + u_hp);
    \\  s += texture(u_tex, v_uv + vec2(u_hp.x, -u_hp.y));
    \\  s += texture(u_tex, v_uv + vec2(-u_hp.x, u_hp.y));
    \\  o = s * 0.125;
    \\}
;

const kawase_up_fs =
    \\#version 320 es
    \\precision mediump float;
    \\uniform sampler2D u_tex;
    \\uniform vec2 u_hp;
    \\in vec2 v_uv;
    \\out vec4 o;
    \\void main() {
    \\  vec2 hp = u_hp;
    \\  vec4 s = texture(u_tex, v_uv + vec2(-hp.x * 2.0, 0.0));
    \\  s += texture(u_tex, v_uv + vec2(-hp.x, hp.y)) * 2.0;
    \\  s += texture(u_tex, v_uv + vec2(0.0, hp.y * 2.0));
    \\  s += texture(u_tex, v_uv + vec2(hp.x, hp.y)) * 2.0;
    \\  s += texture(u_tex, v_uv + vec2(hp.x * 2.0, 0.0));
    \\  s += texture(u_tex, v_uv + vec2(hp.x, -hp.y)) * 2.0;
    \\  s += texture(u_tex, v_uv + vec2(0.0, -hp.y * 2.0));
    \\  s += texture(u_tex, v_uv + vec2(-hp.x, -hp.y)) * 2.0;
    \\  o = s * (1.0 / 12.0);
    \\}
;

const backdrop_fs =
    \\#version 320 es
    \\precision mediump float;
    \\uniform sampler2D u_tex;
    \\uniform float u_alpha;
    \\in vec2 v_uv;
    \\out vec4 o;
    \\void main() { o = vec4(texture(u_tex, v_uv).rgb, 1.0) * u_alpha; }
;

const TIME_ELAPSED = 0x88BF;
const MAP_PERSISTENT = 0x0040;
const MAP_COHERENT = 0x0080;
const GPU_DISJOINT = 0x8FBB;
const queries = 4;

pub const Gpu = struct {
    display: c.EGLDisplay = null,
    config: c.EGLConfig = null,
    context: c.EGLContext = null,
    surface: c.EGLSurface = null,
    width: f32 = 0,
    height: f32 = 0,

    prog: c.GLuint = 0,
    vao: c.GLuint = 0,
    quad_vbo: c.GLuint = 0,
    inst_vbo: c.GLuint = 0,
    u_screen: c.GLint = 0,
    u_fade: c.GLint = 0,
    u_atlas: c.GLint = 0,
    u_blur: c.GLint = 0,
    atlas: c.GLuint = 0,
    atlas_w: u32 = 0,
    atlas_h: u32 = 0,

    u_fc: c.GLint = 0,
    u_bg_luma: c.GLint = 0,
    /// Lean flat-core program for big rects/glass cores (`Kind.fill`).
    fill_prog: c.GLuint = 0,
    fill_screen: c.GLint = 0,
    fill_fade: c.GLint = 0,
    fill_fc: c.GLint = 0,
    fill_blur: c.GLint = 0,
    /// The lean shadow-only program and its uniforms (see `shadow_fs`).
    sh_prog: c.GLuint = 0,
    sh_screen: c.GLint = 0,
    sh_fade: c.GLint = 0,
    sh_fc: c.GLint = 0,
    /// The region being blurred (see `glassArea`).
    blur_area: [4]i32 = .{ 0, 0, 0, 0 },
    /// Submission time split since the last report: timer read, upload, blur, screen, swap.
    t_sum: [5]u64 = @splat(0),
    t_scr: [3]u64 = @splat(0),
    ring_i: usize = 0,
    fences: [ring_parts]c.GLsync = @splat(null),
    /// The instance ring mapped once for good (EXT_buffer_storage), when the driver has it:
    /// a frame's upload is then a plain copy, with no map, unmap or driver-side copy.
    mapped: ?[*]u8 = null,
    /// What each blur was last made from (0: not made), so an unchanged backdrop is reused.
    blur_hash: [2]u64 = @splat(0),
    blurs_reused: u32 = 0,

    /// Dual-Kawase frosted glass. Everything before a `snapshotBlur` split is drawn a second
    /// time into `low` (a quarter of the screen each way), blurred down to 1/8 and 1/16 and back
    /// up into `blur[k]`. All of that happens before the screen's own pass, so the screen is
    /// drawn in one go: no full-size offscreen copy, no mid-frame resolve, no full-screen blit.
    /// The textures are made once per surface size.
    down_prog: c.GLuint = 0,
    down_tex: c.GLint = 0,
    down_hp: c.GLint = 0,
    up_prog: c.GLuint = 0,
    up_tex: c.GLint = 0,
    up_hp: c.GLint = 0,
    empty_vao: c.GLuint = 0,
    back_prog: c.GLuint = 0,
    back_top: c.GLint = 0,
    back_bottom: c.GLint = 0,
    back_pool: c.GLint = 0,
    back_pool_col: c.GLint = 0,
    back_ratio: c.GLint = 0,
    back_alpha: c.GLint = 0,
    /// Fast 1-tap dithered blit of the cached 1/4-res ambient room onto the full screen.
    blit_prog: c.GLuint = 0,
    blit_tex: c.GLint = 0,
    blit_alpha: c.GLint = 0,
    /// low (1/4), mid (1/8), tiny (1/16), blur[0] and blur[1] (1/4), micro (1/32 for chrome).
    fbo: [6]c.GLuint = @splat(0),
    tex: [6]c.GLuint = @splat(0),
    fbo_w: i32 = 0,
    fbo_h: i32 = 0,
    /// Offscreen passes last frame (blur source draws plus Kawase steps).
    blur_passes: u32 = 0,

    /// GPU time per frame, through EXT_disjoint_timer_query when the driver has it.
    timer: bool = false,
    query: [queries]c.GLuint = @splat(0),
    query_used: [queries]bool = @splat(false),
    query_next: usize = 0,
    /// The last GPU time read back, in nanoseconds (0 until one arrives).
    gpu_ns: u64 = 0,
    gpu_fresh: bool = false,
    draw_calls: u32 = 0,

    pub fn ready(g: *const Gpu) bool {
        return g.surface != null;
    }

    /// GL_MAX_TEXTURE_SIZE of the current context (at least 2048 on any GLES 3 GPU).
    pub fn maxTextureSize(g: *const Gpu) u32 {
        _ = g;
        var n: c.GLint = 0;
        c.glGetIntegerv(c.GL_MAX_TEXTURE_SIZE, &n);
        return @intCast(@max(n, 2048));
    }

    pub fn attach(g: *Gpu, window: *c.ANativeWindow) !void {
        if (g.display == null) try g.start();
        g.surface = c.eglCreateWindowSurface(g.display, g.config, window, null);
        if (g.surface == null) return error.Surface;
        if (c.eglMakeCurrent(g.display, g.surface, g.surface, g.context) == 0) return error.MakeCurrent;
        _ = c.eglSwapInterval(g.display, 1);
        if (g.prog == 0) try g.build();
        var w: c.EGLint = 0;
        var h: c.EGLint = 0;
        _ = c.eglQuerySurface(g.display, g.surface, c.EGL_WIDTH, &w);
        _ = c.eglQuerySurface(g.display, g.surface, c.EGL_HEIGHT, &h);
        g.width = @floatFromInt(w);
        g.height = @floatFromInt(h);
        g.ensureFbos(w, h);
    }

    pub fn detach(g: *Gpu) void {
        if (g.surface == null) return;
        _ = c.eglMakeCurrent(g.display, null, null, null);
        _ = c.eglDestroySurface(g.display, g.surface);
        g.surface = null;
    }

    /// Full teardown on activity destroy: releases GL objects, FBOs, EGL context, and display.
    pub fn deinit(g: *Gpu) void {
        if (g.display == null) return;
        if (g.context != null) {
            if (g.surface != null) {
                _ = c.eglMakeCurrent(g.display, g.surface, g.surface, g.context);
            } else {
                _ = c.eglMakeCurrent(g.display, null, null, g.context);
            }
            g.freeFbos();
            if (g.timer) c.glDeleteQueries(queries, &g.query);
            if (g.atlas != 0) c.glDeleteTextures(1, &g.atlas);
            if (g.inst_vbo != 0) {
                if (g.mapped != null) {
                    c.glBindBuffer(c.GL_ARRAY_BUFFER, g.inst_vbo);
                    _ = c.glUnmapBuffer(c.GL_ARRAY_BUFFER);
                    g.mapped = null;
                }
                c.glDeleteBuffers(1, &g.inst_vbo);
            }
            for (&g.fences) |*f| if (f.*) |sync| {
                c.glDeleteSync(sync);
                f.* = null;
            };
            if (g.quad_vbo != 0) c.glDeleteBuffers(1, &g.quad_vbo);
            if (g.vao != 0) c.glDeleteVertexArrays(1, &g.vao);
            if (g.empty_vao != 0) c.glDeleteVertexArrays(1, &g.empty_vao);
            if (g.prog != 0) c.glDeleteProgram(g.prog);
            if (g.fill_prog != 0) c.glDeleteProgram(g.fill_prog);
            if (g.sh_prog != 0) c.glDeleteProgram(g.sh_prog);
            if (g.down_prog != 0) c.glDeleteProgram(g.down_prog);
            if (g.up_prog != 0) c.glDeleteProgram(g.up_prog);
            if (g.back_prog != 0) c.glDeleteProgram(g.back_prog);
            if (g.blit_prog != 0) c.glDeleteProgram(g.blit_prog);
            g.prog = 0;
            g.fill_prog = 0;
            g.sh_prog = 0;
            g.down_prog = 0;
            g.up_prog = 0;
            g.back_prog = 0;
            g.blit_prog = 0;
            g.vao = 0;
            g.empty_vao = 0;
            g.quad_vbo = 0;
            g.inst_vbo = 0;
            g.atlas = 0;
            g.query = @splat(0);
            g.query_used = @splat(false);
            g.timer = false;
        }
        _ = c.eglMakeCurrent(g.display, null, null, null);
        if (g.surface != null) {
            _ = c.eglDestroySurface(g.display, g.surface);
            g.surface = null;
        }
        if (g.context != null) {
            _ = c.eglDestroyContext(g.display, g.context);
            g.context = null;
        }
        _ = c.eglTerminate(g.display);
        g.display = null;
    }

    fn freeFbos(g: *Gpu) void {
        if (g.fbo[0] != 0) c.glDeleteFramebuffers(g.fbo.len, &g.fbo);
        if (g.tex[0] != 0) c.glDeleteTextures(g.tex.len, &g.tex);
        g.fbo = @splat(0);
        g.tex = @splat(0);
        g.fbo_w = 0;
        g.fbo_h = 0;
        g.blur_hash = @splat(0);
    }

    /// The screen region (GL pixels, origin bottom left: x0, y0, x1, y1) that the glass
    /// instances in [from, to) cover, grown by the blur's reach; null when there are none.
    fn glassArea(batch: *const Batch, from: usize, to: usize, w: i32, h: i32) ?[4]i32 {
        var lo: [2]f32 = .{ 1e9, 1e9 };
        var hi: [2]f32 = .{ -1e9, -1e9 };
        for (batch.items[from..to]) |it| {
            const kind: u8 = @intFromFloat(it.params[1] + 0.5);
            if (kind != @intFromEnum(Kind.rect) and kind != @intFromEnum(Kind.fill)) continue;
            const fl: u32 = @intFromFloat(it.params[3] + 0.5);
            if (fl & 8 == 0) continue;
            const x0 = @max(it.rect[0] - 1, it.clip[0]);
            const y0 = @max(it.rect[1] - 1, it.clip[1]);
            const x1 = @min(it.rect[0] + it.rect[2] + 1, it.clip[2]);
            const y1 = @min(it.rect[1] + it.rect[3] + 1, it.clip[3]);
            if (x1 <= x0 or y1 <= y0) continue;
            lo = .{ @min(lo[0], x0), @min(lo[1], y0) };
            hi = .{ @max(hi[0], x1), @max(hi[1], y1) };
        }
        if (hi[0] <= lo[0]) return null;
        // The Kawase taps reach about 70 px (full size) across the four steps.
        const pad = 96;
        const fw: f32 = @floatFromInt(w);
        const fh: f32 = @floatFromInt(h);
        const x0: i32 = @intFromFloat(std.math.clamp(lo[0] - pad, 0, fw));
        const x1: i32 = @intFromFloat(std.math.clamp(hi[0] + pad, 0, fw));
        const top: i32 = @intFromFloat(std.math.clamp(lo[1] - pad, 0, fh));
        const bottom: i32 = @intFromFloat(std.math.clamp(hi[1] + pad, 0, fh));
        return .{ x0, h - bottom, x1, h - top };
    }

    /// A hash of what a blur is made from: the instances before `end` that reach under the
    /// glass instances in `glass` (each pane's own box and a small margin; everything when
    /// null), the area, the clear colour, the fade and the blur beneath. Changes farther out
    /// only tint the pane's outermost edge through the blur, and wait for the next change.
    fn backdropHash(batch: *const Batch, end: usize, glass: ?[2]usize, area: [4]i32, clear: Color, fade: [4]f32, below: u64, size: i32) u64 {
        var hasher = std.hash.Wyhash.init(0x7e3);
        hasher.update(std.mem.asBytes(&area));
        hasher.update(std.mem.asBytes(&clear));
        hasher.update(std.mem.asBytes(&fade));
        hasher.update(std.mem.asBytes(&below));
        hasher.update(std.mem.asBytes(&size));
        if (batch.ambient) |*amb| hasher.update(std.mem.asBytes(amb));
        // The panes, one box each (a pane drawn in pieces repeats its rect), at most 24.
        var panes: [24][4]f32 = undefined;
        var n_panes: usize = 0;
        var all = glass == null;
        if (glass) |range| for (batch.items[range[0]..range[1]]) |*g| {
            if (!isGlass(g)) continue;
            const margin = 16;
            const box: [4]f32 = .{ g.rect[0] - margin, g.rect[1] - margin, g.rect[0] + g.rect[2] + margin, g.rect[1] + g.rect[3] + margin };
            const seen = for (panes[0..n_panes]) |p| {
                if (std.mem.eql(f32, &p, &box)) break true;
            } else false;
            if (seen) continue;
            if (n_panes == panes.len) {
                all = true;
                break;
            }
            panes[n_panes] = box;
            n_panes += 1;
        };
        for (batch.items[0..end]) |*it| {
            const box = shadedBox(it);
            if (box[2] <= box[0] or box[3] <= box[1]) continue;
            if (!all) {
                const under = for (panes[0..n_panes]) |gb| {
                    if (box[2] > gb[0] and box[0] < gb[2] and box[3] > gb[1] and box[1] < gb[3]) break true;
                } else false;
                if (!under) continue;
            }
            hasher.update(std.mem.asBytes(it));
        }
        return hasher.final() | 1;
    }

    fn isGlass(it: *const Instance) bool {
        const kind: u8 = @intFromFloat(it.params[1] + 0.5);
        if (kind != @intFromEnum(Kind.rect) and kind != @intFromEnum(Kind.fill)) return false;
        const fl: u32 = @intFromFloat(it.params[3] + 0.5);
        return fl & 8 != 0;
    }

    /// The box (x0, y0, x1, y1, top-left origin) the GPU shades for an instance.
    fn shadedBox(it: *const Instance) [4]f32 {
        const kind: u8 = @intFromFloat(it.params[1] + 0.5);
        const pad: f32 = if (kind == 1) it.params[2] * 2.5 + 1 else if (kind == 2 or kind == 6) 0 else 1;
        return .{
            @max(it.rect[0] - pad, it.clip[0]),
            @max(it.rect[1] - pad, it.clip[1]),
            @min(it.rect[0] + it.rect[2] + pad, it.clip[2]),
            @min(it.rect[1] + it.rect[3] + pad, it.clip[3]),
        };
    }

    /// Scissors blur level `i` to `blur_area`, rounded outwards to its pixels.
    fn scissorLevel(g: *const Gpu, i: usize) void {
        const div: i32 = switch (i) {
            1 => 8,
            2 => 16,
            5 => 32,
            else => 4,
        };
        const a = g.blur_area;
        const x0 = @divFloor(a[0], div);
        const y0 = @divFloor(a[1], div);
        const x1 = @divFloor(a[2] + div - 1, div);
        const y1 = @divFloor(a[3] + div - 1, div);
        c.glScissor(x0, y0, x1 - x0, y1 - y0);
    }

    fn levelSize(g: *const Gpu, i: usize) [2]i32 {
        const div: i32 = switch (i) {
            1 => 8,
            2 => 16,
            5 => 32,
            else => 4,
        };
        return .{ @max(@divFloor(g.fbo_w, div), 1), @max(@divFloor(g.fbo_h, div), 1) };
    }

    fn ensureFbos(g: *Gpu, w: i32, h: i32) void {
        if (w <= 0 or h <= 0) return;
        if (g.fbo[0] != 0 and g.fbo_w == w and g.fbo_h == h) return;
        g.freeFbos();
        g.fbo_w = w;
        g.fbo_h = h;
        for (0..g.fbo.len) |i| {
            const sz = g.levelSize(i);
            g.fbo[i] = makeFbo(&g.tex[i], sz[0], sz[1]);
        }
        c.glBindFramebuffer(c.GL_FRAMEBUFFER, 0);
        log.info("gpu: blur targets {d}x{d}, {d}x{d}, {d}x{d}", .{ g.levelSize(0)[0], g.levelSize(0)[1], g.levelSize(1)[0], g.levelSize(1)[1], g.levelSize(2)[0], g.levelSize(2)[1] });
    }

    fn start(g: *Gpu) !void {
        g.display = c.eglGetDisplay(null);
        if (g.display == null or c.eglInitialize(g.display, null, null) == 0) return error.Egl;
        const attribs = [_]c.EGLint{
            c.EGL_RENDERABLE_TYPE, c.EGL_OPENGL_ES3_BIT_KHR,
            c.EGL_SURFACE_TYPE,    c.EGL_WINDOW_BIT,
            c.EGL_RED_SIZE,        8,
            c.EGL_GREEN_SIZE,      8,
            c.EGL_BLUE_SIZE,       8,
            c.EGL_ALPHA_SIZE,      0,
            c.EGL_DEPTH_SIZE,      0,
            c.EGL_NONE,
        };
        var n: c.EGLint = 0;
        if (c.eglChooseConfig(g.display, &attribs, &g.config, 1, &n) == 0 or n == 0) return error.Egl;
        const context_attribs = [_]c.EGLint{ c.EGL_CONTEXT_MAJOR_VERSION, 3, c.EGL_CONTEXT_MINOR_VERSION, 2, c.EGL_NONE };
        g.context = c.eglCreateContext(g.display, g.config, null, &context_attribs);
        if (g.context == null) return error.Egl;
    }

    fn build(g: *Gpu) !void {
        readExperiment();
        g.prog = try program(gu.vertex_src, switch (exp) {
            2 => trivial_src,
            5 => varyings_src,
            6 => gu.fragment_nosq,
            7 => gu.fragment_noglass,
            8 => fragment_nopow,
            9 => fragment_noarc,
            else => gu.fragment_src,
        });
        g.u_screen = c.glGetUniformLocation(g.prog, "u_screen");
        g.u_fade = c.glGetUniformLocation(g.prog, "u_fade");
        g.u_atlas = c.glGetUniformLocation(g.prog, "u_atlas");
        g.u_blur = c.glGetUniformLocation(g.prog, "u_blur");
        g.u_fc = c.glGetUniformLocation(g.prog, "u_fc");
        g.u_bg_luma = c.glGetUniformLocation(g.prog, "u_bg_luma");
        g.fill_prog = try program(gu.vertex_src, gu.fill_fs);
        g.fill_screen = c.glGetUniformLocation(g.fill_prog, "u_screen");
        g.fill_fade = c.glGetUniformLocation(g.fill_prog, "u_fade");
        g.fill_fc = c.glGetUniformLocation(g.fill_prog, "u_fc");
        g.fill_blur = c.glGetUniformLocation(g.fill_prog, "u_blur");
        g.sh_prog = try program(gu.vertex_src, shadow_fs);
        g.sh_screen = c.glGetUniformLocation(g.sh_prog, "u_screen");
        g.sh_fade = c.glGetUniformLocation(g.sh_prog, "u_fade");
        g.sh_fc = c.glGetUniformLocation(g.sh_prog, "u_fc");

        g.down_prog = try program(gu.fs_tri_vs, gu.kawase_down_fs);
        g.down_tex = c.glGetUniformLocation(g.down_prog, "u_tex");
        g.down_hp = c.glGetUniformLocation(g.down_prog, "u_hp");
        g.up_prog = try program(gu.fs_tri_vs, gu.kawase_up_fs);
        g.up_tex = c.glGetUniformLocation(g.up_prog, "u_tex");
        g.up_hp = c.glGetUniformLocation(g.up_prog, "u_hp");
        g.back_prog = try program(gu.fs_tri_vs, gu.backdrop_fs);
        g.back_top = c.glGetUniformLocation(g.back_prog, "u_top");
        g.back_bottom = c.glGetUniformLocation(g.back_prog, "u_bottom");
        g.back_pool = c.glGetUniformLocation(g.back_prog, "u_pool");
        g.back_pool_col = c.glGetUniformLocation(g.back_prog, "u_pool_col");
        g.back_ratio = c.glGetUniformLocation(g.back_prog, "u_ratio");
        g.back_alpha = c.glGetUniformLocation(g.back_prog, "u_alpha");
        g.blit_prog = try program(gu.fs_tri_vs, gu.room_blit_fs);
        g.blit_tex = c.glGetUniformLocation(g.blit_prog, "u_tex");
        g.blit_alpha = c.glGetUniformLocation(g.blit_prog, "u_alpha");
        c.glGenVertexArrays(1, &g.empty_vao);

        c.glGenVertexArrays(1, &g.vao);
        c.glBindVertexArray(g.vao);
        const quad = [_]f32{ 0, 0, 1, 0, 0, 1, 1, 1 };
        c.glGenBuffers(1, &g.quad_vbo);
        c.glBindBuffer(c.GL_ARRAY_BUFFER, g.quad_vbo);
        c.glBufferData(c.GL_ARRAY_BUFFER, @sizeOf(@TypeOf(quad)), &quad, c.GL_STATIC_DRAW);
        c.glEnableVertexAttribArray(0);
        c.glVertexAttribPointer(0, 2, c.GL_FLOAT, c.GL_FALSE, 0, null);

        c.glGenBuffers(1, &g.inst_vbo);
        c.glBindBuffer(c.GL_ARRAY_BUFFER, g.inst_vbo);
        const ring_bytes = @sizeOf(Instance) * max_instances * ring_parts;
        g.mapped = null;
        const storage: c.PFNGLBUFFERSTORAGEEXTPROC = @ptrCast(c.eglGetProcAddress("glBufferStorageEXT"));
        if (storage != null and exp != 14) {
            const flags = c.GL_MAP_WRITE_BIT | MAP_PERSISTENT | MAP_COHERENT;
            storage.?(c.GL_ARRAY_BUFFER, ring_bytes, null, flags);
            if (c.glMapBufferRange(c.GL_ARRAY_BUFFER, 0, ring_bytes, flags)) |p| g.mapped = @ptrCast(p);
        }
        if (g.mapped == null) c.glBufferData(c.GL_ARRAY_BUFFER, ring_bytes, null, c.GL_DYNAMIC_DRAW);
        log.info("gpu: instance ring {d} KiB, {s}", .{ ring_bytes / 1024, if (g.mapped != null) "persistently mapped" else "mapped per frame" });
        // The instance attributes share binding 1 (GLES 3.1 separate attribute format), so a
        // draw of a slice moves all seven with one glBindVertexBuffer.
        for (0..7) |i| {
            const loc: c.GLuint = @intCast(i + 1);
            c.glEnableVertexAttribArray(loc);
            c.glVertexAttribFormat(loc, 4, c.GL_FLOAT, c.GL_FALSE, @intCast(i * 16));
            c.glVertexAttribBinding(loc, 1);
        }
        c.glVertexBindingDivisor(1, 1);
        c.glBindVertexBuffer(1, g.inst_vbo, 0, @sizeOf(Instance));

        c.glEnable(c.GL_BLEND);
        c.glBlendFunc(c.GL_ONE, c.GL_ONE_MINUS_SRC_ALPHA);
        c.glDisable(c.GL_DEPTH_TEST);
        c.glDisable(c.GL_DITHER);

        const ext_raw = c.glGetString(c.GL_EXTENSIONS);
        const ext: [*:0]const u8 = if (ext_raw != null) @ptrCast(ext_raw) else "";
        g.timer = std.mem.indexOf(u8, std.mem.span(ext), "GL_EXT_disjoint_timer_query") != null;
        if (g.timer) c.glGenQueries(queries, &g.query);
        const r_raw = c.glGetString(c.GL_RENDERER);
        const v_raw = c.glGetString(c.GL_VERSION);
        const renderer: [*:0]const u8 = if (r_raw != null) @ptrCast(r_raw) else "?";
        const version: [*:0]const u8 = if (v_raw != null) @ptrCast(v_raw) else "?";
        log.info("gpu: {s}, {s}, GPU timer {s}", .{ renderer, version, if (g.timer) "on" else "unavailable" });
    }

    /// The text atlas: one R8 texture, `w` × `h`.
    pub fn uploadAtlas(g: *Gpu, pixels: []const u8, w: u32, h: u32) void {
        if (g.atlas == 0) c.glGenTextures(1, &g.atlas);
        c.glActiveTexture(c.GL_TEXTURE0);
        c.glBindTexture(c.GL_TEXTURE_2D, g.atlas);
        c.glPixelStorei(c.GL_UNPACK_ALIGNMENT, 1);
        c.glTexImage2D(c.GL_TEXTURE_2D, 0, c.GL_R8, @intCast(w), @intCast(h), 0, c.GL_RED, c.GL_UNSIGNED_BYTE, pixels.ptr);
        c.glTexParameteri(c.GL_TEXTURE_2D, c.GL_TEXTURE_MIN_FILTER, c.GL_LINEAR);
        c.glTexParameteri(c.GL_TEXTURE_2D, c.GL_TEXTURE_MAG_FILTER, c.GL_LINEAR);
        c.glTexParameteri(c.GL_TEXTURE_2D, c.GL_TEXTURE_WRAP_S, c.GL_CLAMP_TO_EDGE);
        c.glTexParameteri(c.GL_TEXTURE_2D, c.GL_TEXTURE_WRAP_T, c.GL_CLAMP_TO_EDGE);
        g.atlas_w = w;
        g.atlas_h = h;
    }

    fn bindInstSlice(g: *Gpu, first: usize) void {
        c.glBindVertexArray(g.vao);
        c.glBindVertexBuffer(1, g.inst_vbo, @intCast((g.ring_i * max_instances + first) * @sizeOf(Instance)), @sizeOf(Instance));
    }

    /// One Kawase step: `src` texture into framebuffer `dst` (both indices into fbo/tex).
    fn kawase(g: *Gpu, up: bool, src: usize, dst: usize, offset: f32) void {
        const ss = g.levelSize(src);
        const ds = g.levelSize(dst);
        c.glBindFramebuffer(c.GL_FRAMEBUFFER, g.fbo[dst]);
        // Every pixel is overwritten: tell the tiler not to load the old contents.
        const attachment = [_]c.GLenum{c.GL_COLOR_ATTACHMENT0};
        c.glInvalidateFramebuffer(c.GL_FRAMEBUFFER, 1, &attachment);
        c.glViewport(0, 0, ds[0], ds[1]);
        g.scissorLevel(dst);
        c.glUseProgram(if (up) g.up_prog else g.down_prog);
        c.glUniform1i(if (up) g.up_tex else g.down_tex, 1);
        c.glUniform2f(if (up) g.up_hp else g.down_hp, offset / @as(f32, @floatFromInt(ss[0])), offset / @as(f32, @floatFromInt(ss[1])));
        c.glBindTexture(c.GL_TEXTURE_2D, g.tex[src]);
        c.glDrawArrays(c.GL_TRIANGLES, 0, 3);
    }

    fn drawAmbient(g: *Gpu, a: *const gu.Ambient, alpha: f32) void {
        c.glUseProgram(g.back_prog);
        c.glUniform3fv(g.back_top, 1, &a.top);
        c.glUniform3fv(g.back_bottom, 1, &a.bottom);
        c.glUniform4fv(g.back_pool, 3, &a.pool[0][0]);
        c.glUniform3fv(g.back_pool_col, 3, &a.pool_col[0][0]);
        c.glUniform1f(g.back_ratio, a.ratio);
        c.glUniform1f(g.back_alpha, alpha);
        c.glBindVertexArray(g.empty_vao);
        c.glDrawArrays(c.GL_TRIANGLES, 0, 3);
    }

    fn bindUiProgram(g: *Gpu, fade: [4]f32, fc: f32, bg_luma: f32) void {
        c.glUseProgram(g.fill_prog);
        c.glUniform2f(g.fill_screen, g.width, g.height);
        c.glUniform4f(g.fill_fade, fade[0], fade[1], fade[2], fade[3]);
        c.glUniform1f(g.fill_fc, fc);
        c.glUniform1i(g.fill_blur, 1);
        c.glUseProgram(g.sh_prog);
        // The vertex stage's u_screen too: it is the same shader, linked twice.
        c.glUniform2f(g.sh_screen, g.width, g.height);
        c.glUniform4f(g.sh_fade, fade[0], fade[1], fade[2], fade[3]);
        c.glUniform1f(g.sh_fc, fc);
        c.glUseProgram(g.prog);
        c.glUniform2f(g.u_screen, g.width, g.height);
        c.glUniform4f(g.u_fade, fade[0], fade[1], fade[2], fade[3]);
        c.glUniform1f(g.u_fc, fc);
        c.glUniform1f(g.u_bg_luma, bg_luma);
        c.glUniform1i(g.u_atlas, 0);
        c.glUniform1i(g.u_blur, 1);
        c.glActiveTexture(c.GL_TEXTURE0);
        c.glBindTexture(c.GL_TEXTURE_2D, g.atlas);
    }

    fn programFor(g: *const Gpu, it: Instance) c.GLuint {
        const kind: u8 = @intFromFloat(it.params[1] + 0.5);
        return switch (kind) {
            @intFromEnum(Kind.shadow) => if (exp == 12) g.prog else g.sh_prog,
            else => g.prog,
        };
    }

    /// Draws instances [from, to) in order, switching to the lean shadow program for each run
    /// of shadows (painter's order is kept: runs are drawn one after another). Leaves the uber
    /// program bound.
    fn drawSlice(g: *Gpu, batch: *const Batch, from: usize, to: usize, blur: usize) u32 {
        if (to <= from) return 0;
        c.glActiveTexture(c.GL_TEXTURE1);
        c.glBindTexture(c.GL_TEXTURE_2D, g.tex[blur]);
        var calls: u32 = 0;
        var i = from;
        var bound: c.GLuint = g.prog;
        while (i < to) {
            const p = g.programFor(batch.items[i]);
            var j = i + 1;
            while (j < to and g.programFor(batch.items[j]) == p) j += 1;
            if (p != bound) c.glUseProgram(p);
            bound = p;
            g.bindInstSlice(i);
            c.glDrawArraysInstanced(c.GL_TRIANGLE_STRIP, 0, 4, @intCast(j - i));
            calls += 1;
            i = j;
        }
        if (bound != g.prog) c.glUseProgram(g.prog);
        return calls;
    }

    /// Draws the batch onto a cleared screen. With `snapshotBlur` splits, the blurred backdrops
    /// are made first (see `fbo`), then the screen is drawn in one pass, each slice sampling the
    /// blur of everything before it.
    pub fn render(g: *Gpu, batch: *const Batch, clear: Color, fade: [4]f32) void {
        const t0 = log.now();
        g.readTimer();
        const t1 = log.now();
        const timing = g.timer and !g.query_used[g.query_next];
        if (timing) c.glBeginQuery(TIME_ELAPSED, g.query[g.query_next]);

        const w_i: i32 = @intFromFloat(g.width);
        const h_i: i32 = @intFromFloat(g.height);
        // Upload the frame's instances once, into the ring part the GPU finished with.
        c.glBindVertexArray(g.vao);
        c.glBindBuffer(c.GL_ARRAY_BUFFER, g.inst_vbo);
        g.ring_i = (g.ring_i + 1) % ring_parts;
        if (g.fences[g.ring_i]) |sync| {
            // Three frames back: done long ago, unless the GPU is far behind.
            _ = c.glClientWaitSync(sync, 0, 100 * std.time.ns_per_ms);
            c.glDeleteSync(sync);
            g.fences[g.ring_i] = null;
        }
        const bytes = @sizeOf(Instance) * batch.len;
        const part: c.GLintptr = @intCast(g.ring_i * max_instances * @sizeOf(Instance));
        if (g.mapped) |m| {
            const at: usize = @intCast(part);
            @memcpy(m[at..][0..bytes], std.mem.sliceAsBytes(batch.items[0..batch.len]));
        } else if (bytes > 0) {
            const access = c.GL_MAP_WRITE_BIT | c.GL_MAP_INVALIDATE_RANGE_BIT | c.GL_MAP_UNSYNCHRONIZED_BIT;
            if (c.glMapBufferRange(c.GL_ARRAY_BUFFER, part, @intCast(bytes), access)) |p| {
                @memcpy(@as([*]u8, @ptrCast(p))[0..bytes], std.mem.sliceAsBytes(batch.items[0..batch.len]));
                _ = c.glUnmapBuffer(c.GL_ARRAY_BUFFER);
            } else c.glBufferSubData(c.GL_ARRAY_BUFFER, part, @intCast(bytes), &batch.items);
        }
        const t2 = log.now();

        const bg_luma = 0.2126 * clear[0] + 0.7152 * clear[1] + 0.0722 * clear[2];
        var calls: u32 = 0;
        const splits = if (g.fbo[0] != 0 and exp != 10) batch.split_len else 0;
        var passes: u32 = 0;
        // 1. The blurred backdrops, each from a quarter-size redraw of what lies under it.
        for (0..splits) |k| {
            const end = @min(batch.splits[k], batch.len);
            // Only what the glass after this split shows is blurred (all of it under a
            // backdrop); with no glass there, this blur is never read, so it is not made.
            const next = if (k + 1 < splits) @min(batch.splits[k + 1], batch.len) else batch.len;
            const area: [4]i32 = if (k == 0 and batch.backdrop > 0.002) .{ 0, 0, w_i, h_i } else glassArea(batch, end, next, w_i, h_i) orelse continue;
            g.blur_area = area;
            // The same backdrop as last frame (what lies under the area, and the blur below
            // it): the blur already made still holds.
            const whole = k == 0 and batch.backdrop > 0.002;
            const hash = backdropHash(batch, end, if (whole) null else .{ end, next }, area, clear, fade, if (k > 0) g.blur_hash[k - 1] else 0, g.fbo_w);
            if (hash == g.blur_hash[k] and exp != 17) {
                g.blurs_reused += 1;
                continue;
            }
            g.blur_hash[k] = hash;
            // Split 0 with an analytical room: draw the smooth room straight into `fbo[3]` at 1/4
            // size — no Kawase blur chain needed because the room is already smooth.
            if (k == 0 and batch.ambient != null) {
                const amb = &batch.ambient.?;
                const low = g.levelSize(3);
                c.glBindFramebuffer(c.GL_FRAMEBUFFER, g.fbo[3]);
                const att = [_]c.GLenum{c.GL_COLOR_ATTACHMENT0};
                c.glInvalidateFramebuffer(c.GL_FRAMEBUFFER, 1, &att);
                c.glViewport(0, 0, low[0], low[1]);
                c.glDisable(c.GL_BLEND);
                g.drawAmbient(amb, 1.0);
                c.glEnable(c.GL_BLEND);
                calls += 1;
                passes += 1;
                continue;
            }
            c.glEnable(c.GL_SCISSOR_TEST);
            const low = g.levelSize(0);
            c.glBindFramebuffer(c.GL_FRAMEBUFFER, g.fbo[0]);
            c.glViewport(0, 0, low[0], low[1]);
            g.scissorLevel(0);
            c.glClearColor(clear[0], clear[1], clear[2], 1);
            c.glClear(c.GL_COLOR_BUFFER_BIT);
            if (batch.ambient) |*amb| if (batch.backdrop > 0.002) {
                g.drawAmbient(amb, @min(batch.backdrop, 1));
                calls += 1;
            };
            g.bindUiProgram(fade, 4, bg_luma);
            const prev = if (k > 0) @min(batch.splits[k - 1], end) else 0;
            const start_slice = if (batch.ambient != null) @max(batch.low_only, prev) else prev;
            if (batch.ambient == null) calls += g.drawSlice(batch, 0, prev, 3);
            calls += g.drawSlice(batch, start_slice, end, 3 + (if (k > 0) k - 1 else 0));
            c.glDisable(c.GL_BLEND);
            c.glBindVertexArray(g.empty_vao);
            c.glActiveTexture(c.GL_TEXTURE1);
            if (k == 1 or (k == 0 and batch.ambient == null)) {
                // Deeper 1/32 pyramid for floating chrome so text underneath melts into velvet bokeh.
                g.kawase(false, 0, 1, 1.0);
                g.kawase(false, 1, 2, 1.0);
                g.kawase(false, 2, 5, 1.0);
                g.kawase(true, 5, 2, 1.0);
                g.kawase(true, 2, 1, 1.0);
                g.kawase(true, 1, 3 + k, 1.0);
                calls += 6;
                passes += 7;
            } else {
                g.kawase(false, 0, 1, 1.0);
                g.kawase(false, 1, 2, 1.0);
                g.kawase(true, 2, 1, 1.0);
                g.kawase(true, 1, 3 + k, 1.0);
                calls += 4;
                passes += 5;
            }
            c.glEnable(c.GL_BLEND);
            c.glDisable(c.GL_SCISSOR_TEST);
        }
        g.blur_passes = passes;
        const t3 = log.now();

        // 2. The screen, in one pass.
        c.glBindFramebuffer(c.GL_FRAMEBUFFER, 0);
        c.glViewport(0, 0, w_i, h_i);
        c.glClearColor(clear[0], clear[1], clear[2], 1);
        c.glClear(c.GL_COLOR_BUFFER_BIT);
        const ta = log.now();
        const hidden = @min(batch.hidden, batch.len);
        if (splits > 0 and batch.ambient != null and batch.backdrop > 0.002 and hidden == 0) {
            // Blit the cached 1/4-res analytical room (already smooth) with 1/2 LSB dither:
            // 1 texture read/px instead of 3 exp2() × 2.59M px on Adreno 610.
            c.glUseProgram(g.blit_prog);
            c.glUniform1i(g.blit_tex, 1);
            c.glUniform1f(g.blit_alpha, @min(batch.backdrop, 1));
            c.glActiveTexture(c.GL_TEXTURE1);
            c.glBindTexture(c.GL_TEXTURE_2D, g.tex[3]);
            c.glBindVertexArray(g.empty_vao);
            c.glDrawArrays(c.GL_TRIANGLES, 0, 3);
            calls += 1;
        }
        g.bindUiProgram(fade, 1, bg_luma);
        const tb = log.now();
        var cursor: usize = @max(hidden, if (splits > 0) @min(batch.low_only, batch.splits[0]) else 0);
        for (0..splits + 1) |k| {
            const end = if (k < splits) @min(batch.splits[k], batch.len) else batch.len;
            calls += g.drawSlice(batch, cursor, end, 3 + (if (k > 0) k - 1 else 0));
            cursor = @max(cursor, end);
        }
        g.draw_calls = calls;
        if (g.fences[g.ring_i]) |old| c.glDeleteSync(old);
        g.fences[g.ring_i] = c.glFenceSync(c.GL_SYNC_GPU_COMMANDS_COMPLETE, 0);
        const t4 = log.now();
        g.t_sum[0] += t1 - t0;
        g.t_sum[1] += t2 - t1;
        g.t_sum[2] += t3 - t2;
        g.t_sum[3] += t4 - t3;
        g.t_scr[0] += ta - t3;
        g.t_scr[1] += tb - ta;
        g.t_scr[2] += t4 - tb;

        if (timing) {
            c.glEndQuery(TIME_ELAPSED);
            g.query_used[g.query_next] = true;
            g.query_next = (g.query_next + 1) % queries;
        }
    }

    pub fn present(g: *Gpu) void {
        const t = log.now();
        _ = c.eglSwapBuffers(g.display, g.surface);
        g.t_sum[4] += log.now() - t;
    }

    /// Collects finished GPU timings (a few frames behind, never waiting).
    fn readTimer(g: *Gpu) void {
        if (!g.timer) return;
        var disjoint: c.GLint = 0;
        c.glGetIntegerv(GPU_DISJOINT, &disjoint);
        for (0..queries) |k| {
            const i = (g.query_next + k) % queries;
            if (!g.query_used[i]) continue;
            var available: c.GLuint = 0;
            c.glGetQueryObjectuiv(g.query[i], c.GL_QUERY_RESULT_AVAILABLE, &available);
            if (available == 0) continue;
            var ns: c.GLuint = 0;
            c.glGetQueryObjectuiv(g.query[i], c.GL_QUERY_RESULT, &ns);
            g.query_used[i] = false;
            if (disjoint == 0) {
                g.gpu_ns = ns;
                g.gpu_fresh = true;
            }
        }
    }

    pub fn glErrors(g: *Gpu) u32 {
        _ = g;
        var n: u32 = 0;
        while (c.glGetError() != c.GL_NO_ERROR) : (n += 1) if (n > 16) break;
        return n;
    }
};

fn makeFbo(tex: *c.GLuint, w: i32, h: i32) c.GLuint {
    var fbo: c.GLuint = 0;
    c.glGenTextures(1, tex);
    c.glBindTexture(c.GL_TEXTURE_2D, tex.*);
    c.glTexImage2D(c.GL_TEXTURE_2D, 0, c.GL_RGBA8, w, h, 0, c.GL_RGBA, c.GL_UNSIGNED_BYTE, null);
    c.glTexParameteri(c.GL_TEXTURE_2D, c.GL_TEXTURE_MIN_FILTER, c.GL_LINEAR);
    c.glTexParameteri(c.GL_TEXTURE_2D, c.GL_TEXTURE_MAG_FILTER, c.GL_LINEAR);
    c.glTexParameteri(c.GL_TEXTURE_2D, c.GL_TEXTURE_WRAP_S, c.GL_CLAMP_TO_EDGE);
    c.glTexParameteri(c.GL_TEXTURE_2D, c.GL_TEXTURE_WRAP_T, c.GL_CLAMP_TO_EDGE);
    c.glGenFramebuffers(1, &fbo);
    c.glBindFramebuffer(c.GL_FRAMEBUFFER, fbo);
    c.glFramebufferTexture2D(c.GL_FRAMEBUFFER, c.GL_COLOR_ATTACHMENT0, c.GL_TEXTURE_2D, tex.*, 0);
    return fbo;
}

fn compile(kind: c.GLenum, src: [*:0]const u8) !c.GLuint {
    const s = c.glCreateShader(kind);
    const srcs = [_][*c]const u8{src};
    c.glShaderSource(s, 1, &srcs, null);
    c.glCompileShader(s);
    return s;
}

fn program(vs_src: [*:0]const u8, fs_src: [*:0]const u8) !c.GLuint {
    const vs = try compile(c.GL_VERTEX_SHADER, vs_src);
    const fs = try compile(c.GL_FRAGMENT_SHADER, fs_src);
    const p = c.glCreateProgram();
    c.glAttachShader(p, vs);
    c.glAttachShader(p, fs);
    c.glLinkProgram(p);
    // Checked once, at link (not after each compile, which would stall the pipeline).
    var ok: c.GLint = 0;
    c.glGetProgramiv(p, c.GL_LINK_STATUS, &ok);
    if (ok == 0) {
        var buf: [2048]u8 = undefined;
        var len: c.GLsizei = 0;
        for ([_]c.GLuint{ vs, fs }) |s| {
            c.glGetShaderInfoLog(s, buf.len, &len, &buf);
            if (len > 0) log.err("gpu: shader: {s}", .{buf[0..@intCast(len)]});
        }
        c.glGetProgramInfoLog(p, buf.len, &len, &buf);
        log.err("gpu: link: {s}", .{buf[0..@intCast(len)]});
        return error.Shader;
    }
    c.glDeleteShader(vs);
    c.glDeleteShader(fs);
    return p;
}

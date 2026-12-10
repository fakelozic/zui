//! Frosted Glass v3 for Tempo: drop-in shaders, material tokens and the crispness fixes, ready
//! to wire into gpu.zig / theme.zig / ui.zig / text.zig / raster.zig. Nothing imports this file
//! yet; it compiles and tests on its own (`zig test src/glass_upgrade.zig`).
//!
//! What was wrong (v2 screenshots `r2-focus-frost.png`, `r1-tasks-frost.png`, and the code)
//! ----------------------------------------------------------------------------------------
//! - The room: four `erf2` shadow orbs at 32-62% alpha in full accent chroma (vermilion, ocean,
//!   amber, sage) read as muddy orange/purple blobs. They are drawn only into the 1/4-size blur
//!   source (`markLowOnly`), twice (once per split), so the orbs cost ~1/8 of a screen of erf
//!   maths, not a full screen. The bigger fixed costs are a whole extra Dual-Kawase chain to blur
//!   a backdrop that is already soft, and a full-screen blit of that blur.
//! - Glass: a uniform 1 px white rim at 30% all round plus a 16% milky tint is 2014 "wireframe"
//!   glassmorphism, and floating chrome (nav pill, perf HUD, menus) used the same thin material
//!   as cards, so content behind it stayed readable through it. Note the HUD in
//!   `r2-focus-frost.png` was also caught mid-fade: `Batch.glass` multiplies the whole pane,
//!   blur included, by `b.opacity`, so at k≈0.3 the dial shows straight through.
//! - Text: `Text.draw` rounds the pen, but `Batch.mapRect` then adds `dx` (tab slide) and the
//!   scroll offset, which are fractional, so glyph quads land between pixels and the bilinear
//!   atlas read smears every glyph by up to half a pixel. That is the blur seen on scrolled text.
//!
//! Two corrections to the brief, after reading the code and the GLSL ES 3.20 spec
//! ----------------------------------------------------------------------------
//! - The blur chain is **already** 1/4 → 1/8 → 1/16 → 1/8 → 1/4 (`Gpu.levelSize`, `render`).
//!   "Stronger" here means a deeper chain for floating chrome only (1/32, 33×75 px: ~2.5k pixels,
//!   2 extra passes) and no chain at all for the backdrop (see integration step 3).
//! - `uniform mediump sampler2D` does not quantise UVs: in GLSL ES a sampler's precision
//!   qualifier sets the precision of the value a texture call returns, not of its coordinates.
//!   The atlas UV is `q / textureSize(...)` with `q` a highp varying, so it is already highp.
//!   `highp sampler2D` below is harmless belt and braces; the real text fix is the integer snap
//!   (integration step 2).
//! - `smoothstep(0.35, -0.95, x)` (edges reversed) is undefined in GLSL ES (the spec's
//!   smoothstep entry: "Results are undefined if edge0 >= edge1"). The rim uses
//!   `1.0 - smoothstep(-0.95, 0.35, x)`, which is the intended curve.
//! - Two glass levels can't be told apart by tint alpha: paper *surface* (0.78) and frosted
//!   *chrome* (0.80) are 0.02 apart, and a theme switch animates alpha through every value in
//!   between. The level is the flag pair `glass | gradient` (`flag_chrome`, 12) instead: a glass
//!   pane never had a gradient, so it costs no instance bytes and no threshold.
//!
//! The design
//! ----------
//! - **Room** (`backdrop_fs`): an obsidian-slate vertical gradient, three soft low-chroma light
//!   pools (Gaussian, `exp2`, no erf) and a faint vignette, with ±½ LSB interleaved-gradient
//!   dither (GL_DITHER is off, and an 8-bit dark gradient bands visibly). The pools take the
//!   session's colour: Focus a deep ember, Short break deep botanical teal, Long break deep
//!   twilight sapphire, blended by the mode weights. Static: nothing moves unless the mode does,
//!   so it never keeps the app drawing (battery).
//! - **Surface glass** (cards, dial plate, task groups): smoked frost, vibrancy 1.15, a delicate
//!   inner sheen that fades out ~16 px below the top edge.
//! - **Chrome glass** (nav pill, menus, Quick-Add sheet, perf HUD, reminder banner): denser
//!   velvet frost over the deeper blur, vibrancy 1.06, so whatever scrolls under it melts into
//!   bokeh and the text on it stays crisp.
//! - **Rim**: a top-lit bevel, full strength along the top curve down to 18% at the sides and
//!   bottom, composited source-over the frost inside the shader (never a separate blended pass,
//!   so no doubled or punched-through halo at the rim).
//! - **AA**: `aa(d) = smoothstep(-0.55, 0.55, -d)` on every SDF edge (rects, circles, arcs, lines,
//!   triangles), computed from highp distances at the exact pixel centre (`gl_FragCoord`).
//!
//! GPU cost (1080×2400, Adreno 610). Estimates, not measurements; measure with the in-app GPU
//! timer before and after (`perf` HUD), e.g. by adding a `debug.tempo.exp` case per change.
//! - Full-res `backdrop_fs`: 2.59 Mpx × (~30 ALU incl. 3 `exp2`, no texture). It replaces the
//!   current full-screen blit (1 texture read/pixel). Expect ≈0.3-0.5 ms; the blit it replaces
//!   was ≈0.2-0.3 ms.
//! - Removed: one whole Dual-Kawase chain (4 passes) and the orb instances in both 1/4-size
//!   redraws. Added: `backdrop_fs` at 1/4 size twice (2 × 162k px) and two 1/32 steps.
//!   `cost_pixels` below has the exact pixel counts (tested).
//!
//! One token differs from the brief: frosted surface glass is `rgba(34, 40, 54, 0.50)`, not
//! `rgba(20, 24, 34, 0.56)`. Rendered, the brief's tint sat darker than the lit room, so cards
//! read as holes in it; the lighter, thinner smoke lifts them and lets the mode's colour through.
//! Text on it still clears AA over the room's brightest spot (tested).
//!
//! Verified off-device (2026-12-10): `zig test` (this file's tests); every program compiled and
//! linked by glslangValidator 16.6 (ESSL 3.20), NVIDIA's GLES 3.2 driver and Mesa 26.2 llvmpipe
//! (GLES 3.2), with every uniform gpu.zig looks up active; and a Focus/Short/Long screen rendered
//! on llvmpipe through integration steps 3-4 (room, surface glass, content blur to 1/32, chrome).
//! Not verifiable off-device: Adreno's fp16 `mediump` behaviour and the GPU times above.

const std = @import("std");
const color = @import("color.zig");
const theme = @import("theme.zig");
const Color = color.Color;
const hex = color.hex;

// ---------------------------------------------------------------------------------------------
// Instance flags (gpu.zig's `flag_*`): chrome glass is glass + gradient, a pair no pane used.

pub const flag_squircle: f32 = 1;
pub const flag_fade: f32 = 2;
pub const flag_gradient: f32 = 4;
pub const flag_glass: f32 = 8;
pub const flag_chrome: f32 = flag_glass + flag_gradient;

// ---------------------------------------------------------------------------------------------
// Glass material tokens.

pub const Glass = struct {
    /// Straight-alpha tints: cards, dial plate, task groups.
    surface: Color,
    /// Straight-alpha tint for everything floating: nav pill, menus, sheet, perf HUD, banner.
    chrome: Color,
    /// The rim's colour at the top bevel; the shader fades it to 18% along sides and bottom.
    rim: Color,
    /// The rim's width, dp.
    rim_dp: f32,
};

fn rgba(r: u8, g: u8, b: u8, a: f32) Color {
    return .{ @as(f32, @floatFromInt(r)) / 255.0, @as(f32, @floatFromInt(g)) / 255.0, @as(f32, @floatFromInt(b)) / 255.0, a };
}

pub const glass_paper: Glass = .{
    .surface = rgba(252, 250, 246, 0.78),
    .chrome = rgba(254, 252, 249, 0.88),
    .rim = .{ 1, 1, 1, 0.90 },
    .rim_dp = 0.75,
};

/// Warm carbon, not the frosted slate: Dark's surfaces are warm (`0x1D1A16`), and a cool slate
/// pane over them reads as a mismatched sticker. Same density as the frosted chrome (0.80+).
pub const glass_dark: Glass = .{
    .surface = rgba(29, 26, 22, 0.62),
    .chrome = rgba(24, 22, 19, 0.82),
    .rim = .{ 1.0, 0.98, 0.95, 0.20 },
    .rim_dp = 0.75,
};

pub const glass_frosted: Glass = .{
    .surface = rgba(34, 40, 54, 0.50),
    .chrome = rgba(15, 19, 28, 0.80),
    .rim = .{ 1, 1, 1, 0.26 },
    .rim_dp = 0.75,
};

/// Blend across the themes like `theme.at`: 0 paper, 1 dark, 2 frosted.
pub fn glassAt(t: f32) Glass {
    if (t <= 1.0) return mixGlass(&glass_paper, &glass_dark, std.math.clamp(t, 0, 1));
    return mixGlass(&glass_dark, &glass_frosted, std.math.clamp(t - 1.0, 0, 1));
}

fn mixGlass(a: *const Glass, b: *const Glass, t: f32) Glass {
    return .{
        .surface = color.mix(a.surface, b.surface, t),
        .chrome = color.mix(a.chrome, b.chrome, t),
        .rim = color.mix(a.rim, b.rim, t),
        .rim_dp = a.rim_dp + (b.rim_dp - a.rim_dp) * t,
    };
}

/// The refined Frosted palette: deeper obsidian slate, `glass_tint`/`glass_rim` are now the
/// surface material (theme.zig keeps the same field names, so `card` needs no change).
pub const frosted: theme.Palette = .{
    .bg = hex(0x0B0E15),
    .surface = hex(0x171D29),
    .sunken = hex(0x0F131C),
    .ink = hex(0xF2F5FA),
    .muted = hex(0xA6B1C3),
    .faint = hex(0x3B4557),
    .track = hex(0x232B3A),
    .shadow = .{ 0.0, 0.01, 0.03, 1 },
    .inverse = hex(0xEEF2F8),
    .inverse_ink = hex(0x111620),
    .danger = hex(0xFF8A80),
    .amber = hex(0xF5B95A),
    .glass_tint = glass_frosted.surface,
    .glass_rim = glass_frosted.rim,
    .accent = .{ hex(0xFF7A52), hex(0x5AD09E), hex(0x7EA8FF) },
    .on_accent = hex(0x0E121B),
};

// ---------------------------------------------------------------------------------------------
// The ambient room behind Frosted glass.

/// Uniforms for `backdrop_fs`, ready for `glUniform3fv` / `glUniform4fv`.
pub const Ambient = extern struct {
    top: [3]f32,
    bottom: [3]f32,
    /// Per pool: centre x, y (0..1 of the screen, y down), 1/r² (r in screen widths), strength.
    pool: [3][4]f32,
    /// Per pool: the light it adds (sRGB, additive).
    pool_col: [3][3]f32,
    /// Screen height / width (pools stay round on any aspect).
    ratio: f32,
};

const Pool = struct { x: f32, y: f32, r: f32, s: f32 };

/// Where the light falls: behind the dial's upper left (the key), the right edge (fill), the
/// lower left (bounce). Shared by all modes so a mode change only recolours the room.
const pools = [3]Pool{
    .{ .x = 0.16, .y = 0.30, .r = 0.80, .s = 1.0 },
    .{ .x = 0.98, .y = 0.56, .r = 0.72, .s = 1.0 },
    .{ .x = 0.22, .y = 0.94, .r = 0.66, .s = 1.0 },
};

/// Per mode (focus, short, long): the three pools' light, restrained (max channel ≤ 0.21).
const mode_light = [3][3][3]f32{
    // Focus: deep ember key, plum-slate fill, warm-neutral bounce.
    .{ .{ 0.210, 0.075, 0.040 }, .{ 0.065, 0.055, 0.110 }, .{ 0.080, 0.055, 0.040 } },
    // Short break: deep botanical teal key, teal-slate fill, moss bounce.
    .{ .{ 0.030, 0.150, 0.125 }, .{ 0.035, 0.075, 0.095 }, .{ 0.040, 0.075, 0.060 } },
    // Long break: twilight sapphire key, violet fill, cold-slate bounce.
    .{ .{ 0.050, 0.080, 0.155 }, .{ 0.075, 0.055, 0.100 }, .{ 0.035, 0.050, 0.080 } },
};

const room_top = [3]f32{ 0.031, 0.040, 0.063 };
const room_bottom = [3]f32{ 0.055, 0.068, 0.098 };
const vignette = 0.22;

/// The room's uniforms for mode weights `w` (focus, short, long; they should sum to 1, e.g. the
/// mode-change spring's progress) on a `width` × `height` screen.
pub fn ambient(w: [3]f32, width: f32, height: f32) Ambient {
    var a: Ambient = .{ .top = room_top, .bottom = room_bottom, .pool = undefined, .pool_col = undefined, .ratio = height / @max(width, 1) };
    for (pools, 0..) |p, i| {
        a.pool[i] = .{ p.x, p.y, 1.0 / (p.r * p.r), p.s };
        for (0..3) |ch| a.pool_col[i][ch] = w[0] * mode_light[0][i][ch] + w[1] * mode_light[1][i][ch] + w[2] * mode_light[2][i][ch];
    }
    return a;
}

/// What `backdrop_fs` computes at `uv` (0..1, y down), without the dither: the reference the
/// tests (and contrast checks) use.
pub fn ambientAt(a: *const Ambient, u: f32, v: f32) [3]f32 {
    var c: [3]f32 = undefined;
    for (0..3) |ch| c[ch] = a.top[ch] + (a.bottom[ch] - a.top[ch]) * v;
    for (a.pool, a.pool_col) |p, pc| {
        const dx = u - p[0];
        const dy = (v - p[1]) * a.ratio;
        const k = p[3] * @exp2(-(dx * dx + dy * dy) * p[2]);
        for (0..3) |ch| c[ch] += pc[ch] * k;
    }
    const vx = u - 0.5;
    const vy = v - 0.5;
    const shade = 1 - vignette * (vx * vx + vy * vy);
    for (&c) |*x| x.* *= shade;
    return c;
}

/// What the glass shader shows for a tint (straight alpha) over a backdrop colour, before any
/// sheen: the backdrop made more vivid, then the tint over it.
pub fn frostOver(tint: Color, backdrop: [3]f32, chrome: bool) Color {
    const luma = 0.2126 * backdrop[0] + 0.7152 * backdrop[1] + 0.0722 * backdrop[2];
    const vib: f32 = if (chrome) 1.06 else 1.15;
    var out: Color = .{ 0, 0, 0, 1 };
    for (0..3) |ch| {
        const bg = std.math.clamp(luma + (backdrop[ch] - luma) * vib, 0, 1);
        out[ch] = tint[ch] * tint[3] + bg * (1 - tint[3]);
    }
    return out;
}

/// The rim's strength along the pane, as the shader works it out: 1 along the top curve, 0.28
/// along the bottom. `y` is from the centre, -1 at the top edge and 1 at the bottom.
pub fn rimScale(y: f32) f32 {
    const top = 1 - smoothstep(-0.95, 0.35, y);
    return 0.28 + (1 - 0.28) * top;
}

fn smoothstep(e0: f32, e1: f32, x: f32) f32 {
    const t = std.math.clamp((x - e0) / (e1 - e0), 0, 1);
    return t * t * (3 - 2 * t);
}

// ---------------------------------------------------------------------------------------------
// Crisp text and curves.

/// Text gamma (coverage exponent) for theme `t` (0 paper .. 2 frosted):
/// On light paper, 0.92 gives crisp CoreGraphics-style stem weight; on dark/frosted, 0.58
/// compensates for sRGB framebuffer blending so white-on-dark curves never crush to jaggies.
pub fn textGamma(t: f32) f32 {
    return 0.92 - 0.34 * std.math.clamp(t, 0, 1);
}

/// A glyph quad after `Batch.mapRect`: at scale 1 its top-left goes to a whole pixel, so each
/// atlas texel lands on exactly one pixel (no bilinear smear from fractional scroll or slide).
/// While scaled (press feedback, sheets) it is left alone: the motion hides the softness there.
pub fn snapGlyphRect(m: [4]f32, sx: f32) [4]f32 {
    if (sx != 1) return m;
    return .{ @round(m[0]), @round(m[1]), m[2], m[3] };
}

/// raster.zig's quadratic flattening tolerance. font-rs's `n = 1 + floor((tol·|dev|²)^¼)`
/// segments keep every chord within about 1/(4·√tol) px of the curve, whatever its size:
/// 3.0 gives 0.144 px (facets catch the light on the 200 px timer digits), 14.0 gives 0.067 px
/// for ~2.2× the segments, at bake time only (the atlas is built once at startup).
pub const quad_tolerance: f32 = 14.0;

/// Segments raster.zig cuts a quadratic into, for a given tolerance (its formula).
pub fn quadSegments(p0: [2]f32, p1: [2]f32, p2: [2]f32, tolerance: f32) usize {
    const devx = p0[0] - 2 * p1[0] + p2[0];
    const devy = p0[1] - 2 * p1[1] + p2[1];
    const devsq = devx * devx + devy * devy;
    if (!(devsq >= 0.333)) return 1;
    return 1 + @as(usize, @intFromFloat(@floor(std.math.clamp(@sqrt(@sqrt(tolerance * devsq)), 0, 4096))));
}

// ---------------------------------------------------------------------------------------------
// The blur pyramid, with a 1/32 level for chrome.

/// Pixels of each level on the moto g52 (1080×2400): 1/4, 1/8, 1/16, 1/32.
pub fn levelPixels(w: i32, h: i32, div: i32) i64 {
    return @as(i64, @max(@divFloor(w, div), 1)) * @max(@divFloor(h, div), 1);
}

/// Pixels written per frame by the passes this upgrade adds and removes (see header).
pub const cost_pixels = struct {
    pub const screen: i64 = 1080 * 2400;
    pub const quarter: i64 = 270 * 600;
    pub const eighth: i64 = 135 * 300;
    pub const sixteenth: i64 = 67 * 150;
    pub const thirty_second: i64 = 33 * 75;
    /// The old backdrop chain (down ×2, up ×2), which goes.
    pub const removed_chain: i64 = eighth + sixteenth + eighth + quarter;
    /// The two 1/32 steps chrome gains.
    pub const added_chain: i64 = thirty_second + sixteenth;
};

// ---------------------------------------------------------------------------------------------
// Shaders. `vertex_src` and `fs_tri_vs` are unchanged from gpu.zig (repeated so this set is
// complete and checked together); everything else is new.

pub const vertex_src =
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
    \\    v_a = vec4(i_extra.xy - center, i_extra.z - center.x, i_radii.x);
    \\  }
    \\}
;

pub const fs_tri_vs =
    \\#version 320 es
    \\out vec2 v_uv;
    \\void main() {
    \\  vec2 p = vec2(float((gl_VertexID & 1) * 2), float(gl_VertexID & 2));
    \\  v_uv = p;
    \\  gl_Position = vec4(p * 2.0 - 1.0, 0.0, 1.0);
    \\}
;

/// Shared by the uber shader and `fill_fs`, so a pane's core and its edge bands are the same
/// glass to the bit. Needs `u_screen` and `u_blur` declared before it.
const glass_glsl =
    \\// Edge coverage from a signed distance (pixels, highp, at the pixel centre).
    \\// Constant-slope 1.33 px filter (no smoothstep S-curve steepening) keeps curved pills & arcs silky.
    \\mediump float aa(float d) { return clamp(0.5 - d * 0.75, 0.0, 1.0); }
    \\
    \\// Frosted glass at this pixel: the live blur, a touch more vivid, a sheen just under the
    \\// top bevel when the pane has a rim (`lit`; full-screen scrims don't), then the tint.
    \\// `tint` is premultiplied; `op` fades the whole pane, blur included.
    \\mediump vec4 frost(mediump vec4 tint, vec2 q, vec2 hs, bool chrome, bool lit, vec2 fc, mediump float op) {
    \\  mediump vec3 bg = texture(u_blur, fc / u_screen).rgb;
    \\  mediump float luma = dot(bg, vec3(0.2126, 0.7152, 0.0722));
    \\  bg = clamp(mix(vec3(luma), bg, chrome ? 1.06 : 1.15), 0.0, 1.0);
    \\  mediump vec3 c = tint.rgb + bg * (1.0 - tint.a);
    \\  if (lit) {
    \\    mediump float s = max(1.0 - max(hs.y + q.y, 0.0) * 0.045, 0.0);
    \\    c += vec3((chrome ? 0.055 : 0.04) * (s * s));
    \\  }
    \\  return vec4(c, 1.0) * op;
    \\}
    \\
    \\// The rim's strength: the top bevel catches the light, sides and bottom keep 28% so circles stay whole.
    \\mediump float rimScale(float qy, float hsy) {
    \\  mediump float top = 1.0 - smoothstep(-0.95, 0.35, qy / max(hsy, 1.0));
    \\  return mix(0.28, 1.0, top);
    \\}
    \\
;

const fragment_head =
    \\#version 320 es
    \\
;

const fragment_uniforms =
    \\precision highp float;
    \\precision highp int;
    \\uniform vec2 u_screen;
    \\uniform vec4 u_fade;
    \\// gl_FragCoord to full-resolution pixels: 1, or 4 in the quarter-size blur source pass.
    \\uniform float u_fc;
    \\// Approximate scene background sRGB luma (0..1) for linear-light AA compensation on edges.
    \\uniform mediump float u_bg_luma;
    \\uniform highp sampler2D u_atlas;
    \\uniform mediump sampler2D u_blur;
    \\in vec2 v_q;
    \\flat in vec4 v_a;
    \\flat in highp uvec4 v_b;
    \\out mediump vec4 o;
    \\
;

const fragment_main =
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
    \\    if ((flags & 12u) == 4u) col = mix(col, unpackUnorm4x8(v_b.y), clamp(q.y / (2.0 * v_a.y) + 0.5, 0.0, 1.0));
    \\#ifndef NO_GLASS
    \\    if ((flags & 8u) != 0u) col = frost(col, q, v_a.xy, (flags & 12u) == 12u, v_a.z > 0.0, fc, float(v_b.w >> 8) / 255.0);
    \\#endif
    \\  } else if (kind == 0u) {
    \\    vec2 hs = v_a.xy;
    \\    float bw = v_a.z;
    \\    // glass = 8, chrome glass = 8|4; a gradient is 4 alone.
    \\    bool glass = (flags & 8u) != 0u;
    \\    if ((flags & 12u) == 4u) col = mix(col, unpackUnorm4x8(v_b.y), clamp(q.y / (2.0 * hs.y) + 0.5, 0.0, 1.0));
    \\#ifndef NO_GLASS
    \\    if (glass) col = frost(col, q, hs, (flags & 12u) == 12u, bw > 0.0, fc, float(v_b.w >> 8) / 255.0);
    \\#endif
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
    \\      float d = (squircle && r_eff > 0.0)
    \\        ? sd_continuous(q, hs, r_eff)
    \\        : (min(max(e.x, e.y), 0.0) + length(max(e, 0.0)) - r_eff);
    \\      if (bw > 0.0) {
    \\        // The border over the fill, source-over, in this one pass: never a second blend.
    \\        mediump vec4 bc = unpackUnorm4x8(v_b.y);
    \\        if (glass) bc *= rimScale(q.y, hs.y);
    \\        mediump vec4 over_border = bc + col * (1.0 - bc.a);
    \\        col = mix(over_border, col, aa(d + bw));
    \\      }
    \\      cov = aa(d);
    \\    }
    \\  } else if (kind == 1u) {
    \\    mediump vec2 hs = v_a.xy;
    \\    mediump float sigma = v_a.z;
    \\    mediump float corner = v_a.w;
    \\    mediump float k = 0.70710678 / sigma;
    \\    mediump vec2 mq = q;
    \\    if (abs(hs.x - hs.y) < 0.5 && corner >= hs.x - 0.5) {
    \\      mediump float dd = length(q) - v_a.x;
    \\      if (dd > -2.5 * sigma) cov = 0.5 - 0.5 * erf2(vec2(dd * k)).x;
    \\    } else if (any(greaterThan(abs(mq), hs - corner - 2.5 * sigma))) {
    \\      mediump float delta = min(hs.y - corner - abs(mq.y), 0.0);
    \\      mediump float curved = hs.x - corner + sqrt(max(0.0, corner * corner - delta * delta));
    \\      mediump vec4 e = vec4(mq.x + curved, mq.x - curved, mq.y + hs.y, mq.y - hs.y) * k;
    \\      mediump vec2 ex = erf2(e.xy);
    \\      mediump vec2 ey = erf2(e.zw);
    \\      cov = 0.25 * (ex.x - ex.y) * (ey.x - ey.y);
    \\    }
    \\  } else if (kind == 2u) {
    \\    // Snapped quads (CPU side) put each texel on one pixel; the UV is highp throughout.
    \\    highp vec2 uv = q / vec2(textureSize(u_atlas, 0));
    \\    cov = pow(texture(u_atlas, uv).r, v_a.x);
    \\  } else if (kind == 3u) {
    \\    float R = v_a.z, hw = v_a.w;
    \\    float d = abs(length(q) - R) - hw;
    \\    if (d < 1.0 && v_a.y - v_a.x < 6.2831) {
    \\      float rel = mod(atan(q.x, -q.y) - v_a.x, 6.2831853);
    \\      if (rel > v_a.y - v_a.x) {
    \\        vec2 c0 = R * vec2(sin(v_a.x), -cos(v_a.x));
    \\        vec2 c1 = R * vec2(sin(v_a.y), -cos(v_a.y));
    \\        d = min(length(q - c0), length(q - c1)) - hw;
    \\      }
    \\    }
    \\    cov = aa(d);
    \\  } else if (kind == 4u) {
    \\    vec2 ba = v_a.xy;
    \\    float h = clamp(dot(q, ba) / max(dot(ba, ba), 1e-6), 0.0, 1.0);
    \\    cov = aa(length(q - ba * h) - v_a.z);
    \\  } else {
    \\    float r = v_a.w;
    \\    float cy = 0.0;
    \\    vec2 a = vec2(v_a.x + r, v_a.y + r * 1.8);
    \\    vec2 c = vec2(v_a.z - r * 1.8, cy);
    \\    vec2 n1 = normalize(vec2(c.y - a.y, a.x - c.x));
    \\    vec2 pm = vec2(q.x, cy - abs(q.y - cy));
    \\    float d = max(a.x - q.x, dot(pm - a, n1));
    \\    cov = aa(d - r);
    \\  }
    \\  if (kind != 1u && kind != 2u && kind != 6u && cov > 0.001 && cov < 0.999) {
    \\    // Perceptual linear-light edge AA in an sRGB framebuffer: lifts bright-on-dark edge pixels
    \\    // so circles, arcs, and glass rims never crush into stair-stepped jaggies.
    \\    mediump float fg = dot(col.rgb, vec3(0.2126, 0.7152, 0.0722)) / max(col.a, 0.001);
    \\    mediump float diff = clamp((fg - u_bg_luma) * 1.6, -1.0, 1.0);
    \\    mediump float g = mix(1.0, diff > 0.0 ? 0.70 : 1.35, abs(diff));
    \\    cov = pow(cov, g);
    \\  }
    \\  if ((flags & 2u) != 0u) {
    \\    float y = u_screen.y - fc.y;
    \\    cov *= smoothstep(u_fade.x, u_fade.x + u_fade.y, y) * (1.0 - smoothstep(u_fade.z - u_fade.w, u_fade.z, y));
    \\  }
    \\  o = col * cov;
    \\}
;

/// The uber shader (gpu.zig `fragment_src`). Same uniforms and interface as today.
pub const fragment_src = fragment_head ++ fragment_uniforms ++ glass_glsl ++ fragment_main;
/// The experiment variants gpu.zig builds (`debug.tempo.exp` 6 and 7).
pub const fragment_nosq = fragment_head ++ "#define NO_SQUIRCLE 1\n" ++ fragment_uniforms ++ glass_glsl ++ fragment_main;
pub const fragment_noglass = fragment_head ++ "#define NO_GLASS 1\n" ++ fragment_uniforms ++ glass_glsl ++ fragment_main;

/// The flat core of a big rect (gpu.zig `fill_fs`): fill, gradient or glass, no edges.
pub const fill_fs = fragment_head ++
    \\precision highp float;
    \\precision highp int;
    \\uniform vec2 u_screen;
    \\uniform vec4 u_fade;
    \\uniform float u_fc;
    \\uniform mediump sampler2D u_blur;
    \\in vec2 v_q;
    \\flat in vec4 v_a;
    \\flat in highp uvec4 v_b;
    \\out mediump vec4 o;
    \\
++ glass_glsl ++
    \\void main() {
    \\  uint flags = (v_b.w >> 4) & 15u;
    \\  vec2 fc = gl_FragCoord.xy * u_fc;
    \\  mediump vec4 col = unpackUnorm4x8(v_b.x);
    \\  if ((flags & 12u) == 4u) col = mix(col, unpackUnorm4x8(v_b.y), clamp(v_q.y / (2.0 * v_a.y) + 0.5, 0.0, 1.0));
    \\  if ((flags & 8u) != 0u) col = frost(col, v_q, v_a.xy, (flags & 12u) == 12u, v_a.z > 0.0, fc, float(v_b.w >> 8) / 255.0);
    \\  if ((flags & 2u) != 0u) {
    \\    float y = u_screen.y - fc.y;
    \\    col *= smoothstep(u_fade.x, u_fade.x + u_fade.y, y) * (1.0 - smoothstep(u_fade.z - u_fade.w, u_fade.z, y));
    \\  }
    \\  o = col;
    \\}
;

/// The room (replaces gpu.zig's `backdrop_fs` blit): drawn full-screen on the screen pass, and at
/// 1/4 size as the blur source (where it needs no blurring: it is already smooth). Resolution-
/// independent (it works from `v_uv`), premultiplied by `u_alpha` for the theme fade.
pub const backdrop_fs =
    \\#version 320 es
    \\precision mediump float;
    \\uniform vec3 u_top;
    \\uniform vec3 u_bottom;
    \\// Per pool: centre (0..1, y down), 1/r^2 (r in screen widths), strength.
    \\uniform vec4 u_pool[3];
    \\uniform vec3 u_pool_col[3];
    \\// Screen height / width.
    \\uniform float u_ratio;
    \\uniform float u_alpha;
    \\in highp vec2 v_uv;
    \\out vec4 o;
    \\void main() {
    \\  vec2 uv = vec2(v_uv.x, 1.0 - v_uv.y);
    \\  vec3 c = mix(u_top, u_bottom, uv.y);
    \\  for (int i = 0; i < 3; i++) {
    \\    vec2 d = vec2(uv.x - u_pool[i].x, (uv.y - u_pool[i].y) * u_ratio);
    \\    c += u_pool_col[i] * (u_pool[i].w * exp2(-dot(d, d) * u_pool[i].z));
    \\  }
    \\  vec2 v = uv - 0.5;
    \\  c *= 1.0 - 0.22 * dot(v, v);
    \\  // Interleaved gradient noise, +-1/2 LSB: no 8-bit banding in the dark gradient.
    \\  highp vec2 px = gl_FragCoord.xy;
    \\  float n = fract(52.9829189 * fract(dot(px, vec2(0.06711056, 0.00583715))));
    \\  c += (n - 0.5) * (1.0 / 255.0);
    \\  o = vec4(c, 1.0) * u_alpha;
    \\}
;

/// Blits the cached 1/4-res analytical room (`tex[3]`) to the full screen with +-1/2 LSB dither:
/// visually identical to full-res `backdrop_fs` (the room is already smooth) at 1 texture read/px.
pub const room_blit_fs =
    \\#version 320 es
    \\precision mediump float;
    \\uniform sampler2D u_tex;
    \\uniform float u_alpha;
    \\in vec2 v_uv;
    \\out vec4 o;
    \\void main() {
    \\  vec3 c = texture(u_tex, v_uv).rgb;
    \\  vec2 px = fract(gl_FragCoord.xy * 0.5);
    \\  c += (px.x * 0.5 + px.y * 0.25 - 0.375) * (1.0 / 255.0);
    \\  o = vec4(c, 1.0) * u_alpha;
    \\}
;

/// Dual-Kawase down (unchanged maths; the UV is highp so 1/4-size coordinates stay exact).
pub const kawase_down_fs =
    \\#version 320 es
    \\precision mediump float;
    \\uniform sampler2D u_tex;
    \\uniform highp vec2 u_hp;
    \\in highp vec2 v_uv;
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

/// Dual-Kawase up (unchanged maths, highp UV).
pub const kawase_up_fs =
    \\#version 320 es
    \\precision mediump float;
    \\uniform sampler2D u_tex;
    \\uniform highp vec2 u_hp;
    \\in highp vec2 v_uv;
    \\out vec4 o;
    \\void main() {
    \\  highp vec2 hp = u_hp;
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

/// Every program this file defines, (vertex, fragment, name), and the uniforms gpu.zig looks up
/// in each: for the GLSL checks.
pub const programs = [_]struct { vs: [:0]const u8, fs: [:0]const u8, name: []const u8, uniforms: []const []const u8 }{
    .{ .vs = vertex_src, .fs = fragment_src, .name = "uber", .uniforms = &.{ "u_screen", "u_fade", "u_fc", "u_atlas", "u_blur" } },
    .{ .vs = vertex_src, .fs = fragment_nosq, .name = "uber_nosq", .uniforms = &.{ "u_screen", "u_atlas", "u_blur" } },
    .{ .vs = vertex_src, .fs = fragment_noglass, .name = "uber_noglass", .uniforms = &.{ "u_screen", "u_atlas" } },
    .{ .vs = vertex_src, .fs = fill_fs, .name = "fill", .uniforms = &.{ "u_screen", "u_fade", "u_fc", "u_blur" } },
    .{ .vs = fs_tri_vs, .fs = backdrop_fs, .name = "backdrop", .uniforms = &.{ "u_top", "u_bottom", "u_pool", "u_pool_col", "u_ratio", "u_alpha" } },
    .{ .vs = fs_tri_vs, .fs = kawase_down_fs, .name = "kawase_down", .uniforms = &.{ "u_tex", "u_hp" } },
    .{ .vs = fs_tri_vs, .fs = kawase_up_fs, .name = "kawase_up", .uniforms = &.{ "u_tex", "u_hp" } },
};

// ---------------------------------------------------------------------------------------------
// Integration, once the other agent is done with gpu.zig / ui.zig (in this order; each step
// builds and runs on its own):
//
// 1. gpu.zig shaders: replace `vertex_src`, `fragment_src`, `fragment_nosq`, `fragment_noglass`,
//    `fill_fs`, `backdrop_fs`, `kawase_down_fs`, `kawase_up_fs` with `gu.<same name>`
//    (`const gu = @import("glass_upgrade.zig");`). `fragment_nopow`/`fragment_noarc` can go, or
//    keep the old body for them. Add `pub const flag_chrome = gu.flag_chrome;`.
//
// 2. gpu.zig `Batch`: a chrome pane is `glass` with `flag_chrome` instead of `flag_glass`:
//        pub fn glassChrome(b: *Batch, r, radii, tint, rim, rim_w, squircle) void  // copy of
//        `glass` with `b.flags(flag_chrome + (if (squircle) flag_squircle else 0))`.
//    And snap glyphs: in `Batch.glyph`, `.rect = gu.snapGlyphRect(b.mapRect(r), b.sx),`.
//
// 3. gpu.zig room: `back_prog = program(fs_tri_vs, gu.backdrop_fs)`; look up `u_top`,
//    `u_bottom`, `u_pool`, `u_pool_col`, `u_ratio`, `u_alpha`. Give `Batch` a field
//    `ambient: ?gu.Ambient = null`. In `render`, when it is set:
//      - screen pass: instead of the `back_prog` blit of `tex[3]`, draw `back_prog` full screen
//        with `u_alpha = batch.backdrop` (uniforms: `glUniform3fv(u_top, 1, &a.top)`,
//        `glUniform4fv(u_pool, 3, &a.pool[0])`, `glUniform3fv(u_pool_col, 3, &a.pool_col[0])`, ...).
//      - split 0 (the room's blur): draw `back_prog` into `fbo[3]` at 1/4 size and skip its
//        Kawase steps (and the low-only instances: there are none now).
//      - split 1 (what chrome sees): start `fbo[0]` with `back_prog` (alpha 1) instead of
//        `glClear`, then the content instances, then the Kawase chain below.
//    In ui.zig `build`: stop drawing `u.backdrop(...)` orbs; set
//    `b.ambient = gu.ambient(modeWeights, u.w, u.h)` (weights from the mode spring, e.g. the
//    same mix `mixAccent` uses), keep `b.markLowOnly(); b.snapshotBlur(); b.backdrop = u.fk;`.
//
// 4. gpu.zig blur for chrome: one more level, `fbo/tex: [6]`, `levelSize` 5 => 32. For split
//    k == 1: down 0→1, 1→2, 2→5 (offset 1.0 each), up 5→2, 2→1, 1→4 (offset 1.0). 1/32 is
//    33×75 on the g52: the two extra passes write ~12.5k pixels (`cost_pixels.added_chain`).
//
// 5. Text: ui.zig `b.text_gamma = gu.textGamma(u.tt);` raster.zig `quad`:
//    `const tolerance = gu.quad_tolerance;` (or the literal 14.0: raster.zig is shared with zui).
//
// 6. Tokens: theme.zig `frosted = gu.frosted` (or copy the values); ui.zig `pane()` uses
//    `b.glassChrome(r, @splat(radius), g.chrome, g.rim, u.d(g.rim_dp), true)` with
//    `g = gu.glassAt(u.tt)`, and `card()` uses `g.surface` / `g.rim` / `u.d(g.rim_dp)`.
//    Panes that should read as chrome: nav pill, menu, Quick-Add sheet, perf HUD, banner,
//    toasts. Full-screen dimming scrims stay plain `glass` with rim width 0 (no sheen then).
//    The HUD should settle at `b.opacity = 1`: the whole pane, blur included, fades with it.

// ---------------------------------------------------------------------------------------------
// Tests.

const testing = std.testing;

fn over(top: Color, below: [3]f32) Color {
    return .{ top[0] * top[3] + below[0] * (1 - top[3]), top[1] * top[3] + below[1] * (1 - top[3]), top[2] * top[3] + below[2] * (1 - top[3]), 1 };
}

fn rgb(c: Color) [3]f32 {
    return .{ c[0], c[1], c[2] };
}

test "the refined Frosted palette meets the same WCAG AA bar as theme.zig" {
    const p = &frosted;
    try testing.expect(color.contrast(p.ink, p.bg) >= 7);
    try testing.expect(color.contrast(p.muted, p.bg) >= 4.5);
    try testing.expect(color.contrast(p.muted, p.surface) >= 4.5);
    try testing.expect(color.contrast(p.muted, p.sunken) >= 4.5);
    try testing.expect(color.contrast(p.inverse_ink, p.inverse) >= 7);
    try testing.expect(color.contrast(p.amber, p.surface) >= 3);
    for (p.accent) |a| {
        try testing.expect(color.contrast(p.on_accent, a) >= 4.5);
        try testing.expect(color.contrast(a, p.bg) >= 3);
        try testing.expect(color.contrast(a, p.surface) >= 3);
    }
}

test "the room is restrained: dark, low chroma, brightest pool well below mid grey" {
    for ([_][3]f32{ .{ 1, 0, 0 }, .{ 0, 1, 0 }, .{ 0, 0, 1 }, .{ 0.5, 0.5, 0 } }) |w| {
        const a = ambient(w, 1080, 2400);
        var brightest: f32 = 0;
        var max_chroma: f32 = 0;
        var y: usize = 0;
        while (y <= 128) : (y += 1) {
            var x: usize = 0;
            while (x <= 64) : (x += 1) {
                const c = ambientAt(&a, @as(f32, @floatFromInt(x)) / 64, @as(f32, @floatFromInt(y)) / 128);
                for (c) |ch| try testing.expect(ch >= 0 and ch <= 1);
                brightest = @max(brightest, @max(c[0], @max(c[1], c[2])));
                const lab = color.toOklab(.{ c[0], c[1], c[2], 1 });
                max_chroma = @max(max_chroma, @sqrt(lab[1] * lab[1] + lab[2] * lab[2]));
            }
        }
        // sRGB 0.30 is OKLab L ≈ 0.4: a lit room, never a neon blob.
        try testing.expect(brightest < 0.30);
        try testing.expect(max_chroma < 0.10);
    }
}

test "text on surface glass over the brightest spot of the room meets AA" {
    for ([_][3]f32{ .{ 1, 0, 0 }, .{ 0, 1, 0 }, .{ 0, 0, 1 } }) |w| {
        const a = ambient(w, 1080, 2400);
        var worst: Color = .{ 0, 0, 0, 1 };
        var worst_l: f32 = -1;
        var y: usize = 0;
        while (y <= 64) : (y += 1) {
            var x: usize = 0;
            while (x <= 32) : (x += 1) {
                const c = ambientAt(&a, @as(f32, @floatFromInt(x)) / 32, @as(f32, @floatFromInt(y)) / 64);
                const g = frostOver(glass_frosted.surface, c, false);
                const l = color.toOklab(g)[0];
                if (l > worst_l) {
                    worst_l = l;
                    worst = g;
                }
            }
        }
        try testing.expect(color.contrast(frosted.ink, worst) >= 7);
        try testing.expect(color.contrast(frosted.muted, worst) >= 4.5);
    }
}

test "text on chrome glass stays legible over whatever scrolls under it" {
    const Case = struct { glass: *const Glass, pal: *const theme.Palette, extra: []const Color };
    const cases = [_]Case{
        // Frosted: even over pure white (an inverse chip, an accent button, blurred or not).
        .{ .glass = &glass_frosted, .pal = &frosted, .extra = &.{ hex(0xFFFFFF), frosted.inverse } },
        .{ .glass = &glass_dark, .pal = &theme.dark, .extra = &.{} },
        .{ .glass = &glass_paper, .pal = &theme.light, .extra = &.{hex(0x000000)} },
    };
    for (cases) |cs| {
        var under: [8]Color = undefined;
        var n: usize = 0;
        for ([_]Color{ cs.pal.bg, cs.pal.surface, cs.pal.sunken, cs.pal.accent[0], cs.pal.accent[1], cs.pal.accent[2] }) |k| {
            under[n] = k;
            n += 1;
        }
        for (cs.extra) |k| {
            under[n] = k;
            n += 1;
        }
        for (under[0..n]) |k| {
            const g = frostOver(cs.glass.chrome, rgb(k), true);
            try testing.expect(color.contrast(cs.pal.ink, g) >= 7);
            try testing.expect(color.contrast(cs.pal.muted, g) >= 4.5);
        }
    }
}

test "paper surface glass over paper keeps AA" {
    const g = frostOver(glass_paper.surface, rgb(theme.light.bg), false);
    try testing.expect(color.contrast(theme.light.ink, g) >= 7);
    try testing.expect(color.contrast(theme.light.muted, g) >= 4.5);
}

test "chrome is denser than surface glass in every theme, and themes blend" {
    for ([_]f32{ 0, 0.5, 1, 1.5, 2 }) |t| {
        const g = glassAt(t);
        try testing.expect(g.chrome[3] > g.surface[3]);
    }
    try testing.expectEqual(glass_paper.surface, glassAt(0).surface);
    try testing.expectEqual(glass_frosted.chrome, glassAt(2).chrome);
    try testing.expectEqual(frosted.glass_tint, glass_frosted.surface);
}

test "the rim is lit along the top and fades to 28% at the bottom" {
    try testing.expectApproxEqAbs(@as(f32, 1.0), rimScale(-1.0), 1e-6);
    try testing.expectApproxEqAbs(@as(f32, 0.28), rimScale(1.0), 1e-6);
    var prev: f32 = 2;
    var y: f32 = -1;
    while (y <= 1) : (y += 0.05) {
        const s = rimScale(y);
        try testing.expect(s <= prev + 1e-6);
        prev = s;
    }
    // Halfway down the sides it has already dropped to under a half.
    try testing.expect(rimScale(0) < 0.5);
}

test "glyphs snap to whole pixels at scale 1 only" {
    try testing.expectEqual([4]f32{ 13, 41, 20, 30 }, snapGlyphRect(.{ 12.6, 40.5, 20, 30 }, 1));
    try testing.expectEqual([4]f32{ 12.6, 40.4, 20, 30 }, snapGlyphRect(.{ 12.6, 40.4, 20, 30 }, 0.96));
}

test "text gamma: 0.92 on paper, 0.58 in dark and frosted (sRGB linear-light compensation)" {
    try testing.expectApproxEqAbs(@as(f32, 0.92), textGamma(0), 1e-6);
    try testing.expectApproxEqAbs(@as(f32, 0.58), textGamma(1), 1e-6);
    try testing.expectApproxEqAbs(@as(f32, 0.58), textGamma(2), 1e-6);
}

/// The furthest a flattened quadratic strays from the true curve, sampled finely.
fn flattenError(p0: [2]f32, p1: [2]f32, p2: [2]f32, n: usize) f32 {
    const B = struct {
        fn at(a: [2]f32, b: [2]f32, c: [2]f32, t: f32) [2]f32 {
            const u = 1 - t;
            return .{ u * u * a[0] + 2 * u * t * b[0] + t * t * c[0], u * u * a[1] + 2 * u * t * b[1] + t * t * c[1] };
        }
    };
    var worst: f32 = 0;
    for (0..n) |i| {
        const t0 = @as(f32, @floatFromInt(i)) / @as(f32, @floatFromInt(n));
        const t1 = @as(f32, @floatFromInt(i + 1)) / @as(f32, @floatFromInt(n));
        const s = B.at(p0, p1, p2, t0);
        const e = B.at(p0, p1, p2, t1);
        for (1..32) |j| {
            const t = t0 + (t1 - t0) * @as(f32, @floatFromInt(j)) / 32;
            const p = B.at(p0, p1, p2, t);
            // Distance from p to the chord s-e.
            const dx = e[0] - s[0];
            const dy = e[1] - s[1];
            const len = @sqrt(dx * dx + dy * dy);
            const d = if (len > 1e-6) @abs((p[0] - s[0]) * dy - (p[1] - s[1]) * dx) / len else @sqrt((p[0] - s[0]) * (p[0] - s[0]) + (p[1] - s[1]) * (p[1] - s[1]));
            worst = @max(worst, d);
        }
    }
    return worst;
}

test "tolerance 14 halves the flattening error of big glyph curves" {
    // Bowls of a 205 px timer digit (78 dp at 2.625), and a small 30 px one.
    const curves = [_][3][2]f32{
        .{ .{ 0, 0 }, .{ 0, 100 }, .{ 100, 100 } },
        .{ .{ 10, 200 }, .{ 10, 20 }, .{ 120, 10 } },
        .{ .{ 0, 0 }, .{ 15, 30 }, .{ 30, 0 } },
    };
    for (curves) |cv| {
        const old_n = quadSegments(cv[0], cv[1], cv[2], 3.0);
        const new_n = quadSegments(cv[0], cv[1], cv[2], quad_tolerance);
        const old_err = flattenError(cv[0], cv[1], cv[2], old_n);
        const new_err = flattenError(cv[0], cv[1], cv[2], new_n);
        try testing.expect(old_err <= 0.15);
        try testing.expect(new_err <= 0.07);
        try testing.expect(new_err < old_err * 0.75);
        try testing.expect(new_n <= old_n * 2 + 1);
    }
}

test "pixel counts behind the cost estimate" {
    try testing.expectEqual(cost_pixels.quarter, levelPixels(1080, 2400, 4));
    try testing.expectEqual(cost_pixels.eighth, levelPixels(1080, 2400, 8));
    try testing.expectEqual(cost_pixels.sixteenth, levelPixels(1080, 2400, 16));
    try testing.expectEqual(cost_pixels.thirty_second, levelPixels(1080, 2400, 32));
    // The chain that goes writes far more than the two steps chrome gains.
    try testing.expect(cost_pixels.removed_chain > 18 * cost_pixels.added_chain);
}

test "shaders: one version line first, the uniforms gpu.zig looks up are declared" {
    for (programs) |p| {
        try testing.expect(std.mem.startsWith(u8, p.vs, "#version 320 es\n"));
        try testing.expect(std.mem.startsWith(u8, p.fs, "#version 320 es\n"));
        try testing.expectEqual(@as(usize, 1), std.mem.count(u8, p.fs, "#version"));
        for (p.uniforms) |u| try testing.expect(std.mem.indexOf(u8, p.fs, u) != null);
    }
    // No reversed smoothstep edges (undefined behaviour in GLSL ES).
    try testing.expect(std.mem.indexOf(u8, fragment_src, "smoothstep(0.35, -0.95") == null);
    // The glass block is the same text in both programs that draw glass.
    try testing.expect(std.mem.indexOf(u8, fill_fs, glass_glsl) != null);
    try testing.expect(std.mem.indexOf(u8, fragment_src, glass_glsl) != null);
}

#version 300 es
#extension GL_EXT_blend_func_extended : require
// Fills one shape as draw/canvas.zig does: the same distances, coverage, mixing and Gaussian, in the same order. Its
// only loop runs at most 127 times, and gate.zig counts how often before a shape gets here.
precision highp float;
precision highp int;
precision highp sampler2DArray;
flat in vec4 v_rect;
flat in vec4 v_fill;
flat in vec4 v_edge;
flat in vec4 v_low;
flat in vec4 v_ground;
flat in vec4 v_own;
flat in vec4 v_look;
flat in vec4 v_high;
flat in vec4 v_wide;
flat in float v_clear;
flat in uint v_kind;
uniform sampler2DArray u_letters;
uniform sampler2DArray u_pictures;
uniform vec2 u_tone; // light, dark
// What the pixel gets, and how much of what is there goes, a channel at a time.
layout(location = 0, index = 0) out vec4 o;
layout(location = 0, index = 1) out vec4 gone;

// Canvas's Near: how far from the edge, its slope as the longer and the shorter side, and how it bends.
struct Near {
    float d;
    float along;
    float across;
    float bend;
};

const float diagonal = 0.7072;

// Canvas's Shape.near: a box as its middle and half its size, corners of radius r and exponent e.
Near near(vec2 p, vec2 middle, vec2 half_size, float r, float e, float inset) {
    vec2 q = abs(p - middle) - (half_size - r);
    if (q.x <= 0.0 || q.y <= 0.0 || r <= 0.0) return Near(max(q.x, q.y) - r, 1.0, 0.0, 0.0);
    if (e == 2.0) {
        float from = length(q);
        return Near(from - r, max(q.x, q.y) / from, min(q.x, q.y) / from, 1.0 / r);
    }
    vec2 m = q / r;
    // Far outside a corner with a high exponent the powers below pass what a float holds. There, nearly right is enough.
    float most = max(m.x, m.y);
    if (most > 8.0) return Near(r * (most - 1.0), 1.0, 0.0, 0.0);
    vec2 a = pow(m, vec2(e));
    float sum = a.x + a.y;
    float n = pow(sum, 1.0 / e);
    vec2 g = a / m;
    float steep = length(g);
    float slope = steep * n / sum;
    float d = slope > 1e-6 ? r * (n - 1.0) / slope : r * (n - 1.0);
    if (d >= diagonal || d <= -diagonal - inset || steep <= 0.0) return Near(d, 1.0, 0.0, 0.0);
    g /= steep;
    // How a curve that is where a formula is 1 bends, from the formula's first and second slopes.
    float bend = (e - 1.0) / r * (g.x / m.x * g.y * g.y + g.y / m.y * g.x * g.x);
    return Near(d, max(g.x, g.y), min(g.x, g.y), max(bend, 0.0));
}

// Canvas's Near.cover: how much of the pixel is inside, `inset` further in than the edge.
float cover(Near n, float inset) {
    float d = n.d + inset;
    if (d >= diagonal) return 0.0;
    if (d <= -diagonal) return 1.0;
    if (n.across == 0.0 && n.bend == 0.0) return clamp(0.5 - d, 0.0, 1.0);
    float bend = min(inset > 0.0 ? n.bend / max(1.0 - n.bend * inset, 0.2) : n.bend, 1.0);
    float s = abs(d);
    float whole = (n.along - n.across) * 0.5;
    float left = max((n.along + n.across) * 0.5 - s, 0.0);
    float per_long = 1.0 / n.along;
    float per_both = 1.0 / max(n.along * n.across, 1e-6);
    float chord = s <= whole ? per_long : left * per_both;
    float beyond = s <= whole ? 0.5 - s * per_long : left * left * per_both * 0.5;
    float straight = d > 0.0 ? beyond : 1.0 - beyond;
    return clamp(straight - bend * chord * chord * chord / 24.0, 0.0, 1.0);
}

// All of a colour, over what is there by as much as it lets through.
void whole(vec4 colour) {
    o = colour;
    gone = colour.aaaa;
}

// A colour's share, rounded to whole steps of 255 as Premul.scale rounds it. Left to the blending alone, faint shadows
// over one another came out up to 5 steps from the canvas's.
void share(vec4 colour, float part) {
    whole(floor(colour * floor(part * 255.0 + 0.5) + 0.5) / 255.0);
}

// Canvas's inkStep: a colour through its coverage, which bends by light. How far depends on what is there, which a
// shader can't read. So the app says what it put there: with that the result is exact, and right to the second order
// beside it, as what is there still counts for itself.
void ink(vec4 colour, float part) {
    float a = floor(part * 255.0 + 0.5) / 255.0;
    if (a <= 0.0) discard;
    if (a >= 1.0) {
        whole(colour);
        return;
    }
    vec4 far = colour - colour.a * v_ground;
    float keep = 1.0 - colour.a;
    vec3 up = u_tone.x / (colour.rgb + (keep * 20.0 + 20.0) / 255.0);
    vec3 down = u_tone.y / max(colour.rgb + (keep * 242.0 + 242.0) / 255.0, 1.0);
    vec3 lean = mix(down, up, step(0.0, far.rgb)) * far.rgb;
    vec4 bend = vec4(a * (1.0 - a) * v_ground.a * lean, 0.0);
    vec4 most = clamp(a + 2.0 * bend, 0.0, 1.0);
    o = colour * most - (most - a - bend) * far;
    gone = colour.a * most;
}

vec4 erf4(vec4 x) {
    vec4 s = sign(x);
    vec4 a = abs(x);
    x = 1.0 + (0.278393 + (0.230389 + (0.000972 + 0.078108 * a) * a) * a) * a;
    x *= x;
    return s - s / (x * x);
}

// How much of a Gaussian at `at` lies within each `half_` of 0; `k` as erf wants it.
vec2 within(float at, vec2 half_, float k) {
    vec4 e = erf4(vec4(half_ - at, half_ + at) * k);
    return 0.5 * (e.xy + e.zw);
}

// Canvas's `Slices`: a round box blurred is a few blurred boxes with square corners, a middle and strips above and below it
// that get narrower. Each is how much of the Gaussian lies on it across, times how much does down.
float shadow(vec2 p, vec2 middle, vec2 half_size, float r, float e, float sigma) {
    // 0 for a hard one; any other is over 0.28 (`draw.canvas.Cast`).
    if (sigma < 0.25) return cover(near(p, middle, half_size, r, e, 0.0), 0.0);
    float k = 0.70710678 / sigma;
    vec2 at = abs(p - middle);
    float straight = half_size.y - r;
    float n = v_look.w;
    if (n > 0.0 && n <= 3.0) {
        // The vertices brought them, so the Gaussian is all that is left. Each strip down is what lies within its upper
        // edge less what lies within its lower one.
        vec4 down = erf4((v_high - at.y) * k) + (v_clear > 0.0 ? vec4(1.0) : erf4((v_high + at.y) * k));
        vec4 along = erf4((v_wide - at.x) * k) + (v_clear > 0.0 ? vec4(1.0) : erf4((v_wide + at.x) * k));
        return 0.25 * dot(down - vec4(down.yzw, 0.0), along);
    }
    vec4 sides = erf4(vec4(straight - at.y, straight + at.y, half_size.x - at.x, half_size.x + at.x) * k);
    float total = 0.25 * (sides.x + sides.y) * (sides.z + sides.w);
    if (r <= 0.0) return total;
    float bend = 2.0 - 1.0 / e;
    // Only the strips so near that the Gaussian reaches them, from this side and, in a low box, from the other.
    float reach = 3.6 * sigma;
    vec2 depth = vec2(half_size.y - at.y - reach, (half_size.y + at.y < r + reach ? half_size.y + at.y : half_size.y - at.y) + reach);
    vec2 ends = pow(clamp(depth / r, 0.0, 1.0), vec2(1.0 / bend)) * n;
    float last = min(ceil(ends.y), n);
    float i = floor(ends.x);
    float outer = half_size.y - r * pow(i / n, bend);
    for (int count = 0; count < 128 && i < last; count++) {
        float inner = half_size.y - r * pow((i + 1.0) / n, bend);
        float q = 1.0 - pow((i + 0.5) / n, bend);
        float wide = half_size.x - r + r * pow(max(1.0 - pow(q, e), 0.0), 1.0 / e);
        vec2 down = within(at.y, vec2(outer, inner), k);
        total += (down.x - down.y) * within(at.x, vec2(wide), k).x;
        outer = inner;
        i += 1.0;
    }
    return total;
}

// A mark's texel. One that moves lies `lower` of a pixel down, and has one row more: each takes that much from the
// row above it. Outside the mark there is nothing.
vec4 texel(sampler2DArray marks, vec2 p, float lower) {
    ivec3 at = ivec3(floor(p - v_rect.xy), 0);
    ivec3 from = ivec3(v_own.xyz);
    if (lower <= 0.0) return texelFetch(marks, from + at, 0);
    int rows = int(v_rect.w) - 1;
    vec4 here = at.y < rows ? texelFetch(marks, from + at, 0) : vec4(0.0);
    vec4 above = at.y > 0 ? texelFetch(marks, from + at - ivec3(0, 1, 0), 0) : vec4(0.0);
    return mix(here, above, lower);
}

void main() {
    vec2 p = gl_FragCoord.xy;
    float width = v_look.z;
    if (v_kind == 2u) {
        ink(v_fill, texel(u_letters, p, width).r);
        return;
    }
    vec2 half_size = v_rect.zw * 0.5;
    vec2 middle = v_rect.xy + half_size;
    float r = v_look.x;
    float e = v_look.y;
    if (v_kind == 4u) {
        // Canvas's fade: what is there, by how much of the pixel lies inside.
        o = vec4(0.0);
        gone = vec4(1.0 - cover(near(p, middle, half_size, r, e, 0.0), 0.0));
        return;
    }
    if (v_kind == 1u) {
        // Nothing under the box itself, and at its edge as much more as the box will hide there (Canvas's
        // Soft.beside).
        vec4 b = floor(v_edge * 255.0 + 0.5);
        float own_radius = b.x / 256.0 + b.y + b.z * 256.0 + b.w * 65536.0;
        float under = cover(near(p, middle - v_own.xy / 64.0, half_size - v_own.z / 64.0, own_radius, e, 0.0), 0.0);
        if (under >= 1.0) discard;
        float all_ = shadow(p, middle, half_size, r, e, width);
        float free = width < 0.25 ? max(all_ - under, 0.0) : all_ * (1.0 - under);
        share(v_fill, min(free / max(1.0 - under * clamp(v_own.w / 3.0, 0.0, 1.0), 1e-6), 1.0));
        return;
    }
    if (v_kind == 3u) {
        vec4 colour = texel(u_pictures, p, width);
        if (r <= 0.0) {
            whole(colour);
            return;
        }
        // The corners of the whole picture are cut here: the light they mix with is what lies under it.
        vec4 begins = floor(v_edge * 255.0 + 0.5);
        vec4 size = floor(v_low * 255.0 + 0.5);
        half_size = (size.xz + size.yw * 256.0) * 0.5;
        middle = v_rect.xy - (begins.xz + begins.yw * 256.0) + half_size;
        ink(colour, cover(near(p, middle, half_size, r, e, 0.0), 0.0));
        return;
    }
    // Most of a box is its middle.
    vec2 in_ = half_size - abs(p - middle);
    if (min(in_.x, in_.y) >= max(r, width + 1.0)) {
        whole(v_fill);
        return;
    }
    Near n = near(p, middle, half_size, r, e, width);
    float all = cover(n, 0.0);
    if (width <= 0.0) {
        ink(v_fill, all);
        return;
    }
    float down = clamp((p.y - 0.5 - v_rect.y) / max(v_rect.w - 1.0, 1.0), 0.0, 1.0);
    vec4 edge = floor(mix(v_edge, v_low, down) * 255.0 + 0.5) / 255.0;
    // The fill's part and the border's, each rounded as Share.color does.
    float inner = floor((all > 0.0 ? cover(n, width) / all : 0.0) * 255.0 + 0.5);
    ink((floor(v_fill * inner + 0.5) + floor(edge * (255.0 - inner) + 0.5)) / 255.0, all);
}

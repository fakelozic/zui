#version 300 es
// Fills one shape as draw/canvas.zig does: the same distances, coverage and Gaussian, in the same order. Its only loop
// runs six times whatever it is given.
precision highp float;
precision highp int;
flat in vec4 v_rect;
flat in vec4 v_fill;
flat in vec4 v_edge;
flat in vec4 v_more;
flat in vec3 v_look;
flat in uint v_kind;
uniform sampler2D u_letters;
uniform sampler2D u_pictures;
out vec4 o;

// Canvas's Shape.distance: a box as its middle and half its size, corners of radius r and exponent e.
float dist(vec2 p, vec2 middle, vec2 half_size, float r, float e) {
    r = min(r, min(half_size.x, half_size.y));
    vec2 q = abs(p - middle) - (half_size - r);
    if (q.x <= 0.0 || q.y <= 0.0 || r <= 0.0) return max(q.x, q.y) - r;
    if (e == 2.0) return length(q) - r;
    vec2 m = q / r;
    // Far outside a corner with a high exponent the powers below pass what a float holds. There, nearly right is enough.
    float most = max(m.x, m.y);
    if (most > 8.0) return r * (most - 1.0);
    vec2 a = pow(m, vec2(e));
    float sum = a.x + a.y;
    float n = pow(sum, 1.0 / e);
    float slope = length(a / m) * n / sum;
    return slope > 1e-6 ? r * (n - 1.0) / slope : r * (n - 1.0);
}

float coverage(float d) {
    return clamp(0.5 - d, 0.0, 1.0);
}

// A colour's share, rounded to whole steps of 255 as Premul.scale rounds it. Left to the blending alone, faint shadows
// over one another came out up to 5 steps from the canvas's.
vec4 share(vec4 colour, float cover) {
    return floor(colour * floor(cover * 255.0 + 0.5) + 0.5) / 255.0;
}

vec2 erf2(vec2 x) {
    vec2 s = sign(x);
    vec2 a = abs(x);
    x = 1.0 + (0.278393 + (0.230389 + (0.000972 + 0.078108 * a) * a) * a) * a;
    x *= x;
    return s - s / (x * x);
}

// Half the box's width on the row y from its middle.
float half_width(float y, vec2 half_size, float r, float e) {
    if (abs(y) >= half_size.y) return 0.0;
    float q = abs(y) - (half_size.y - r);
    if (q <= 0.0 || r <= 0.0) return half_size.x;
    return half_size.x - r + r * pow(max(1.0 - pow(min(q / r, 1.0), e), 0.0), 1.0 / e);
}

float shadow(vec2 p, vec2 middle, vec2 half_size, float r, float e, float sigma) {
    if (sigma < 0.25) return coverage(dist(p, middle, half_size, r, e));
    float k = 0.70710678 / sigma;
    vec2 q = p - middle;
    float low = max(-3.0 * sigma, q.y - half_size.y);
    float high = min(3.0 * sigma, q.y + half_size.y);
    if (high <= low) return 0.0;
    r = min(r, min(half_size.x, half_size.y));
    float straight = half_size.y - r;
    if (q.y - high >= -straight && q.y - low <= straight) {
        vec2 across = erf2(vec2(q.x + half_size.x, q.x - half_size.x) * k);
        vec2 down = erf2(vec2(high, low) * k);
        return 0.25 * (across.x - across.y) * (down.x - down.y);
    }
    float step_ = (high - low) / 6.0;
    float t = low + step_ * 0.5;
    float total = 0.0;
    for (int i = 0; i < 6; i++) {
        float h = half_width(q.y - t, half_size, r, e);
        vec2 across = erf2(vec2(q.x + h, q.x - h) * k);
        if (h > 0.0) total += 0.5 * (across.x - across.y) * exp(-t * t / (2.0 * sigma * sigma)) * step_ / (sigma * 2.5066283);
        t += step_;
    }
    return total;
}

void main() {
    vec2 p = gl_FragCoord.xy;
    if (v_kind >= 2u) {
        ivec2 at = ivec2(p - v_rect.xy + v_more.xy);
        o = v_kind == 2u ? share(v_fill, texelFetch(u_letters, at, 0).r) : texelFetch(u_pictures, at, 0);
        return;
    }
    vec2 half_size = v_rect.zw * 0.5;
    vec2 middle = v_rect.xy + half_size;
    float r = v_look.x;
    float e = v_look.y;
    if (v_kind == 1u) {
        // Nothing under the box itself.
        vec4 b = floor(v_edge * 255.0 + 0.5);
        float own_radius = b.x / 256.0 + b.y + b.z * 256.0 + b.w * 65536.0;
        float under = coverage(dist(p, v_more.xy, v_more.zw, own_radius, e));
        if (under >= 1.0) discard;
        o = share(v_fill, shadow(p, middle, half_size, r, e, v_look.z) * (1.0 - under));
        return;
    }
    float d = dist(p, middle, half_size, r, e);
    float c = coverage(d);
    float width = v_look.z;
    if (width <= 0.0) {
        o = share(v_fill, c);
        return;
    }
    float inner = coverage(d + width);
    float down = clamp((p.y - 0.5 - v_rect.y) / max(v_rect.w - 1.0, 1.0), 0.0, 1.0);
    o = share(v_fill, inner) + share(mix(v_edge, v_more, down), c - inner);
}

#version 300 es
// One shape's rectangle, cut to its clip. Row 0 of the window is row 0 of the texture, so gl_FragCoord is zui's own
// pixel centre and nothing is flipped.
precision highp float;
layout(location = 0) in vec4 a_rect;
layout(location = 1) in vec4 a_clip;
layout(location = 2) in vec4 a_fill;
layout(location = 3) in vec4 a_edge;
layout(location = 4) in vec4 a_low;
layout(location = 5) in vec4 a_ground;
layout(location = 6) in vec4 a_own;
layout(location = 7) in vec3 a_look; // radius, exponent, width
layout(location = 8) in uint a_kind;
uniform vec2 u_size;
flat out vec4 v_rect;
flat out vec4 v_fill;
flat out vec4 v_edge;
flat out vec4 v_low;
flat out vec4 v_ground;
flat out vec4 v_own;
flat out vec4 v_look; // those three, and how many strips each corner of a shadow is (shadow() in shape.frag)
// A shadow of up to three strips: half of what each is high with those inside it, and half its width. The last is the middle.
flat out vec4 v_high;
flat out vec4 v_wide;
flat out float v_clear;
flat out uint v_kind;

void main() {
    float reach = a_kind == 1u ? ceil(3.0 * a_look.z) + 1.0 : 0.0;
    // What moves lies between pixels, and has a part of those at its edges.
    vec2 low = max(floor(a_rect.xy - reach), a_clip.xy);
    vec2 high = max(min(ceil(a_rect.xy + a_rect.zw + reach), a_clip.zw), low);
    vec2 corner = vec2(float(gl_VertexID & 1), float(gl_VertexID >> 1));
    gl_Position = vec4(mix(low, high, corner) / u_size * 2.0 - 1.0, 0.0, 1.0);
    v_rect = a_rect;
    v_fill = a_fill;
    v_edge = a_edge;
    v_low = a_low;
    v_ground = a_ground;
    v_own = a_own;
    v_kind = a_kind;
    float strips = a_kind == 1u && a_look.x > 0.0 ? clamp(ceil(1.2 * a_look.x / max(a_look.z, 0.25)), 2.0, 127.0) : 0.0;
    v_look = vec4(a_look, strips);
    v_high = vec4(0.0);
    v_wide = vec4(0.0);
    v_clear = 0.0;
    if (strips > 0.0 && strips <= 3.0) {
        // Few, as in every usual shadow: where they lie is worked out here once. Those past the last have no height.
        float r = a_look.x;
        float e = a_look.y;
        vec4 place = min(vec4(0.0, 1.0, 2.0, 3.0) / strips, 1.0);
        float bend = 2.0 - 1.0 / e;
        v_high = a_rect.w * 0.5 - r * pow(place, vec4(bend));
        vec3 q = 1.0 - pow(min(vec3(0.5, 1.5, 2.5) / strips, 1.0), vec3(bend));
        v_wide = a_rect.z * 0.5 - vec4(r - r * pow(max(1.0 - pow(q, vec3(e)), 0.0), vec3(1.0 / e)), 0.0);
        // Canvas's `Slices.clear`: a box so large that from no pixel its far side is felt.
        v_clear = min(v_high.w, v_wide.x) > 3.3 * a_look.z ? 1.0 : 0.0;
    }
}

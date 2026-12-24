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
flat out vec3 v_look;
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
    v_look = a_look;
    v_kind = a_kind;
}

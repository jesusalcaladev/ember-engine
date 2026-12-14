#version 430 core
//! M2 sprite vertex stage — INSTANCED (one 36-byte record per sprite).
//!
//! The four quad corners come from gl_VertexID as a triangle strip, so no
//! vertex buffer is bound and no CPU vertex expansion happens (the Dawn
//! WGSL did the same). `i_packed` is bytes 28..31 of the record read as one
//! UBYTE4 attribute: x = atlas slot (batching only, unused here),
//! y = shape, z = light layer, w = normal strength (128 == 1.0).

uniform mat4 vp;
uniform vec2 texel;
uniform vec2 inverse;
uniform vec2 pad;

in vec2 i_pos;
in vec2 i_half;
in vec4 i_uv;
in vec4 i_color;
in uvec4 i_packed;
in float i_rot;

out vec2 v_uv;
out vec4 v_color;
out vec2 v_local;
flat out uint v_shape;
flat out uint v_layer;
flat out vec4 v_uv_rect;
flat out float v_normal_strength;

void main() {
    int vi = gl_VertexID;
    float cx = float(vi & 1);
    float cy = float((vi >> 1) & 1);
    vec2 corner = vec2(cx, cy) * 2.0 - 1.0;

    vec2 local = corner * i_half;
    float c = cos(i_rot);
    float s = sin(i_rot);
    vec2 turned = vec2(local.x * c - local.y * s, local.x * s + local.y * c);
    gl_Position = vp * vec4(i_pos + turned, 0.0, 1.0);
    v_uv = mix(i_uv.xy, i_uv.zw, vec2(cx, cy));
    v_color = i_color;
    v_local = corner;
    v_shape = i_packed.y;
    v_layer = i_packed.z;
    v_uv_rect = i_uv;
    v_normal_strength = float(i_packed.w) / 128.0;
}

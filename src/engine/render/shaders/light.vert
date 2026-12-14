#version 430 core
//! M7 light pass vertex stage: one instanced quad per light, corners from
//! gl_VertexID (triangle strip), everything per-instance in the attributes.

uniform mat4 vp;
uniform vec2 screen;
uniform vec2 inv_screen;
uniform vec4 ambient;
uniform vec4 mask_rect;
uniform vec4 surface;

in vec2 i_pos;
in vec2 i_radius_extent;
in vec2 i_half;
in vec2 i_angle_cos;
in vec2 i_cos_inner_energy;
in vec4 i_color;
in vec2 i_atten_soft;
in uint i_flags;
in uint i_cull_mask;

out vec2 v_light_pos;
out vec2 v_world;
out float v_radius;
out float v_energy;
out float v_atten;
out float v_softness;
out float v_cos_outer;
out float v_cos_inner;
out float v_angle;
out float v_shadow_ratio;
flat out uint v_flags;
flat out uint v_filter;
flat out vec4 v_color;
flat out uint v_cull_mask;

void main() {
    int vi = gl_VertexID;
    vec2 corner = vec2(float(vi & 1), float((vi >> 1) & 1)) * 2.0 - 1.0;
    gl_Position = vp * vec4(i_pos + corner * i_half, 0.0, 1.0);
    v_light_pos = i_pos;
    v_world = i_pos + corner * i_half;
    v_radius = i_radius_extent.x;
    v_shadow_ratio = i_radius_extent.y;
    v_energy = i_cos_inner_energy.y;
    v_atten = i_atten_soft.x;
    v_softness = i_atten_soft.y;
    v_cos_outer = i_angle_cos.y;
    v_cos_inner = i_cos_inner_energy.x;
    v_angle = i_angle_cos.x;
    v_flags = i_flags;
    v_filter = (i_flags >> 5) & 3u;
    v_color = i_color;
    v_cull_mask = i_cull_mask;
}

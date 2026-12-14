#version 430 core
//! Untextured sprite variant: solid tint, same three attachments as the
//! textured path (the layer MUST be written here too — see WGSL history:
//! solid sprites still occupy a light layer and occlude).

uniform mat4 vp;
uniform vec2 texel;
uniform vec2 inverse;
uniform vec2 pad;
uniform sampler2D atlas_normal_tex;

in vec2 v_uv;
in vec4 v_color;
in vec2 v_local;
flat in uint v_shape;
flat in uint v_layer;
flat in vec4 v_uv_rect;
flat in float v_normal_strength;

layout(location=0) out vec4 o_color;
layout(location=1) out float o_layer;
layout(location=2) out vec4 o_normal;

void main() {
    // No shape mask here, matching the WGSL solid entry point exactly.
    float rough = texture(atlas_normal_tex, v_uv).b;
    o_color = v_color;
    o_layer = float(v_layer) / 255.0;
    o_normal = vec4(0.5, 0.5, rough, 0.0);
}

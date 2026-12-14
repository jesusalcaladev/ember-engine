#version 430 core
//! SMAA 1x stage (see smaa.wgsl history). uv comes from the fullscreen
//! vertex stage (v_uv, bottom-left origin); neighbor offsets are symmetric
//! so the v-axis flip vs WGSL changes nothing.
uniform vec2 texel;
uniform vec2 inverse;
uniform vec2 params;
uniform sampler2D src_tex;
uniform sampler2D weights_tex;
in vec2 v_uv;
layout(location=0) out vec4 o_color;
float luma(vec3 c) { return dot(c, vec3(0.299, 0.587, 0.114)); }

void main() {
    vec2 t = texel;
    vec2 uv = v_uv;
    float w = texture(weights_tex, uv).x;
    vec2 ortho = vec2(inverse.y, -inverse.x) * t;
    vec4 center = texture(src_tex, uv);
    vec4 a = texture(src_tex, uv - ortho);
    vec4 b = texture(src_tex, uv + ortho);
    o_color = w >= 0.0312 ? mix(a, b, w) : center;
}

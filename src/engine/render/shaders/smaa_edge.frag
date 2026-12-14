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
    vec2 uv = v_uv;
    vec2 t = texel;
    float l_nw = luma(texture(src_tex, uv + vec2(-t.x, -t.y)).rgb);
    float l_ne = luma(texture(src_tex, uv + vec2( t.x, -t.y)).rgb);
    float l_sw = luma(texture(src_tex, uv + vec2(-t.x,  t.y)).rgb);
    float l_se = luma(texture(src_tex, uv + vec2( t.x,  t.y)).rgb);
    float l_m  = luma(texture(src_tex, uv).rgb);
    float l_min = min(l_m, min(min(l_nw, l_ne), min(l_sw, l_se)));
    float l_max = max(l_m, max(max(l_nw, l_ne), max(l_sw, l_se)));
    if (l_max - l_min < max(0.0312, l_max * 0.125)) {
        o_color = vec4(0.0);
        return;
    }
    float d = abs(l_m - l_nw);
    float d_n = abs(l_m - l_ne);
    float d_sw = abs(l_m - l_sw);
    float d_se = abs(l_m - l_se);
    float d_min = min(d, min(min(d_n, d_sw), d_se));
    vec2 dir = vec2(
        (d == abs(l_m - l_nw) || d_sw <= d_min) ? -1.0 : 1.0,
        (d == abs(l_m - l_nw) || d_n <= d_min) ? -1.0 : 1.0);
    o_color = vec4(dir * 0.5 + 0.5, 0.0, 1.0);
}

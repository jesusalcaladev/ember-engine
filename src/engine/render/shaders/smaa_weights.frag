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
    vec2 e = texture(src_tex, uv).rg;
    vec2 dir = e.rg * 2.0 - 1.0;
    vec2 ortho = vec2(dir.y, -dir.x);
    float l_n = luma(texture(src_tex, uv - ortho * t).rgb);
    float l_s = luma(texture(src_tex, uv + ortho * t).rgb);
    float l_w = luma(texture(src_tex, uv + dir * t).rgb);
    float l_e = luma(texture(src_tex, uv - dir * t).rgb);
    float l_m = luma(texture(src_tex, uv).rgb);
    float l_min = min(l_m, min(min(l_n, l_s), min(l_w, l_e)));
    float l_max = max(l_m, max(max(l_n, l_s), max(l_w, l_e)));
    float contrast = l_max - l_min;
    bool has_edge = dot(dir, dir) >= 0.25 && contrast >= max(0.0312, l_max * 0.125);
    float d_n = abs(l_m - l_n);
    float d_s = abs(l_m - l_s);
    float d_w = abs(l_m - l_w);
    float d_e = abs(l_m - l_e);
    float d = d_n;
    d = min(d, d_n); d = min(d, d_s); d = min(d, d_w); d = min(d, d_e);
    float w = has_edge ? (0.5 - 0.5 * clamp(d / params.x, 0.0, 1.0)) : 0.0;
    o_color = vec4(w, w, w, 1.0);
}

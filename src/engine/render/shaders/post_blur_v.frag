#version 430 core
//! Post pass stage (see post.wgsl history): bloom bright-pass / separable
//! blur / composite (fog+tonemap+tint+fade) / copy. Std140 layout identical
//! to the old WGSL PostParams; the backend packs it (writePostUniform).
uniform vec2 texel;
uniform vec2 inv_texel;
uniform vec2 bloom_texel;
uniform float exposure;
uniform float _pad0;
uniform vec2 fog;
uniform vec2 _pad1;
uniform vec4 fog_color;
uniform vec4 flags;
uniform vec2 focus;
uniform vec2 grade;
uniform vec4 fade;
uniform vec4 tint;
uniform vec4 tint_mode;
uniform sampler2D src_tex;
uniform sampler2D bloom_tex;
in vec2 v_uv;
layout(location=0) out vec4 o_color;

vec4 blur(vec2 dir) {
    float w0 = 0.2270270270;
    float w1 = 0.3162162162;
    float w2 = 0.0702702703;
    float o1 = 1.3846153846;
    float o2 = 3.2307692308;
    vec3 acc = texture(src_tex, v_uv).rgb * w0;
    acc += texture(src_tex, v_uv + dir * o1).rgb * w1;
    acc += texture(src_tex, v_uv - dir * o1).rgb * w1;
    acc += texture(src_tex, v_uv + dir * o2).rgb * w2;
    acc += texture(src_tex, v_uv - dir * o2).rgb * w2;
    return vec4(acc, 1.0);
}

void main() { o_color = blur(vec2(0.0, bloom_texel.y)); }

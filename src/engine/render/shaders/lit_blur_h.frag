#version 430 core
//! Lit chain stage: AO blur / bleed blur / resolve (see lit.wgsl history).
uniform vec2 texel;
uniform float bleed;
uniform float ao;
uniform vec4 ambient;
uniform sampler2D src_tex;
uniform sampler2D light_tex;
uniform sampler2D bleed_tex;
uniform sampler2D ao_tex;
in vec2 v_uv;
layout(location=0) out vec4 o_color;
vec4 blur(vec2 delta) {
    vec3 acc = texture(src_tex, v_uv).rgb * 0.375;
    acc += texture(src_tex, v_uv + delta).rgb * 0.25;
    acc += texture(src_tex, v_uv - delta).rgb * 0.25;
    acc += texture(src_tex, v_uv + delta * 2.0).rgb * 0.0625;
    acc += texture(src_tex, v_uv - delta * 2.0).rgb * 0.0625;
    return vec4(acc, 1.0);
}
void main() { o_color = blur(vec2(texel.x, 0.0)); }

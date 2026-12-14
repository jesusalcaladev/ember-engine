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

void main() {
    vec4 albedo = texture(src_tex, v_uv);
    vec3 L = texture(light_tex, v_uv).rgb;
    vec3 bleed_c = texture(bleed_tex, v_uv).rgb;
    float occupancy = texture(ao_tex, v_uv).r;
    vec3 lighting = L + bleed * bleed_c + ambient.rgb * ambient.a;
    float ao_factor = 1.0 - occupancy * ao * (1.0 - albedo.a);
    o_color = vec4(albedo.rgb * lighting * ao_factor, albedo.a);
}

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

float luma(vec3 c) { return dot(c, vec3(0.2126, 0.7152, 0.0722)); }
void main() {
    vec3 c = texture(src_tex, v_uv).rgb;
    float l = luma(c);
    float t = flags.z;
    float knee = max(t * 0.33, 1e-4);
    float w = clamp((l - t + knee) / (2.0 * knee), 0.0, 1.0);
    o_color = vec4(c * w * w, 1.0);
}

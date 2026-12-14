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

vec3 tonemap(vec3 c) {
    float a = 2.51; float b = 0.03; float cc = 2.43; float d = 0.59; float e = 0.14;
    return clamp((c * (a * c + b)) / (c * (cc * c + d) + e), vec3(0.0), vec3(1.0));
}
float grainAt(vec2 uv) {
    vec2 p = uv * vec2(1920.0, 1080.0);
    float h = dot(p, vec2(12.9898, 78.233));
    return fract(sin(h) * 43758.5453) - 0.5;
}
void main() {
    vec3 c = texture(src_tex, v_uv).rgb;
    if (grade.y > 0.0) {
        vec2 dir = (v_uv - 0.5) * grade.y * 0.02;
        float r = texture(src_tex, v_uv + dir).r;
        float b = texture(src_tex, v_uv - dir).b;
        c = vec3(r, c.g, b);
    }
    if (flags.w > 0.0) {
        c += texture(bloom_tex, v_uv).rgb * flags.y;
    }
    c *= exposure;
    if (fog.y > fog.x) {
        float d = length((v_uv - 0.5) * 2.0);
        float t = clamp((d - fog.x) / max(fog.y - fog.x, 1e-6), 0.0, 1.0);
        float f = t * t * (3.0 - 2.0 * t) * fog_color.a;
        c = mix(c, fog_color.rgb, f);
    }
    if (flags.x > 0.0) c = tonemap(c);
    if (tint_mode.x > 0.0 && tint.a > 0.0) {
        float amt = clamp(tint.a, 0.0, 1.0);
        if (tint_mode.x < 1.5) {
            c = c * mix(vec3(1.0), tint.rgb, amt);
        } else if (tint_mode.x < 2.5) {
            c = c + tint.rgb * amt;
        } else {
            c = mix(c, tint.rgb, amt);
        }
    }
    if (grade.x > 0.0) {
        float d = length((v_uv - 0.5) * 2.0);
        float v = smoothstep(0.35, 1.25, d) * clamp(grade.x, 0.0, 1.0);
        c *= (1.0 - v);
    }
    if (tint_mode.y > 0.0) {
        c += grainAt(v_uv) * tint_mode.y;
    }
    if (fade.a > 0.0) {
        c = mix(c, fade.rgb, fade.a);
    }
    o_color = vec4(c, 1.0);
}

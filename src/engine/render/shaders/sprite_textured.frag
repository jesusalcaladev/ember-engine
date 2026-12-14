#version 430 core
//! M2 sprite fragment (textured): colour, light layer and normal into three
//! attachments. Ported line-for-line from the WGSL `fs_main`; the layer and
//! normal targets REPLACE (no blend), the colour target alpha-blends.

uniform mat4 vp;
uniform vec2 texel;
uniform vec2 inverse;
uniform vec2 pad;
uniform sampler2D atlas_tex;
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

float rect_alpha(vec2 uv, vec4 rect) {
    return texture(atlas_tex, clamp(uv, rect.xy, rect.zw)).a;
}

void main() {
    float inset = min(0.5, min(min(v_uv.x, 1.0 - v_uv.x) * texel.x,
                                min(v_uv.y, 1.0 - v_uv.y) * texel.y));
    vec2 uv = clamp(v_uv + vec2(inset) * sign(v_uv - vec2(0.5)), vec2(0.0), vec2(1.0));

    if (v_shape == 1u) {
        if (dot(v_local, v_local) > 1.0) discard;
    }

    vec4 texel_c = texture(atlas_tex, uv);
    vec4 nmap = texture(atlas_normal_tex, clamp(uv, v_uv_rect.xy, v_uv_rect.zw));
    o_color = v_color * texel_c;
    o_layer = float(v_layer) / 255.0;

    float strength = clamp(v_normal_strength, 0.0, 2.0);

    vec2 t = inverse;
    float a_l = rect_alpha(uv - vec2(t.x, 0.0), v_uv_rect);
    float a_r = rect_alpha(uv + vec2(t.x, 0.0), v_uv_rect);
    float a_u = rect_alpha(uv - vec2(0.0, t.y), v_uv_rect);
    float a_d = rect_alpha(uv + vec2(0.0, t.y), v_uv_rect);
    vec2 g = vec2(a_r - a_l, a_d - a_u);
    float gl = length(g);
    vec2 dir = vec2(0.0);
    if (gl > 1e-5) dir = g / gl;
    vec2 enc = clamp(vec2(0.5) + dir * 0.5 * strength, vec2(0.0), vec2(1.0));

    if (nmap.a > 0.5) {
        enc = clamp((nmap.rg * 2.0 - 1.0) * strength * 0.5 + vec2(0.5), vec2(0.0), vec2(1.0));
    }

    o_normal = vec4(enc.x, enc.y, nmap.b, strength);
}

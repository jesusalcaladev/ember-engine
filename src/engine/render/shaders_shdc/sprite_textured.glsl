@vs vs
layout(binding=0) uniform vs_params {
    mat4 vp;
};
//! M2 sprite vertex stage — INSTANCED (one 36-byte record per sprite).
//!
//! The four quad corners come from gl_VertexIndex as a triangle strip, so no
//! vertex buffer is bound and no CPU vertex expansion happens (the Dawn
//! WGSL did the same). `i_packed` is bytes 28..31 of the record read as one
//! UBYTE4 attribute: x = atlas slot (batching only, unused here),
//! y = shape, z = light layer, w = normal strength (128 == 1.0).


in vec2 i_pos;
in vec2 i_half;
in vec4 i_uv;
in vec4 i_color;
in uvec4 i_packed;
in float i_rot;

out vec2 v_uv;
out vec4 v_color;
out vec2 v_local;
flat out uint v_shape;
flat out uint v_layer;
flat out vec4 v_uv_rect;
flat out float v_normal_strength;

void main() {
    int vi = gl_VertexIndex;
    float cx = float(vi & 1);
    float cy = float((vi >> 1) & 1);
    vec2 corner = vec2(cx, cy) * 2.0 - 1.0;

    vec2 local = corner * i_half;
    float c = cos(i_rot);
    float s = sin(i_rot);
    vec2 turned = vec2(local.x * c - local.y * s, local.x * s + local.y * c);
    gl_Position = vp * vec4(i_pos + turned, 0.0, 1.0);
    v_uv = mix(i_uv.xy, i_uv.zw, vec2(cx, cy));
    v_color = i_color;
    v_local = corner;
    v_shape = i_packed.y;
    v_layer = i_packed.z;
    v_uv_rect = i_uv;
    v_normal_strength = float(i_packed.w) / 128.0;
}
@end

@fs fs
layout(binding=1) uniform fs_params {
    vec2 texel;
    vec2 inverse;
    vec2 pad;
};
//! M2 sprite fragment (textured): colour, light layer and normal into three
//! attachments. Ported line-for-line from the WGSL `fs_main`; the layer and
//! normal targets REPLACE (no blend), the colour target alpha-blends.

layout(binding=0) uniform texture2D atlas_tex;
layout(binding=0) uniform sampler atlas_tex_smp;
layout(binding=1) uniform texture2D atlas_normal_tex;
layout(binding=1) uniform sampler atlas_normal_tex_smp;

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
    return texture(sampler2D(atlas_tex, atlas_tex_smp), clamp(uv, rect.xy, rect.zw)).a;
}

void main() {
    float inset = min(0.5, min(min(v_uv.x, 1.0 - v_uv.x) * texel.x,
                                min(v_uv.y, 1.0 - v_uv.y) * texel.y));
    vec2 uv = clamp(v_uv + vec2(inset) * sign(v_uv - vec2(0.5)), vec2(0.0), vec2(1.0));

    if (v_shape == 1u) {
        if (dot(v_local, v_local) > 1.0) discard;
    }

    vec4 texel_c = texture(sampler2D(atlas_tex, atlas_tex_smp), uv);
    vec4 nmap = texture(sampler2D(atlas_normal_tex, atlas_normal_tex_smp), clamp(uv, v_uv_rect.xy, v_uv_rect.zw));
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
@end

@program sprite_textured vs fs

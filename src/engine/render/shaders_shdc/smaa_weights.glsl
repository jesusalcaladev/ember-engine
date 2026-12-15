@vs vs
// Fullscreen triangle: 3 vertices generated from gl_VertexIndex, no vertex
// buffer. uv is bottom-left origin (GL clip space), which is the texture
// space of every target this engine renders (row 0 in memory = v 0).
out vec2 v_uv;
void main() {
    vec2 p = vec2(float((gl_VertexIndex << 1) & 2), float(gl_VertexIndex & 2));
    // Triangle corners (-1,-1) (3,-1) (-1,3): one covers the clip square.
    vec2 pos = vec2(p.x * 4.0 - 1.0, p.y * 4.0 - 1.0);
    gl_Position = vec4(pos, 0.0, 1.0);
    v_uv = pos * 0.5 + 0.5;
}
@end

@fs fs
layout(binding=0) uniform fs_params {
    vec2 texel;
    vec2 params;
};

//! SMAA 1x stage (see smaa.wgsl history). uv comes from the fullscreen
//! vertex stage (v_uv, bottom-left origin); neighbor offsets are symmetric
//! so the v-axis flip vs WGSL changes nothing.
layout(binding=0) uniform texture2D src_tex;
layout(binding=0) uniform sampler src_tex_smp;
layout(binding=1) uniform texture2D weights_tex;
layout(binding=1) uniform sampler weights_tex_smp;
in vec2 v_uv;
layout(location=0) out vec4 o_color;
float luma(vec3 c) { return dot(c, vec3(0.299, 0.587, 0.114)); }

void main() {
    vec2 uv = v_uv;
    vec2 t = texel;
    vec2 e = texture(sampler2D(src_tex, src_tex_smp), uv).rg;
    vec2 dir = e.rg * 2.0 - 1.0;
    vec2 ortho = vec2(dir.y, -dir.x);
    float l_n = luma(texture(sampler2D(src_tex, src_tex_smp), uv - ortho * t).rgb);
    float l_s = luma(texture(sampler2D(src_tex, src_tex_smp), uv + ortho * t).rgb);
    float l_w = luma(texture(sampler2D(src_tex, src_tex_smp), uv + dir * t).rgb);
    float l_e = luma(texture(sampler2D(src_tex, src_tex_smp), uv - dir * t).rgb);
    float l_m = luma(texture(sampler2D(src_tex, src_tex_smp), uv).rgb);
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
@end

@program smaa_weights vs fs

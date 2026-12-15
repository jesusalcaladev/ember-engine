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
    float l_nw = luma(texture(sampler2D(src_tex, src_tex_smp), uv + vec2(-t.x, -t.y)).rgb);
    float l_ne = luma(texture(sampler2D(src_tex, src_tex_smp), uv + vec2( t.x, -t.y)).rgb);
    float l_sw = luma(texture(sampler2D(src_tex, src_tex_smp), uv + vec2(-t.x,  t.y)).rgb);
    float l_se = luma(texture(sampler2D(src_tex, src_tex_smp), uv + vec2( t.x,  t.y)).rgb);
    float l_m  = luma(texture(sampler2D(src_tex, src_tex_smp), uv).rgb);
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
@end

@program smaa_edge vs fs

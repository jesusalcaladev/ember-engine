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
    vec2 inverse;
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
    vec2 t = texel;
    vec2 uv = v_uv;
    float w = texture(sampler2D(weights_tex, weights_tex_smp), uv).x;
    vec2 ortho = vec2(inverse.y, -inverse.x) * t;
    vec4 center = texture(sampler2D(src_tex, src_tex_smp), uv);
    vec4 a = texture(sampler2D(src_tex, src_tex_smp), uv - ortho);
    vec4 b = texture(sampler2D(src_tex, src_tex_smp), uv + ortho);
    o_color = w >= 0.0312 ? mix(a, b, w) : center;
}
@end

@program smaa_blend vs fs

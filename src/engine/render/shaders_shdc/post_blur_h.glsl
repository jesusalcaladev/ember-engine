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
    vec2 bloom_texel;
    vec2 fog;
    vec4 fade;
    vec4 tint;
};

//! Post pass stage (see post.wgsl history): bloom bright-pass / separable
//! blur / composite (fog+tonemap+tint+fade) / copy. Std140 layout identical
//! to the old WGSL PostParams; the backend packs it (writePostUniform).
layout(binding=0) uniform texture2D src_tex;
layout(binding=0) uniform sampler src_tex_smp;
layout(binding=1) uniform texture2D bloom_tex;
layout(binding=1) uniform sampler bloom_tex_smp;
in vec2 v_uv;
layout(location=0) out vec4 o_color;

vec4 blur(vec2 dir) {
    float w0 = 0.2270270270;
    float w1 = 0.3162162162;
    float w2 = 0.0702702703;
    float o1 = 1.3846153846;
    float o2 = 3.2307692308;
    vec3 acc = texture(sampler2D(src_tex, src_tex_smp), v_uv).rgb * w0;
    acc += texture(sampler2D(src_tex, src_tex_smp), v_uv + dir * o1).rgb * w1;
    acc += texture(sampler2D(src_tex, src_tex_smp), v_uv - dir * o1).rgb * w1;
    acc += texture(sampler2D(src_tex, src_tex_smp), v_uv + dir * o2).rgb * w2;
    acc += texture(sampler2D(src_tex, src_tex_smp), v_uv - dir * o2).rgb * w2;
    return vec4(acc, 1.0);
}

void main() { o_color = blur(vec2(bloom_texel.x, 0.0)); }
@end

@program post_blur_h vs fs

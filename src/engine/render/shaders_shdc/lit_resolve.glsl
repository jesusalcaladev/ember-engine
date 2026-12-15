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
    float bleed;
    float ao;
    vec4 ambient;
};

//! Lit chain stage: AO blur / bleed blur / resolve (see lit.wgsl history).
layout(binding=0) uniform texture2D src_tex;
layout(binding=0) uniform sampler src_tex_smp;
layout(binding=1) uniform texture2D light_tex;
layout(binding=1) uniform sampler light_tex_smp;
layout(binding=2) uniform texture2D bleed_tex;
layout(binding=2) uniform sampler bleed_tex_smp;
layout(binding=3) uniform texture2D ao_tex;
layout(binding=3) uniform sampler ao_tex_smp;
in vec2 v_uv;
layout(location=0) out vec4 o_color;
vec4 blur(vec2 delta) {
    vec3 acc = texture(sampler2D(src_tex, src_tex_smp), v_uv).rgb * 0.375;
    acc += texture(sampler2D(src_tex, src_tex_smp), v_uv + delta).rgb * 0.25;
    acc += texture(sampler2D(src_tex, src_tex_smp), v_uv - delta).rgb * 0.25;
    acc += texture(sampler2D(src_tex, src_tex_smp), v_uv + delta * 2.0).rgb * 0.0625;
    acc += texture(sampler2D(src_tex, src_tex_smp), v_uv - delta * 2.0).rgb * 0.0625;
    return vec4(acc, 1.0);
}

void main() {
    vec4 albedo = texture(sampler2D(src_tex, src_tex_smp), v_uv);
    vec3 L = texture(sampler2D(light_tex, light_tex_smp), v_uv).rgb;
    vec3 bleed_c = texture(sampler2D(bleed_tex, bleed_tex_smp), v_uv).rgb;
    float occupancy = texture(sampler2D(ao_tex, ao_tex_smp), v_uv).r;
    vec3 lighting = L + bleed * bleed_c + ambient.rgb * ambient.a;
    float ao_factor = 1.0 - occupancy * ao * (1.0 - albedo.a);
    o_color = vec4(albedo.rgb * lighting * ao_factor, albedo.a);
}
@end

@program lit_resolve vs fs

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
    float exposure;
    vec2 fog;
    vec4 fog_color;
    vec4 flags;
    vec2 grade;
    vec4 fade;
    vec4 tint;
    vec4 tint_mode;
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
    vec3 c = texture(sampler2D(src_tex, src_tex_smp), v_uv).rgb;
    if (grade.y > 0.0) {
        vec2 dir = (v_uv - 0.5) * grade.y * 0.02;
        float r = texture(sampler2D(src_tex, src_tex_smp), v_uv + dir).r;
        float b = texture(sampler2D(src_tex, src_tex_smp), v_uv - dir).b;
        c = vec3(r, c.g, b);
    }
    if (flags.w > 0.0) {
        c += texture(sampler2D(bloom_tex, bloom_tex_smp), v_uv).rgb * flags.y;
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
@end

@program post_composite vs fs

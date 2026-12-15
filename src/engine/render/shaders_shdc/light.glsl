@vs vs
layout(binding=0) uniform vs_params {
    mat4 vp;
};
//! M7 light pass vertex stage: one instanced quad per light, corners from
//! gl_VertexIndex (triangle strip), everything per-instance in the attributes.


in vec2 i_pos;
in vec2 i_radius_extent;
in vec2 i_half;
in vec2 i_angle_cos;
in vec2 i_cos_inner_energy;
in vec4 i_color;
in vec2 i_atten_soft;
in uint i_flags;
in uint i_cull_mask;

out vec2 v_light_pos;
out vec2 v_world;
out float v_radius;
out float v_energy;
out float v_atten;
out float v_softness;
out float v_cos_outer;
out float v_cos_inner;
out float v_angle;
out float v_shadow_ratio;
flat out uint v_flags;
flat out uint v_filter;
flat out vec4 v_color;
flat out uint v_cull_mask;

void main() {
    int vi = gl_VertexIndex;
    vec2 corner = vec2(float(vi & 1), float((vi >> 1) & 1)) * 2.0 - 1.0;
    gl_Position = vp * vec4(i_pos + corner * i_half, 0.0, 1.0);
    v_light_pos = i_pos;
    v_world = i_pos + corner * i_half;
    v_radius = i_radius_extent.x;
    v_shadow_ratio = i_radius_extent.y;
    v_energy = i_cos_inner_energy.y;
    v_atten = i_atten_soft.x;
    v_softness = i_atten_soft.y;
    v_cos_outer = i_angle_cos.y;
    v_cos_inner = i_cos_inner_energy.x;
    v_angle = i_angle_cos.x;
    v_flags = i_flags;
    v_filter = (i_flags >> 5) & 3u;
    v_color = i_color;
    v_cull_mask = i_cull_mask;
}
@end

@fs fs
layout(binding=1) uniform fs_params {
    vec2 screen;
    vec2 inv_screen;
    vec4 ambient;
    vec4 mask_rect;
    vec4 surface;
};
//! M7: the light pass fragment stage. Ported from `light.wgsl` line for line
//! logic; the CPU reference in `light.zig` remains the correctness anchor.
//! Differences are mechanical: texelFetch with a flipped Y (GL framebuffer
//! origin is bottom-left, the layer/normal attachments are indexed from the
//! top), and `textureSize` instead of `textureDimensions`.


layout(binding=0) uniform texture2D shadow_map;
layout(binding=0) uniform sampler shadow_map_smp;
layout(binding=1) uniform texture2D layer_tex;
layout(binding=1) uniform sampler layer_tex_smp;
layout(binding=2) uniform texture2D normal_tex;
layout(binding=2) uniform sampler normal_tex_smp;
layout(binding=3) uniform texture2DArray dir_shadow;
layout(binding=3) uniform sampler dir_shadow_smp;

in vec2 v_light_pos;
in vec2 v_world;
in float v_radius;
in float v_energy;
in float v_atten;
in float v_softness;
in float v_cos_outer;
in float v_cos_inner;
in float v_angle;
in float v_shadow_ratio;
flat in uint v_flags;
flat in uint v_filter;
flat in vec4 v_color;
flat in uint v_cull_mask;

layout(location=0) out vec4 o_light;

const uint KIND_POINT = 0u;
const uint KIND_SPOT = 1u;
const uint KIND_DIRECTIONAL = 2u;
const uint KIND_AMBIENT = 3u;
const uint LAYER_WILDCARD = 255u;

float intervalVis(vec2 se, float r01, float w) {
    float enter = smoothstep(se.x - w, se.x, r01);
    float leave = smoothstep(se.y, se.y + w, r01);
    return 1.0 - enter * (1.0 - leave);
}

float directionalVisibility(vec2 world, uint layer, uint steps, float softness) {
    vec4 rect = mask_rect;
    if (rect.z <= 0.0 || rect.w <= 0.0) return 1.0;
    vec2 uv = (world - rect.xy) / rect.zw;
    if (uv.x < 0.0 || uv.y < 0.0 || uv.x >= 1.0 || uv.y >= 1.0) return 1.0;
    ivec2 dims_i = textureSize(sampler2DArray(dir_shadow, dir_shadow_smp), 0).xy;
    vec2 dims = vec2(dims_i);
    ivec2 max_i = dims_i - ivec2(1);
    ivec2 base = ivec2(floor(uv * dims));
    int li = int(layer);

    float occ = texelFetch(sampler2DArray(dir_shadow, dir_shadow_smp), ivec3(clamp(base, ivec2(0), max_i), li), 0).r;
    if (steps != 0u) {
        int rr = steps >= 2u ? 2 : 1;
        rr = max(rr, int(round(max(softness, 0.0) * 12.0)));
        float sum = 0.0;
        float n = 0.0;
        for (int dy = -rr; dy <= rr; dy++) {
            for (int dx = -rr; dx <= rr; dx++) {
                ivec2 o = clamp(base + ivec2(dx, dy), ivec2(0), max_i);
                sum += texelFetch(sampler2DArray(dir_shadow, dir_shadow_smp), ivec3(o, li), 0).r;
                n += 1.0;
            }
        }
        occ = sum / max(n, 1.0);
    }
    return 1.0 - occ;
}

void main() {
    uint kind = v_flags & 7u;
    vec4 color = v_color;

    // Framebuffer pixel identity, flipped to texture rows (see header).
    ivec2 ip = ivec2(gl_FragCoord.xy);
    ip.y = int(screen.y) - 1 - ip.y;

    if (v_cull_mask != 0xFFFFFFFFu) {
        float raw = texelFetch(sampler2D(layer_tex, layer_tex_smp), ip, 0).r * 255.0;
        uint layer = uint(raw + 0.5);
        uint bit = (v_cull_mask >> layer) & 1u;
        if (layer != LAYER_WILDCARD && bit == 0u) {
            o_light = vec4(0.0);
            return;
        }
    }

    vec2 to_pixel = v_world - v_light_pos;
    float dist = length(to_pixel);
    float radius = max(v_radius, 1e-4);
    float rec01 = dist / radius;

    float falloff = 0.0;
    if (kind == KIND_AMBIENT) {
        falloff = 1.0 - smoothstep(0.8, 1.0, rec01);
    } else if (kind == KIND_POINT) {
        falloff = 1.0 - min(rec01, 1.0);
    } else {
        vec2 light_dir = vec2(cos(v_angle), sin(v_angle));
        vec2 pixel_dir = to_pixel / max(dist, 1e-6);
        float c = dot(light_dir, pixel_dir);
        if (c >= v_cos_inner) {
            falloff = 1.0 - min(rec01, 1.0);
        } else if (c <= v_cos_outer) {
            falloff = 0.0;
        } else {
            float t = (c - v_cos_outer) / max(v_cos_inner - v_cos_outer, 1e-6);
            falloff = t * t * (3.0 - 2.0 * t) * (1.0 - min(rec01, 1.0));
        }
    }
    if (falloff <= 0.0) {
        o_light = vec4(0.0);
        return;
    }
    falloff = pow(max(falloff, 0.0), max(v_atten, 0.0));

    float vis = 1.0;
    if ((v_flags & (1u << 7u)) != 0u) {
        uint channel = (v_flags >> 8u) & 15u;
        if (kind == KIND_DIRECTIONAL) {
            vis = directionalVisibility(v_world, channel, v_filter, v_softness);
            if (vis <= 0.0) {
                o_light = vec4(0.0);
                return;
            }
        } else {
            float theta = atan(to_pixel.y, to_pixel.x);
            if (theta < 0.0) theta += 6.283185307179586;
            int n_angles = textureSize(sampler2D(shadow_map, shadow_map_smp), 0).x;
            float turn = 6.283185307179586 / float(n_angles);
            uint idx = min(uint(theta / turn), uint(n_angles - 1));

            float r01 = rec01 / max(v_shadow_ratio, 1e-4);
            float w = max(v_softness * r01, 1e-4);

            vec2 se = texelFetch(sampler2D(shadow_map, shadow_map_smp), ivec2(int(idx), int(channel)), 0).rg;
            vis = intervalVis(se, r01, w);

            if (v_filter != 0u) {
                uint ni = uint(n_angles);
                vec2 sp = texelFetch(sampler2D(shadow_map, shadow_map_smp), ivec2(int((idx + ni - 1u) % ni), int(channel)), 0).rg;
                vec2 sn = texelFetch(sampler2D(shadow_map, shadow_map_smp), ivec2(int((idx + 1u) % ni), int(channel)), 0).rg;
                float vp = intervalVis(sp, r01, w);
                float vn = intervalVis(sn, r01, w);
                if (v_filter == 1u) {
                    vis = vp * 0.25 + vis * 0.5 + vn * 0.25;
                } else if (v_filter == 2u) {
                    vis = vis * 0.5 + 0.5 * vn;
                } else {
                    vec2 sn2 = texelFetch(sampler2D(shadow_map, shadow_map_smp), ivec2(int((idx + 2u) % ni), int(channel)), 0).rg;
                    vec2 sp2 = texelFetch(sampler2D(shadow_map, shadow_map_smp), ivec2(int((idx + ni - 2u) % ni), int(channel)), 0).rg;
                    vis = intervalVis(sp2, r01, w) * 0.15 + vp * 0.2 + vis * 0.3 +
                          vn * 0.2 + intervalVis(sn2, r01, w) * 0.15;
                }
            }
        }
    }

    float a = falloff * vis * v_energy * color.a;
    float spec = 0.0;

    vec4 n4 = texelFetch(sampler2D(normal_tex, normal_tex_smp), ip, 0);
    float s = n4.a;
    if (s > 0.0) {
        float factor = 1.0;
        if (kind != KIND_AMBIENT) {
            vec2 nxy = n4.rg * 2.0 - 1.0;
            float nz = sqrt(max(0.0, 1.0 - dot(nxy, nxy)));

            vec2 ldir;
            if (kind == KIND_POINT || kind == KIND_SPOT) {
                ldir = normalize(v_light_pos - v_world);
            } else {
                ldir = vec2(cos(v_angle), sin(v_angle));
            }

            float dial = float((v_flags >> 12u) & 255u) / 255.0;
            vec3 L;
            if (kind == KIND_DIRECTIONAL) {
                float elev = dial * 1.5707963267948966;
                L = normalize(vec3(ldir * cos(elev), max(sin(elev), 0.05)));
            } else {
                float zl = dial / max(rec01, 0.02);
                if (dial <= 0.0) zl = 0.5;
                L = normalize(vec3(ldir, max(zl, 0.05)));
            }

            float d = dot(vec3(nxy, nz), L);
            factor = pow(clamp((d + 0.5) / 1.5, 0.0, 1.0), 1.5);

            if (surface.x > 0.0) {
                vec3 V = vec3(0.0, 0.0, 1.0);
                vec3 H = normalize(L + V);
                float nh = max(dot(vec3(nxy, nz), H), 0.0);
                float rough = clamp(n4.b, 0.02, 1.0);
                float r2 = rough * rough;
                float shininess = max(2.0 / (r2 * r2) - 2.0, 0.0);
                spec = surface.x * pow(nh, shininess);
            }
        }
        a *= factor;
    }
    o_light = vec4(color.rgb * (a + spec), a);
}
@end

@program light vs fs

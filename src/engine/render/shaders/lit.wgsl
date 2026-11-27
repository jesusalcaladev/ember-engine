//! Lit: AO blur, light-bleed blur, and the final resolve.
//!
//! Three entry points in one file because they are one chain: the sprite pass
//! writes albedo, the light pass writes direct light, and the two blur passes
//! make soft occlusion and spill before the resolve puts the frame together.
//!
//! # Why the blurs are separable
//!
//! A 2D Gaussian is a outer product of two 1D ones, so five taps across and
//! five taps down cost ten samples, not twenty-five. Both passes share one
//! bind group and one sampler: the blurs only ever read `src_tex`, and the
//! additional textures are bound as placeholders so a single layout serves
//! all three pipelines.
//!
//! # Why AO multiplies the GROUND and not the sprite
//!
//! `occupancy` is how much solid sprite cover sits over a pixel. Darkening by
//! it would darken the sprite itself wherever it is opaque — a black outline
//! around every object, which reads as a rendering error. Multiplying by
//! `1 - albedo.a` restricts the shadow to the empty ground UNDER the sprite,
//! which is the only place contact shadow is meaningful in a 2D scene.

struct Params {
    /// 1 / source width, 1 / source height — one texel in UV.
    texel: vec2f,
    /// How much of the blurred light is added back. Zero disables bleed.
    bleed: f32,
    /// How dark the ground under a sprite gets. Zero disables AO.
    ao: f32,
    /// Ambient rgb plus its opacity in alpha.
    ambient: vec4f,
};
// 8 + 4 + 4 + 16 = 32 bytes, aligned as a uniform struct requires.

@group(0) @binding(0) var<uniform> params: Params;
@group(0) @binding(1) var src_tex: texture_2d<f32>;
@group(0) @binding(2) var src_smp: sampler;
@group(0) @binding(3) var light_tex: texture_2d<f32>;
@group(0) @binding(4) var bleed_tex: texture_2d<f32>;
@group(0) @binding(5) var ao_tex: texture_2d<f32>;

struct VSOut {
    @builtin(position) pos: vec4f,
    @location(0) uv: vec2f,
};

/// A fullscreen triangle from the vertex index — no vertex buffer, and no
/// diagonal seam: a quad is two triangles whose shared edge is somewhere the
/// rasterizer's fill rules can disagree with themselves.
fn fullscreenVertex(vi: u32) -> VSOut {
    var out: VSOut;
    // 0,0 / 2,0 / 0,2 covers the whole clip square.
    let x = f32((vi << 1u) & 2u);
    let y = f32(vi & 2u);
    out.pos = vec4f(x * 2.0 - 1.0, 1.0 - y * 2.0, 0.0, 1.0);
    out.uv = vec2f(x, y);
    return out;
}

@vertex
fn vs_main(@builtin(vertex_index) vi: u32) -> VSOut {
    return fullscreenVertex(vi);
}

/// The lighting POST pipelines are built by the same helper as SMAA's, which
/// asks every module for `vs_fullscreen`. Without this entry point Dawn rejects
/// lit.ao / lit.bleed / lit.resolve and the editor's scene pass is invalid.
@vertex
fn vs_fullscreen(@builtin(vertex_index) vi: u32) -> VSOut {
    return fullscreenVertex(vi);
}

/// Five taps at 0, ±1 and ±2 texels, Pascal weights (1,4,6,4,1)/16. A real
/// Gaussian would need an `exp` per tap for a difference nobody can see.
fn blur(uv: vec2f, delta: vec2f) -> vec4f {
    var acc = textureSample(src_tex, src_smp, uv).rgb * 0.375;
    acc = acc + textureSample(src_tex, src_smp, uv + delta).rgb * 0.25;
    acc = acc + textureSample(src_tex, src_smp, uv - delta).rgb * 0.25;
    acc = acc + textureSample(src_tex, src_smp, uv + delta * 2.0).rgb * 0.0625;
    acc = acc + textureSample(src_tex, src_smp, uv - delta * 2.0).rgb * 0.0625;
    return vec4f(acc, 1.0);
}

/// Pass 1: horizontal half — the source is whichever mask is being softened.
@fragment
fn fs_blur_h(in: VSOut) -> @location(0) vec4f {
    return blur(in.uv, vec2f(params.texel.x, 0.0));
}

/// Pass 2: vertical half. The two together are one round Gaussian blob.
@fragment
fn fs_blur_v(in: VSOut) -> @location(0) vec4f {
    return blur(in.uv, vec2f(0.0, params.texel.y));
}

/// Pass 3: albedo times everything that arrived, with ground-only AO.
@fragment
fn fs_resolve(in: VSOut) -> @location(0) vec4f {
    let albedo = textureSample(src_tex, src_smp, in.uv);
    let L = textureSample(light_tex, src_smp, in.uv).rgb;
    let bleed = textureSample(bleed_tex, src_smp, in.uv).rgb;
    let occupancy = textureSample(ao_tex, src_smp, in.uv).r;

    // Bleed is light that spilled past its quad, so it ADDS rather than
    // replacing; ambient is a floor multiplied by its own opacity.
    let lighting = L + params.bleed * bleed + params.ambient.rgb * params.ambient.a;
    let ao_factor = 1.0 - occupancy * params.ao * (1.0 - albedo.a);
    return vec4f(albedo.rgb * lighting * ao_factor, albedo.a);
}

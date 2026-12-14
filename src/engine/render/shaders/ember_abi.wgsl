//! Ember shader ABI v1 — the prelude prepended to every user shader (F2).
//!
//! A user shader is ONE fragment function; everything else is the engine's:
//!
//! ```wgsl
//! fn ember_fragment(in: FragmentIn) -> FragmentOut {
//!     var c = in.color * textureSample(atlas_tex, atlas_smp, in.uv);
//!     if (ember_noise(in.uv * 3.0) < threshold()) { discard; }
//!     return FragmentOut(c, in.layer, in.normal);
//! }
//! ```
//!
//! Contract (versioned by the struct names — a v2 prelude ships beside this
//! file, never edits it in place):
//! - The vertex stage, the instanced layout and the 3-target fragment output
//!   (color / light-layer / normal) are IDENTICAL to `sprite.wgsl`. A user
//!   fragment that does not write layer+normal breaks the light pass, so
//!   `FragmentIn` carries pass-throughs and the wrapper fills them.
//! - `@group(1)` is the per-material binding: binding 0 = the 16-float param
//!   block (std140-packed by `shader_registry.zig`), binding 1 = the
//!   material's extra texture (`tex1`, 1x1 white when unbound), binding 2 =
//!   its sampler. Binds are per material INSTANCE, created at load.
//! - Param accessors (`threshold()`, `edge_color()`…) are generated per
//!   shader from its schema and inserted between this prelude and the user
//!   source by `shader_registry.assemble`.
//! - `ember_time()` is game time in seconds (the fixed-step clock), never
//!   wall clock — determinism (spec §6) depends on it.

struct Globals {
    vp: mat4x4<f32>,
    texel: vec2f,
    inverse: vec2f,
    time: f32,
    _pad0: f32,
    _pad1: vec2f,
};

@group(0) @binding(0) var<uniform> globals: Globals;
@group(0) @binding(1) var atlas_tex: texture_2d<f32>;
@group(0) @binding(2) var atlas_smp: sampler;
@group(0) @binding(3) var atlas_normal_tex: texture_2d<f32>;

struct EmberMaterialParams {
    p: array<f32, 16>,
};

@group(1) @binding(0) var<uniform> ember_mat: EmberMaterialParams;
@group(1) @binding(1) var ember_tex1: texture_2d<f32>;
@group(1) @binding(2) var ember_smp: sampler;

struct Instance {
    @location(0) pos: vec2f,
    @location(1) half: vec2f,
    @location(2) uv: vec4f,
    @location(3) color: vec4f,
    @location(4) slot: u32,
    @location(5) shape: u32,
    @location(6) layer: u32,
    @location(7) rot: f32,
    @location(8) normal_strength: u32,
};

struct VSOut {
    @builtin(position) pos: vec4f,
    @location(0) uv: vec2f,
    @location(1) color: vec4f,
    @location(2) local: vec2f,
    @location(3) @interpolate(flat) shape: u32,
    @location(4) @interpolate(flat) layer: u32,
    @location(5) @interpolate(flat) uv_rect: vec4f,
    @location(6) @interpolate(flat) normal_strength: f32,
};

@vertex
fn vs_main(@builtin(vertex_index) vi: u32, inst: Instance) -> VSOut {
    let cx = f32(vi & 1u);
    let cy = f32((vi >> 1u) & 1u);
    let corner = vec2f(cx, cy) * 2.0 - 1.0;
    var out: VSOut;
    let local = corner * inst.half;
    let c = cos(inst.rot);
    let s = sin(inst.rot);
    let turned = vec2f(local.x * c - local.y * s, local.x * s + local.y * c);
    out.pos = globals.vp * vec4f(inst.pos + turned, 0.0, 1.0);
    out.uv = mix(inst.uv.xy, inst.uv.zw, vec2f(cx, cy));
    out.color = inst.color;
    out.local = corner;
    out.shape = inst.shape;
    out.layer = inst.layer;
    out.uv_rect = inst.uv;
    out.normal_strength = f32(inst.normal_strength) / 128.0;
    return out;
}

struct FragmentIn {
    uv: vec2f,
    uv_rect: vec4f,
    color: vec4f,
    local: vec2f,
    shape: u32,
    layer: u32,
    normal_strength: f32,
    normal: vec3f,
};

struct FragmentOut {
    @location(0) color: vec4f,
    @location(1) layer: f32,
    @location(2) normal: vec4f,
};

fn ember_time() -> f32 {
    return globals.time;
}

/// Sample the material's extra texture (1x1 white when the material binds none).
fn ember_tex1_sample(uv: vec2f) -> vec4f {
    return textureSample(ember_tex1, ember_smp, uv);
}

// NOTE: no declaration of `ember_fragment` here — WGSL has no prototypes.
// The assembler appends the `@fragment fs_main` wrapper AFTER the user
// source, and the wrapper calls the user's `ember_fragment`.

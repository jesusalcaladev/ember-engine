#version 430 core
//! Ember shader ABI v1 (GLSL) — the prelude prepended to every user shader.
//!
//! A user shader is ONE fragment function; everything else is the engine's:
//!
//! ```glsl
//! FragmentOut ember_fragment(FragmentIn fin) {
//!     vec4 c = fin.color * texture(atlas_tex, fin.uv);
//!     if (ember_noise(fin.uv * 3.0) < threshold()) { discard; }
//!     return FragmentOut(c, float(fin.layer) / 255.0, vec4(0.5, 0.5, 1.0, 0.0));
//! }
//! ```
//!
//! Contract (versioned by the struct names — a v2 prelude ships beside this
//! file, never edits it in place):
//! - The vertex stage, the instanced layout and the 3-target fragment output
//!   (color / light-layer / normal) are IDENTICAL to `sprite.vert` +
//!   `sprite_textured.frag`. A user fragment that does not write layer+normal
//!   breaks the light pass, so `FragmentIn` carries pass-throughs and the
//!   wrapper fills them.
//! - Uniform block 1 is the per-material block: `ember_p[16]` (std140-packed
//!   by `shader_registry.zig`), plus the material's extra texture (`ember_tex1`,
//!   1x1 white when unbound).
//! - Param accessors (`threshold()`, `edge_color()`...) are generated per
//!   shader from its schema and inserted between this prelude and the user
//!   source by `shader_registry.assemble`.
//! - `ember_time()` is game time in seconds (the fixed-step clock), never
//!   wall clock — determinism (spec §6) depends on it.

layout(std140) uniform Globals {
    mat4 vp;
    vec2 texel;
    vec2 inverse;
    float ember_time_v;
    float _pad0;
    vec2 _pad1;
};
layout(std140) uniform EmberMaterial {
    float ember_p[16];
};
uniform sampler2D atlas_tex;
uniform sampler2D atlas_normal_tex;
uniform sampler2D ember_tex1;

in vec2 v_uv;
in vec4 v_color;
in vec2 v_local;
flat in uint v_shape;
flat in uint v_layer;
flat in vec4 v_uv_rect;
flat in float v_normal_strength;

struct FragmentIn {
    vec2 uv;
    vec4 uv_rect;
    vec4 color;
    vec2 local;
    uint shape;
    uint layer;
    float normal_strength;
    vec3 normal;
};

struct FragmentOut {
    vec4 color;
    float layer;
    vec4 normal;
};

float ember_time() { return ember_time_v; }
vec4 ember_tex1_sample(vec2 uv) { return texture(ember_tex1, uv); }

// NOTE: no declaration of `ember_fragment` here — the assembler appends the
// `main` wrapper AFTER the user source, and the wrapper calls the user's
// `ember_fragment`.

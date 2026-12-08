//! M7: the light pass.
//!
//! One instanced quad per light. Everything a pixel needs — where the light is,
//! how far it reaches, how wide its cone is, how soft its shadow is — arrives in
//! the instance. The only texture lookups are the shadow the CPU built, which is
//! an angular [start, end] interval for a lamp and a projected 2D mask for a
//! sun, plus the layer and normal attachments the sprite pass wrote.
//!
//! # Why a quad per light and not a fullscreen loop
//!
//! A fullscreen fragment loop over twenty lights reads every light of the scene
//! for every pixel of every frame, whether or not the light reaches that pixel.
//! A quad per light is bounded by the lit area, and it discards nothing: the
//! falloff reaches exactly zero at the quad's edge, which is why the quad can be
//! exactly the light's radius.
//!
//! # The three blend modes are three pipelines, not a branch
//!
//! `add` and `subtract` are different blend factors, and `mix` is a lerp that
//! only the fixed-function blend stage can express: the fragment program cannot
//! read the destination it is writing. So the three modes are three pipelines
//! sharing one vertex layout and one fragment program, and the mode is part of
//! the instance's flags — which is also how the CPU reference selects it.
//!
//! # This mirrors `light.zig`'s `coverage` and `sampleLight`
//!
//! Line for line, function for function. The CPU half is the reference because
//! it can be tested headless, which is the only reason to trust a shader nobody
//! can read. If the two ever disagree, the CPU is right and the shader has a bug.
//! The diffuse term at the end of `fs_main` is `sampleLight` in particular: the
//! normal decoding, the elevation packed into the flags and the half-Lambert
//! wrap are written out in both languages on purpose.

struct LightIn {
    /// Byte 0: world centre.
    @location(0) pos: vec2f,
    /// Byte 8: reach (used), extent (unused).
    @location(1) radius_extent: vec2f,
    /// Byte 16: quad half extents.
    @location(2) half: vec2f,
    /// Byte 24: direction in radians, cos of the outer cone.
    @location(3) angle_cos: vec2f,
    /// Byte 32: cos of the inner cone, energy.
    @location(4) cos_inner_energy: vec2f,
    /// Byte 40: rgb + opacity.
    @location(5) color: vec4f,
    /// Byte 56: attenuation exponent, shadow softness.
    @location(6) atten_soft: vec2f,
    /// Byte 64: the packed flags (kind, blend, filter, shadow, channel).
    @location(7) flags: u32,
    /// Byte 68: the sprite layers this light affects, as a bitmask.
    ///
    /// A separate attribute and not part of the packed flags because it is 32
    /// bits of its own: cramming it in would mean either a second vertex buffer
    /// or dropping to u16 layers, and the mask is the one field a scene with
    /// twenty lights most wants to vary between them.
    @location(8) cull_mask: u32,
};

// flags: kind & 7 | blend << 3 | filter << 5 | has_shadow << 7 | channel << 8
const KIND_MASK: u32 = 7u;
const KIND_POINT: u32 = 0u;
const KIND_SPOT: u32 = 1u;
const KIND_DIRECTIONAL: u32 = 2u;
// An ambient is not a point light at a large radius: its curve is FLAT across
// 80% of its reach, because the whole point of an ambient is that it does not
// dim as you walk away from it.
const KIND_AMBIENT: u32 = 3u;
const HAS_SHADOW_SHIFT: u32 = 7u;
const CHANNEL_SHIFT: u32 = 8u;
const CHANNEL_MASK: u32 = 15u;

struct Globals {
    vp: mat4x4f,
    // Screen size in pixels and the inverse.
    screen: vec2f,
    inv_screen: vec2f,
    // Ambient colour and the global light energy: the Environment (M7).
    ambient: vec4f,
    // The occluder mask's world rectangle: xy = min, zw = size. The directional
    // shadow masks are indexed by WORLD position, so this is how a fragment
    // becomes a texel. Zero size means "no mask yet", and the shader then
    // leaves the pixel lit rather than shadowed.
    mask_rect: vec4f,
    // Phase 2 material globals. x is the specular AMPLITUDE (the
    // `lighting.specular` dial); the rest is reserved and must stay zero rather
    // than become three more dials nobody documented. Width is deliberately NOT
    // here: it is per-pixel, read from the normal attachment's blue channel.
    surface: vec4f,
};

@group(0) @binding(0) var<uniform> globals: Globals;

// The 1D shadow maps: one row per channel, one column per direction. Sampled
// with texelFetch rather than a sampler because the index is an ANGLE BUCKET,
// not a coordinate: a filtered sample would blend two directions and produce a
// shadow that leaks on one side and darkens the other.
@group(0) @binding(1) var shadow_map: texture_2d<f32>;

/// Which sprite layer each pixel of the scene is on, written by the sprite pass
/// as a SECOND colour target.
///
/// ## Why this exists rather than a light list per sprite
///
/// `LightBase.item_cull_mask` says "this light affects these sprite layers". The
/// light pass draws a quad over the lit area and never learns which sprite is
/// under a pixel, so it has to be told. The alternatives are all worse:
///
///   - a per-pixel loop over lights in the SPRITE shader: every pixel reads every
///     light, which is the thing the quad-per-light design exists to avoid;
///   - drawing sprites once per layer so only some lights apply: breaks the
///     batcher, and 8 layers is 8 sprite passes;
///   - sorting lights and skipping whole quads: a light that covers two layers
///     either lights both or neither.
///
/// One byte per pixel, written for free by a pass that already runs, and read
/// once by a fragment that already runs. The cost is a second attachment.
@group(0) @binding(2) var layer_tex: texture_2d<f32>;

/// The projected shadow masks, one LAYER per directional shadow channel.
///
/// A sun's rays are parallel, so its shadows cannot live in the angular map
/// above: that map is indexed by an angle FROM the light, and a sun is not
/// anywhere. This is a plain 2D coverage mask over the same world rectangle as
/// the occluder mask, indexed by the fragment's world position, which is what
/// makes two identical walls at opposite ends of the screen cast identical,
/// parallel shadows.
///
/// The channel each light was granted IS its layer, so no extra attribute is
/// needed and a point light and a sun can share the four-channel budget.
@group(0) @binding(4) var dir_shadow: texture_2d_array<f32>;

/// The sprite pass's third target: tangent normal in rg, sprite alpha in b,
/// and the 0..2 strength in a. `textureLoad`, not a sampler, at the SAME integer
/// pixel coordinate as `layer_tex`: filtering would blend two sprites' normals
/// at their shared edge, which is exactly where the normal matters most.
@group(0) @binding(3) var normal_tex: texture_2d<f32>;

/// The layer a pixel with NO sprite carries.
///
/// The scene clears this target to it, and the light pass treats it as "lit by
/// everything". A light that stopped lighting the background the moment a layer
/// mask was set is not what anyone means by a layer mask — the mask is about
/// which SPRITES a light touches, and the empty background belongs to everyone.
const LAYER_WILDCARD: u32 = 255;

struct VSOut {
    @builtin(position) clip: vec4f,
    @location(0) light_pos: vec2f,
    @location(1) world: vec2f,
    // Every per-instance scalar travels as its own location so nothing is
    // interpolated: a `u32` that survived a varying would be garbage.
    @location(2) si_radius: f32,
    @location(3) si_energy: f32,
    @location(4) si_atten: f32,
    @location(5) si_softness: f32,
    @location(6) si_cos_outer: f32,
    @location(7) si_cos_inner: f32,
    @location(8) si_angle: f32,
    @location(9) si_shadow_ratio: f32,
    @location(10) @interpolate(flat) si_flags: u32,
    @location(11) @interpolate(flat) si_filter: u32,
    @location(12) @interpolate(flat) si_color: vec4f,
    @location(13) @interpolate(flat) si_cull_mask: u32,
};

@vertex
fn vs_main(@builtin(vertex_index) vi: u32, in: LightIn) -> VSOut {
    // The four corners of a triangle strip, in the light's own rectangle. No
    // vertex buffer beyond the instance stream, which is the same trick the
    // sprite shader uses.
    let cx = f32(vi & 1u);
    let cy = f32((vi >> 1u) & 1u);
    let corner = vec2f(cx, cy) * 2.0 - 1.0;
    let flags = in.flags;

    var out: VSOut;
    out.clip = globals.vp * vec4f(in.pos + corner * in.half, 0.0, 1.0);
    out.light_pos = in.pos;
    out.world = in.pos + corner * in.half;
    out.si_radius = in.radius_extent.x;
    out.si_shadow_ratio = in.radius_extent.y;
    out.si_energy = in.cos_inner_energy.y;
    out.si_atten = in.atten_soft.x;
    out.si_softness = in.atten_soft.y;
    out.si_cos_outer = in.angle_cos.y;
    out.si_cos_inner = in.cos_inner_energy.x;
    out.si_angle = in.angle_cos.x;
    out.si_flags = flags;
    out.si_filter = (flags >> 5) & 3u;
    out.si_color = in.color;
    out.si_cull_mask = in.cull_mask;
    return out;
}

@fragment
fn fs_main(in: VSOut) -> @location(0) vec4f {
    let kind = in.si_flags & KIND_MASK;
    let color = in.si_color;

    // LAYER CULLING. One texel fetch and one shift, before anything else.
    //
    // `textureLoad`, not a sampler: this is an integer ID, and filtering one
    // would invent layers that no sprite is on. The coordinate is the fragment's
    // own position, which needs no uniform — the target is the same size as the
    // one being written.
    if (in.si_cull_mask != 0xFFFFFFFF) {
        let lp = vec2u(in.clip.xy);
        let raw = textureLoad(layer_tex, lp, 0).r * 255.0;
        let layer: u32 = u32(raw + 0.5);
        // Split out because a shift-and-mask inside an `if` is a wall of
        // parentheses, and a wall of parentheses is where a precedence bug hides.
        let bit: u32 = (in.si_cull_mask >> layer) & 1u;
        if (layer != LAYER_WILDCARD && bit == 0u) {
            // This pixel is on a layer this light does not affect. Early out, so
            // a scene with many masked lights pays for the cone test only where
            // the light actually applies.
            return vec4f(0.0);
        }
    }

    let to_pixel = in.world - in.light_pos;
    let dist = length(to_pixel);
    let radius = max(in.si_radius, 1e-4);
    let rec01 = dist / radius;

    var falloff: f32 = 0.0;
    if (kind == KIND_AMBIENT) {
        // Flat, then a soft edge over the last fifth of the reach. A scene-wide
        // ambient is sized by the CPU so that `rec01` never exceeds 0.8 on
        // screen, which lands entirely in the flat part.
        falloff = 1.0 - smoothstep(0.8, 1.0, rec01);
    } else if (kind == KIND_POINT) {
        falloff = 1.0 - min(rec01, 1.0);
    } else {
        // A spot or a directional light: how much the direction to the pixel
        // agrees with the light's own direction. ONE `dot` of two unit-ish
        // vectors, and it is the whole cone test. A directional light carries
        // both cosines as 1, so this costs a multiply and rejects nothing —
        // which is the right price for "has no cone".
        let light_dir = vec2f(cos(in.si_angle), sin(in.si_angle));
        let pixel_dir = to_pixel / max(dist, 1e-6);
        let c = dot(light_dir, pixel_dir);
        // FULLY INSIDE FIRST. A directional light carries both cosines as 1,
        // and testing the outer edge first meant `1 <= 1` was true: every sun
        // was rejected as "outside its own cone" and lit nothing. Same order
        // as `light.zig`'s `coverage`, which is the reference.
        if (c >= in.si_cos_inner) {
            falloff = 1.0 - min(rec01, 1.0);
        } else if (c <= in.si_cos_outer) {
            // Behind the cone, or past its outer edge: nothing.
            falloff = 0.0;
        } else {
            // The penumbra: a smooth ramp across the cone's edge, so a spotlight
            // looks like a light and not a triangle. Mirrors `coverage`.
            let t = (c - in.si_cos_outer) / max(in.si_cos_inner - in.si_cos_outer, 1e-6);
            falloff = t * t * (3.0 - 2.0 * t) * (1.0 - min(rec01, 1.0));
        }
    }
    if (falloff <= 0.0) {
        return vec4f(0.0);
    }
    falloff = pow(max(falloff, 0.0), max(in.si_atten, 0.0));

    // SHADOWS. The 1D shadow map is indexed by the pixel's ANGLE from the
    // light, in the light's own row — one texel fetch for the whole test.
    //
    // Each texel is an INTERVAL: where the shadow starts and where it ends,
    // both as fractions of the light's shadow reach. Two values rather than one
    // because a shadow has a LENGTH in 2.5D — a lamp at height `zl` over a
    // blocker of top `top` ends its shadow at `t*zl/(zl-top)` — and one
    // "proximity" value could only describe a shadow that never ends.
    var vis: f32 = 1.0;
    if ((in.si_flags & (1u << HAS_SHADOW_SHIFT)) != 0u) {
        let channel: u32 = (in.si_flags >> CHANNEL_SHIFT) & CHANNEL_MASK;
        if (kind == KIND_DIRECTIONAL) {
            vis = directionalVisibility(in.world, channel, in.si_filter, in.si_softness);
            if (vis <= 0.0) {
                return vec4f(0.0);
            }
        } else {
        var theta = atan2(to_pixel.y, to_pixel.x);
        if (theta < 0.0) {
            theta = theta + 6.283185307179586;
        }
        let n_angles = u32(textureDimensions(shadow_map).x);
        let turn = 6.283185307179586 / f32(n_angles);
        let idx = min(u32(theta / turn), n_angles - 1u);

        // Distance from the light as a fraction of the SHADOW reach, which is
        // the unit the stored interval is in. Using the falloff radius here
        // instead is a shadow of invisibly the wrong length.
        let r01 = rec01 / max(in.si_shadow_ratio, 1e-4);
        let w = max(in.si_softness * r01, 1e-4);

        let se = textureLoad(shadow_map, vec2u(idx, channel), 0).rg;
        vis = intervalVis(se, r01, w);

        // The filter is an average of NEIGHBOURS, which is what makes a shadow
        // edge soft rather than blocky. Weights sum to 1 and the centre tap
        // always counts, so `off` and the highest filter cannot differ in
        // brightness -- only in how hard the edge is.
        if (in.si_filter != 0u) {
            let sp = textureLoad(shadow_map, vec2u((idx + n_angles - 1u) % n_angles, channel), 0).rg;
            let sn = textureLoad(shadow_map, vec2u((idx + 1u) % n_angles, channel), 0).rg;
            let vp = intervalVis(sp, r01, w);
            let vn = intervalVis(sn, r01, w);
            if (in.si_filter == 1u) {
                vis = vp * 0.25 + vis * 0.5 + vn * 0.25;
            } else if (in.si_filter == 2u) {
                vis = vis * 0.5 + 0.5 * vn;
            } else {
                let sn2 = textureLoad(shadow_map, vec2u((idx + 2u) % n_angles, channel), 0).rg;
                let sp2 = textureLoad(shadow_map, vec2u((idx + n_angles - 2u) % n_angles, channel), 0).rg;
                vis = intervalVis(sp2, r01, w) * 0.15 + vp * 0.2 + vis * 0.3 +
                    vn * 0.2 + intervalVis(sn2, r01, w) * 0.15;
            }
        }
        }
    }

    // `energy` and the colour's alpha BOTH scale what arrives. Alpha is the
    // light's opacity, which is why fading a light needs no extra attribute and
    // no extra blend mode — and why `mix` can lerp by the amount that arrives
    // rather than by the colour.
    var a = falloff * vis * in.si_energy * color.a;
    var spec: f32 = 0.0;

    // DIFFUSE. The sprite pass wrote a tangent-space normal into a third
    // attachment. Strength zero means "flat sprite", the common case, and
    // skips the whole term: normal maps stay opt-in without a second shader.
    let n4 = textureLoad(normal_tex, vec2u(in.clip.xy), 0);
    let s = n4.a;
    if (s > 0.0) {
        var factor: f32 = 1.0;
        if (kind != KIND_AMBIENT) {
            // Already scaled by strength at write time, so there is nothing to
            // undo here; z is implicit from the unit-length tangent xy.
            let nxy = n4.rg * 2.0 - 1.0;
            let nz = sqrt(max(0.0, 1.0 - dot(nxy, nxy)));

            // A point/spot faces the pixel from where it sits; a directional
            // light has no position, so its angle IS its direction.
            var ldir: vec2f;
            if (kind == KIND_POINT || kind == KIND_SPOT) {
                ldir = normalize(in.light_pos - in.world);
            } else {
                ldir = vec2f(cos(in.si_angle), sin(in.si_angle));
            }

            // HEIGHT, a byte in bits 12..19 of the packed flags.
            //
            // A sun's byte is its 0..1 ELEVATION DIAL: `elevation = dial * 90°`,
            // so the light vector is `(cos(e) * direction, sin(e))` — the same
            // angle the CPU used to project the shadow, which is what makes the
            // shading and the shadow agree.
            //
            // A lamp's byte is its world height divided by its reach, because
            // the light vector needs `z / distance` and `distance` is already
            // here as `rec01`. Zero means "no height configured" and keeps the
            // old flat-ish default; it used to be the ONLY value, because the
            // CPU never wrote this byte at all.
            let dial = f32((in.si_flags >> 12u) & 255u) / 255.0;
            var L: vec3f;
            if (kind == KIND_DIRECTIONAL) {
                let elev = dial * 1.5707963267948966;
                L = normalize(vec3f(ldir * cos(elev), max(sin(elev), 0.05)));
            } else {
                var zl = dial / max(rec01, 0.02);
                if (dial <= 0.0) {
                    zl = 0.5;
                }
                L = normalize(vec3f(ldir, max(zl, 0.05)));
            }

            // Half-Lambert: the wrap carries light halfway round the back of a
            // sprite, so a 2D face does not snap to black across one column.
            let d = dot(vec3f(nxy, nz), L);
            factor = pow(clamp((d + 0.5) / 1.5, 0.0, 1.0), 1.5);

            // SPECULAR. Blinn-Phong against a viewer straight on: a 2D scene
            // has no depth buffer to derive a view vector from, and a
            // camera-derived one would slide the highlight as the camera pans.
            // The lobe is NOT energy-normalized by (n+8)/8pi: at roughness 0.1
            // that is a spike of ~800 in a single-sample pass, which clips every
            // mirror to white. 0..1 lobe x an authored amplitude keeps the
            // roughness changing the WIDTH and nothing else.
            if (globals.surface.x > 0.0) {
                let V = vec3f(0.0, 0.0, 1.0);
                let H = normalize(L + V);
                let nh = max(dot(vec3f(nxy, nz), H), 0.0);
                // The BLUE channel is the surface roughness, authored with the
                // atlas page's normal map. 1 is matte.
                let rough = clamp(n4.b, 0.02, 1.0);
                let r2 = rough * rough;
                let shininess = max(2.0 / (r2 * r2) - 2.0, 0.0);
                spec = globals.surface.x * pow(nh, shininess);
            }
        }
        a *= factor;
    }
    // The specular is ADDED to the diffuse and tinted by the light's colour,
    // because the additive pipeline consumes a premultiplied colour. Alpha stays
    // the diffuse coverage: `mix` blends by how much light arrives, and a
    // highlight is not a second light.
    return vec4f(color.rgb * (a + spec), a);
}

/// The sun's visibility at a world position, from its projected mask.
///
/// Indexed by WORLD position rather than by an angle: a sun has no position to
/// measure an angle from, and pretending it does is what produced radial
/// shadows. Outside the mask's rectangle the pixel is lit — the mask is built
/// over the view plus a margin, so a fragment out there is a fragment the mask
/// was never asked about, and shadowing it would darken the screen's edge.
///
/// Filters average NEIGHBOURING TEXELS and return coverage, which is why a hard
/// mask plus a filter is a penumbra rather than a blocky edge. `off` is one tap.
fn directionalVisibility(world: vec2f, layer: u32, steps: u32, softness: f32) -> f32 {
    let rect = globals.mask_rect;
    if (rect.z <= 0.0 || rect.w <= 0.0) {
        return 1.0;
    }
    let uv = (world - rect.xy) / rect.zw;
    if (uv.x < 0.0 || uv.y < 0.0 || uv.x >= 1.0 || uv.y >= 1.0) {
        return 1.0;
    }
    let dims_i = vec2i(textureDimensions(dir_shadow));
    let dims = vec2f(dims_i);
    let max_i = dims_i - vec2i(1);
    let base = vec2i(floor(uv * dims));
    let li = i32(layer);

    var occ = textureLoad(dir_shadow, clamp(base, vec2i(0), max_i), li, 0).r;
    if (steps != 0u) {
        var rr: i32 = select(1, 2, steps >= 2u);
        rr = max(rr, i32(round(max(softness, 0.0) * 12.0)));
        var sum = 0.0;
        var n = 0.0;
        for (var dy = -rr; dy <= rr; dy = dy + 1) {
            for (var dx = -rr; dx <= rr; dx = dx + 1) {
                let o = clamp(base + vec2i(dx, dy), vec2i(0), max_i);
                sum = sum + textureLoad(dir_shadow, o, li, 0).r;
                n = n + 1.0;
            }
        }
        occ = sum / max(n, 1.0);
    }
    return 1.0 - occ;
}

/// Visibility from one angular interval: lit before the shadow starts, dark
/// between start and end, lit again past its end. `w` softens both edges, which
/// is what gives a lamp's shadow a penumbra at its tip as well as at its caster.
fn intervalVis(se: vec2f, r01: f32, w: f32) -> f32 {
    let enter = smoothstep(se.x - w, se.x, r01);
    let leave = smoothstep(se.y, se.y + w, r01);
    return 1.0 - enter * (1.0 - leave);
}

/// A smoothstep, mirroring `light.zig`'s.
fn smoothstep(e0: f32, e1: f32, x: f32) -> f32 {
    let t = clamp((x - e0) / max(e1 - e0, 1e-9), 0.0, 1.0);
    return t * t * (3.0 - 2.0 * t);
}

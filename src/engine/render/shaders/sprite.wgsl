//! M2 sprite shader — INSTANCED (one 32-byte record per sprite).
//!
//! Why instanced: 6 vertices x 36 B x 50k sprites = 10.8 MB uploaded every
//! frame, which breaks spec §4 ("staging uploads <= 2 MB/frame") by 5x. One
//! 32-byte instance record keeps the 50k scene at 1.6 MB and the four quad
//! corners are derived from `vertex_index` with a triangle-strip topology —
//! no index buffer, no CPU-side vertex expansion.
//!
//! Draw-call budget: one instanced draw per (atlas slot, blend) run, so a
//! scene built from one atlas is 1 draw call (spec §4 allows 32).

struct Globals {
    // Column-major view-projection. Uploaded once per scene pass.
    vp: mat4x4<f32>,
    // xy = texture size in pixels, zw = 1 / texture size.
    texel: vec2f,
    inverse: vec2f,
    _pad: vec2f,
};

@group(0) @binding(0) var<uniform> globals: Globals;
@group(0) @binding(1) var atlas_tex: texture_2d<f32>;
@group(0) @binding(2) var atlas_smp: sampler;
/// The slot's authored NORMAL page: same size, same rects as `atlas_tex`.
///
/// R,G = tangent normal xy encoded, B = the page material's roughness, A = 1
/// where a normal was authored. A is the switch that keeps this optional: an
/// atlas that never authored normals binds a 1x1 flat texel here (128,128,255,0)
/// and every sprite on it keeps the alpha-derived relief it had before Phase 2.
@group(0) @binding(3) var atlas_normal_tex: texture_2d<f32>;

/// One sprite: 32 bytes. Matches render.SpriteInstance field for field.
struct Instance {
    @location(0) pos: vec2f,      // world center
    @location(1) half: vec2f,     // half extents
    @location(2) uv: vec4f,       // (u0, v0, u1, v1) unorm16
    @location(3) color: vec4f,    // rgba unorm8
    @location(4) slot: u32,       // atlas slot (unused here; drives batching)
    @location(5) shape: u32,      // 0 = quad, 1 = circle
    /// Which light layer this sprite is on. Travels as its own attribute so the
    /// fragment stage can hand it to the LAYER TARGET without a varying — a
    /// per-pixel-varying integer would be flat, and flat on a sprite that spans
    /// the screen is fine, but it costs an interpolator for one byte.
    @location(6) layer: u32,
    /// The rotation about the sprite's centre, in radians.
    ///
    /// The corners are derived here, so this is where the rotation belongs: a
    /// quad's corners are a centre plus two half extents, and a turned quad
    /// needs a third number. It used to be missing, and the transform's
    /// rotation was carried by the ECS, read by the physics and written by the
    /// editor's gizmo — and thrown away on the way to the screen.
    @location(7) rot: f32,
    /// Per-sprite normal strength, packed into the byte that used to be padding.
    /// 0..255 with 128 == 1.0. Zero means a flat sprite: the light pass skips
    /// the normal for it, which keeps normal maps opt-in and otherwise free.
    @location(8) normal_strength: u32,
};

struct VSOut {
    @builtin(position) pos: vec4f,
    @location(0) uv: vec2f,
    @location(1) color: vec4f,
    @location(2) local: vec2f,    // -1..1 across the quad, for the mask
    // `flat`, and not decoration: WGSL requires it on every integral output, and
    // tint rejects the file without it. It is also correct — the shape is a
    // property of the sprite, not of the pixel.
    @location(3) @interpolate(flat) shape: u32, // which mask to apply
    @location(4) @interpolate(flat) layer: u32, // which light layer this is
    // The atlas rect travels flat so the fragment stage can clamp its normal
    // taps to THIS sprite's slot. An interpolated rect would give every pixel a
    // slightly different bound, which is exactly how a packed neighbour bleeds in.
    @location(5) @interpolate(flat) uv_rect: vec4f,
    @location(6) @interpolate(flat) normal_strength: f32,
};

/// Triangle-strip corners from the vertex index: (0,0) (1,0) (0,1) (1,1).
/// No vertex buffer is bound at all.
@vertex
fn vs_main(@builtin(vertex_index) vi: u32, inst: Instance) -> VSOut {
    let cx = f32(vi & 1u);
    let cy = f32((vi >> 1u) & 1u);
    let corner = vec2f(cx, cy) * 2.0 - 1.0; // -1..1

    var out: VSOut;
    // The corner in the sprite's own frame, turned by the instance's rotation.
    // The local coordinate the fragment stage masks with is the UNROTATED
    // one: a circle is a circle whichever way it points.
    let local = corner * inst.half;
    let c = cos(inst.rot);
    let s = sin(inst.rot);
    let turned = vec2f(local.x * c - local.y * s, local.x * s + local.y * c);
    out.pos = globals.vp * vec4f(inst.pos + turned, 0.0, 1.0);
    out.uv = mix(inst.uv.xy, inst.uv.zw, vec2f(cx, cy));
    out.color = inst.color;
    // Carried so the fragment stage can mask the quad without recomputing where
    // it is. One vec2 per vertex, and it is what makes `sprite.circle` a real
    // circle rather than a square pretending to be one.
    out.local = corner;
    out.shape = inst.shape;
    out.layer = inst.layer;
    out.uv_rect = inst.uv;
    // The byte is unorm8 and 128 is the identity. Divide here so the fragment
    // stage only has to clamp the result to its 0..2 range.
    out.normal_strength = f32(inst.normal_strength) / 128.0;
    return out;
}

/// The sprite's colour, and its light layer.
///
/// ## Why the layer is an output and not a uniform
///
/// `LightBase.item_cull_mask` says "this light affects these sprite layers". The
/// light pass is a quad drawn over the whole scene, so it cannot know which
/// sprite is under each pixel — it only knows the pixel. Something has to record
/// "which layer is here", and recording it as the sprite pass writes is the
/// cheapest place there is: one extra byte per pixel, no extra pass, no readback.
///
/// ## Why the second target REPLACES rather than blends
///
/// The layer is not a colour to accumulate; it is which sprite is ON TOP. The
/// scene already resolved that with the painter's algorithm, so the last sprite
/// to write a pixel is the one a user sees, and that is the one whose layer the
/// light pass should consult. Blending two layers would produce a number that is
/// neither.
///
/// @location(1) has NO blend state in the pipeline, which is what makes it a
/// replace. The colour target keeps its alpha blend.
struct FragOut {
    @location(0) color: vec4f,
    @location(1) layer: f32,
    /// Tangent-space normal packed as (x, y, alpha, strength). The light pass
    /// reads it with `textureLoad` at the pixel's own coordinate, so every
    /// fragment entry point of this pass must write all three attachments.
    @location(2) normal: vec4f,
};

/// One alpha tap, clamped into this sprite's atlas rect. Without the clamp a
/// bilinear tap at the edge of a packed slot mixes in the neighbour's alpha,
/// and the gradient would point at the neighbour rather than at this sprite.
fn rect_alpha(uv: vec2f, rect: vec4f) -> f32 {
    return textureSample(atlas_tex, atlas_smp, clamp(uv, rect.xy, rect.zw)).a;
}

@fragment
fn fs_main(in: VSOut) -> FragOut {
    // Clamp half a texel inside the sprite rect: without it the bilinear
    // filter of a packed atlas bleeds the neighbouring sprite (the classic
    // transparent fringe).
    let inset = min(
        0.5,
        min(
            min(in.uv.x, 1.0 - in.uv.x) * globals.texel.x,
            min(in.uv.y, 1.0 - in.uv.y) * globals.texel.y,
        ),
    );
    let uv = clamp(
        in.uv + vec2f(inset) * sign(in.uv - vec2f(0.5)),
        vec2f(0.0),
        vec2f(1.0),
    );

    // SHAPE MASK. A circle is the quad with the corners knocked off, tested on
    // the LOCAL coordinate rather than the sampled one -- sampling would make the
    // shape depend on which atlas region happened to be bound, so the same
    // sprite would be round or square depending on its texture.
    //
    // The radius is 1.0 in local space, so the test is a plain length. The
    // discard rather than an alpha ramp: a faded edge on a prototype circle
    // looks like a bug, and `discard` costs nothing here because the sprite is
    // already blended.
    if (in.shape == 1u) {
        if (dot(in.local, in.local) > 1.0) {
            discard;
        }
    }

    var out: FragOut;
    let texel = textureSample(atlas_tex, atlas_smp, uv);
    // The normal page uses the same uv and the same rect clamp: it was packed
    // rect for rect beside the albedo, so a tap that is inside one is inside
    // the other.
    let nmap = textureSample(atlas_normal_tex, atlas_smp, clamp(uv, in.uv_rect.xy, in.uv_rect.zw));
    out.color = in.color * texel;
    // The layer, normalized: the target is R8Unorm, so the light pass multiplies
    // by 255 to get the number back. Unorm rather than an integer format
    // because R8Unorm is renderable everywhere an R8Uint is, and one conversion
    // in one place is cheaper than a format that some drivers refuse.
    out.layer = f32(in.layer) / 255.0;

    // Strength is allowed past 1.0: a value of 2 exaggerates the tilt without
    // changing the sprite's colour, which is the whole point of a normal dial.
    let strength = clamp(in.normal_strength, 0.0, 2.0);

    // NORMAL FROM ALPHA. The sprite's own coverage is the height field, so its
    // gradient is the direction the surface leans. Four taps one texel apart,
    // each clamped into this sprite's rect: a tap that crossed into a packed
    // neighbour would bake a shape that is not ours into our normal. `inverse`
    // is the one-texel-in-UV scale Globals carries.
    //
    // Computed UNCONDITIONALLY, before the authored-normal test: WGSL forbids a
    // `textureSample` whose control flow depends on another sample's result, and
    // `nmap.a` is exactly that. The cost is four taps on texels that a normal
    // map covers, which is the price of a validate-able shader.
    let t = globals.inverse.xy;
    let a_l = rect_alpha(in.uv - vec2f(t.x, 0.0), in.uv_rect);
    let a_r = rect_alpha(in.uv + vec2f(t.x, 0.0), in.uv_rect);
    let a_u = rect_alpha(in.uv - vec2f(0.0, t.y), in.uv_rect);
    let a_d = rect_alpha(in.uv + vec2f(0.0, t.y), in.uv_rect);
    let g = vec2f(a_r - a_l, a_d - a_u);
    let gl = length(g);
    var dir = vec2f(0.0);
    if (gl > 1e-5) {
        dir = g / gl;
    }
    var enc = clamp(vec2f(0.5) + dir * 0.5 * strength, vec2f(0.0), vec2f(1.0));

    // AUTHORED NORMAL wins where the page carries one. This is the atlas half
    // of Phase 2: an artist paints the relief once and every sprite packed from
    // that image gets it, instead of the engine guessing from coverage. RG are
    // already the tangent normal; the strength bends it back toward flat rather
    // than scaling a gradient, so 0 is genuinely no relief.
    if (nmap.a > 0.5) {
        enc = clamp((nmap.rg * 2.0 - 1.0) * strength * 0.5 + vec2f(0.5), vec2f(0.0), vec2f(1.0));
    }

    // B is the page material's ROUGHNESS and it is a pass-through: it does not
    // depend on whether the normal was authored, so a page can be rough without
    // a normal map. The flat filler carries 1.0, the matte default.
    out.normal = vec4f(enc.x, enc.y, nmap.b, strength);
    return out;
}

/// Untextured variant (a material without atlas): solid tint per instance.
@fragment
/// The untextured variant, and it returns the SAME three outputs as `fs_main`.
///
/// It used to return a bare `@location(0) vec4f`, which is wrong in a way only a
/// real GPU notices: the sprite pass has TWO colour attachments, and a fragment
/// stage that writes only the first leaves the second untouched while its write
/// mask says otherwise. Dawn rejects that at pipeline creation, so every solid
/// sprite in every windowed run failed to build its pipeline.
///
/// And the layer genuinely has to be written here. A solid sprite still occupies
/// a light layer, and it still occludes the ones behind it -- leaving this
/// variant out of the layer target would make every untextured sprite invisible
/// to `item_cull_mask`, which reads as "lights do not reach solid geometry"
/// rather than as the bug it is.
fn fs_main_solid(in: VSOut) -> FragOut {
    // A solid sprite has no alpha edge to take a gradient from, so its normal is
    // exactly (0, 0, 1) in tangent space and its strength is zero. The zero also
    // tells the light pass to skip normal work for this pixel entirely.
    // Roughness is the page's, so a solid surface can still be glossy.
    let rough = textureSample(atlas_normal_tex, atlas_smp, in.uv).b;
    return FragOut(in.color, f32(in.layer), vec4f(0.5, 0.5, rough, 0.0));
}
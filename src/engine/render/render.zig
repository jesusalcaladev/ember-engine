//! Renderer interface (spec §7: the engine never uses Dawn directly).
//!
//! M0 draws a quad with an MVP. M2 adds: sprite batcher, offscreen target,
//! orthographic cameras + layers, SMAA 1x post-process. The interface keeps
//! the `ptr + vtable` shape so the backend can change (null / dawn) without
//! touching the runtime.

const std = @import("std");
const core_mod = @import("core");
const ecs_mod = @import("ecs");
const math3d = core_mod.math3d;
pub const light_mod = @import("light.zig");

// Submodule exports. The engine boundary and the bench/test roots reach these
// THROUGH the `render` module rather than by relative path, because a file may
// only belong to one module: `script` imports `render` for the camera view, so
// every file under `render/` already lives in this module and a second relative
// import from `engine/root.zig` is the "file exists in two modules" error.
pub const batcher = @import("batcher.zig");
pub const atlas = @import("atlas.zig");
pub const render2d = @import("2d.zig");
/// M14: text — TrueType rasterizing, metrics and string layout.
pub const font = @import("font.zig");
/// M14: game-UI instance emission — panels, buttons, bars and glyphs.
pub const ui_draw = @import("ui_draw.zig");
/// M9: the CPU particle system (the GPU simulator is `particles_gpu`).
pub const particles = @import("particles.zig");
/// M15: the tilemap renderer — the chunks drawn as instances.
pub const tilemap = @import("tilemap.zig");
/// M9: the GPU particle backend — the emitters whose particles live on the GPU.
pub const particles_gpu = @import("particles_gpu.zig");
/// M9: scene transitions — the fade.
pub const fade = @import("fade.zig");
/// M14: CanvasModulate — the full-screen tint.
pub const tint = @import("tint.zig");
pub const light = @import("light.zig");
/// Pure 3D shading for the instanced mesh path (ambient + directional).
pub const lighting3d = @import("lighting3d.zig");
pub const lighting_driver = @import("lighting_driver.zig");
pub const backend_null = @import("backend_null.zig");
pub const backend_dawn = @import("backend_dawn.zig");
/// The atlas bridge (M3): the CPU-side packer a backend fills and then uploads
/// as one texture. Public because the backends' VTable signatures are typed on
/// it — the manager is the bridge's own type, not the renderer's.
pub const atlas_bridge = @import("atlas_bridge.zig");

/// The render half of asset hot reload (M6): the callback that ties
/// `assets.HotReload` to an atlas. Public because the runtime and the editor own
/// one of these and `assets` cannot — it must not import `render`.
pub const asset_reload = @import("asset_reload.zig");

pub const QuadVertex = struct {
    pos: [2]f32,
    color: [4]f32,
};

/// Centered unit quad (the shader scales it with the MVP).
pub const quad_vertices = [_]QuadVertex{
    .{ .pos = .{ -0.5, -0.5 }, .color = .{ 1.0, 0.4, 0.2, 1.0 } },
    .{ .pos = .{ 0.5, -0.5 }, .color = .{ 0.2, 0.9, 0.6, 1.0 } },
    .{ .pos = .{ 0.5, 0.5 }, .color = .{ 0.3, 0.5, 1.0, 1.0 } },
    .{ .pos = .{ -0.5, 0.5 }, .color = .{ 1.0, 0.8, 0.2, 1.0 } },
};

pub const quad_indices = [_]u16{ 0, 1, 2, 0, 2, 3 };

/// Per-sprite GPU record (M2, instanced).
///
/// Why instanced and not 6 vertices per sprite: 6 vertices x 36 B x 50k =
/// 10.8 MB uploaded EVERY FRAME, which breaks spec §4 ("staging uploads
/// <= 2 MB/frame in steady state") by 5x. One instance record of 36 B keeps
/// the same scene at 1.8 MB — inside the budget — and the vertex shader
/// derives the 4 corners from `vertex_index` with a triangle-strip topology,
/// so there is no index buffer and no per-vertex expansion at all.
///
/// Field packing (the reason it is 36 and not 52): uv as 4x u16 unorm and
/// tint as 4x u8 unorm are visually lossless for 2D sprites and save 20
/// bytes per sprite = 1 MB per frame at the 50k scene.
///
/// An EXTERN struct, and that is not a style choice: this record's bytes ARE
/// the vertex layout the backend declares, field by field and offset by
/// offset. Zig's default struct layout is free to REORDER fields to save
/// padding — and it did, the moment a `f32` joined the record — which moved
/// the shape and the layer out from under the shader's attribute offsets.
/// `extern` pins the declaration order, and the offsets below are asserted
/// against it at compile time.
pub const SpriteInstance = extern struct {
    /// World-space center.
    pos: [2]f32,
    /// Half extents in world units.
    half: [2]f32,
    /// Atlas rect (u0, v0, u1, v1) as unorm16.
    uv: [4]u16,
    /// Tint RGBA as unorm8.
    color: [4]u8,
    /// Atlas slot; consecutive instances with the same slot batch together.
    slot: u8,
    /// How the quad is masked: 0 = quad, 1 = circle.
    ///
    /// It lives in what used to be padding rather than in a new field, because
    /// `SpriteInstance` is a hard 32 bytes (asserted right below) and it is the
    /// stride of the whole vertex buffer. Growing it to carry one enum would
    /// double the buffer's memory for a prototype feature.
    shape: u8 = 0,
    /// Which render/light layer this sprite is on, 0..255.
    ///
    /// In what used to be padding, for the same reason `shape` is: this struct is
    /// a hard 32 bytes and it is the stride of the whole vertex buffer, so a new
    /// field costs a megabyte at 32k instances. The cap is 255 rather than the
    /// component's u16 because a single byte is what fits, and a scene with 256
    /// distinct layers is not a scene anyone has.
    layer: u8 = 0,
    /// Per-sprite normal-map strength, 0..255 where 128 == 1.0. The byte that
    /// used to be padding, so the 36-byte stride (and every asserted offset)
    /// stays put. Zero is the legacy flat sprite: the light pass skips the
    /// normal entirely for it, which is what makes normal maps opt-in without
    /// a second shader or a second draw call.
    normal_strength: u8 = 0,
    /// The sprite's rotation about its centre, in radians.
    ///
    /// Four bytes, and they are the difference between a 2D engine that can
    /// turn something and one that cannot: the transform has carried a
    /// rotation since M1, the physics reads it, the editor's gizmo writes it
    /// — and the renderer threw it away, so a rotated body turned and its
    /// sprite did not.
    ///
    /// The instance is 36 bytes now, not 32, and the extra four are the price
    /// of a quad whose corners are rotated in the vertex shader. At the 50k
    /// scene that is 1.8 MB a frame against a 2 MB ceiling — inside the
    /// budget, with less room in it, and the number is printed by the bench
    /// so the room that is left is visible rather than assumed.
    rot: f32 = 0,
};

comptime {
    // The backend hardcodes the stride; this assert keeps the two in sync.
    if (@sizeOf(SpriteInstance) != 36) @compileError("SpriteInstance must stay 36 bytes");
    // Dawn's `mesh3d.wgsl` instance layout is 4 x mat4 column + one unorm8x4
    // at byte 64. A field move here must break the BUILD, not just the picture.
    if (@sizeOf(Mesh3DInstance) != 80 or @offsetOf(Mesh3DInstance, "model") != 0 or
        @offsetOf(Mesh3DInstance, "color") != 64)
    {
        @compileError("Mesh3DInstance must stay 80 bytes with the model at 0 and colour at 64");
    }

    // The vertex layout in `backend_dawn.zig` names the OFFSET of every
    // field, and those offsets are the struct's byte positions. They were off
    // by one for the shape and the layer — so the shape mask was the layer
    // (a sprite on layer 1 drew as a circle) and the light layer was the
    // padding (always zero, so a light mask matched nothing).
    //
    // A number in a table is a number nobody reads. These asserts make the
    // table and the struct agree by construction: move a field and the build
    // breaks instead of the picture.
    if (@offsetOf(SpriteInstance, "slot") != 28) @compileError("SpriteInstance.slot must stay at byte 28");
    if (@offsetOf(SpriteInstance, "shape") != 29) @compileError("SpriteInstance.shape must stay at byte 29");
    if (@offsetOf(SpriteInstance, "layer") != 30) @compileError("SpriteInstance.layer must stay at byte 30");
    if (@offsetOf(SpriteInstance, "normal_strength") != 31) @compileError("SpriteInstance.normal_strength must stay at byte 31");
    if (@offsetOf(SpriteInstance, "rot") != 32) @compileError("SpriteInstance.rot must stay at byte 32");
}

/// Converts a float 0..1 to unorm16 (the atlas uv packing).
/// `@min`/`@max` instead of `std.math.clamp`: this runs 4x per sprite on the
/// 50k scene and the generic clamp was measurable there.
pub fn toUnorm16(v: f32) u16 {
    const c = @max(0.0, @min(1.0, v));
    return @intFromFloat(c * 65535.0 + 0.5);
}

/// Converts a float 0..1 to unorm8 (the tint packing).
pub fn toUnorm8(v: f32) u8 {
    const c = @max(0.0, @min(1.0, v));
    return @intFromFloat(c * 255.0 + 0.5);
}

/// Maximum sprites per batch (tuned for uniform buffer size and draw call efficiency).
pub const MAX_SPRITES_PER_BATCH: usize = 4096;

/// Orthographic camera: view-projection matrix + viewport.
/// One 3D mesh instance: a full column-major model matrix plus a packed tint.
/// The 64-byte matrix is the whole point — a future Dawn pipeline uploads
/// this buffer as one instanced vertex stream, exactly as `SpriteInstance`
/// does for 2D. The CPU path and the null backend already consume it today.
pub const Mesh3DInstance = struct {
    model: [16]f32,
    color: [4]u8 = .{ 255, 255, 255, 255 },
    _pad: [12]u8 = .{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 },
};

/// Builds a mesh instance from a registered `Transform3D` and a packed colour.
/// No allocation, no native call — the matrix is ready for a WGSL uniform.
pub fn mesh3DFromTransform(transform: *const ecs_mod.components.Transform3D, color: [4]u8) Mesh3DInstance {
    const m = transform.toMat4();
    return .{ .model = m.m, .color = color };
}

pub const Camera = struct {
    /// Column-major view-projection matrix (ortho).
    vp: [16]f32 = [_]f32{ 1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1 },
    /// Viewport in pixels (for scissor / SMAA resolve).
    viewport_x: u32 = 0,
    viewport_y: u32 = 0,
    viewport_w: u32 = 0,
    viewport_h: u32 = 0,
};

/// Per-frame render metrics. The runtime copies them into the profiler's
/// counters so the report and the trace can check them against spec.md:
/// draw calls (§4), uploads (§4), GPU timestamps (§4) and — the important
/// one — GPU objects created DURING the frame (§3.6 forbids them).
pub const FrameStats = struct {
    draw_calls: u64 = 0,
    render_passes: u64 = 0,
    pipeline_changes: u64 = 0,
    bind_group_changes: u64 = 0,
    vertex_count: u64 = 0,
    /// Bytes staged to the GPU this frame (spec §4: <= 2 MB/frame).
    upload_bytes: u64 = 0,
    /// GPU frame time from timestamp queries, 0 when unavailable.
    gpu_ns: u64 = 0,
    gpu_passes: u32 = 0,
    /// M7: post-processing passes this frame — 0 for a scene with nothing
    /// enabled, 1 for fog or tonemap, 4 for bloom.
    ///
    /// Reported separately from `render_passes` because it is the number a
    /// quality dial is judged on: bloom is four passes at half resolution plus
    /// one full-screen composite, and a scene that turned it on without knowing
    /// should be able to find out what it cost.
    post_passes: u32 = 0,
    /// M5: render passes the editor overlay cost this frame — 0 when no editor
    /// is attached, 1 when the UI drew (one load pass on the swapchain).
    ///
    /// Separate from `render_passes` and from `draw_calls` on purpose, and for
    /// the same reason `post_passes` is: the scene budget is "four draw calls"
    /// (spec §4) and the editor's UI is not part of the scene. Counting ImGui's
    /// triangles in `draw_calls` would make an idle scene look like it blew the
    /// budget the first time a panel opened.
    overlay_passes: u32 = 0,
    /// GPU objects created since boot.
    resources_created_total: u64 = 0,
    /// GPU objects created in the CURRENT frame (must be 0: spec §3.6).
    resources_created_frame: u64 = 0,
    present_mode: c_uint = 1, // PresentMode_Fifo by default
    timestamp_queries: bool = false,
    /// Diagnostic counters of the timestamp readback pipeline.
    timestamp_maps: u64 = 0,
    timestamp_reads: u64 = 0,
    timestamp_bad: u64 = 0,
    timestamp_ranges: u64 = 0,
};

/// Offscreen render target (M2: game always renders here; editor composes).
pub const OffscreenTarget = struct {
    width: u32,
    height: u32,
    /// Opaque handle for the backend; null when there is no GPU object (the
    /// null backend has none, and a failed creation reports null too).
    handle: ?*anyopaque = null,
};

/// SMAA quality presets.
pub const SMAAQuality = enum { Low, Medium, High };

/// The draw half of `Renderer.VTable.overlay`: draws UI into an open pass.
///
/// The handle is the backend's own (a `WGPURenderPassEncoder` on Dawn, null
/// on the null backend) and is only valid inside the call. A draw that needs a
/// real API (ImGui, say) takes the handle, casts it, and never stores it —
/// storing one is the classic "works until the next resize" WebGPU bug.
pub const OverlayFn = *const fn (ctx: ?*anyopaque, pass: ?*anyopaque) void;

/// M14R: the RmlUI draw list, passed by callbacks so `render` never imports
/// `rmlui` (module boundary) and the null backend stays headless. Layouts are
/// duplicated here deliberately: they are the C ABI, not RmlUi C++ types.
pub const UiVertex = extern struct {
    x: f32, y: f32,
    r: u8, g: u8, b: u8, a: u8,
    u: f32, v: f32,
};
pub const UiCommand = extern struct {
    vertex_offset: u32,
    index_offset: u32,
    index_count: u32,
    texture_id: u32,
    scissor_x: i32, scissor_y: i32, scissor_w: i32, scissor_h: i32,
    translate_x: f32, translate_y: f32,
    vertex_count: u32,
};
pub const UiDrawSource = struct {
    ctx: ?*anyopaque = null,
    command_count: ?*const fn (?*anyopaque) u32 = null,
    command_data: ?*const fn (?*anyopaque) ?*const anyopaque = null,
    vertex_count: ?*const fn (?*anyopaque) u32 = null,
    vertex_data: ?*const fn (?*anyopaque) ?*const anyopaque = null,
};

/// M7: the pieces of an `Environment` a backend needs, as plain data.
///
/// A POD rather than the ECS component itself: a backend should not have to
/// import the ECS to know what colour the sky is, and the null backend in
/// particular has no business depending on a world it will never read.
pub const SceneEnvironment = struct {
    /// Ambient colour, already multiplied by energy. Alpha is the ambient's
    /// opacity, like every other light.
    ambient: [4]f32 = .{ 0, 0, 0, 1 },
    /// How much of the key light is fed back as a flat, opposite-direction
    /// ambient. This is the "fake bounce" that gives shadowed sides a coloured
    /// lift without a radiance field: one extra ambient instance per key light,
    /// generated on the CPU, so the GPU cost is zero.
    bounce_intensity: f32 = 0,
    /// Tint applied to that bounce, in linear RGB. Authored per scene; the
    /// default is neutral so enabling bounce never changes the hue by accident.
    bounce_tint: [3]f32 = .{ 1, 1, 1 },
    /// How much of a half-res blur of the light buffer is added back. This is
    /// the screen-space light bleed that softens cones and simulates scatter;
    /// zero skips both blur passes entirely.
    bleed: f32 = 0,
    /// How much contact occlusion darkens the ground under occupied sprites.
    /// Zero skips the AO blur pass; the occupancy itself is already written by
    /// the sprite pass as the blue channel of the normal attachment.
    ao_strength: f32 = 0,
    /// Default normal strength for sprites that have not set their own. The
    /// per-sprite value is in the instance byte and wins over this.
    normal_strength: f32 = 1,
    /// Fog's near and far distance from the centre of the screen, 0 disabling.
    ///
    /// RADIAL, and that is a limitation rather than a choice: Godot's fog reads
    /// a depth buffer, and a 2D scene has none because every pixel is at the
    /// same depth by construction. Distance from what the camera is looking at
    /// is the closest honest substitute, and it reads as depth at the screen
    /// edges. It is named `fog` and not `fog_depth` so nothing downstream
    /// assumes it is a z.
    fog: [2]f32 = .{ 0, 0 },
    fog_color: [4]f32 = .{ 0.5, 0.5, 0.55, 1 },

    /// Screen-space tonemap (ACES). Off by default: it is for an HDR scene where
    /// a light at energy 3 otherwise clips to white and a colour ramp nobody
    /// chose, and applying it to an LDR scene desaturates it for nothing.
    tonemap: bool = false,

    /// How much bloom is added, 0..1. Zero disables the chain ENTIRELY — the
    /// four passes are skipped, not run with a zero multiplier — because a scene
    /// that has never enabled bloom should not be paying for a half-resolution
    /// blur every frame.
    bloom_intensity: f32 = 0,
    /// Luminance above which a pixel contributes to the bloom, 0..1.
    bloom_threshold: f32 = 1,

    /// M9: the scene-transition curtain, rgb + amount in alpha (the same
    /// convention `fog_color` uses for its strength). Zero amount disables it:
    /// the composite pass is not the only thing that skips, `postActive` does
    /// too, so a scene with no fade pays nothing for one.
    ///
    /// It rides on the Environment rather than being its own callback because it
    /// is exactly what the other post-processing knobs are: a per-frame value the
    /// composite shader reads, published by whoever owns the transition. The
    /// `Fader` in `fade.zig` computes the amount; this is where it lands.
    fade_color: [4]f32 = .{ 0, 0, 0, 0 },

    /// M14: CanvasModulate — a full-screen tint over the finished image (world
    /// AND game UI, because the UI is drawn into the scene target). rgb + the
    /// strength in alpha, the same convention `fade_color` uses; a zero strength
    /// is a no-op and `postActive` skips the whole composite for it.
    ///
    /// It rides on the Environment beside the fade for the identical reason: it
    /// is a per-frame value the composite shader reads, published by whoever
    /// owns the tint. The `Tint` in `tint.zig` holds the state; this is where it
    /// lands.
    tint_color: [4]f32 = .{ 1, 1, 1, 0 },
    /// How the tint mixes: 0 off, 1 multiply, 2 add, 3 alpha (`tint.Mode`).
    /// A `u8` and not the enum because these PODs cross module boundaries as
    /// plain data; the enum's wire codes are pinned in `tint.zig`.
    tint_mode: u8 = 0,

    /// The cinematic grade, from the Environment component. All three are 0
    /// by default, and the post pass branches them out entirely when they are.
    vignette: f32 = 0,
    grain: f32 = 0,
    chromatic: f32 = 0,
};

pub const Renderer = struct {
    ptr: *anyopaque,
    vtable: *const VTable,

    pub const VTable = struct {
        /// Starts a frame: resets the counters and (on Dawn) publishes the GPU
        /// timestamps resolved two frames ago.
        beginFrame: *const fn (ptr: *anyopaque) void,
        /// Acquires the surface texture. Must be called once per frame, before
        /// any draw calls. With a Fifo present mode this is where the frame blocks
        /// waiting for the display: it is deliberately a separate call so the
        /// profiler can time the wait apart from the encoding cost.
        acquireSurface: *const fn (ptr: *anyopaque) void,
        /// M0 legacy: draws a quad with an MVP transform (column-major 4x4).
        /// Kept for compatibility; M2 code should use drawSprites.
        drawQuad: *const fn (ptr: *anyopaque, mvp: *const [16]f32) void,
        /// Presents the frame (swapchain on dawn; no-op on null).
        present: *const fn (ptr: *anyopaque) void,
        /// The framebuffer changed size.
        resize: *const fn (ptr: *anyopaque, width: u32, height: u32) void,
        /// Frame metrics (stable pointer to the backend's own struct).
        stats: *const fn (ptr: *anyopaque) *const FrameStats,
        /// Releases backend resources.
        deinit: *const fn (ptr: *anyopaque) void,

        // ── M2 extensions ──────────────────────────────────────────────────
        /// Creates the offscreen target the game renders to (editor requirement).
        /// Called once at boot or on resize.
        createOffscreenTarget: *const fn (ptr: *anyopaque, width: u32, height: u32) OffscreenTarget,
        /// Destroys an offscreen target.
        destroyOffscreenTarget: *const fn (ptr: *anyopaque, target: OffscreenTarget) void,
        /// Begins the scene pass: binds the offscreen target, clears, sets camera.
        beginScene: *const fn (ptr: *anyopaque, target: OffscreenTarget, camera: Camera) void,
        /// The colour the scene target clears to. The editor wants a clean black
        /// viewport (Godot-style); an exported game wants its project's clear
        /// colour. One backend knob, set at boot — never inside the frame.
        setClearColor: *const fn (ptr: *anyopaque, rgba: [4]f32) void,
        /// Ends the scene pass and (optionally) runs SMAA resolve into the
        /// offscreen target's color attachment.
        endScene: *const fn (ptr: *anyopaque, enable_smaa: bool, smaa_quality: SMAAQuality) void,
        /// Submits a batch of sprites, already ordered by the CPU batcher. The
        /// backend issues one instanced draw per (slot, blend) run.
        drawSprites: *const fn (ptr: *anyopaque, instances: []const SpriteInstance, count: usize) void,
        /// 3D-ready geometry: one instanced draw of model matrices. The null
        /// backend consumes it today; Dawn's dedicated pipeline is a later
        /// milestone (the stub there fails loudly in debug builds).
        drawMeshes3D: *const fn (ptr: *anyopaque, instances: []const Mesh3DInstance, count: usize) void,
        /// M9 (GPU): uploads the emitters' recipes and runs the particle
        /// simulation in a compute shader.
        ///
        /// `params` is the packed recipes, `emitter_count` how many of them
        /// there are. The particles do not come back: the whole point of the
        /// backend is that the CPU never touches them.
        gpuParticlesSimulate: *const fn (ptr: *anyopaque, dt: f32, params: []const u8, emitter_count: u32) void,
        /// M9 (GPU): draws the particles out of the storage buffer the
        /// simulation wrote.
        gpuParticlesDraw: *const fn (ptr: *anyopaque) void,
        /// M7: the light pass. One instanced quad per light, sampled against the
        /// 1D shadow map the CPU built.
        ///
        /// `count` is how many instances this call means. The rest of the slice
        /// belongs to the maximum the buffer is sized for, and uploading all of
        /// it every frame would upload stale lights too.
        drawLights: *const fn (ptr: *anyopaque, instances: []const light_mod.LightInstance, count: usize) void,
        /// M7: the shadow map's texture, `angles` wide by four channels tall.
        /// Created once and re-uploaded, because spec §3.6 forbids creating GPU
        /// objects inside a frame.
        createShadowMap: *const fn (ptr: *anyopaque, angles: u32) ?*anyopaque,
        /// M7: upload the 1D shadow maps as four rows of `angles` bytes.
        uploadShadowMap: *const fn (ptr: *anyopaque, data: []const u8) void,
        /// M7: publish the scene's Environment — the ambient colour and the
        /// look dials (bounce, bleed, AO, normal strength).
        ///
        /// A separate call rather than an argument to `beginScene` because the
        /// Environment belongs to the SCENE and the camera belongs to the VIEW,
        /// and the two change on different clocks: a camera follows a player
        /// every frame, while an Environment changes when an author changes it.
        /// Threading it through `beginScene` would make every caller pass a
        /// value it usually does not have.
        setEnvironment: *const fn (ptr: *anyopaque, env: SceneEnvironment) void,
        /// Resolves the new lighting model: blur the occupancy for contact AO
        /// and the light buffer for bleed, then combine albedo, light, ambient
        /// and AO into the target the post chain reads.
        ///
        /// One call rather than three because the three passes share bind
        /// groups and an order: a caller that could invoke them separately
        /// would eventually invoke them in the wrong one. Zero strengths skip
        /// their passes inside the backend rather than in the caller, so the
        /// skip stays correct for every backend.
        resolveLighting: *const fn (ptr: *anyopaque) void,
        /// Creates a texture from RGBA8 pixels (atlas upload). Returns an opaque
        /// handle the backend understands in drawSprites (via the vertex's texture index).
        createTexture: *const fn (ptr: *anyopaque, width: u32, height: u32, pixels: []const u8) ?*anyopaque,
        /// Destroys a texture created by createTexture.
        destroyTexture: *const fn (ptr: *anyopaque, texture: ?*anyopaque) void,

        // ── Atlas bridge (M3) ──────────────────────────────────────────────────
        /// Creates an AtlasManager for packing sprites into an atlas.
        createAtlasManager: *const fn (ptr: *anyopaque, width: u32, height: u32) ?*anyopaque,
        /// Adds an image to the atlas. Returns UV coordinates.
        addImageToAtlas: *const fn (ptr: *anyopaque, atlas: ?*anyopaque, path: []const u8, width: u32, height: u32, pixels: []const u8) ?[4]f32,
        /// Uploads the atlas page to GPU. Returns the atlas handle for drawSprites.
        uploadAtlas: *const fn (ptr: *anyopaque, atlas: ?*anyopaque) ?*anyopaque,

        // ── M6: asset hot reload ──────────────────────────────────────────────
        /// Swaps an already-packed image's pixels (the hot-reload path).
        ///
        /// Returned because the UVs are not always the same: an image whose size
        /// changed has been repacked to a new rect, and the caller has to re-point
        /// whatever drew the old one. Null only means "the backend could not do
        /// it" — no atlas, a stale handle, or an image bigger than a page.
        updateImageInAtlas: *const fn (ptr: *anyopaque, atlas: ?*anyopaque, path: []const u8, width: u32, height: u32, pixels: []const u8) ?AtlasUpdate,
        /// Re-uploads the atlas's dirty pages IN PLACE.
        ///
        /// A page that already has a texture has its new pixels written over that
        /// texture rather than being given a second one, which is what makes an
        /// edit visible: a sprite stores a texture SLOT, and a slot that stops
        /// resolving is a sprite drawing the white fallback forever. A page that
        /// has never been uploaded is uploaded here too, so a refresh after an
        /// edit to something the boot never packed still works.
        ///
        /// Returns the current page's texture handle, or null.
        refreshAtlas: *const fn (ptr: *anyopaque, atlas: ?*anyopaque) ?*anyopaque,

        // ── M5: editor overlay ────────────────────────────────────────────────
        /// Draws UI on top of the resolved frame, INSIDE the same submit.
        ///
        /// `draw` receives an opaque pass handle the backend opened on the
        /// swapchain with a load, and must draw into it with whatever API it
        /// uses (ImGui, a 2D canvas, a debug HUD). The handle is valid only for
        /// the duration of the call: the backend ends the pass and submits it
        /// immediately afterwards.
        ///
        /// Why a callback and not a texture: the editor's UI is immediate-mode,
        /// so there is no texture to hand anybody — the pixels exist only while
        /// the pass is open. The alternative (render the UI into its own
        /// target, hand the editor a texture, composite) buys nothing here and
        /// costs a full-screen resolve every frame.
        ///
        /// Why it is a vtable entry rather than something only Dawn has: the
        /// editor must be able to ask for this without knowing which backend it
        /// got, or the null backend (CI, tests, the frame budget harness) would
        /// need a second code path for a UI that cannot be drawn anyway.
        overlay: *const fn (ptr: *anyopaque, ctx: ?*anyopaque, draw: OverlayFn) void,
        /// Installs the RmlUI draw source; null clears it. No-op on null backend.
        set_ui_source: *const fn (ptr: *anyopaque, source: UiDrawSource) void,
        /// Registers one RmlUI-generated texture (font atlas) at load/prewarm.
        create_ui_texture: *const fn (ptr: *anyopaque, id: u32, width: u32, height: u32, pixels: []const u8) void,
        /// M14R: draws an EditorContext draw list onto the swapchain (Load pass).
        draw_ui_overlay: *const fn (ptr: *anyopaque, source: UiDrawSource) void,
        /// M14R: writes a PPM screenshot of the current swapchain frame.
        capture_frame: *const fn (ptr: *anyopaque, path: [*:0]const u8) void,
    };

    pub fn beginFrame(self: Renderer) void {
        self.vtable.beginFrame(self.ptr);
    }
    pub fn acquireSurface(self: Renderer) void {
        self.vtable.acquireSurface(self.ptr);
    }
    pub fn drawQuad(self: Renderer, mvp: *const [16]f32) void {
        self.vtable.drawQuad(self.ptr, mvp);
    }
    pub fn present(self: Renderer) void {
        self.vtable.present(self.ptr);
    }
    pub fn resize(self: Renderer, width: u32, height: u32) void {
        self.vtable.resize(self.ptr, width, height);
    }
    pub fn stats(self: Renderer) *const FrameStats {
        return self.vtable.stats(self.ptr);
    }
    pub fn deinit(self: Renderer) void {
        self.vtable.deinit(self.ptr);
    }

    // ── M2 helpers ────────────────────────────────────────────────────────
    pub fn createOffscreenTarget(self: Renderer, width: u32, height: u32) OffscreenTarget {
        return self.vtable.createOffscreenTarget(self.ptr, width, height);
    }
    pub fn destroyOffscreenTarget(self: Renderer, target: OffscreenTarget) void {
        self.vtable.destroyOffscreenTarget(self.ptr, target);
    }
    pub fn beginScene(self: Renderer, target: OffscreenTarget, camera: Camera) void {
        self.vtable.beginScene(self.ptr, target, camera);
    }
    pub fn setClearColor(self: Renderer, rgba: [4]f32) void {
        self.vtable.setClearColor(self.ptr, rgba);
    }
    pub fn endScene(self: Renderer, enable_smaa: bool, smaa_quality: SMAAQuality) void {
        self.vtable.endScene(self.ptr, enable_smaa, smaa_quality);
    }
    pub fn drawSprites(self: Renderer, instances: []const SpriteInstance, count: usize) void {
        self.vtable.drawSprites(self.ptr, instances, count);
    }
    /// Submits a batch of 3D model matrices through the SAME renderer interface.
    pub fn drawMeshes3D(self: Renderer, instances: []const Mesh3DInstance, count: usize) void {
        self.vtable.drawMeshes3D(self.ptr, instances, count);
    }
    /// M9 (GPU): runs the particle simulation on the GPU.
    pub fn gpuParticlesSimulate(self: Renderer, dt: f32, params: []const u8, emitter_count: u32) void {
        self.vtable.gpuParticlesSimulate(self.ptr, dt, params, emitter_count);
    }
    /// M9 (GPU): draws the particles the simulation produced.
    pub fn gpuParticlesDraw(self: Renderer) void {
        self.vtable.gpuParticlesDraw(self.ptr);
    }
    /// M5: draws the editor overlay on top of the resolved frame.
    ///
    /// A no-op on the null backend (there is no swapchain to draw on, and a
    /// headless test run must not have to special-case it). On Dawn it costs
    /// exactly one extra render pass with `LoadOp_Load`, in the submit that
    /// `endScene` already makes — so the game's draw calls stay at four and the
    /// UI is not antialiased.
    pub fn drawOverlay(self: Renderer, ctx: ?*anyopaque, draw: OverlayFn) void {
        self.vtable.overlay(self.ptr, ctx, draw);
    }
    /// M14R: hand the backend the borrowed RmlUi draw list for this frame.
    pub fn setUiSource(self: Renderer, source: UiDrawSource) void {
        self.vtable.set_ui_source(self.ptr, source);
    }
    /// M14R: upload an RmlUI texture BEFORE the frame loop. No-op on null.
    pub fn createUiTexture(self: Renderer, id: u32, width: u32, height: u32, pixels: []const u8) void {
        self.vtable.create_ui_texture(self.ptr, id, width, height, pixels);
    }
    /// M14R: RmlUI editor chrome on top of the resolved frame.
    pub fn drawUiOverlay(self: Renderer, source: UiDrawSource) void {
        self.vtable.draw_ui_overlay(self.ptr, source);
    }
    /// Optional visual proof of the rendered frame; no-op on the null backend.
    pub fn captureFrame(self: Renderer, path: [*:0]const u8) void {
        self.vtable.capture_frame(self.ptr, path);
    }
    /// M7: draws `count` lights from `instances`.
    ///
    /// `count` is what this call means. The slice may be longer — it is the
    /// capacity the instance buffer was sized for — and uploading all of it
    /// would commit stale lights and pay the bandwidth for them.
    pub fn drawLights(self: Renderer, instances: []const light_mod.LightInstance, count: usize) void {
        self.vtable.drawLights(self.ptr, instances, count);
    }
    /// M7: sizes the 1D shadow map. Returns null if the backend declined, which
    /// is a real outcome rather than an error: a boot with no GPU cannot make
    /// one, and the caller still gets a frame.
    pub fn createShadowMap(self: Renderer, angles: u32) ?*anyopaque {
        return self.vtable.createShadowMap(self.ptr, angles);
    }
    /// M7: uploads the four rows of `angles` bytes.
    pub fn uploadShadowMap(self: Renderer, data: []const u8) void {
        self.vtable.uploadShadowMap(self.ptr, data);
    }
    /// M7: publishes the scene's environment.
    pub fn setEnvironment(self: Renderer, env: SceneEnvironment) void {
        self.vtable.setEnvironment(self.ptr, env);
    }
    /// Resolves albedo × (ambient + light + bleed) × AO into the post source.
    pub fn resolveLighting(self: Renderer) void {
        self.vtable.resolveLighting(self.ptr);
    }
    pub fn createTexture(self: Renderer, width: u32, height: u32, pixels: []const u8) ?*anyopaque {
        return self.vtable.createTexture(self.ptr, width, height, pixels);
    }
    pub fn destroyTexture(self: Renderer, texture: ?*anyopaque) void {
        self.vtable.destroyTexture(self.ptr, texture);
    }

    // ── Atlas bridge (M3) ──────────────────────────────────────────────────
    pub fn createAtlasManager(self: Renderer, width: u32, height: u32) ?*anyopaque {
        return self.vtable.createAtlasManager(self.ptr, width, height);
    }
    // The parameter is `atlas_handle` and not `atlas`: `atlas` is the module's
    // own submodule export (the packer), and a parameter that shadows it is a
    // compile error now that the two share a namespace.
    pub fn addImageToAtlas(self: Renderer, atlas_handle: ?*anyopaque, path: []const u8, width: u32, height: u32, pixels: []const u8) ?[4]f32 {
        return self.vtable.addImageToAtlas(self.ptr, atlas_handle, path, width, height, pixels);
    }
    pub fn uploadAtlas(self: Renderer, atlas_handle: ?*anyopaque) ?*anyopaque {
        return self.vtable.uploadAtlas(self.ptr, atlas_handle);
    }

    // ── M6: asset hot reload ──────────────────────────────────────────────────
    //
    // The pair is what turns "a file changed" into "the sprite is different".
    //
    // `updateImageInAtlas` puts the new pixels on the rect the sprite's UVs
    // already point at, and `refreshAtlas` writes that page into the texture the
    // sprite's slot already resolves to. Both halves are needed: the first
    // without the second leaves the CPU right and the GPU stale, and the second
    // without the first uploads an unchanged page. A caller that does only one
    // of the two has a reload that appears to work and changes nothing.
    pub fn updateImageInAtlas(self: Renderer, atlas_handle: ?*anyopaque, path: []const u8, width: u32, height: u32, pixels: []const u8) ?AtlasUpdate {
        return self.vtable.updateImageInAtlas(self.ptr, atlas_handle, path, width, height, pixels);
    }
    pub fn refreshAtlas(self: Renderer, atlas_handle: ?*anyopaque) ?*anyopaque {
        return self.vtable.refreshAtlas(self.ptr, atlas_handle);
    }
};

/// What an atlas reload changed, as the renderer reports it.
///
/// The `uv` is what to draw with AFTER the reload — the same rect for a
/// same-size edit, a new one when the image was resized. `repositioned` records
/// which of the two happened, so the caller only goes looking for sprites to
/// re-point when it actually has to.
pub const AtlasUpdate = struct {
    uv: [4]f32,
    repositioned: bool,
};

/// Creates an orthographic camera covering `width` x `height` pixels.
pub fn makeCamera(width: f32, height: f32) Camera {
    // Ortho: left=-w/2, right=w/2, bottom=-h/2, top=h/2, near=-1, far=1
    const left = -width * 0.5;
    const right = width * 0.5;
    const bottom = -height * 0.5;
    const top = height * 0.5;
    const near = -1.0;
    const far = 1.0;

    // Column-major mat4: [sx 0 0 tx, 0 sy 0 ty, 0 0 sz tz, 0 0 0 1]
    const sx = 2.0 / (right - left);
    const sy = 2.0 / (top - bottom);
    const sz = -2.0 / (far - near);
    const tx = -(right + left) / (right - left);
    const ty = -(top + bottom) / (top - bottom);
    const tz = -(far + near) / (far - near);

    return Camera{
        .vp = .{
            sx, 0,  0,  0,
            0,  sy, 0,  0,
            0,  0,  sz, 0,
            tx, ty, tz, 1,
        },
        .viewport_w = @intFromFloat(width),
        .viewport_h = @intFromFloat(height),
    };
}

/// Creates the render camera from a 3D-ready `Camera3D` and the WORLD matrix
/// produced by `ecs.transform3d_system.Resolver`. This is the render-side
/// half of the 3D door: the same `Camera` the runtime hands to
/// `Renderer.beginScene`, so a future 3D camera does not need a second
/// backend or a second uniform layout. The world matrix is authoritative —
/// a parented camera's movement is already in it.
pub fn makeCamera3D(
    camera: *const ecs_mod.components.Camera3D,
    world_matrix: math3d.Mat4,
    viewport_w: u32,
    viewport_h: u32,
) Camera {
    const view = math3d.invert(world_matrix) orelse math3d.Mat4.identity;
    const vp = math3d.multiply(camera.projectionMatrix(), view);
    var vp_array: [16]f32 = undefined;
    @memcpy(&vp_array, &vp.m);
    return makeCameraCustom(vp_array, 0, 0, viewport_w, viewport_h);
}

/// Creates a camera with custom view-projection (for editor viewport, etc.).
pub fn makeCameraCustom(vp: [16]f32, vp_x: u32, vp_y: u32, vp_w: u32, vp_h: u32) Camera {
    return Camera{
        .vp = vp,
        .viewport_x = vp_x,
        .viewport_y = vp_y,
        .viewport_w = vp_w,
        .viewport_h = vp_h,
    };
}

// Layout guard for the hand-written Dawn bindings.
//
// Three separate validation failures came from struct layouts that LOOKED
// right in Zig but did not match `webgpu.h` byte for byte: a missing
// `hasDynamicOffset`, `format` declared after `sampleCount`, and an invented
// `sampler_count` that shifted the array stride. These sizes are what the C
// header produces; if a binding ever changes, this fails at compile time
// instead of at 60 FPS on someone else's GPU.
test "dawn binding layouts match the C header" {
    const wgpu = @import("webgpu.zig");
    // WGPUBindGroupLayoutEntry, flattened: 8+4(pad)+8+4(pad) = 32, then
    // buffer (24) + sampler (16) + texture (24) + storageTexture (24) = 120.
    try std.testing.expectEqual(@as(usize, 120), @sizeOf(wgpu.BindGroupLayoutEntry));
    // WGPUBufferBindingLayout { ptr, u32, bool, pad, u64 }.
    try std.testing.expectEqual(@as(usize, 24), @sizeOf(struct {
        next: ?*anyopaque,
        ty: c_uint,
        dyn: wgpu.Bool,
        min: u64,
    }));
    // WGPUBindGroupEntry { ptr, u32, pad, buffer ptr, u64, u64, sampler, view }.
    try std.testing.expectEqual(@as(usize, 56), @sizeOf(wgpu.BindGroupEntry));
    // WGPUTexelCopyBufferLayout has NO nextInChain: 8 + 4 + 4.
    try std.testing.expectEqual(@as(usize, 16), @sizeOf(wgpu.TexelCopyBufferLayout));
    // WGPUBlendState has NO nextInChain either: 2 x BlendComponent (12) = 24.
    try std.testing.expectEqual(@as(usize, 24), @sizeOf(wgpu.BlendState));
}

test "quad has 4 vertices and valid indices" {
    try std.testing.expectEqual(@as(usize, 4), quad_vertices.len);
    for (quad_indices) |i| try std.testing.expect(i < quad_vertices.len);
}

test "sprite instance is 36 bytes (the 50k scene stays inside the 2 MB upload budget)" {
    try std.testing.expectEqual(@as(usize, 36), @sizeOf(SpriteInstance));
    try std.testing.expectEqual(@as(usize, 80), @sizeOf(Mesh3DInstance));
    try std.testing.expectEqual(@as(usize, 64), @offsetOf(Mesh3DInstance, "color"));
    try std.testing.expectEqual(@as(usize, 4), @alignOf(SpriteInstance));
    // spec §4: <= 2 MB/frame of staging uploads.
    try std.testing.expect(@as(usize, 36) * 50_000 <= 2 * 1024 * 1024);
}

test "unorm packing round-trips within its resolution" {
    try std.testing.expectEqual(@as(u16, 0), toUnorm16(0.0));
    try std.testing.expectEqual(@as(u16, 65535), toUnorm16(1.0));
    // Midpoint survives within 1/65535 (visually lossless).
    const mid = toUnorm16(0.5);
    try std.testing.expect(@abs(@as(f32, @floatFromInt(mid)) / 65535.0 - 0.5) < 0.001);
    try std.testing.expectEqual(@as(u8, 255), toUnorm8(1.0));
    try std.testing.expectEqual(@as(u8, 0), toUnorm8(0.0));
}

test "camera ortho matrix is correct" {
    const cam = makeCamera(800.0, 600.0);
    // Test that (0,0) maps to center of NDC
    const x = cam.vp[0] * 0.0 + cam.vp[4] * 0.0 + cam.vp[8] * 0.0 + cam.vp[12];
    const y = cam.vp[1] * 0.0 + cam.vp[5] * 0.0 + cam.vp[9] * 0.0 + cam.vp[13];
    try std.testing.expectApproxEqAbs(0.0, x, 0.0001);
    try std.testing.expectApproxEqAbs(0.0, y, 0.0001);
}


test "a parented Camera3D drives the real renderer camera path" {
    // Not a parked-data test: this goes through `Renderer.beginScene`, the
    // same call the runtime uses each frame, on the null backend.
    var backend = backend_null.Backend{};
    const renderer = backend.renderer();
    const target = renderer.createOffscreenTarget(640, 360);
    defer renderer.destroyOffscreenTarget(target);

    var resolver = try ecs_mod.transform3d_system.Resolver.init(std.testing.allocator, 1);
    defer resolver.deinit();
    const nodes = [_]ecs_mod.transform3d_system.Node{
        .{ .transform = .{ .position = .{ .x = 0, .y = 0, .z = 10 } } },
    };
    _ = resolver.resolve(&nodes);

    var cam = ecs_mod.components.Camera3D{};
    cam.setPerspective(@as(f32, std.math.pi) / 2, 640.0 / 360.0, 0.1, 100);
    const render_cam = makeCamera3D(&cam, resolver.worldMatrix(0), 640, 360);
    const expected = resolver.viewProjection(&cam, 0);
    for (render_cam.vp, expected.m) |got, want| {
        try std.testing.expectApproxEqAbs(want, got, 0.0001);
    }
    try std.testing.expectEqual(@as(u32, 640), render_cam.viewport_w);

    renderer.beginScene(target, render_cam);
    renderer.endScene(false, SMAAQuality.Medium);
}

test "makeCamera3D: 1k parented cameras inside a measured budget" {
    // The render-side integration is a per-frame call, so it gets a budget
    // like the ECS side. Debug ms are not comparable to ReleaseSafe benches;
    // the gate is deliberately generous, the printed p50 is the evidence.
    var resolver = try ecs_mod.transform3d_system.Resolver.init(std.testing.allocator, 1);
    defer resolver.deinit();
    const nodes = [_]ecs_mod.transform3d_system.Node{
        .{ .transform = .{ .position = .{ .x = 3, .y = 4, .z = 10 } } },
    };
    _ = resolver.resolve(&nodes);
    var cam = ecs_mod.components.Camera3D{};
    cam.setPerspective(@as(f32, std.math.pi) / 2, 16.0 / 9.0, 0.1, 100);

    var samples: [16]u64 = undefined;
    var sink: f32 = 0;
    var warm: usize = 0;
    while (warm < 4) : (warm += 1) {
        const c = makeCamera3D(&cam, resolver.worldMatrix(0), 640, 360);
        sink += c.vp[0];
    }
    for (&samples) |*sample| {
        const start = core_mod.time.clockGetTimeNs();
        var i: usize = 0;
        while (i < 1_000) : (i += 1) {
            const c = makeCamera3D(&cam, resolver.worldMatrix(0), 640, 360);
            sink += c.vp[0];
        }
        sample.* = core_mod.time.clockGetTimeNs() -% start;
    }
    std.mem.sort(u64, &samples, {}, std.sort.asc(u64));
    const p50_ms = @as(f64, @floatFromInt(samples[samples.len / 2])) / @as(f64, @floatFromInt(std.time.ns_per_ms));
    std.debug.print("render makeCamera3D budget: 1k cameras p50 {d:.3} ms\n", .{p50_ms});
    try std.testing.expect(sink != 0); // no dead-code elimination
    // Debug's un-inlined 4x4 Gauss-Jordan is ~40x slower than the ReleaseSafe
    // bench, and a shared CI box adds jitter: measured 6-14 ms for 1k calls.
    // 40 ms still fails a gross regression (3x the slow observed sample), and
    // the printed p50 is the number that matters. The ReleaseSafe budgets in
    // `zig build bench` are the tight ones for this path.
    try std.testing.expect(p50_ms < 40.0);
}

test "3D mesh instances flow through the renderer interface and null backend" {
    var backend = backend_null.Backend{};
    const renderer = backend.renderer();
    renderer.beginFrame();
    const target = renderer.createOffscreenTarget(320, 240);
    defer renderer.destroyOffscreenTarget(target);
    renderer.beginScene(target, makeCamera(320, 240));

    var transform = ecs_mod.components.Transform3D{
        .position = .{ .x = 10, .y = 20, .z = 30 },
    };
    var meshes: [3]Mesh3DInstance = undefined;
    for (&meshes, 0..) |*mesh, i| {
        transform.position.x += @floatFromInt(i);
        mesh.* = mesh3DFromTransform(&transform, .{ 255, 0, 128, 255 });
    }
    try std.testing.expectApproxEqAbs(@as(f32, 11), meshes[1].model[12], 0.0001);
    try std.testing.expectEqual(@as(u8, 128), meshes[0].color[2]);

    renderer.drawMeshes3D(&meshes, meshes.len);
    try std.testing.expectEqual(@as(u64, 3), backend.meshes_drawn);
    try std.testing.expectEqual(@as(u64, 0), backend.mesh_nan_models);
    try std.testing.expect(renderer.stats().upload_bytes >= 3 * @sizeOf(Mesh3DInstance));
    try std.testing.expect(renderer.stats().vertex_count >= 3 * 36);

    // A non-finite model matrix is reported, not silently uploaded.
    var bad = meshes[0];
    bad.model[0] = std.math.nan(f32);
    const one = [_]Mesh3DInstance{bad};
    renderer.drawMeshes3D(&one, 1);
    try std.testing.expectEqual(@as(u64, 1), backend.mesh_nan_models);
    renderer.endScene(false, SMAAQuality.Low);
}

test "3D mesh upload: 10k transforms into model matrices inside a budget" {
    // The CPU half of a future instanced mesh pass: build model matrices from
    // registered Transform3D data and hand one batch to the render interface.
    const count: usize = 10_000;
    const transforms = try std.testing.allocator.alloc(ecs_mod.components.Transform3D, count);
    defer std.testing.allocator.free(transforms);
    const instances = try std.testing.allocator.alloc(Mesh3DInstance, count);
    defer std.testing.allocator.free(instances);
    for (transforms, 0..) |*t, i| {
        const f: f32 = @floatFromInt(i);
        t.* = .{ .position = .{ .x = f, .y = 0, .z = 0 } };
    }
    var backend = backend_null.Backend{};
    const renderer = backend.renderer();
    renderer.beginFrame();
    const target = renderer.createOffscreenTarget(64, 64);
    defer renderer.destroyOffscreenTarget(target);
    renderer.beginScene(target, makeCamera(64, 64));

    var samples: [16]u64 = undefined;
    var warm: usize = 0;
    while (warm < 4) : (warm += 1) {
        for (instances, transforms) |*dst, *t| dst.* = mesh3DFromTransform(t, .{ 255, 255, 255, 255 });
        renderer.drawMeshes3D(instances, instances.len);
    }
    for (&samples) |*sample| {
        const start = core_mod.time.clockGetTimeNs();
        for (instances, transforms) |*dst, *t| dst.* = mesh3DFromTransform(t, .{ 255, 255, 255, 255 });
        renderer.drawMeshes3D(instances, instances.len);
        sample.* = core_mod.time.clockGetTimeNs() -% start;
    }
    std.mem.sort(u64, &samples, {}, std.sort.asc(u64));
    const p50_ms = @as(f64, @floatFromInt(samples[samples.len / 2])) / @as(f64, @floatFromInt(std.time.ns_per_ms));
    std.debug.print("render 3D mesh budget: 10k instances p50 {d:.3} ms\n", .{p50_ms});
    try std.testing.expectEqual(@as(u64, @intCast(count * (warm + samples.len))), backend.meshes_drawn);
    // Debug's un-inlined matrix work is much slower than the ReleaseSafe bench;
    // this is a same-mode gross-regression gate, not a shipped-frame number.
    try std.testing.expect(p50_ms < 40.0);
    renderer.endScene(false, SMAAQuality.Low);
}

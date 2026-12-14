//! Dawn (WebGPU) backend — the real renderer (M0 + M2).
//!
//! Isolation (spec §7): only this file touches webgpu.zig.
//!
//! M2 pipeline, in this exact order (see `present`):
//! 1. **Scene pass** → offscreen color target (spec §7: the game ALWAYS renders
//!    to an offscreen target; the editor composites it into the viewport).
//!    Sprites arrive already sorted by the CPU batcher, so this is one pass
//!    with 1 draw call per (texture, blend) pair.
//! 2. **SMAA** (optional, 3 passes on the offscreen color) → same target's
//!    second color attachment... no: SMAA resolves into the swapchain. The
//!    edge and weight passes use two half-resolution scratch targets so the
//!    post cost is ~0.2 ms on the reference iGPU instead of 3 full-res passes.
//! 3. **Present** → swapchain.
//!
//! Every GPU object (pipelines, buffers, textures, bind groups) is created at
//! BOOT or on RESIZE only — never inside a frame (spec §3.6). The frame loop
//! only calls writeBuffer + record + submit.
//!
//! Profiling (spec §4): per-pass GPU timestamps chained into every render pass,
//! resolved and read back with 2 frames of latency and a non-blocking map poll.

const std = @import("std");
const render = @import("render.zig");
/// The atlas bridge packs `assets.Image` pixels; the image type is what an
/// importer hands over, so the two modules meet here rather than duplicating it.
const assets = @import("assets");
pub const wgpu = @import("webgpu.zig");
const platform = @import("platform");
const log = @import("core").log.scoped("render");
var ui_log_tick: usize = 0;

const quad_wgsl = @embedFile("shaders/quad.wgsl");
const light_wgsl = @embedFile("shaders/light.wgsl");
const sprite_wgsl = @embedFile("shaders/sprite.wgsl");
const smaa_wgsl = @embedFile("shaders/smaa.wgsl");
const post_wgsl = @embedFile("shaders/post.wgsl");
const lit_wgsl = @embedFile("shaders/lit.wgsl");
const particle_sim_wgsl = @embedFile("shaders/particle_sim.wgsl");
const particle_draw_wgsl = @embedFile("shaders/particle_draw.wgsl");
const ui_wgsl = @embedFile("shaders/ui.wgsl");

// ── M9: the GPU particle pool's measures ────────────────────────────────────
//
// 256 emitters, 256 particles each, 64 bytes per particle: 4 MB of GPU
// memory, uploaded ONCE at boot and never touched by the CPU again.
const ParticleEmitterCount: u32 = 256;
const ParticleSliceSize: u32 = 256;
const ParticleBytes: u64 = 64;
const ParticlePoolBytes: u64 = ParticleEmitterCount * ParticleSliceSize * ParticleBytes;
const ParticleStateBytes: u64 = ParticleEmitterCount * 20;
const ParticleParamsBytes: u64 = ParticleEmitterCount * 104;

// Dawn ships the C API as a dispatch table (libdawn_proc) whose default
// procs are null stubs; the real implementation lives in libdawn_native.
const DawnProcTable = opaque {};
extern fn dawnProcSetProcs(procs: *const DawnProcTable) void;
extern fn _ZN4dawn6native15GetProcsAutogenEv() *const DawnProcTable;

fn initProcTable() void {
    dawnProcSetProcs(_ZN4dawn6native15GetProcsAutogenEv());
}

/// Context for the requestAdapter callback (boot, single-threaded).
const AdapterCtx = struct {
    adapter: ?wgpu.WGPUAdapter = null,
};

fn adapterCallback(
    status: c_uint,
    adapter: ?wgpu.WGPUAdapter,
    message: wgpu.StringView,
    userdata1: ?*anyopaque,
    userdata2: ?*anyopaque,
) callconv(.c) void {
    _ = userdata2;
    const ctx: *AdapterCtx = @ptrCast(@alignCast(userdata1.?));
    if (status == wgpu.RequestAdapterStatus_Success) {
        ctx.adapter = adapter;
    } else {
        const msg: []const u8 = if (message.data) |p| p[0..message.length] else "no detail";
        log.err("requestAdapter failed (status {d}): {s}", .{ status, msg });
    }
}

/// Synchronous adapter request (WaitAny pattern, boot is single-threaded).
/// `force_fallback` asks Dawn for its software adapter (SwiftShader when
/// built via DAWN_ENABLE_SWIFTSHADER) — the no-GPU path Godot pobres across.
fn requestAdapterSync(instance: wgpu.WGPUInstance, surface: wgpu.WGPUSurface, force_fallback: bool) ?wgpu.WGPUAdapter {
    var ctx = AdapterCtx{};
    const future = wgpu.wgpuInstanceRequestAdapter(instance, &.{
        .compatibleSurface = surface,
        .forceFallbackAdapter = if (force_fallback) @as(wgpu.Bool, 1) else @as(wgpu.Bool, 0),
    }, .{
        .mode = wgpu.CallbackMode_WaitAnyOnly,
        .callback = adapterCallback,
        .userdata1 = &ctx,
    });
    var wait = [_]wgpu.FutureWaitInfo{.{ .future = future }};
    const status = wgpu.wgpuInstanceWaitAny(instance, 1, &wait, 5 * std.time.ns_per_s);
    if (status != wgpu.WaitStatus_Success) return null;
    return ctx.adapter;
}

/// Points Vulkan at the bundled SwiftShader ICD when one is present next to
/// the build tree, unless the user already chose an ICD. Must run before
/// the first instance/adapter enumeration (loader reads the env once).
extern fn setenv(name: [*:0]const u8, value: [*:0]const u8) c_int;

fn envVarZ(key: [*:0]const u8) ?[]const u8 {
    const raw = std.c.getenv(key) orelse return null;
    return std.mem.span(raw);
}

fn discoverSwiftShaderIcd() void {
    if (envVarZ("VK_ICD_FILENAMES") != null) return;
    const io = std.Io.Threaded.global_single_threaded.io();
    const candidates = [_][]const u8{
        "libs/dawn/install/share/vulkan/icd.d/vk_swiftshader_icd.json",
        "libs/dawn/build/vk_swiftshader_icd.json",
        // Where the in-tree SwiftShader build actually lands its ICD.
        "libs/dawn/build/Linux/vk_swiftshader_icd.json",
    };
    for (candidates) |cand| {
        const f = std.Io.Dir.cwd().openFile(io, cand, .{}) catch continue;
        f.close(io);
        var key_buf: [256:0]u8 = @splat(0);
        if (cand.len >= key_buf.len) {
            log.warn("swiftshader ICD path too long: {s}", .{cand});
            return;
        }
        @memcpy(key_buf[0..cand.len], cand);
        key_buf[cand.len] = 0;
        const rc = setenv("VK_ICD_FILENAMES", &key_buf);
        if (rc != 0) log.warn("could not set VK_ICD_FILENAMES for swiftshader discovery", .{});
        log.info("swiftshader ICD found at {s} (software rendering available)", .{cand});
        return;
    }
}

/// Context for the requestDevice callback (boot, single-threaded).
const DeviceCtx = struct {
    device: ?wgpu.WGPUDevice = null,
};

fn deviceCallback(
    status: c_uint,
    device: ?wgpu.WGPUDevice,
    message: wgpu.StringView,
    userdata1: ?*anyopaque,
    userdata2: ?*anyopaque,
) callconv(.c) void {
    _ = userdata2;
    const ctx: *DeviceCtx = @ptrCast(@alignCast(userdata1.?));
    if (status == wgpu.RequestDeviceStatus_Success) {
        ctx.device = device;
    } else {
        const msg: []const u8 = if (message.data) |p| p[0..message.length] else "no detail";
        log.err("requestDevice failed (status {d}): {s}", .{ status, msg });
    }
}

/// How many uncaptured GPU errors this process has seen.
///
/// THE COUNTER, and it exists because logging an error is not the same as
/// failing on one. Every one of the five defects in `12c9062` printed a red line
/// and the build stayed green: a validation error is not a compile error, it is a
/// message the driver chose to send, and a pipeline that comes back invalid takes
/// the rest of the frame down with it while the process exits zero.
///
/// With this, a test can assert that a run produced no GPU errors, and the
/// assertion is about the thing that was actually broken rather than about a
/// string appearing in a log someone has to remember to read.
pub var gpu_error_count: usize = 0;

/// How many GPU shader modules this process has failed to compile.
///
/// Separate from `gpu_error_count` because a shader that will not compile is a
/// different failure with a different owner, and lumping them together means a
/// smoke test can only say "something went wrong".
pub var gpu_shader_failures: usize = 0;

/// Uncaptured GPU errors are counted AND logged. Never swallowed.
fn deviceErrorCallback(
    device: ?wgpu.WGPUDevice,
    error_type: c_uint,
    message: wgpu.StringView,
    userdata1: ?*anyopaque,
    userdata2: ?*anyopaque,
) callconv(.c) void {
    _ = device;
    _ = userdata1;
    _ = userdata2;
    const msg: []const u8 = if (message.data) |p| p[0..message.length] else "no detail";
    gpu_error_count += 1;
    log.err("WebGPU error (type {d}): {s}", .{ error_type, msg });
}

/// The map callback only reports failures: the frames themselves are polled
/// with WaitAny(0) from beginFrame, so the frame never blocks on the GPU.
fn mapCallback(
    status: c_uint,
    message: wgpu.StringView,
    ud1: ?*anyopaque,
    ud2: ?*anyopaque,
) callconv(.c) void {
    _ = ud1;
    _ = ud2;
    if (status != wgpu.MapAsyncStatus_Success) {
        const msg: []const u8 = if (message.data) |p| p[0..message.length] else "no detail";
        log.warn("timestamp readback map failed (status {d}): {s}", .{ status, msg });
    }
}

pub const Options = struct {
    /// true = Fifo (vsync). false = Immediate/Mailbox when the surface
    /// supports it: required to measure unthrottled CPU cost.
    vsync: bool = true,
    /// Enable SMAA 1x post-process (ROADMAP M2: default on).
    smaa: bool = true,
    /// SMAA quality (thresholds only; the passes are the same 3).
    smaa_quality: render.SMAAQuality = .Medium,
    /// Max sprites per frame; sizes the batch vertex buffer at boot.
    max_sprites: u32 = 65536,
    /// Max lights per frame; sizes the M7 instance buffer at boot.
    max_lights: u32 = 4096,
};

/// Readback slots. The resolve of frame N is READ at frame N+2 (map issued)
/// and the data GENERALLY lands on N+3, so a slot is busy for ~3 frames while
/// it is reused every SLOTS frames. With SLOTS=3 the reuse always raced the
/// drain and every third resolve was skipped (stale GPU times); 6 gives the
/// map round-trip room. Costs 12 tiny buffers.
const SLOTS = 6;
/// 2 timestamps per instrumented pass. M2 instruments: scene, smaa_edge,
/// smaa_weights, smaa_blend, present-composite = 5 passes → 10 slots.
const GPU_TIMESTAMP_SLOTS: u32 = 12;
/// Nanoseconds per TSC-style tick for the query results. On Vulkan the
/// timestamp period is a device property; 1.0 ns is what desktop GPUs report
/// and is what Dawn's backends use. If a device reported something else, the
/// numbers would be uniformly scaled — the comparison across frames holds.
const GPU_TIMESTAMP_PERIOD_NS: f64 = 1.0;

const ReadbackState = enum { idle, mapping, ready };

const Slot = struct {
    resolve_buf: wgpu.WGPUBuffer = undefined,
    readback_buf: wgpu.WGPUBuffer = undefined,
    future: wgpu.Future = .{},
    state: ReadbackState = .idle,
    frame_index: u64 = 0,
    used: bool = false,
};

/// A texture uploaded from CPU pixels (an atlas). Created at load time only.
const AtlasTexture = struct {
    texture: wgpu.WGPUTexture,
    view: wgpu.WGPUTextureView,
    /// The slot's authored normal page, when the atlas has one. Null means
    /// "no normal map on this page" and the bind group keeps the 1x1 flat
    /// normal, which is what makes authored normals cost nothing on a project
    /// that has none.
    normal_texture: ?wgpu.WGPUTexture = null,
    normal_view: ?wgpu.WGPUTextureView = null,
    bind_group: wgpu.WGPUBindGroup,
    width: u32,
    height: u32,
};

/// The offscreen target: color + depth/stencil, plus the half-res SMAA scratch.
const Offscreen = struct {
    width: u32,
    height: u32,
    // Filled in createOffscreenTarget; `undefined` here is only a placeholder
    // for the allocator (nothing may read the struct before that function
    // finishes, or it reads garbage).
    color: ?wgpu.WGPUTexture = null,
    color_view: ?wgpu.WGPUTextureView = null,
    /// Which sprite layer each pixel is on, written by the sprite pass as a
    /// second colour attachment and read by the light pass for `item_cull_mask`.
    ///
    /// R8Unorm, not an integer format: R8Unorm is renderable on every backend
    /// that can render to R8 at all, and the one `* 255` on the read side is
    /// cheaper than a format some drivers refuse.
    layer: ?wgpu.WGPUTexture = null,
    layer_view: ?wgpu.WGPUTextureView = null,
    depth: ?wgpu.WGPUTexture = null,
    depth_view: ?wgpu.WGPUTextureView = null,
    /// SMAA pass 1 output (edge directions), half resolution.
    edge: ?wgpu.WGPUTexture = null,
    edge_view: ?wgpu.WGPUTextureView = null,
    /// SMAA pass 2 output (blend weights), half resolution.
    weights: ?wgpu.WGPUTexture = null,
    weights_view: ?wgpu.WGPUTextureView = null,
    /// The post pass's output, full resolution.
    ///
    /// A separate texture rather than an in-place pass because a post pass reads
    /// the frame it is modifying, and reading and writing one texture in a
    /// single pass is undefined rather than merely slow. When the post pass is
    /// off this is never written, and SMAA reads `color` instead.
    post: ?wgpu.WGPUTexture = null,
    post_view: ?wgpu.WGPUTextureView = null,
    /// Bloom's two half-resolution ping-pong buffers.
    bloom_a: ?wgpu.WGPUTexture = null,
    bloom_a_view: ?wgpu.WGPUTextureView = null,
    bloom_b: ?wgpu.WGPUTexture = null,
    bloom_b_view: ?wgpu.WGPUTextureView = null,
    /// The new lighting model's targets. `normal` is written by the sprite pass
    /// as a third colour attachment: RG = derived tangent normal, B = sprite
    /// occupancy (the alpha that feeds contact AO), A = normal strength.
    normal: ?wgpu.WGPUTexture = null,
    normal_view: ?wgpu.WGPUTextureView = null,
    /// Lights accumulate HERE, not into the albedo. Keeping them apart is what
    /// makes the bleed blur possible and what lets AO multiply only at resolve.
    light: ?wgpu.WGPUTexture = null,
    light_view: ?wgpu.WGPUTextureView = null,
    /// Contact AO at half resolution: a blur of the occupancy channel.
    ao: ?wgpu.WGPUTexture = null,
    ao_view: ?wgpu.WGPUTextureView = null,
    /// Light bleed, half resolution, ping-pong for the separable blur.
    bleed_a: ?wgpu.WGPUTexture = null,
    bleed_a_view: ?wgpu.WGPUTextureView = null,
    bleed_b: ?wgpu.WGPUTexture = null,
    bleed_b_view: ?wgpu.WGPUTextureView = null,
    /// The resolved frame the post chain reads. A separate texture because a
    /// resolve reads albedo while writing its result — one texture cannot be
    /// both a sampled binding and a render attachment in the same pass.
    lit: ?wgpu.WGPUTexture = null,
    lit_view: ?wgpu.WGPUTextureView = null,
    /// Bind groups for the three new passes, rebuilt with the target.
    lit_ao_bind: ?wgpu.WGPUBindGroup = null,
    lit_bleed_h_bind: ?wgpu.WGPUBindGroup = null,
    lit_bleed_v_bind: ?wgpu.WGPUBindGroup = null,
    lit_resolve_bind: ?wgpu.WGPUBindGroup = null,
    /// Bind groups that reference the views (recreated with the target).
    smaa_edge_bind: ?wgpu.WGPUBindGroup = null,
    smaa_weights_bind: ?wgpu.WGPUBindGroup = null,
    smaa_blend_bind: ?wgpu.WGPUBindGroup = null,
    /// M7: one per post pipeline. All five share a bind group LAYOUT but bind
    /// different textures, so a pass that does not read `bloom_tex` still has to
    /// name something for it.
    post_bright_bind: ?wgpu.WGPUBindGroup = null,
    post_blur_h_bind: ?wgpu.WGPUBindGroup = null,
    post_blur_v_bind: ?wgpu.WGPUBindGroup = null,
    post_composite_bind: ?wgpu.WGPUBindGroup = null,
    /// SMAA's groups rebuilt against the POST output, created on first use and
    /// released with the rest. Null until a frame actually needs them.
    smaa_post_edge_bind: ?wgpu.WGPUBindGroup = null,
    smaa_post_blend_bind: ?wgpu.WGPUBindGroup = null,
};

pub const Backend = struct {
    allocator: std.mem.Allocator,
    /// What the scene target clears to. The editor sets this to black at boot;
    /// a game keeps the default (or sets its project's clear colour).
    clear_color: [4]f32 = .{ 0.06, 0.07, 0.10, 1.0 },
    instance: wgpu.WGPUInstance,
        // M7: the light pass's own resources. One pipeline per blend mode, one
        // instance buffer, one uniform buffer, one shadow-map texture, one bind
        // group. All of them created here and re-used, so spec §3.6 holds.
        light_pipeline_add: wgpu.WGPURenderPipeline = undefined,
        light_pipeline_sub: wgpu.WGPURenderPipeline = undefined,
        light_pipeline_mix: wgpu.WGPURenderPipeline = undefined,
        light_instance_buf: wgpu.WGPUBuffer = undefined,
        light_uniform_buf: wgpu.WGPUBuffer = undefined,
        /// Null until `createShadowMap` has run; a shadow map is created once
        /// and re-uploaded, never per frame (spec §3.6).
        light_shadow_texture: ?wgpu.WGPUTexture = null,
        light_shadow_view: ?wgpu.WGPUTextureView = null,
        /// The light pass's bind group LAYOUT, kept because the bind GROUP has
        /// to be rebuilt whenever either of its views changes (a resize replaces
        /// the sprite-layer view) and a bind group cannot be rebuilt without the
        /// layout it was created from. The GI removal deleted this field while
        /// leaving `rebuildLightBindGroup` calling it, which is the shape of
        /// bug a compiler catches and nothing else does.
        light_bgl: wgpu.WGPUBindGroupLayout = undefined,
        light_bind_group: wgpu.WGPUBindGroup = undefined,
        /// The projected sun shadow masks, one R8 layer per shadow channel.
        /// Created once at boot; written by `uploadDirectionalShadow`.
        light_dir_texture: wgpu.WGPUTexture = undefined,
        light_dir_view: wgpu.WGPUTextureView = undefined,
        /// The occluder mask's world rectangle: min.xy, size.zw. Written by
        /// `setLightMaskRect`, read by `writeLightUniform`.
        light_mask_rect: [4]f32 = .{ 0, 0, 0, 0 },
        /// Layers of the sun mask uploaded since boot. The number to watch when
        /// someone asks whether the mask is reaching the GPU at all.
        directional_uploads: u64 = 0,
        /// The shadow map's width in angle buckets; zero until it is created.
        light_shadow_angles: u32 = 0,
        /// How many shadow-map textures this backend has actually built.
        ///
        /// A counter and not a comment, because "it is created once" is exactly
        /// the kind of claim that was false for a long time and looked fine: the
        /// function was called every frame and created a texture every frame,
        /// right underneath a comment saying it did not. Spec §3.6 says nothing
        /// may be created inside a frame, so the number is the check.
        shadow_map_creations: u64 = 0,
        /// M7: the post pass's resources. Five pipelines off one module, one
        /// bind group LAYOUT, and four bind groups that live on the Offscreen
        /// because they name its textures.
        post_bgl: wgpu.WGPUBindGroupLayout = undefined,
        post_pipeline_bright: wgpu.WGPURenderPipeline = undefined,
        post_pipeline_blur_h: wgpu.WGPURenderPipeline = undefined,
        post_pipeline_blur_v: wgpu.WGPURenderPipeline = undefined,
        post_pipeline_composite: wgpu.WGPURenderPipeline = undefined,
        post_pipeline_copy: wgpu.WGPURenderPipeline = undefined,
        post_uniform_buf: wgpu.WGPUBuffer = undefined,
        /// How many post passes the last frame ran. Zero for a scene that has not
        /// enabled anything, and the number a profile is read against: four for
        /// bloom, one for fog or tonemap alone.
        post_passes: u32 = 0,
        /// The new lighting model: one module, one bind group layout, three
        /// pipelines (AO blur, bleed blur H/V share one shader, resolve). All
        /// boot-time resources, like every other pipeline here.
        lit_shader: wgpu.WGPUShaderModule = undefined,
        lit_layout: wgpu.WGPUPipelineLayout = undefined,
        lit_bgl: wgpu.WGPUBindGroupLayout = undefined,
        lit_pipeline_ao: wgpu.WGPURenderPipeline = undefined,
        lit_pipeline_blur_h: wgpu.WGPURenderPipeline = undefined,
        lit_pipeline_blur_v: wgpu.WGPURenderPipeline = undefined,
        lit_pipeline_resolve: wgpu.WGPURenderPipeline = undefined,
        lit_uniform_buf: wgpu.WGPUBuffer = undefined,
        lit_passes: u32 = 0,
        /// The offscreen target's LAYER view, which is what `item_cull_mask` is
        /// tested against. Null until a target exists, so the boot bind group
        /// carries a 1x1 placeholder instead — a bind group that names a view
        /// that does not exist yet is not a thing you can build.
        light_layer_view: ?wgpu.WGPUTextureView = null,
        /// The normal attachment's view. Tracked beside the layer view because
        /// the light bind group names both, and a resize replaces both at once.
        light_normal_view: ?wgpu.WGPUTextureView = null,
        /// The layer texture view used in atlas bind groups for item_cull_mask.
        /// Updated when the offscreen target's layer view changes.
        layer_atlas_view: ?wgpu.WGPUTextureView = null,
        environment: render.SceneEnvironment = .{},
        /// Which light the last drawLights call actually drew. Reported through
        /// FrameStats so a scene with no lights can be told apart from a pass
        /// that was never called.
        lights_drawn: u32 = 0,
        light_instance_capacity: u32 = 0,

    adapter: wgpu.WGPUAdapter,
    device: wgpu.WGPUDevice,
    queue: wgpu.WGPUQueue,
    surface: wgpu.WGPUSurface,
    format: c_uint,

    // ── M0 legacy quad pipeline (kept: the runtime's fallback path) ────────
    quad_shader: wgpu.WGPUShaderModule,
    quad_bgl: wgpu.WGPUBindGroupLayout,
    quad_layout: wgpu.WGPUPipelineLayout,
    quad_pipeline: wgpu.WGPURenderPipeline,
    quad_bind_group: wgpu.WGPUBindGroup,
    quad_uniform_buf: wgpu.WGPUBuffer,
    quad_vertex_buf: wgpu.WGPUBuffer,
    quad_index_buf: wgpu.WGPUBuffer,

    // ── M2 sprite pipeline ─────────────────────────────────────────────────
    sprite_shader: wgpu.WGPUShaderModule,
    sprite_bgl: wgpu.WGPUBindGroupLayout,
    sprite_layout: wgpu.WGPUPipelineLayout,

    // ── M9: the GPU particle backend ───────────────────────────────────────
    // The particles live in a storage buffer the compute shader writes and
    // the draw shader reads. The CPU never sees them.
    particle_buf: wgpu.WGPUBuffer,
    particle_state_buf: wgpu.WGPUBuffer,
    particle_params_buf: wgpu.WGPUBuffer,
    particle_sim_uniform_buf: wgpu.WGPUBuffer,
    particle_sim_bgl: wgpu.WGPUBindGroupLayout,
    particle_sim_layout: wgpu.WGPUPipelineLayout,
    particle_sim_pipeline: wgpu.WGPUComputePipeline,
    particle_spawn_pipeline: wgpu.WGPUComputePipeline,
    particle_sim_bind_group: wgpu.WGPUBindGroup,
    particle_draw_bgl: wgpu.WGPUBindGroupLayout,
    particle_draw_layout: wgpu.WGPUPipelineLayout,
    particle_draw_pipeline: wgpu.WGPURenderPipeline,
    particle_draw_bind_group: wgpu.WGPUBindGroup,
    /// Textured + solid variants, and the alpha/additive blend variants.
    sprite_pipeline_textured: wgpu.WGPURenderPipeline,
    sprite_pipeline_solid: wgpu.WGPURenderPipeline,
    sprite_pipeline_additive: wgpu.WGPURenderPipeline,
    sprite_uniform_buf: wgpu.WGPUBuffer,
    /// Dynamic instance buffer: max_sprites x 32 bytes, written once per
    /// frame. 65536 sprites = 2 MB, the ceiling of spec §4.
    sprite_instance_buf: wgpu.WGPUBuffer,
    sprite_instance_capacity: u32,
    /// Boot-sized CPU scratch for the stable slot counting sort. Sorting by
    /// atlas turns N alternating runs into at most 256 draws without a
    /// comparison sort or a per-frame allocation.
    sort_scratch: []render.SpriteInstance = &.{},
    // ── F2: user materials (ember_shader_abi_v1) ────────────────────────────
    /// Group-1 layout (params uniform + tex1 + sampler) and the two-group
    /// pipeline layout user pipelines are built against. Stock pipelines
    /// keep the one-group `sprite_layout` — the layouts differ, which is
    /// what lets one pass mix stock and user draws.
    material_bgl: wgpu.WGPUBindGroupLayout,
    material_layout: wgpu.WGPUPipelineLayout,
    /// Per-slot pipelines (index 0 unused = stock). Created at register
    /// time (load), never inside a frame (spec §3.6).
    material_pipelines: [64]?wgpu.WGPURenderPipeline = @splat(null),
    material_uniforms: [64]?wgpu.WGPUBuffer = @splat(null),
    material_bind_groups: [64]?wgpu.WGPUBindGroup = @splat(null),
    material_textures: [64]?wgpu.WGPUTexture = @splat(null),
    material_views: [64]?wgpu.WGPUTextureView = @splat(null),
    /// Surface format the pipelines target, kept for register-time creation.
    surface_format: c_uint,
    /// The sprite vertex layout, kept so user pipelines share it exactly.
    sprite_attrs: [9]wgpu.VertexAttribute,
    sort_scratch2: []render.SpriteInstance = &.{},
    sort_mats: []u8 = &.{},
    sort_mats2: []u8 = &.{},
    // ── 3D-ready mesh pipeline (WGSL) ─────────────────────────────────────

    sampler: wgpu.WGPUSampler,
    /// Fallback 1x1 white texture so a sprite with no atlas still draws.
    white_tex: wgpu.WGPUTexture,
    white_view: wgpu.WGPUTextureView,
    /// The 1x1 FLAT NORMAL: (128, 128, 255, 0) — flat tangent normal, matte,
    /// and A = 0 so the sprite shader falls back to the alpha-derived relief.
    /// Bound at the normal slot of every atlas that has no authored page.
    white_normal_tex: wgpu.WGPUTexture,
    white_normal_view: wgpu.WGPUTextureView,
    white_bind_group: wgpu.WGPUBindGroup,

    // M14R: RmlUI UI pass. Boot-created only; nothing here is created in a frame.
    ui_shader: wgpu.WGPUShaderModule,
    ui_bgl: wgpu.WGPUBindGroupLayout,
    ui_layout: wgpu.WGPUPipelineLayout,
    ui_pipeline: wgpu.WGPURenderPipeline,
    ui_bind_group: wgpu.WGPUBindGroup,
    ui_uniform: wgpu.WGPUBuffer,
    /// RmlUi vertex stream, resized only at boot/create time. 64k vertices x 20B
    /// = 1.28 MB, within one staging upload budget.
    ui_vertex_buf: wgpu.WGPUBuffer,
    ui_vertex_capacity: usize = 64 * 1024,
    ui_source: render.UiDrawSource = .{},
    ui_textures: [64]?wgpu.WGPUTexture = @splat(null),
    ui_views: [64]?wgpu.WGPUTextureView = @splat(null),
    ui_bind_groups: [64]?wgpu.WGPUBindGroup = @splat(null),

    /// Uploaded atlases, indexed by the sprite's texture slot.
    atlases: std.ArrayList(?AtlasTexture) = .empty,
    atlas_allocator: std.mem.Allocator,

    // ── Atlas bridge (M3) ────────────────────────────────────────────────────
    // Packed atlas managers, one per `createAtlasManager` call, addressed from
    // the outside by INDEX + 1 (0 = "no atlas"), the same convention
    // `createTexture` uses. The packers and their page pixels are CPU-side; the
    // GPU sees one texture per uploaded page.
    atlas_managers: std.ArrayList(render.atlas_bridge.AtlasManager) = .empty,
    atlas_managers_allocator: std.mem.Allocator,

    // ── M2 SMAA pipelines ──────────────────────────────────────────────────
    smaa_shader: wgpu.WGPUShaderModule,
    smaa_bgl: wgpu.WGPUBindGroupLayout,
    smaa_layout: wgpu.WGPUPipelineLayout,
    smaa_pipeline_edge: wgpu.WGPURenderPipeline,
    smaa_pipeline_weights: wgpu.WGPURenderPipeline,
    smaa_pipeline_blend: wgpu.WGPURenderPipeline,
    /// Plain copy (composition when SMAA is off / editor viewport blit).
    smaa_pipeline_copy: wgpu.WGPURenderPipeline,
    smaa_uniform_buf: wgpu.WGPUBuffer,
    /// params uniform for pass 3 (texel + edge direction).
    smaa_blend_uniform_buf: wgpu.WGPUBuffer,

    // ── Frame state ────────────────────────────────────────────────────────
    width: u32,
    height: u32,
    offscreen: ?*Offscreen = null,
    /// Set by `resize`: the current target no longer matches the surface.
    offscreen_stale: bool = false,
    smaa_quality: render.SMAAQuality = .Medium,
    smaa_enabled: bool = true,

    /// True between a successful surface acquire and the matching present.
    acquired: bool = false,
    /// Texture acquired for the current frame (released after the view).
    surface_texture: ?wgpu.WGPUTexture = null,
    surface_acquires: u64 = 0,
    frames: u64 = 0,
    quads_drawn: u64 = 0,
    sprites_drawn: u64 = 0,
    present_mode: c_uint = wgpu.PresentMode_Fifo,
    /// Which non-Fifo modes the surface offered at creation. Kept so a live
    /// `[display].vsync` edit can reconfigure WITHOUT re-querying capabilities
    /// (which may allocate/free the modes array — forbidden inside a frame).
    have_immediate: bool = false,
    have_mailbox: bool = false,
    /// Scene pass state (beginScene → drawSprites → endScene).
    scene_active: bool = false,
    /// M9: the camera's look-at point, world units, published to the post pass's
    /// uniform. The M7 fog is RADIAL and measures distance from here; until M9
    /// it read zeros, which made the falloff originate at the centre of the
    /// screen for every camera in every scene.
    focus_x: f32 = 0,
    focus_y: f32 = 0,
    scene_camera: render.Camera = .{},
    scene_target: ?*Offscreen = null,

    // ── GPU timestamps ──────────────────────────────────────────────────────
    timestamps: bool = false,
    query_set: ?wgpu.WGPUQuerySet = null,
    slots: [SLOTS]Slot = @as([SLOTS]Slot, @splat(.{})),
    /// GPU ns of the frame measured 2 frames ago (0 = nothing yet).
    gpu_ns_last: u64 = 0,
    gpu_pass_count: u32 = 0,
    /// Timestamp index cursor within the frame (2 per instrumented pass).
    ts_cursor: u32 = 0,

    stats_data: render.FrameStats = .{},

    /// 64 bytes of MVP + alignment headroom (min uniform binding size).
    const UniformSize: u64 = 256;
    /// 2 u64 timestamps per instrumented pass.
    const TimestampBytes: u64 = GPU_TIMESTAMP_SLOTS * @sizeOf(u64);
    /// Instance record: pos(8) + half(8) + uv4xu16(8) + color4xu8(4) +
    /// slot(1) + shape(1) + layer(1) + pad(1) + rot(4) = 36 bytes, exactly
    /// @sizeOf(render.SpriteInstance) — which asserts it at compile time.
    const SpriteInstanceBytes: u32 = 36;
    /// `Globals` in light.wgsl: mat4(64) + vec2 + vec2 + vec4(16) = 96. The
    /// ambient colour is here rather than in the instance because it is the
    /// same for every light in the frame, and per-instance means per-vertex.
    /// The sun masks' size, in cells per axis. One number, shared by the CPU
    /// mask and this texture, so the two can never disagree about the mapping
    /// from a world position to a texel.
    const DirShadowSize: u32 = 512;

    /// mat4 (64) + screen + inv_screen (16) + ambient vec4 (16) + the
    /// directional mask's world rect (16) = 112. The rect is the one addition,
    /// and it is what lets the light shader index a sun's projected mask by
    /// world position instead of by an angle it does not have.
    const LightUniformBytes: u64 = 128;
    /// `LightInstance` in light.zig: pos(8) + radius + shadow_ratio(8) +
    /// half(8) + angle + cos_outer + cos_inner + energy(16) + color(16) +
    /// attenuation + softness(8) + flags + item_cull_mask(8) = 72.
    ///
    /// Derived from the struct rather than written down again. The two used to
    /// be separate numbers and they DISAGREED: the struct was 68 bytes and the
    /// shader read offsets laid out for 72, so every light reached the GPU with
    /// its half extents where its colour goes. One definition cannot drift.
    const LightInstanceBytes: u64 = @sizeOf(render.light_mod.LightInstance);
    /// Globals uniform: mat4 (64) + texel (8) + inverse (8) + pad(8) = 88 → 96.
    const SpriteUniformBytes: u64 = 96;
    /// SMAA `EdgeUniforms`: 2 x vec2f = 24 bytes.
    const SmaaUniformBytes: u64 = 24;
    /// `PostParams`: texel(8) + inv(8) + bloom_texel(8) + exposure(4) +
    /// fog(8) + fog_color(16) + flags(16) + focus(8) + pad(8) + fade(16) =
    /// 112 bytes, then M14's tint(16) + tint_mode(16) = 144.
    const PostUniformBytes: u64 = 144; // 36 floats: PostParams incl. fade + tint
    /// `lit.wgsl`'s Params: texel(8) + bleed(4) + ao(4) + ambient(16) = 32.
    const LitUniformBytes: u64 = 32;

    const vtable = render.Renderer.VTable{
        .beginFrame = beginFrame,
        .acquireSurface = acquireSurface,
        .drawQuad = drawQuad,
        .present = present,
        .resize = resize,
        .stats = stats,
        .deinit = deinit,
        .createOffscreenTarget = createOffscreenTarget,
        .destroyOffscreenTarget = destroyOffscreenTarget,
        .beginScene = beginScene,
        .setClearColor = setClearColor,
        .endScene = endScene,
        .drawSprites = drawSprites,
        .registerMaterial = registerMaterial,
        .setMaterialParams = setMaterialParams,
        .setMaterialTexture = setMaterialTexture,
        .gpuParticlesSimulate = gpuParticlesSimulate,
        .gpuParticlesDraw = gpuParticlesDraw,
        .drawLights = drawLights,
        .createShadowMap = createShadowMap,
        .uploadShadowMap = uploadShadowMap,
        .uploadDirectionalShadow = uploadDirectionalShadow,
        .setLightMaskRect = setLightMaskRect,
        .setEnvironment = setEnvironment,
        .resolveLighting = resolveLighting,
        .createTexture = createTexture,
        .destroyTexture = destroyTexture,
        .createAtlasManager = createAtlasManager,
        .addImageToAtlas = addImageToAtlas,
        .uploadAtlas = uploadAtlas,
        .setAtlasNormal = setAtlasNormal,
        .setNormalInAtlas = setNormalInAtlas,
        .updateImageInAtlas = updateImageInAtlas,
        .refreshAtlas = refreshAtlas,
        .overlay = drawOverlay,
        .set_ui_source = setUiSource,
        .create_ui_texture = createUiTexture,
        .draw_ui_overlay = drawUiOverlay,
        .capture_frame = captureFrame,
    };

    pub fn renderer(self: *Backend) render.Renderer {
        return .{ .ptr = self, .vtable = &vtable };
    }

    /// Every shader this engine ships, as (label, source).
    ///
    /// One list so that "all the shaders compile" is a question with one answer
    /// rather than six, and so that adding a shader without adding it HERE is
    /// visible: the list is the only place a `.wgsl` gets into the smoke test.
    const shader_sources = [_]struct { label: [:0]const u8, src: []const u8 }{
        .{ .label = "quad.wgsl", .src = quad_wgsl },
        .{ .label = "light.wgsl", .src = light_wgsl },
        .{ .label = "sprite.wgsl", .src = sprite_wgsl },
        .{ .label = "smaa.wgsl", .src = smaa_wgsl },
        .{ .label = "post.wgsl", .src = post_wgsl },
        .{ .label = "lit.wgsl", .src = lit_wgsl },
        // M9: the GPU particle shaders. They are in the list because the list
        // is the gate: a WGSL file that does not compile is a mistake the
        // device catches, and the only place that catches it is here.
        .{ .label = "particle_sim.wgsl", .src = particle_sim_wgsl },
        .{ .label = "particle_draw.wgsl", .src = particle_draw_wgsl },
    };

    /// Compiles every shipped shader on a REAL device and reports what failed.
    ///
    /// The gate that the null backend cannot be. Every test in this repository
    /// runs against `backend_null`, which takes the same structs and draws
    /// nothing, so the entire time between writing `backend_dawn.zig` and
    /// running it on a GPU it could not have been correct. It was not: five
    /// defects, every one of them visible to the driver's validator on the first
    /// frame.
    ///
    /// Returns the number of shaders the device refused. Zero is the only good
    /// answer, and a caller that gets a non-zero should FAIL rather than warn --
    /// a shader that does not compile is the most expensive kind of broken.
    pub fn checkShaders(device: wgpu.WGPUDevice) usize {
        var failed: usize = 0;
        for (shader_sources) |sh| {
            // Through the SAME `createShader` the pipelines use, so this gate
            // cannot pass while the real path fails: a second descriptor spelled
            // out here would be a second definition of "a shader", and the two
            // would drift exactly the way the attribute counts did.
            if (createShader(device, sh.src, sh.label)) |m| {
                wgpu.wgpuShaderModuleRelease(m);
            } else |_| {
                failed += 1;
                log.err("shader {s} was refused by the device", .{sh.label});
            }
        }
        return failed;
    }

    /// The device this backend was built on, for the GPU gate. It compiles
    /// shaders against the SAME device the frames are drawn on rather than a
    /// second one that might disagree.
    pub fn gpuDevice(self: *Backend) wgpu.WGPUDevice {
        return self.device;
    }

    /// Applies a live `[display].vsync` change by reconfiguring the surface.
    /// Called from the config-apply path, OUTSIDE the frame guard: a
    /// reconfiguration replaces GPU objects and is not legal mid-frame.
    pub fn setVsync(self: *Backend, enabled: bool) void {
        if (enabled) {
            self.present_mode = wgpu.PresentMode_Fifo;
        } else if (self.have_immediate) {
            self.present_mode = wgpu.PresentMode_Immediate;
        } else if (self.have_mailbox) {
            self.present_mode = wgpu.PresentMode_Mailbox;
        } else {
            log.warn("vsync off requested, but the surface only supports Fifo; keeping Fifo", .{});
            return;
        }
        self.configureSurface();
        self.stats_data.present_mode = self.present_mode;
    }

    /// The swapchain's texture format, as the raw `WGPUTextureFormat` value.
    ///
    /// M5 needs it because the editor's UI draws into the swapchain through
    /// `Renderer.drawOverlay`, and ImGui's WebGPU backend builds its pipeline
    /// for ONE format. A UI compiled for `BGRA8Unorm` and a surface that is
    /// `RGBA8Unorm` is a validation error on the first frame, and the fix is to
    /// read the number from here rather than to hardcode it in the UI — which is
    /// the same rule as handing ImGui the device instead of letting it make one.
    pub fn swapchainFormat(self: *Backend) u32 {
        return @intCast(self.format);
    }

    pub fn create(
        allocator: std.mem.Allocator,
        native: platform.NativeHandle,
        width: u32,
        height: u32,
        options: Options,
    ) !*Backend {
        initProcTable();
        discoverSwiftShaderIcd();

        // TimedWaitAny enables wgpuInstanceWaitAny(timeoutNS > 0), which the
        // synchronous boot below relies on.
        const instance_features = [_]c_uint{wgpu.InstanceFeatureName_TimedWaitAny};
        const instance = wgpu.wgpuCreateInstance(&.{
            .requiredFeatureCount = instance_features.len,
            .requiredFeatures = @ptrCast(&instance_features),
        }) orelse return error.InstanceCreationFailed;

        // Surface from the platform handle (the chain structs live on the
        // stack during the call, as the C API requires).
        var xlib: wgpu.SurfaceSourceXlibWindow = undefined;
        var wayland: wgpu.SurfaceSourceWaylandSurface = undefined;
        var surf_desc = wgpu.SurfaceDescriptor{};
        switch (native) {
            .x11 => |h| {
                xlib = .{
                    .chain = .{ .sType = wgpu.SType_SurfaceSourceXlibWindow },
                    .display = h.display,
                    .window = h.window,
                };
                surf_desc.nextInChain = @ptrCast(&xlib.chain);
            },
            .wayland => |h| {
                wayland = .{
                    .chain = .{ .sType = wgpu.SType_SurfaceSourceWaylandSurface },
                    .display = h.display,
                    .surface = h.surface,
                };
                surf_desc.nextInChain = @ptrCast(&wayland.chain);
            },
        }
        const surface = wgpu.wgpuInstanceCreateSurface(instance, &surf_desc) orelse return error.SurfaceCreationFailed;

        // Adapter chain (F9 no-GPU support): EMBER_GPU=software forces the
        // fallback adapter (SwiftShader); otherwise hardware first, and a
        // null answer retries with the fallback instead of dying — the
        // adapter a weak laptop reports is often integrated-only, and
        // SwiftShader is the floor Godot-class engines render on.
        const force_software = blk: {
            const v = envVarZ("EMBER_GPU") orelse break :blk false;
            break :blk std.mem.eql(u8, v, "software");
        };
        var adapter_opt = requestAdapterSync(instance, surface, force_software);
        if (adapter_opt == null and !force_software) {
            log.warn("no hardware GPU adapter; retrying with the software (SwiftShader) fallback", .{});
            adapter_opt = requestAdapterSync(instance, surface, true);
        }
        if (adapter_opt == null) {
            return error.AdapterRequestFailed;
        }
        {
            var info = wgpu.AdapterInfo{};
            wgpu.wgpuAdapterGetInfo(adapter_opt.?, &info);
            const name_len = std.mem.indexOfScalar(u8, &info.name, 0) orelse info.name.len;
            log.info("gpu adapter: {s} (vendor 0x{x:0>4} device 0x{x:0>4} type {d} backend {d})", .{
                info.name[0..name_len],
                info.vendorID,
                info.deviceID,
                info.adapterType,
                info.backendType,
            });
        }
        const adapter = adapter_opt.?;

        // Device: same async request + WaitAny pattern. The TimestampQuery
        // feature is requested only if the adapter has it (§4: mandatory in
        // debug, and the report says when it is missing).
        const want_timestamps = wgpu.wgpuAdapterHasFeature(adapter, wgpu.FeatureName_TimestampQuery) != 0;
        var device_ctx = DeviceCtx{};
        const ts_features = [_]c_uint{wgpu.FeatureName_TimestampQuery};
        const device_desc = wgpu.DeviceDescriptor{
            .label = wgpu.StringView.from("ember"),
            .requiredFeatureCount = if (want_timestamps) 1 else 0,
            .requiredFeatures = if (want_timestamps) @ptrCast(&ts_features) else null,
            .uncaptured_callback = deviceErrorCallback,
        };
        const device_future = wgpu.wgpuAdapterRequestDevice(adapter, &device_desc, .{
            .mode = wgpu.CallbackMode_WaitAnyOnly,
            .callback = deviceCallback,
            .userdata1 = &device_ctx,
        });
        var device_wait = [_]wgpu.FutureWaitInfo{.{ .future = device_future }};
        const device_status = wgpu.wgpuInstanceWaitAny(instance, 1, &device_wait, 5 * std.time.ns_per_s);
        if (device_status != wgpu.WaitStatus_Success or device_ctx.device == null) {
            return error.DeviceRequestFailed;
        }
        const device = device_ctx.device.?;
        const timestamps = want_timestamps and wgpu.wgpuDeviceHasFeature(device, wgpu.FeatureName_TimestampQuery) != 0;

        const queue = wgpu.wgpuDeviceGetQueue(device) orelse return error.QueueCreationFailed;

        // Surface format: the first one the capabilities report.
        var caps = wgpu.SurfaceCapabilities{};
        if (wgpu.wgpuSurfaceGetCapabilities(surface, adapter, &caps) != wgpu.Status_Success or
            caps.formatCount == 0 or caps.formats == null)
        {
            return error.SurfaceCapabilitiesFailed;
        }
        const format = caps.formats.?[0];
        // Present modes must be read BEFORE FreeMembers releases the array.
        var present_mode: c_uint = wgpu.PresentMode_Fifo;
        var have_immediate = false;
        var have_mailbox = false;
        if (caps.presentModes) |modes| {
            if (caps.presentModeCount > 0) {
                have_immediate = containsMode(modes[0..caps.presentModeCount], wgpu.PresentMode_Immediate);
                have_mailbox = containsMode(modes[0..caps.presentModeCount], wgpu.PresentMode_Mailbox);
            }
        }
        wgpu.wgpuSurfaceCapabilitiesFreeMembers(caps);
        if (!options.vsync) {
            // Prefer Immediate (no vsync); Mailbox is the next best thing.
            if (have_immediate) {
                present_mode = wgpu.PresentMode_Immediate;
            } else if (have_mailbox) {
                present_mode = wgpu.PresentMode_Mailbox;
            } else {
                log.warn("vsync off requested, but the surface only supports Fifo", .{});
            }
        }
        log.info("dawn backend ready — surface format: 0x{x}, present mode: {d}, timestamps: {}, smaa {s}", .{
            format,
            present_mode,
            timestamps,
            if (options.smaa) "on" else "off",
        });

        var resources_created: u64 = 0;

        // ── M0 quad resources (static buffers; spec §3.6) ───────────────────
        const vertex_buf = wgpu.wgpuDeviceCreateBuffer(device, &.{
            .usage = wgpu.BufferUsage_Vertex | wgpu.BufferUsage_CopyDst,
            .size = @sizeOf(@TypeOf(render.quad_vertices)),
        }) orelse return error.BufferCreationFailed;
        resources_created += 1;
        wgpu.wgpuQueueWriteBuffer(queue, vertex_buf, 0, &render.quad_vertices, @sizeOf(@TypeOf(render.quad_vertices)));

        const index_buf = wgpu.wgpuDeviceCreateBuffer(device, &.{
            .usage = wgpu.BufferUsage_Index | wgpu.BufferUsage_CopyDst,
            .size = @sizeOf(@TypeOf(render.quad_indices)),
        }) orelse return error.BufferCreationFailed;
        resources_created += 1;
        wgpu.wgpuQueueWriteBuffer(queue, index_buf, 0, &render.quad_indices, @sizeOf(@TypeOf(render.quad_indices)));

        const uniform_buf = wgpu.wgpuDeviceCreateBuffer(device, &.{
            .usage = wgpu.BufferUsage_Uniform | wgpu.BufferUsage_CopyDst,
            .size = UniformSize,
        }) orelse return error.BufferCreationFailed;
        resources_created += 1;

        const quad_shader = try createShader(device, quad_wgsl, "quad.wgsl");
        resources_created += 1;

        const quad_bgl = try createBindGroupLayout(device, &[_]wgpu.BindGroupLayoutEntry{.{
            .binding = 0,
            .visibility = wgpu.ShaderStage_Vertex | wgpu.ShaderStage_Fragment,
            .buffer_type = wgpu.BufferBindingType_Uniform,
            .buffer_minBindingSize = 64,
        }}, "quad.bgl");
        resources_created += 1;

        const quad_layout = try createPipelineLayout(device, &[_]wgpu.WGPUBindGroupLayout{quad_bgl}, "quad.layout");
        resources_created += 1;

        const vertex_attrs = [_]wgpu.VertexAttribute{
            .{ .format = wgpu.VertexFormat_Float32x2, .offset = 0, .shaderLocation = 0 },
            .{ .format = wgpu.VertexFormat_Float32x4, .offset = 8, .shaderLocation = 1 },
        };
        const vertex_layout = wgpu.VertexBufferLayout{
            .stepMode = wgpu.VertexStepMode_Vertex,
            .arrayStride = 24,
            .attributeCount = 2,
            .attributes = &vertex_attrs,
        };
        const targets = [_]wgpu.ColorTargetState{.{ .format = format }};
        const fragment = wgpu.FragmentState{
            .module = quad_shader,
            .entryPoint = wgpu.StringView.from("fs_main"),
            .targetCount = 1,
            .targets = &targets,
        };
        const quad_pipeline = wgpu.wgpuDeviceCreateRenderPipeline(device, &.{
            .layout = quad_layout,
            .vertex_module = quad_shader,
            .vertex_entryPoint = wgpu.StringView.from("vs_main"),
            .vertex_bufferCount = 1,
            .vertex_buffers = @ptrCast(&vertex_layout),
            .fragment = &fragment,
        }) orelse return error.PipelineCreationFailed;
        resources_created += 1;

        const quad_bind_group = try createBindGroup(device, quad_bgl, &[_]wgpu.BindGroupEntry{.{
            .binding = 0,
            .buffer = uniform_buf,
            .offset = 0,
            .size = 64,
        }}, "quad.bg");
        resources_created += 1;

        // ── M2 sprite resources ─────────────────────────────────────────────
        const sprite_shader = try createShader(device, sprite_wgsl, "sprite.wgsl");
        resources_created += 1;

        // Bind group layout: 0 = globals uniform, 1 = atlas texture, 2 = sampler.
        const sprite_bgl = try createBindGroupLayout(device, &[_]wgpu.BindGroupLayoutEntry{
            .{
                .binding = 0,
                .visibility = wgpu.ShaderStage_Vertex | wgpu.ShaderStage_Fragment,
                .buffer_type = wgpu.BufferBindingType_Uniform,
                // Must equal the shader's `Globals` size (mat4 + 4 x vec2 = 96),
                // not the 64 bytes of the mat4 alone: Dawn validates the whole
                // struct against this number.
                .buffer_minBindingSize = SpriteUniformBytes,
            },
            .{
                .binding = 1,
                .visibility = wgpu.ShaderStage_Fragment,
                .buffer_type = 0, // BindingNotUsed: this entry is a texture
                .texture_sampleType = wgpu.TextureSampleType_Float,
                .texture_viewDimension = wgpu.TextureViewDimension_2D,
            },
            .{
                .binding = 2,
                .visibility = wgpu.ShaderStage_Fragment,
                .buffer_type = 0, // BindingNotUsed: this entry is a sampler
                .sampler_type = wgpu.SamplerBindingType_Filtering,
            },
            // Phase 2: the slot's authored normal page. Always bound, to a 1x1
            // flat texel when the page has none — a bind group missing a
            // binding the shader declares is a validation error on EVERY draw,
            // not a sprite that renders without relief.
            .{
                .binding = 3,
                .visibility = wgpu.ShaderStage_Fragment,
                .buffer_type = 0,
                .texture_sampleType = wgpu.TextureSampleType_Float,
                .texture_viewDimension = wgpu.TextureViewDimension_2D,
            },
            // NO BINDING 4 HERE, and there used to be one.
            //
            // The layer target belongs to the LIGHT pass, at `light.wgsl`'s
            // `@group(0) @binding(4) var layer_tex` -- the sprite pass WRITES it as
            // a second colour attachment and the light pass READS it back. This
            // pass neither declares nor samples it, so an entry for it here was a
            // layout that no shader agreed with.
            //
            // Dawn caught it by refusing the bind group: the layout demanded four
            // entries and `sprite.white` supplied three, so EVERY sprite draw in
            // EVERY windowed run failed validation and the pipeline came back
            // invalid. Nothing in the test suite noticed, because every test runs
            // against `backend_null` -- the one thing the null backend cannot tell
            // you is whether the GPU agrees with the shader.
        }, "sprite.bgl");
        resources_created += 1;

        const sprite_layout = try createPipelineLayout(device, &[_]wgpu.WGPUBindGroupLayout{sprite_bgl}, "sprite.layout");
        resources_created += 1;

        const sprite_uniform_buf = wgpu.wgpuDeviceCreateBuffer(device, &.{
            .usage = wgpu.BufferUsage_Uniform | wgpu.BufferUsage_CopyDst,
            .size = SpriteUniformBytes,
        }) orelse return error.BufferCreationFailed;
        resources_created += 1;

        // Dynamic instance buffer: 32 bytes per sprite, sized at boot.
        const sprite_instance_buf = wgpu.wgpuDeviceCreateBuffer(device, &.{
            .label = wgpu.StringView.from("sprite.instances"),
            .usage = wgpu.BufferUsage_Vertex | wgpu.BufferUsage_CopyDst,
            .size = @as(u64, options.max_sprites) * SpriteInstanceBytes,
        }) orelse return error.BufferCreationFailed;
        resources_created += 1;
        const sort_scratch = allocator.alloc(render.SpriteInstance, options.max_sprites) catch
            return error.OutOfMemory;
        const sort_scratch2 = allocator.alloc(render.SpriteInstance, options.max_sprites) catch
            return error.OutOfMemory;
        const sort_mats = allocator.alloc(u8, options.max_sprites) catch
            return error.OutOfMemory;
        const sort_mats2 = allocator.alloc(u8, options.max_sprites) catch
            return error.OutOfMemory;

        // Filtering sampler (atlas textures are RGBA8, filterable).
        const sampler = wgpu.wgpuDeviceCreateSampler(device, &.{
            .magFilter = wgpu.FilterMode_Linear,
            .minFilter = wgpu.FilterMode_Linear,
            .addressModeU = wgpu.AddressMode_ClampToEdge,
            .addressModeV = wgpu.AddressMode_ClampToEdge,
        }) orelse return error.SamplerCreationFailed;
        resources_created += 1;

        // 1x1 white fallback texture (solid sprites draw without an atlas).
        const white_tex = wgpu.wgpuDeviceCreateTexture(device, &.{
            .usage = wgpu.TextureUsage_TextureBinding | wgpu.TextureUsage_CopyDst,
            .dimension = wgpu.TextureDimension_2D,
            .size = .{ .width = 1, .height = 1 },
            .format = wgpu.TextureFormat_RGBA8Unorm,
        }) orelse return error.TextureCreationFailed;
        resources_created += 1;
        const white_view = wgpu.wgpuTextureCreateView(white_tex, null) orelse return error.TextureViewCreationFailed;
        resources_created += 1;
        {
            const white_pixel = [_]u8{ 255, 255, 255, 255 };
            const dst = wgpu.TexelCopyTextureInfo{ .texture = white_tex };
            const layout = wgpu.TexelCopyBufferLayout{ .bytesPerRow = 4, .rowsPerImage = 1 };
            const size = wgpu.Extent3D{ .width = 1, .height = 1 };
            wgpu.wgpuQueueWriteTexture(queue, &dst, &white_pixel, 4, &layout, &size);
        }
        // The flat-normal fallback, same shape as the white texel above.
        const white_normal_tex = wgpu.wgpuDeviceCreateTexture(device, &.{
            .usage = wgpu.TextureUsage_TextureBinding | wgpu.TextureUsage_CopyDst,
            .dimension = wgpu.TextureDimension_2D,
            .size = .{ .width = 1, .height = 1 },
            .format = wgpu.TextureFormat_RGBA8Unorm,
        }) orelse return error.TextureCreationFailed;
        resources_created += 1;
        const white_normal_view = wgpu.wgpuTextureCreateView(white_normal_tex, null) orelse return error.TextureViewCreationFailed;
        resources_created += 1;
        {
            const flat = [_]u8{ 128, 128, 255, 0 };
            const dst = wgpu.TexelCopyTextureInfo{ .texture = white_normal_tex };
            const layout = wgpu.TexelCopyBufferLayout{ .bytesPerRow = 4, .rowsPerImage = 1 };
            const size = wgpu.Extent3D{ .width = 1, .height = 1 };
            wgpu.wgpuQueueWriteTexture(queue, &dst, &flat, 4, &layout, &size);
        }

        const white_bind_group = try createBindGroup(device, sprite_bgl, &[_]wgpu.BindGroupEntry{
            .{ .binding = 0, .buffer = sprite_uniform_buf, .offset = 0, .size = SpriteUniformBytes },
            .{ .binding = 1, .textureView = white_view },
            .{ .binding = 2, .sampler = @ptrCast(sampler) },
            .{ .binding = 3, .textureView = white_normal_view },
        }, "sprite.white");
        resources_created += 1;

        // ── F2: user-material group (binding 0 of the pipeline layout) ─────
        // Created at boot for every slot: 63 uniform buffers + bind groups
        // (white tex1 until a material binds its own). Nothing here may be
        // created inside a frame (spec §3.6); register-time work swaps the
        // pipeline and the tex1 bind group only.
        const material_bgl = try createBindGroupLayout(device, &[_]wgpu.BindGroupLayoutEntry{
            .{
                .binding = 0,
                .visibility = wgpu.ShaderStage_Fragment,
                .buffer_type = wgpu.BufferBindingType_Uniform,
                .buffer_minBindingSize = 64,
            },
            .{
                .binding = 1,
                .visibility = wgpu.ShaderStage_Fragment,
                .buffer_type = 0,
                .texture_sampleType = wgpu.TextureSampleType_Float,
                .texture_viewDimension = wgpu.TextureViewDimension_2D,
            },
            .{
                .binding = 2,
                .visibility = wgpu.ShaderStage_Fragment,
                .buffer_type = 0,
                .sampler_type = wgpu.SamplerBindingType_Filtering,
            },
        }, "material.bgl");
        resources_created += 1;
        const material_layout = try createPipelineLayout(device, &.{ sprite_bgl, material_bgl }, "material.layout");
        resources_created += 1;
        var material_uniforms_arr: [64]?wgpu.WGPUBuffer = @splat(null);
        var material_bind_groups_arr: [64]?wgpu.WGPUBindGroup = @splat(null);
        for (1..64) |slot| {
            const ubuf = wgpu.wgpuDeviceCreateBuffer(device, &.{
                .label = wgpu.StringView.from("material.uniform"),
                .usage = wgpu.BufferUsage_Uniform | wgpu.BufferUsage_CopyDst,
                .size = 64,
            }) orelse return error.BufferCreationFailed;
            const bg = try createBindGroup(device, material_bgl, &[_]wgpu.BindGroupEntry{
                .{ .binding = 0, .buffer = ubuf, .offset = 0, .size = 64 },
                .{ .binding = 1, .textureView = white_view },
                .{ .binding = 2, .sampler = @ptrCast(sampler) },
            }, "material.bg");
            material_uniforms_arr[slot] = ubuf;
            material_bind_groups_arr[slot] = bg;
            resources_created += 2;
        }

        // ── M14R: RmlUI UI pass resources (boot-time only) ─────────────────
        const ui_shader = try createShader(device, ui_wgsl, "ui.wgsl");
        resources_created += 1;
        const ui_bgl = try createBindGroupLayout(device, &[_]wgpu.BindGroupLayoutEntry{
            .{
                .binding = 0,
                .visibility = wgpu.ShaderStage_Vertex | wgpu.ShaderStage_Fragment,
                .buffer_type = wgpu.BufferBindingType_Uniform,
                .buffer_minBindingSize = 8,
            },
            .{
                .binding = 1,
                .visibility = wgpu.ShaderStage_Fragment,
                .texture_sampleType = wgpu.TextureSampleType_Float,
                .texture_viewDimension = wgpu.TextureViewDimension_2D,
            },
            .{
                .binding = 2,
                .visibility = wgpu.ShaderStage_Fragment,
                .sampler_type = wgpu.SamplerBindingType_Filtering,
            },
        }, "ui.bindings");
        resources_created += 1;
        const ui_layout = try createPipelineLayout(device, &.{ui_bgl}, "ui.layout");
        resources_created += 1;
        // 8 bytes: vec2f target size. Writes happen at load/resize, not in frame.
        const ui_uniform = wgpu.wgpuDeviceCreateBuffer(device, &.{
            .label = wgpu.StringView.from("ui.uniform"),
            .usage = wgpu.BufferUsage_Uniform | wgpu.BufferUsage_CopyDst,
            .size = 16,
        }) orelse return error.BufferCreationFailed;
        resources_created += 1;
        wgpu.wgpuQueueWriteBuffer(queue, ui_uniform, 0, &[_]f32{
            @floatFromInt(width), @floatFromInt(height), 0, 0,
        }, 16);
        const ui_vertex_capacity: usize = 64 * 1024;
        const ui_vertex_buf = wgpu.wgpuDeviceCreateBuffer(device, &.{
            .label = wgpu.StringView.from("ui.vertices"),
            .usage = wgpu.BufferUsage_Vertex | wgpu.BufferUsage_CopyDst,
            .size = ui_vertex_capacity * @sizeOf(render.UiVertex),
        }) orelse return error.BufferCreationFailed;
        resources_created += 1;
        const ui_bind_group = try createBindGroup(device, ui_bgl, &[_]wgpu.BindGroupEntry{
            .{ .binding = 0, .buffer = ui_uniform, .offset = 0, .size = 16 },
            .{ .binding = 1, .textureView = white_view },
            .{ .binding = 2, .sampler = @ptrCast(sampler) },
        }, "ui.bind");
        resources_created += 1;

        // RmlUi Vertex: position f32x2, premultiplied colour unorm8x4, uv f32x2.
        const ui_attrs = [_]wgpu.VertexAttribute{
            .{ .format = wgpu.VertexFormat_Float32x2, .offset = 0, .shaderLocation = 0 },
            .{ .format = wgpu.VertexFormat_Unorm8x4, .offset = 8, .shaderLocation = 1 },
            .{ .format = wgpu.VertexFormat_Float32x2, .offset = 12, .shaderLocation = 2 },
        };
        const ui_vlayout = [_]wgpu.VertexBufferLayout{.{
            .stepMode = wgpu.VertexStepMode_Vertex,
            .arrayStride = 20,
            .attributeCount = ui_attrs.len,
            .attributes = &ui_attrs,
        }};
        const ui_blend = wgpu.BlendState{
            .color = .{
                .srcFactor = wgpu.BlendFactor_One,
                .dstFactor = wgpu.BlendFactor_OneMinusSrcAlpha,
                .operation = wgpu.BlendOperation_Add,
            },
            .alpha = .{
                .srcFactor = wgpu.BlendFactor_One,
                .dstFactor = wgpu.BlendFactor_OneMinusSrcAlpha,
                .operation = wgpu.BlendOperation_Add,
            },
        };
        const ui_target = [_]wgpu.ColorTargetState{.{ .format = format, .blend = @ptrCast(&ui_blend) }};
        const ui_fragment = wgpu.FragmentState{
            .module = ui_shader,
            .entryPoint = wgpu.StringView.from("fs_main"),
            .targetCount = 1,
            .targets = &ui_target,
        };
        const ui_pipeline = wgpu.wgpuDeviceCreateRenderPipeline(device, &.{
            .label = wgpu.StringView.from("ui.rml"),
            .layout = ui_layout,
            .primitive_topology = wgpu.PrimitiveTopology_TriangleList,
            .vertex_module = ui_shader,
            .vertex_entryPoint = wgpu.StringView.from("vs_main"),
            .vertex_bufferCount = 1,
            .vertex_buffers = @ptrCast(&ui_vlayout),
            .fragment = &ui_fragment,
        }) orelse return error.PipelineCreationFailed;
        resources_created += 1;

        // ── M9: the GPU particle resources ─────────────────────────────────
        //
        // The pool is 65 536 particles of 64 bytes (4 MB), split into 256
        // slices of 256 — one slice per emitter. The pool is uploaded ONCE at
        // boot with every slot on its emitter's free list; from then on the
        // GPU owns it.
        const particle_sim_shader = try createShader(device, particle_sim_wgsl, "particle_sim.wgsl");
        resources_created += 1;
        const particle_draw_shader = try createShader(device, particle_draw_wgsl, "particle_draw.wgsl");
        resources_created += 1;

        const particle_buf = wgpu.wgpuDeviceCreateBuffer(device, &.{
            .label = wgpu.StringView.from("particles"),
            .usage = wgpu.BufferUsage_Storage | wgpu.BufferUsage_CopyDst,
            .size = ParticlePoolBytes,
        }) orelse return error.BufferCreationFailed;
        resources_created += 1;

        const particle_state_buf = wgpu.wgpuDeviceCreateBuffer(device, &.{
            .label = wgpu.StringView.from("particles.state"),
            .usage = wgpu.BufferUsage_Storage | wgpu.BufferUsage_CopyDst,
            .size = ParticleStateBytes,
        }) orelse return error.BufferCreationFailed;
        resources_created += 1;

        const particle_params_buf = wgpu.wgpuDeviceCreateBuffer(device, &.{
            .label = wgpu.StringView.from("particles.params"),
            .usage = wgpu.BufferUsage_Storage | wgpu.BufferUsage_CopyDst,
            .size = ParticleParamsBytes,
        }) orelse return error.BufferCreationFailed;
        resources_created += 1;

        const particle_sim_uniform_buf = wgpu.wgpuDeviceCreateBuffer(device, &.{
            .label = wgpu.StringView.from("particles.sim"),
            .usage = wgpu.BufferUsage_Uniform | wgpu.BufferUsage_CopyDst,
            .size = 16,
        }) orelse return error.BufferCreationFailed;
        resources_created += 1;

        // The compute bind group: 0 the particles (read and written), 1 the
        // emitters' state (the free lists), 2 the recipes, 3 the frame's
        // uniforms.
        const particle_sim_bgl = try createBindGroupLayout(device, &[_]wgpu.BindGroupLayoutEntry{
            .{
                .binding = 0,
                .visibility = wgpu.ShaderStage_Compute,
                .buffer_type = wgpu.BufferBindingType_Storage,
                .buffer_minBindingSize = ParticlePoolBytes,
            },
            .{
                .binding = 1,
                .visibility = wgpu.ShaderStage_Compute,
                .buffer_type = wgpu.BufferBindingType_Storage,
                .buffer_minBindingSize = ParticleStateBytes,
            },
            .{
                .binding = 2,
                .visibility = wgpu.ShaderStage_Compute,
                .buffer_type = wgpu.BufferBindingType_ReadOnlyStorage,
                .buffer_minBindingSize = ParticleParamsBytes,
            },
            .{
                .binding = 3,
                .visibility = wgpu.ShaderStage_Compute,
                .buffer_type = wgpu.BufferBindingType_Uniform,
                .buffer_minBindingSize = 16,
            },
        }, "particles.sim.bgl");
        resources_created += 1;

        const particle_sim_layout = try createPipelineLayout(device, &[_]wgpu.WGPUBindGroupLayout{particle_sim_bgl}, "particles.sim.layout");
        resources_created += 1;

        const particle_sim_bind_group = try createBindGroup(device, particle_sim_bgl, &[_]wgpu.BindGroupEntry{
            .{ .binding = 0, .buffer = particle_buf, .offset = 0, .size = ParticlePoolBytes },
            .{ .binding = 1, .buffer = particle_state_buf, .offset = 0, .size = ParticleStateBytes },
            .{ .binding = 2, .buffer = particle_params_buf, .offset = 0, .size = ParticleParamsBytes },
            .{ .binding = 3, .buffer = particle_sim_uniform_buf, .offset = 0, .size = 16 },
        }, "particles.sim");
        resources_created += 1;

        // TWO entry points in ONE module: the spawn pass and the simulation.
        // They run in the same compute pass, in that order, and WebGPU puts a
        // memory barrier between the dispatches — which is what makes a
        // particle spawned by the first visible to the second.
        const particle_sim_pipeline = wgpu.wgpuDeviceCreateComputePipeline(device, &.{
            .label = wgpu.StringView.from("particles.sim"),
            .layout = particle_sim_layout,
            .compute = .{
                .module = particle_sim_shader,
                .entryPoint = wgpu.StringView.from("sim_pass"),
            },
        }) orelse return error.PipelineCreationFailed;
        resources_created += 1;

        const particle_spawn_pipeline = wgpu.wgpuDeviceCreateComputePipeline(device, &.{
            .label = wgpu.StringView.from("particles.spawn"),
            .layout = particle_sim_layout,
            .compute = .{
                .module = particle_sim_shader,
                .entryPoint = wgpu.StringView.from("spawn_pass"),
            },
        }) orelse return error.PipelineCreationFailed;
        resources_created += 1;

        // The draw bind group: 0 the globals (the same uniform the sprites
        // use — the same camera), 1 the particles.
        const particle_draw_bgl = try createBindGroupLayout(device, &[_]wgpu.BindGroupLayoutEntry{
            .{
                .binding = 0,
                .visibility = wgpu.ShaderStage_Vertex | wgpu.ShaderStage_Fragment,
                .buffer_type = wgpu.BufferBindingType_Uniform,
                .buffer_minBindingSize = SpriteUniformBytes,
            },
            .{
                .binding = 1,
                .visibility = wgpu.ShaderStage_Vertex,
                .buffer_type = wgpu.BufferBindingType_ReadOnlyStorage,
                .buffer_minBindingSize = ParticlePoolBytes,
            },
        }, "particles.draw.bgl");
        resources_created += 1;

        const particle_draw_layout = try createPipelineLayout(device, &[_]wgpu.WGPUBindGroupLayout{particle_draw_bgl}, "particles.draw.layout");
        resources_created += 1;

        const particle_draw_bind_group = try createBindGroup(device, particle_draw_bgl, &[_]wgpu.BindGroupEntry{
            .{ .binding = 0, .buffer = sprite_uniform_buf, .offset = 0, .size = SpriteUniformBytes },
            .{ .binding = 1, .buffer = particle_buf, .offset = 0, .size = ParticlePoolBytes },
        }, "particles.draw");
        resources_created += 1;

        // The pool's initial state: every slot on its emitter's free list.
        // This is a ONE-TIME upload of 4 MB at boot, not a per-frame one.
        {
            const pool = try allocator.alloc(u8, ParticlePoolBytes);
            defer allocator.free(pool);
            @memset(pool, 0);
            // The free list: slot i points at i+1, and the last one of each
            // slice points at the sentinel.
            var e: u32 = 0;
            while (e < ParticleEmitterCount) : (e += 1) {
                const base = e * ParticleSliceSize;
                var k: u32 = 0;
                while (k < ParticleSliceSize) : (k += 1) {
                    const idx = base + k;
                    const next = if (k + 1 < ParticleSliceSize) idx + 1 else 0xffffffff;
                    std.mem.writeInt(u32, pool[idx * 64 + 44 ..][0..4], next, .little);
                }
            }
            wgpu.wgpuQueueWriteBuffer(queue, particle_buf, 0, pool.ptr, pool.len);

            const states = try allocator.alloc(u8, ParticleStateBytes);
            defer allocator.free(states);
            @memset(states, 0);
            e = 0;
            while (e < ParticleEmitterCount) : (e += 1) {
                const at = e * 20;
                std.mem.writeInt(u32, states[at..][0..4], e * ParticleSliceSize, .little); // the head
                std.mem.writeInt(u32, states[at + 4 ..][0..4], ParticleSliceSize, .little); // the count
            }
            wgpu.wgpuQueueWriteBuffer(queue, particle_state_buf, 0, states.ptr, states.len);
        }

        // Pipelines: textured (alpha blend), solid (no texture), additive.
        // Instance layout: one 32-byte record per sprite, stepping per INSTANCE.
        // The 4 quad corners come from @builtin(vertex_index), so this is the
        // only vertex buffer in the pipeline.
        const sprite_instance_attrs = [_]wgpu.VertexAttribute{
            .{ .format = wgpu.VertexFormat_Float32x2, .offset = 0, .shaderLocation = 0 },
            .{ .format = wgpu.VertexFormat_Float32x2, .offset = 8, .shaderLocation = 1 },
            .{ .format = wgpu.VertexFormat_Unorm16x4, .offset = 16, .shaderLocation = 2 },
            .{ .format = wgpu.VertexFormat_Unorm8x4, .offset = 24, .shaderLocation = 3 },
            // The slot, the shape and the layer share one word. The shader
            // reads the slot as a u32 and never uses it (the BATCHING is the
            // CPU's job), so this attribute exists to keep the word's first
            // four bytes addressable.
            .{ .format = wgpu.VertexFormat_Uint32, .offset = 28, .shaderLocation = 4 },
            // The SHAPE, and the LIGHT LAYER, and they were off by one byte.
            //
            // The instance's bytes are `slot` (28), `shape` (29), `layer`
            // (30) and the pad (31) — and this layout read the shape from 30
            // and the layer from 31. So the shape mask was the LAYER (a sprite
            // on layer 1 drew as a circle) and the light layer was the pad
            // (always 0, so `light.set_mask` matched nothing). The two
            // symptoms looked like two bugs in two systems; they were one
            // off-by-one in a table nobody read against the header.
            //
            // The offsets are pinned to the struct in `render.zig`, which
            // fails the build if the struct's field order ever moves.
            .{ .format = wgpu.VertexFormat_Uint8, .offset = 29, .shaderLocation = 5 },
            .{ .format = wgpu.VertexFormat_Uint8, .offset = 30, .shaderLocation = 6 },
            // The rotation, in radians. Four bytes at the end of the record:
            // the quad's corners are turned in the vertex shader, which is the
            // only place that knows what a corner is.
            .{ .format = wgpu.VertexFormat_Float32, .offset = 32, .shaderLocation = 7 },
            // The old pad byte, now the per-sprite normal strength. One byte is
            // enough for 0..2 in 1/128 steps, and it keeps the stride at 36.
            .{ .format = wgpu.VertexFormat_Uint8, .offset = 31, .shaderLocation = 8 },
        };
        const sprite_vlayout = wgpu.VertexBufferLayout{
            .stepMode = wgpu.VertexStepMode_Instance,
            .arrayStride = SpriteInstanceBytes,
            .attributeCount = 9,
            .attributes = &sprite_instance_attrs,
        };

        // Alpha blend state (src alpha, one-minus-src alpha).
        var blend = wgpu.BlendState{
            .color = .{ .operation = wgpu.BlendOperation_Add, .srcFactor = wgpu.BlendFactor_SrcAlpha, .dstFactor = wgpu.BlendFactor_OneMinusSrcAlpha },
            .alpha = .{ .operation = wgpu.BlendOperation_Add, .srcFactor = wgpu.BlendFactor_One, .dstFactor = wgpu.BlendFactor_OneMinusSrcAlpha },
        };
        // Two targets. The colour one blends; the layer one does NOT, which is
        // what makes it a replace -- and a replace is right, because the layer is
        // not an accumulation. It is which sprite is ON TOP, and the scene
        // already resolved that with the painter's algorithm. Blending two
        // layers would produce a number that is neither.
        const alpha_target = [_]wgpu.ColorTargetState{
            .{ .format = format, .blend = @ptrCast(&blend) },
            .{ .format = wgpu.TextureFormat_R8Unorm },
            // The normal attachment REPLACES, like the layer: it is the topmost
            // sprite's surface, not an accumulation of surfaces.
            .{ .format = wgpu.TextureFormat_RGBA8Unorm },
        };
        const sprite_fragment_textured = wgpu.FragmentState{
            .module = sprite_shader,
            .entryPoint = wgpu.StringView.from("fs_main"),
            .targetCount = 3,
            .targets = &alpha_target,
        };
        const sprite_pipeline_textured = wgpu.wgpuDeviceCreateRenderPipeline(device, &.{
            .label = wgpu.StringView.from("sprite.textured"),
            .layout = sprite_layout,
            .primitive_topology = wgpu.PrimitiveTopology_TriangleStrip,
            .vertex_module = sprite_shader,
            .vertex_entryPoint = wgpu.StringView.from("vs_main"),
            .vertex_bufferCount = 1,
            .vertex_buffers = @ptrCast(&sprite_vlayout),
            .fragment = &sprite_fragment_textured,
        }) orelse return error.PipelineCreationFailed;
        resources_created += 1;

        // Solid (untextured) variant: no alpha blend needed, writes opaque.
        const solid_target = [_]wgpu.ColorTargetState{
            .{ .format = format },
            .{ .format = wgpu.TextureFormat_R8Unorm },
            .{ .format = wgpu.TextureFormat_RGBA8Unorm },
        };
        const sprite_fragment_solid = wgpu.FragmentState{
            .module = sprite_shader,
            .entryPoint = wgpu.StringView.from("fs_main_solid"),
            .targetCount = 3,
            .targets = &solid_target,
        };
        const sprite_pipeline_solid = wgpu.wgpuDeviceCreateRenderPipeline(device, &.{
            .label = wgpu.StringView.from("sprite.solid"),
            .layout = sprite_layout,
            .primitive_topology = wgpu.PrimitiveTopology_TriangleStrip,
            .vertex_module = sprite_shader,
            .vertex_entryPoint = wgpu.StringView.from("vs_main"),
            .vertex_bufferCount = 1,
            .vertex_buffers = @ptrCast(&sprite_vlayout),
            .fragment = &sprite_fragment_solid,
        }) orelse return error.PipelineCreationFailed;
        resources_created += 1;


        // ── M7: the light pass ───────────────────────────────────────────────
        // One instanced quad per light, one pipeline per blend mode. The three
        // modes are three pipelines because `mix` is a lerp only the
        // fixed-function blend stage can express: a fragment program cannot read
        // the destination it is writing.
        const light_shader_mod = try createShader(device, light_wgsl, "light.shader");
        resources_created += 1;

        const light_bgl = try createBindGroupLayout(device, &[_]wgpu.BindGroupLayoutEntry{
            .{
                .binding = 0,
                .visibility = wgpu.ShaderStage_Vertex | wgpu.ShaderStage_Fragment,
                .buffer_type = wgpu.BufferBindingType_Uniform,
                // mat4 + 2 x vec2 + vec4 = 96 bytes, matching `Globals`.
                .buffer_minBindingSize = LightUniformBytes,
            },
            .{
                .binding = 1,
                .visibility = wgpu.ShaderStage_Fragment,
                .buffer_type = 0,
                .texture_sampleType = wgpu.TextureSampleType_Float,
                .texture_viewDimension = wgpu.TextureViewDimension_2D,
            },
            // The sprite-layer target, for `item_cull_mask`. A 1x1 placeholder
            // at boot because the bind group is built at startup and a binding
            // it does not supply is a validation error on the first draw of the
            // scene.
            .{
                .binding = 2,
                .visibility = wgpu.ShaderStage_Fragment,
                .buffer_type = 0, // BindingNotUsed: this entry is a texture
                .texture_sampleType = wgpu.TextureSampleType_Float,
                .texture_viewDimension = wgpu.TextureViewDimension_2D,
            },
            // The normal attachment written by the sprite pass. Integer pixel
            // coordinates, so no sampler: the light's own clip position indexes
            // it exactly like the layer target above.
            .{
                .binding = 3,
                .visibility = wgpu.ShaderStage_Fragment,
                .buffer_type = 0,
                .texture_sampleType = wgpu.TextureSampleType_Float,
                .texture_viewDimension = wgpu.TextureViewDimension_2D,
            },
            // The projected SUN shadow masks, one layer per directional shadow
            // channel. Sampled with `textureLoad` at a world-derived texel, so
            // no sampler is bound.
            .{
                .binding = 4,
                .visibility = wgpu.ShaderStage_Fragment,
                .buffer_type = 0,
                .texture_sampleType = wgpu.TextureSampleType_Float,
                .texture_viewDimension = wgpu.TextureViewDimension_2DArray,
            },
        }, "light.bgl");
        resources_created += 1;

        const light_layout = try createPipelineLayout(device, &[_]wgpu.WGPUBindGroupLayout{light_bgl}, "light.layout");
        resources_created += 1;

        const light_uniform_buf = wgpu.wgpuDeviceCreateBuffer(device, &.{
            .label = wgpu.StringView.from("light.uniform"),
            .usage = wgpu.BufferUsage_Uniform | wgpu.BufferUsage_CopyDst,
            .size = LightUniformBytes,
        }) orelse return error.BufferCreationFailed;
        resources_created += 1;

        const light_instance_buf = wgpu.wgpuDeviceCreateBuffer(device, &.{
            .label = wgpu.StringView.from("light.instances"),
            .usage = wgpu.BufferUsage_Vertex | wgpu.BufferUsage_CopyDst,
            .size = @as(u64, options.max_lights) * LightInstanceBytes,
        }) orelse return error.BufferCreationFailed;
        resources_created += 1;

        // The nine attributes map exactly onto LightInstance's field offsets. The
        // two flat u32 entries are interpolate(flat) in the shader: a
        // blend mode that went through a varying would be garbage.
        const light_attrs = [_]wgpu.VertexAttribute{
            .{ .format = wgpu.VertexFormat_Float32x2, .offset = 0, .shaderLocation = 0 },
            .{ .format = wgpu.VertexFormat_Float32x2, .offset = 8, .shaderLocation = 1 },
            .{ .format = wgpu.VertexFormat_Float32x2, .offset = 16, .shaderLocation = 2 },
            .{ .format = wgpu.VertexFormat_Float32x2, .offset = 24, .shaderLocation = 3 },
            .{ .format = wgpu.VertexFormat_Float32x2, .offset = 32, .shaderLocation = 4 },
            .{ .format = wgpu.VertexFormat_Float32x4, .offset = 40, .shaderLocation = 5 },
            .{ .format = wgpu.VertexFormat_Float32x2, .offset = 56, .shaderLocation = 6 },
            // The packed flags, their own u32 at byte 64: kind, blend, filter,
            // shadow and channel, all of which the vertex stage needs as an
            // integer rather than as a float that would have to be bitcast back.
            .{ .format = wgpu.VertexFormat_Uint32, .offset = 64, .shaderLocation = 7 },
            // The sprite-layer mask, its own u32 at byte 68. An extra attribute
            // and four more bytes per light, which is what a per-light 32-bit
            // mask costs; folding it into `flags` would mean dropping to u16
            // layers, and layers are a scene author's numbering.
            .{ .format = wgpu.VertexFormat_Uint32, .offset = 68, .shaderLocation = 8 },
        };
        const light_vlayout = wgpu.VertexBufferLayout{
            .stepMode = wgpu.VertexStepMode_Instance,
            .arrayStride = LightInstanceBytes,
            .attributeCount = 9,
            .attributes = &light_attrs,
        };

        // add: src (already scaled by the light) + dst.
        var l_blend = wgpu.BlendState{
            .color = .{ .operation = wgpu.BlendOperation_Add, .srcFactor = wgpu.BlendFactor_One, .dstFactor = wgpu.BlendFactor_One },
            .alpha = .{ .operation = wgpu.BlendOperation_Add, .srcFactor = wgpu.BlendFactor_One, .dstFactor = wgpu.BlendFactor_One },
        };
        var target = [_]wgpu.ColorTargetState{.{ .format = wgpu.TextureFormat_RGBA16Float, .blend = @ptrCast(&l_blend) }};
        const l_frag = wgpu.FragmentState{
            .module = light_shader_mod,
            .entryPoint = wgpu.StringView.from("fs_main"),
            .targetCount = 1,
            .targets = &target,
        };
        const light_pipeline_add = wgpu.wgpuDeviceCreateRenderPipeline(device, &.{
            .label = wgpu.StringView.from("light.add"),
            .layout = light_layout,
            .primitive_topology = wgpu.PrimitiveTopology_TriangleStrip,
            .vertex_module = light_shader_mod,
            .vertex_entryPoint = wgpu.StringView.from("vs_main"),
            .vertex_bufferCount = 1,
            .vertex_buffers = @ptrCast(&light_vlayout),
            .fragment = &l_frag,
        }) orelse return error.PipelineCreationFailed;
        resources_created += 1;

        // subtract: dst - src. The light takes away.
        l_blend = wgpu.BlendState{
            .color = .{ .operation = wgpu.BlendOperation_ReverseSubtract, .srcFactor = wgpu.BlendFactor_One, .dstFactor = wgpu.BlendFactor_One },
            .alpha = .{ .operation = wgpu.BlendOperation_Add, .srcFactor = wgpu.BlendFactor_One, .dstFactor = wgpu.BlendFactor_One },
        };
        target = [_]wgpu.ColorTargetState{.{ .format = wgpu.TextureFormat_RGBA16Float, .blend = @ptrCast(&l_blend) }};
        const l_frag_sub = wgpu.FragmentState{
            .module = light_shader_mod,
            .entryPoint = wgpu.StringView.from("fs_main"),
            .targetCount = 1,
            .targets = &target,
        };
        const light_pipeline_sub = wgpu.wgpuDeviceCreateRenderPipeline(device, &.{
            .label = wgpu.StringView.from("light.subtract"),
            .layout = light_layout,
            .primitive_topology = wgpu.PrimitiveTopology_TriangleStrip,
            .vertex_module = light_shader_mod,
            .vertex_entryPoint = wgpu.StringView.from("vs_main"),
            .vertex_bufferCount = 1,
            .vertex_buffers = @ptrCast(&light_vlayout),
            .fragment = &l_frag_sub,
        }) orelse return error.PipelineCreationFailed;
        resources_created += 1;

        // mix: a lerp. Standard alpha blending expresses it exactly, with the
        // fragment program writing the fully-lit colour and alpha carrying the
        // amount of light that arrived.
        l_blend = wgpu.BlendState{
            .color = .{ .operation = wgpu.BlendOperation_Add, .srcFactor = wgpu.BlendFactor_SrcAlpha, .dstFactor = wgpu.BlendFactor_OneMinusSrcAlpha },
            .alpha = .{ .operation = wgpu.BlendOperation_Add, .srcFactor = wgpu.BlendFactor_One, .dstFactor = wgpu.BlendFactor_OneMinusSrcAlpha },
        };
        target = [_]wgpu.ColorTargetState{.{ .format = wgpu.TextureFormat_RGBA16Float, .blend = @ptrCast(&l_blend) }};
        const l_frag_mix = wgpu.FragmentState{
            .module = light_shader_mod,
            .entryPoint = wgpu.StringView.from("fs_main"),
            .targetCount = 1,
            .targets = &target,
        };
        const light_pipeline_mix = wgpu.wgpuDeviceCreateRenderPipeline(device, &.{
            .label = wgpu.StringView.from("light.mix"),
            .layout = light_layout,
            .primitive_topology = wgpu.PrimitiveTopology_TriangleStrip,
            .vertex_module = light_shader_mod,
            .vertex_entryPoint = wgpu.StringView.from("vs_main"),
            .vertex_bufferCount = 1,
            .vertex_buffers = @ptrCast(&light_vlayout),
            .fragment = &l_frag_mix,
        }) orelse return error.PipelineCreationFailed;
        resources_created += 1;

        // The shadow map: `angles` columns by four rows, each texel an
        // [start, end] interval. Created here, uploaded every frame by
        // `uploadShadowMap`, so nothing GPU-shaped happens inside a frame
        // (spec §3.6).
        const light_shadow_texture = wgpu.wgpuDeviceCreateTexture(device, &.{
            .label = wgpu.StringView.from("light.shadow"),
            .usage = wgpu.TextureUsage_TextureBinding | wgpu.TextureUsage_CopyDst,
            .dimension = wgpu.TextureDimension_2D,
            .size = .{ .width = 128, .height = 4, .depthOrArrayLayers = 1 },
            .format = wgpu.TextureFormat_RG16Float,
            .mipLevelCount = 1,
            .sampleCount = 1,
        }) orelse return error.TextureCreationFailed;
        resources_created += 1;
        const light_shadow_view = wgpu.wgpuTextureCreateView(light_shadow_texture, null) orelse return error.TextureViewCreationFailed;
        resources_created += 1;

        // The layer placeholder: one texel at the WILDCARD value, so a light
        // that samples it before a target exists sees "lit by everything", which
        // is the same answer it would give on the empty background.
        const light_layer_placeholder = wgpu.wgpuDeviceCreateTexture(device, &.{
            .label = wgpu.StringView.from("light.layer.placeholder"),
            .usage = wgpu.TextureUsage_TextureBinding | wgpu.TextureUsage_CopyDst,
            .dimension = wgpu.TextureDimension_2D,
            .size = .{ .width = 1, .height = 1, .depthOrArrayLayers = 1 },
            .format = wgpu.TextureFormat_R8Unorm,
            .mipLevelCount = 1,
            .sampleCount = 1,
        }) orelse return error.TextureCreationFailed;
        resources_created += 1;
        const light_layer_placeholder_view = wgpu.wgpuTextureCreateView(light_layer_placeholder, null) orelse return error.TextureViewCreationFailed;
        resources_created += 1;

        // The projected sun masks: one R8 layer per directional shadow channel,
        // at the CPU mask's fixed resolution. Created once at boot and written
        // with `wgpuQueueWriteTexture`, so no GPU object is ever created in a
        // frame.
        const light_dir_texture = wgpu.wgpuDeviceCreateTexture(device, &.{
            .label = wgpu.StringView.from("light.directional"),
            .usage = wgpu.TextureUsage_TextureBinding | wgpu.TextureUsage_CopyDst,
            .dimension = wgpu.TextureDimension_2D,
            .size = .{ .width = DirShadowSize, .height = DirShadowSize, .depthOrArrayLayers = 4 },
            .format = wgpu.TextureFormat_R8Unorm,
            .mipLevelCount = 1,
            .sampleCount = 1,
        }) orelse return error.TextureCreationFailed;
        resources_created += 1;
        const light_dir_view = wgpu.wgpuTextureCreateView(light_dir_texture, &.{
            .dimension = wgpu.TextureViewDimension_2DArray,
            .arrayLayerCount = 4,
        }) orelse return error.TextureViewCreationFailed;
        resources_created += 1;
        {
            const wildcard = [_]u8{ 255 };
            wgpu.wgpuQueueWriteTexture(
                queue,
                &.{
                    .texture = light_layer_placeholder,
                    .mipLevel = 0,
                    .origin = .{ .x = 0, .y = 0, .z = 0 },
                    .aspect = wgpu.TextureAspect_All,
                },
                &wildcard,
                wildcard.len,
                &.{ .bytesPerRow = 4, .rowsPerImage = 1 },
                &.{ .width = 1, .height = 1, .depthOrArrayLayers = 1 },
            );
        }

        const light_bind_group = wgpu.wgpuDeviceCreateBindGroup(device, &.{
            .label = wgpu.StringView.from("light.bind"),
            .layout = light_bgl,
            .entryCount = 4,
            .entries = &[_]wgpu.BindGroupEntry{
                .{ .binding = 0, .buffer = light_uniform_buf, .offset = 0, .size = LightUniformBytes },
                .{ .binding = 1, .textureView = light_shadow_view },
                .{ .binding = 2, .textureView = light_layer_placeholder_view },
                // `light.bgl` now has a fourth binding (the sprite normal
                // attachment). At boot there is no scene target yet, so the
                // 1x1 white texture stands in — the same fallback beginScene
                // uses when a target has no normal view.
                .{ .binding = 3, .textureView = white_view },
                // The sun masks. Zero-filled at boot, which reads as "nothing
                // shadowed" — the same answer as a scene with no sun.
                .{ .binding = 4, .textureView = light_dir_view },
            },
        }) orelse return error.BindGroupCreationFailed;
        resources_created += 1;

        // Additive (lights in M7): src alpha + one.
        blend = wgpu.BlendState{
            .color = .{ .operation = wgpu.BlendOperation_Add, .srcFactor = wgpu.BlendFactor_SrcAlpha, .dstFactor = wgpu.BlendFactor_One },
            .alpha = .{ .operation = wgpu.BlendOperation_Add, .srcFactor = wgpu.BlendFactor_One, .dstFactor = wgpu.BlendFactor_One },
        };
        // A SPRITE pipeline, so it needs the layer target too — the same second,
        // unblended output as the other two sprite pipelines. An additive sprite
        // (a glow, a flare) still occludes the layer below it, so replacing is
        // right: the light pass must light whatever the user SEES on top.
        const additive_target = [_]wgpu.ColorTargetState{
            .{ .format = format, .blend = @ptrCast(&blend) },
            .{ .format = wgpu.TextureFormat_R8Unorm },
        };
        const sprite_fragment_additive = wgpu.FragmentState{
            .module = sprite_shader,
            .entryPoint = wgpu.StringView.from("fs_main"),
            .targetCount = 2,
            .targets = &additive_target,
        };
        const sprite_pipeline_additive = wgpu.wgpuDeviceCreateRenderPipeline(device, &.{
            .label = wgpu.StringView.from("sprite.additive"),
            .layout = sprite_layout,
            .primitive_topology = wgpu.PrimitiveTopology_TriangleStrip,
            .vertex_module = sprite_shader,
            .vertex_entryPoint = wgpu.StringView.from("vs_main"),
            .vertex_bufferCount = 1,
            .vertex_buffers = @ptrCast(&sprite_vlayout),
            .fragment = &sprite_fragment_additive,
        }) orelse return error.PipelineCreationFailed;
        resources_created += 1;

        // ── M2 SMAA resources ───────────────────────────────────────────────
        const smaa_shader = try createShader(device, smaa_wgsl, "smaa.wgsl");
        resources_created += 1;

        // SMAA bind group layout: 0 = src texture, 1 = sampler, 2 = uniform,
        // 3 = weights texture. All three passes share ONE layout so the three
        // bind groups are created once with the offscreen target and NEVER
        // inside a frame (spec §3.6). Unused bindings are legal in WGSL.
        const smaa_bgl = try createBindGroupLayout(device, &[_]wgpu.BindGroupLayoutEntry{
            .{
                .binding = 0,
                .visibility = wgpu.ShaderStage_Fragment,
                .buffer_type = 0, // BindingNotUsed: this entry is a texture
                .texture_sampleType = wgpu.TextureSampleType_Float,
                .texture_viewDimension = wgpu.TextureViewDimension_2D,
            },
            .{
                .binding = 1,
                .visibility = wgpu.ShaderStage_Fragment,
                .sampler_type = wgpu.SamplerBindingType_Filtering,
            },
            .{
                .binding = 2,
                .visibility = wgpu.ShaderStage_Fragment,
                .buffer_type = wgpu.BufferBindingType_Uniform,
                // `EdgeUniforms` is 2 x vec2f = 24 bytes, NOT the 16 of a bare
                // vec4: Dawn validates the shader's struct against this.
                .buffer_minBindingSize = SmaaUniformBytes,
            },
            .{
                .binding = 3,
                .visibility = wgpu.ShaderStage_Fragment,
                .buffer_type = 0, // BindingNotUsed: this entry is a texture
                .texture_sampleType = wgpu.TextureSampleType_Float,
                .texture_viewDimension = wgpu.TextureViewDimension_2D,
            },
        }, "smaa.bgl");
        resources_created += 1;

        // ── M7: the post pass ─────────────────────────────────────────────────
        //
        // ONE bind group layout for all four pipelines, matching post.wgsl's
        // single `@group(0)` block. The alternative — a layout per pipeline — is
        // four layouts and four chances to bind a view that is also a render
        // attachment, which is the mistake that actually breaks.
        const post_bgl = try createBindGroupLayout(device, &[_]wgpu.BindGroupLayoutEntry{
            .{
                .binding = 0,
                .visibility = wgpu.ShaderStage_Fragment,
                .buffer_type = wgpu.BufferBindingType_Uniform,
                .buffer_minBindingSize = PostUniformBytes,
            },
            .{
                .binding = 1,
                .visibility = wgpu.ShaderStage_Fragment,
                .buffer_type = 0,
                .texture_sampleType = wgpu.TextureSampleType_Float,
                .texture_viewDimension = wgpu.TextureViewDimension_2D,
            },
            .{
                .binding = 2,
                .visibility = wgpu.ShaderStage_Fragment,
                .sampler_type = wgpu.SamplerBindingType_Filtering,
            },
            .{
                .binding = 3,
                .visibility = wgpu.ShaderStage_Fragment,
                .buffer_type = 0,
                .texture_sampleType = wgpu.TextureSampleType_Float,
                .texture_viewDimension = wgpu.TextureViewDimension_2D,
            },
        }, "post.bgl");
        resources_created += 1;

        const post_layout = try createPipelineLayout(device, &[_]wgpu.WGPUBindGroupLayout{post_bgl}, "post.layout");
        resources_created += 1;

        const post_uniform_buf = wgpu.wgpuDeviceCreateBuffer(device, &.{
            .label = wgpu.StringView.from("post.uniforms"),
            .usage = wgpu.BufferUsage_Uniform | wgpu.BufferUsage_CopyDst,
            .size = PostUniformBytes,
        }) orelse return error.BufferCreationFailed;
        resources_created += 1;

        const post_shader = try createShader(device, post_wgsl, "post.wgsl");
        resources_created += 1;

        // Five pipelines off ONE module: bright, blur H, blur V, composite, and
        // the copy used when post is off. No vertex buffers at all — the
        // fullscreen triangle comes from the vertex index, so `vertex_bufferCount`
        // is zero and there is nothing to bind.
        var post_pipelines: [5]wgpu.WGPURenderPipeline = undefined;
        // `[:0]const u8`, not `[]const u8`: `StringView.from` takes a sentinel-
        // terminated string because the C API needs the length AND the pointer,
        // and a slice without one cannot be converted. Naming the type
        // explicitly is the difference between "it compiled in Debug" and "it
        // compiled", since a literal array infers the sentinel for you and a
        // slice of one does not.
        const post_entries = [_][:0]const u8{
            "fs_bright",
            "fs_blur_h",
            "fs_blur_v",
            "fs_composite",
            "fs_copy",
        };
        const post_labels = [_][:0]const u8{
            "post.bright",
            "post.blur.h",
            "post.blur.v",
            "post.composite",
            "post.copy",
        };
        for (post_entries, 0..) |entry, i| {
            post_pipelines[i] = wgpu.wgpuDeviceCreateRenderPipeline(device, &.{
                .label = wgpu.StringView.from(post_labels[i]),
                .layout = post_layout,
                .primitive_topology = wgpu.PrimitiveTopology_TriangleList,
                .vertex_module = post_shader,
                .vertex_entryPoint = wgpu.StringView.from("vs_fullscreen"),
                .vertex_bufferCount = 0,
                // Named explicitly rather than defaulted: this struct has no
                // field defaults, so "no vertex buffers" is a value someone has
                // to say. Leaving it out is a compile error, which is better
                // than a pipeline that silently reads a stale buffer list.
                .vertex_buffers = null,
                .fragment = &wgpu.FragmentState{
                    .module = post_shader,
                    .entryPoint = wgpu.StringView.from(entry),
                    .targetCount = 1,
                    .targets = &[_]wgpu.ColorTargetState{.{ .format = format }},
                },
            }) orelse return error.PipelineCreationFailed;
            resources_created += 1;
        }

        const smaa_layout = try createPipelineLayout(device, &[_]wgpu.WGPUBindGroupLayout{smaa_bgl}, "smaa.layout");
        resources_created += 1;

        const smaa_uniform_buf = wgpu.wgpuDeviceCreateBuffer(device, &.{
            .label = wgpu.StringView.from("smaa.uniforms"),
            .usage = wgpu.BufferUsage_Uniform | wgpu.BufferUsage_CopyDst,
            .size = SmaaUniformBytes,
        }) orelse return error.BufferCreationFailed;
        resources_created += 1;
        const smaa_blend_uniform_buf = wgpu.wgpuDeviceCreateBuffer(device, &.{
            .label = wgpu.StringView.from("smaa.blend.uniforms"),
            .usage = wgpu.BufferUsage_Uniform | wgpu.BufferUsage_CopyDst,
            .size = SmaaUniformBytes,
        }) orelse return error.BufferCreationFailed;
        resources_created += 1;

        // SMAA passes run on the surface format (they blend into it or the
        // scratch targets share it). The edge/weight targets use the same
        // format so a single pipeline works for all three passes.
        const smaa_targets = [_]wgpu.ColorTargetState{.{ .format = format }};
        const smaa_pipeline_edge = try createRenderPipeline(device, smaa_layout, smaa_shader, "smaa.edge", "fs_edge", &smaa_targets);
        resources_created += 1;
        const smaa_pipeline_weights = try createRenderPipeline(device, smaa_layout, smaa_shader, "smaa.weights", "fs_weights", &smaa_targets);
        resources_created += 1;
        const smaa_pipeline_blend = try createRenderPipeline(device, smaa_layout, smaa_shader, "smaa.blend", "fs_blend", &smaa_targets);
        resources_created += 1;
        // Offscreen → swapchain composition when SMAA is off, and the editor's
        // viewport blit in M5. Same layout and the same bind group as the
        // blend pass (src at binding 0), so no extra GPU object at frame time.
        const smaa_pipeline_copy = try createRenderPipeline(device, smaa_layout, smaa_shader, "smaa.copy", "fs_copy", &smaa_targets);
        resources_created += 1;

        // ── The new lighting model ──────────────────────────────────────────
        // One module, one layout, three pipelines. The two blurs differ only in
        // their render-target format (R8 for AO, RGBA16F for light bleed), and
        // the resolve writes the swapchain format so the post chain can read it
        // without a conversion pass.
        const lit_shader = try createShader(device, lit_wgsl, "lit.wgsl");
        resources_created += 1;
        const lit_bgl = try createBindGroupLayout(device, &[_]wgpu.BindGroupLayoutEntry{
            .{
                .binding = 0,
                .visibility = wgpu.ShaderStage_Fragment,
                .buffer_type = wgpu.BufferBindingType_Uniform,
                .buffer_minBindingSize = LitUniformBytes,
            },
            .{
                .binding = 1,
                .visibility = wgpu.ShaderStage_Fragment,
                .buffer_type = 0,
                .texture_sampleType = wgpu.TextureSampleType_Float,
                .texture_viewDimension = wgpu.TextureViewDimension_2D,
            },
            .{
                .binding = 2,
                .visibility = wgpu.ShaderStage_Fragment,
                .buffer_type = 0,
                .sampler_type = wgpu.SamplerBindingType_Filtering,
            },
            .{
                .binding = 3,
                .visibility = wgpu.ShaderStage_Fragment,
                .buffer_type = 0,
                .texture_sampleType = wgpu.TextureSampleType_Float,
                .texture_viewDimension = wgpu.TextureViewDimension_2D,
            },
            .{
                .binding = 4,
                .visibility = wgpu.ShaderStage_Fragment,
                .buffer_type = 0,
                .texture_sampleType = wgpu.TextureSampleType_Float,
                .texture_viewDimension = wgpu.TextureViewDimension_2D,
            },
            .{
                .binding = 5,
                .visibility = wgpu.ShaderStage_Fragment,
                .buffer_type = 0,
                .texture_sampleType = wgpu.TextureSampleType_Float,
                .texture_viewDimension = wgpu.TextureViewDimension_2D,
            },
        }, "lit.bgl");
        resources_created += 1;
        const lit_layout = try createPipelineLayout(device, &[_]wgpu.WGPUBindGroupLayout{lit_bgl}, "lit.layout");
        resources_created += 1;
        const ao_target = [_]wgpu.ColorTargetState{.{ .format = wgpu.TextureFormat_R8Unorm }};
        const bleed_target = [_]wgpu.ColorTargetState{.{ .format = wgpu.TextureFormat_RGBA16Float }};
        const lit_target = [_]wgpu.ColorTargetState{.{ .format = format }};
        const lit_pipeline_ao = try createRenderPipeline(device, lit_layout, lit_shader, "lit.ao", "fs_blur_h", &ao_target);
        resources_created += 1;
        const lit_pipeline_bleed_h = try createRenderPipeline(device, lit_layout, lit_shader, "lit.bleed.h", "fs_blur_h", &bleed_target);
        resources_created += 1;
        const lit_pipeline_bleed_v = try createRenderPipeline(device, lit_layout, lit_shader, "lit.bleed.v", "fs_blur_v", &bleed_target);
        resources_created += 1;
        const lit_pipeline_resolve = try createRenderPipeline(device, lit_layout, lit_shader, "lit.resolve", "fs_resolve", &lit_target);
        resources_created += 1;
        const lit_uniform_buf = wgpu.wgpuDeviceCreateBuffer(device, &.{
            .label = wgpu.StringView.from("lit.params"),
            .usage = wgpu.BufferUsage_Uniform | wgpu.BufferUsage_CopyDst,
            .size = LitUniformBytes,
        }) orelse return error.BufferCreationFailed;
        resources_created += 1;

        // ── Assemble ────────────────────────────────────────────────────────
        const self = try allocator.create(Backend);
        var slots = @as([SLOTS]Slot, @splat(.{}));
        var query_set_made: ?wgpu.WGPUQuerySet = null;
        if (timestamps) blk: {
            const query_set = wgpu.wgpuDeviceCreateQuerySet(device, &.{
                .type = wgpu.QueryType_Timestamp,
                .count = GPU_TIMESTAMP_SLOTS,
            }) orelse {
                log.warn("timestamp-query enabled but wgpuDeviceCreateQuerySet returned null: GPU times will be missing", .{});
                break :blk;
            };
            var i: usize = 0;
            while (i < SLOTS) : (i += 1) {
                slots[i].resolve_buf = wgpu.wgpuDeviceCreateBuffer(device, &.{
                    .usage = wgpu.BufferUsage_QueryResolve | wgpu.BufferUsage_CopySrc,
                    .size = TimestampBytes,
                }) orelse return error.BufferCreationFailed;
                slots[i].readback_buf = wgpu.wgpuDeviceCreateBuffer(device, &.{
                    .usage = wgpu.BufferUsage_MapRead | wgpu.BufferUsage_CopyDst,
                    .size = TimestampBytes,
                }) orelse return error.BufferCreationFailed;
                resources_created += 2;
            }
            query_set_made = query_set;
        }
        // The particle draw pipeline: NO vertex buffer (the particle IS the
        // instance, read by its index in the vertex shader) and one colour
        // attachment (the particles do not write the light-layer target: they
        // are lit by whatever layer is under them).
        const particle_target = [_]wgpu.ColorTargetState{
            .{ .format = format, .blend = @ptrCast(&blend) },
        };
        const particle_fragment = wgpu.FragmentState{
            .module = particle_draw_shader,
            .entryPoint = wgpu.StringView.from("fs_main"),
            .targetCount = 1,
            .targets = &particle_target,
        };
        const particle_draw_pipeline = wgpu.wgpuDeviceCreateRenderPipeline(device, &.{
            .label = wgpu.StringView.from("particles.draw"),
            .layout = particle_draw_layout,
            .primitive_topology = wgpu.PrimitiveTopology_TriangleStrip,
            .vertex_module = particle_draw_shader,
            .vertex_entryPoint = wgpu.StringView.from("vs_main"),
            .vertex_bufferCount = 0,
            .vertex_buffers = null,
            .fragment = &particle_fragment,
        }) orelse return error.PipelineCreationFailed;
        resources_created += 1;

        // NOTE: nothing here may write to `self` before `self.* = .{...}`
        // below: the struct literal would overwrite it.
        self.* = .{
            .allocator = allocator,
            .instance = instance,
            .adapter = adapter,
            .device = device,
            .queue = queue,
            .surface = surface,
            .format = format,
            .quad_shader = quad_shader,
            .quad_bgl = quad_bgl,
            .quad_layout = quad_layout,
            .quad_pipeline = quad_pipeline,
            .quad_bind_group = quad_bind_group,
            .quad_uniform_buf = uniform_buf,
            .quad_vertex_buf = vertex_buf,
            .quad_index_buf = index_buf,
            .sprite_shader = sprite_shader,
            .particle_buf = particle_buf,
            .particle_state_buf = particle_state_buf,
            .particle_params_buf = particle_params_buf,
            .particle_sim_uniform_buf = particle_sim_uniform_buf,
            .particle_sim_bgl = particle_sim_bgl,
            .particle_sim_layout = particle_sim_layout,
            .particle_sim_pipeline = particle_sim_pipeline,
            .particle_spawn_pipeline = particle_spawn_pipeline,
            .particle_sim_bind_group = particle_sim_bind_group,
            .particle_draw_bgl = particle_draw_bgl,
            .particle_draw_layout = particle_draw_layout,
            .particle_draw_pipeline = particle_draw_pipeline,
            .particle_draw_bind_group = particle_draw_bind_group,
            .sprite_bgl = sprite_bgl,
            .sprite_layout = sprite_layout,
            .sprite_pipeline_textured = sprite_pipeline_textured,
            .light_pipeline_add = light_pipeline_add,
            .light_pipeline_sub = light_pipeline_sub,
            .light_pipeline_mix = light_pipeline_mix,
            .light_instance_buf = light_instance_buf,
            .light_uniform_buf = light_uniform_buf,
            .light_bgl = light_bgl,
            .light_shadow_texture = light_shadow_texture,
            .light_shadow_view = light_shadow_view,
            .light_dir_texture = light_dir_texture,
            .light_dir_view = light_dir_view,
            .light_bind_group = light_bind_group,
            .light_instance_capacity = options.max_lights,
            .sprite_pipeline_solid = sprite_pipeline_solid,
            .sprite_pipeline_additive = sprite_pipeline_additive,
            .sprite_uniform_buf = sprite_uniform_buf,
            .sprite_instance_buf = sprite_instance_buf,
            .sprite_instance_capacity = options.max_sprites,
            .sort_scratch = sort_scratch,
            .material_bgl = material_bgl,
            .material_layout = material_layout,
            .material_uniforms = material_uniforms_arr,
            .material_bind_groups = material_bind_groups_arr,
            .surface_format = format,
            .sprite_attrs = sprite_instance_attrs,
            .sort_scratch2 = sort_scratch2,
            .sort_mats = sort_mats,
            .sort_mats2 = sort_mats2,
            .sampler = sampler,
            .white_tex = white_tex,
            .white_view = white_view,
            .white_normal_tex = white_normal_tex,
            .white_normal_view = white_normal_view,
            .white_bind_group = white_bind_group,
            .ui_shader = ui_shader,
            .ui_bgl = ui_bgl,
            .ui_layout = ui_layout,
            .ui_pipeline = ui_pipeline,
            .ui_bind_group = ui_bind_group,
            .ui_uniform = ui_uniform,
            .ui_vertex_buf = ui_vertex_buf,
            .ui_vertex_capacity = ui_vertex_capacity,
            .atlases = .empty,
            .atlas_allocator = allocator,
            .atlas_managers = .empty,
            .atlas_managers_allocator = allocator,
            .smaa_shader = smaa_shader,
            .smaa_bgl = smaa_bgl,
            .post_bgl = post_bgl,
            .post_pipeline_bright = post_pipelines[0],
            .post_pipeline_blur_h = post_pipelines[1],
            .post_pipeline_blur_v = post_pipelines[2],
            .post_pipeline_composite = post_pipelines[3],
            .post_pipeline_copy = post_pipelines[4],
            .post_uniform_buf = post_uniform_buf,
            .lit_shader = lit_shader,
            .lit_layout = lit_layout,
            .lit_bgl = lit_bgl,
            .lit_pipeline_ao = lit_pipeline_ao,
            .lit_pipeline_blur_h = lit_pipeline_bleed_h,
            .lit_pipeline_blur_v = lit_pipeline_bleed_v,
            .lit_pipeline_resolve = lit_pipeline_resolve,
            .lit_uniform_buf = lit_uniform_buf,
            .smaa_layout = smaa_layout,
            .smaa_pipeline_edge = smaa_pipeline_edge,
            .smaa_pipeline_weights = smaa_pipeline_weights,
            .smaa_pipeline_blend = smaa_pipeline_blend,
            .smaa_pipeline_copy = smaa_pipeline_copy,
            .smaa_uniform_buf = smaa_uniform_buf,
            .smaa_blend_uniform_buf = smaa_blend_uniform_buf,
            .width = width,
            .height = height,
            .smaa_quality = options.smaa_quality,
            .smaa_enabled = options.smaa,
            .present_mode = present_mode,
            .have_immediate = have_immediate,
            .have_mailbox = have_mailbox,
            .timestamps = timestamps and query_set_made != null,
            .query_set = query_set_made,
            .slots = slots,
            .stats_data = .{
                .resources_created_total = resources_created,
                .present_mode = present_mode,
                .timestamp_queries = timestamps and query_set_made != null,
            },
        };

        // The compute pipeline, and the buffer its results are copied into.
        //
        // HERE and not with the other pipelines, because this is the first thing
        // in `create` that needs `self`, and the note above the struct literal
        // says nothing may write to it before that assignment. Built at boot
        // rather than lazily on the first frame so a shader the driver dislikes
        // is an error with a stack trace, not a frame that quietly renders
        // without bounce.
        self.configureSurface();
        if (!timestamps) {
            log.warn("timestamp queries unavailable: GPU time will not be measured (spec §4)", .{});
        } else if (query_set_made == null) {
            log.warn("timestamp-query enabled but the query set could not be created", .{});
        }
        return self;
    }

    fn createShader(device: wgpu.WGPUDevice, source: []const u8, label: [:0]const u8) !wgpu.WGPUShaderModule {
        var wgsl_src = wgpu.ShaderSourceWGSL{
            .chain = .{ .sType = wgpu.SType_ShaderSourceWGSL },
            .code = wgpu.StringView.slice(source),
        };
        var shader_desc = wgpu.ShaderModuleDescriptor{
            .nextInChain = @ptrCast(&wgsl_src),
            .label = wgpu.StringView.from(label),
        };
        return wgpu.wgpuDeviceCreateShaderModule(device, &shader_desc) orelse error.ShaderCompilationFailed;
    }

    fn createBindGroupLayout(
        device: wgpu.WGPUDevice,
        entries: []const wgpu.BindGroupLayoutEntry,
        label: [:0]const u8,
    ) !wgpu.WGPUBindGroupLayout {
        return wgpu.wgpuDeviceCreateBindGroupLayout(device, &.{
            .label = wgpu.StringView.from(label),
            .entryCount = entries.len,
            .entries = @ptrCast(entries.ptr),
        }) orelse error.BindGroupLayoutFailed;
    }

    fn createPipelineLayout(
        device: wgpu.WGPUDevice,
        layouts: []const wgpu.WGPUBindGroupLayout,
        label: [:0]const u8,
    ) !wgpu.WGPUPipelineLayout {
        return wgpu.wgpuDeviceCreatePipelineLayout(device, &.{
            .label = wgpu.StringView.from(label),
            .bindGroupLayoutCount = layouts.len,
            .bindGroupLayouts = @ptrCast(layouts.ptr),
        }) orelse error.PipelineLayoutFailed;
    }

    fn createBindGroup(
        device: wgpu.WGPUDevice,
        layout: wgpu.WGPUBindGroupLayout,
        entries: []const wgpu.BindGroupEntry,
        label: [:0]const u8,
    ) !wgpu.WGPUBindGroup {
        return wgpu.wgpuDeviceCreateBindGroup(device, &.{
            .label = wgpu.StringView.from(label),
            .layout = layout,
            .entryCount = entries.len,
            .entries = @ptrCast(entries.ptr),
        }) orelse error.BindGroupGroupFailed;
    }

    fn createRenderPipeline(
        device: wgpu.WGPUDevice,
        layout: wgpu.WGPUPipelineLayout,
        module: wgpu.WGPUShaderModule,
        label: [:0]const u8,
        entry_point: [:0]const u8,
        targets: []const wgpu.ColorTargetState,
    ) !wgpu.WGPURenderPipeline {
        // SMAA passes use the fullscreen triangle: NO vertex buffer.
        const fragment = wgpu.FragmentState{
            .module = module,
            .entryPoint = wgpu.StringView.from(entry_point),
            .targetCount = 1,
            .targets = @ptrCast(targets.ptr),
        };
        return wgpu.wgpuDeviceCreateRenderPipeline(device, &.{
            .label = wgpu.StringView.from(label),
            .layout = layout,
            .vertex_module = module,
            .vertex_entryPoint = wgpu.StringView.from("vs_fullscreen"),
            .vertex_bufferCount = 0,
            .vertex_buffers = null,
            .fragment = &fragment,
        }) orelse error.PipelineCreationFailed;
    }

    fn configureSurface(self: *Backend) void {
        wgpu.wgpuSurfaceConfigure(self.surface, &.{
            .device = self.device,
            .format = self.format,
            .usage = wgpu.TextureUsage_RenderAttachment | wgpu.TextureUsage_CopySrc,
            .width = self.width,
            .height = self.height,
            .presentMode = self.present_mode,
        });
    }

    /// Acquires the surface texture, reconfiguring once on outdated/lost.
    fn acquireTexture(self: *Backend) ?wgpu.WGPUTexture {
        var surf_tex = wgpu.SurfaceTexture{};
        wgpu.wgpuSurfaceGetCurrentTexture(self.surface, &surf_tex);
        const status = surf_tex.status;
        if (status == wgpu.SurfaceGetCurrentTextureStatus_Outdated or
            status == wgpu.SurfaceGetCurrentTextureStatus_Lost)
        {
            self.configureSurface();
            wgpu.wgpuSurfaceGetCurrentTexture(self.surface, &surf_tex);
        }
        const ok_status = surf_tex.status == wgpu.SurfaceGetCurrentTextureStatus_SuccessOptimal or
            surf_tex.status == wgpu.SurfaceGetCurrentTextureStatus_SuccessSuboptimal;
        if (!ok_status or surf_tex.texture == null) return null;
        return surf_tex.texture;
    }

    // ── GPU timestamps: resolve, copy and non-blocking readback ─────────────

    /// Advances every readback slot: map (non-blocking), poll, read. Polling
    /// only the "expected" slot was the bug that kept every map pending
    /// forever: each slot must be advanced every frame, not once.
    fn pumpTimestamps(self: *Backend) void {
        if (!self.timestamps) return;
        for (&self.slots) |*slot| {
            if (!slot.used) continue;
            // Give the GPU at least 2 frames to have flushed the copy.
            if (self.frames < slot.frame_index + 2) continue;
            switch (slot.state) {
                .idle => {
                    slot.future = wgpu.wgpuBufferMapAsync(
                        slot.readback_buf,
                        wgpu.MapMode_Read,
                        0,
                        TimestampBytes,
                        .{
                            .mode = wgpu.CallbackMode_WaitAnyOnly,
                            .callback = mapCallback,
                        },
                    );
                    slot.state = .mapping;
                    self.stats_data.timestamp_maps = self.stats_data.timestamp_maps + 1;
                },
                .mapping => {
                    var wait = [_]wgpu.FutureWaitInfo{.{ .future = slot.future }};
                    if (wgpu.wgpuInstanceWaitAny(self.instance, 1, &wait, 0) == wgpu.WaitStatus_Success) {
                        slot.state = .ready;
                    }
                },
                .ready => {
                    // Read map -> ConstMappedRange: GetMappedRange is the
                    // writable variant and returns null here.
                    const range = wgpu.wgpuBufferGetConstMappedRange(slot.readback_buf, 0, TimestampBytes);
                    self.stats_data.timestamp_ranges = self.stats_data.timestamp_ranges + 1;
                    if (range == null) {
                        // Never leave a buffer mapped: re-mapping it next frame
                        // is a validation error.
                        wgpu.wgpuBufferUnmap(slot.readback_buf);
                        self.stats_data.timestamp_bad = self.stats_data.timestamp_bad + 1;
                        slot.state = .idle;
                        continue;
                    }
                    const samples: [*]const u64 = @ptrCast(@alignCast(range.?));
                    const begin = samples[0];
                    const end = samples[1];
                    if (end > begin) {
                        const ns: u64 = @intFromFloat(@as(f64, @floatFromInt(end - begin)) * GPU_TIMESTAMP_PERIOD_NS);
                        self.gpu_ns_last = ns;
                        self.gpu_pass_count = 1;
                        self.stats_data.timestamp_reads = self.stats_data.timestamp_reads + 1;
                    } else {
                        self.stats_data.timestamp_bad = self.stats_data.timestamp_bad + 1;
                    }
                    wgpu.wgpuBufferUnmap(slot.readback_buf);
                    slot.state = .idle;
                },
            }
        }
        self.stats_data.gpu_ns = self.gpu_ns_last;
        self.stats_data.gpu_passes = self.gpu_pass_count;
    }

    /// Submits the resolve+copy of the PREVIOUS frame's timestamps. Called
    /// after the main command buffer of the frame, so the query results are
    /// already written by the time this runs.
    fn submitTimestampResolve(self: *Backend) void {
        if (!self.timestamps) return;
        const qs = self.query_set orelse return;
        const idx = self.frames % SLOTS;
        const slot = &self.slots[idx];
        if (slot.state != .idle) return; // not drained yet: skip, lose one sample

        const encoder = wgpu.wgpuDeviceCreateCommandEncoder(self.device, null) orelse return;
        defer wgpu.wgpuCommandEncoderRelease(encoder);
        slot.used = true;
        slot.frame_index = self.frames;
        wgpu.wgpuCommandEncoderResolveQuerySet(encoder, qs, 0, GPU_TIMESTAMP_SLOTS, slot.resolve_buf, 0);
        wgpu.wgpuCommandEncoderCopyBufferToBuffer(
            encoder,
            slot.resolve_buf,
            0,
            slot.readback_buf,
            0,
            TimestampBytes,
        );
        const cmd = wgpu.wgpuCommandEncoderFinish(encoder, null) orelse return;
        defer wgpu.wgpuCommandBufferRelease(cmd);
        wgpu.wgpuQueueSubmit(self.queue, 1, @ptrCast(&cmd));
        slot.frame_index = self.frames;
    }

    fn beginFrame(ptr: *anyopaque) void {
        const self: *Backend = @ptrCast(@alignCast(ptr));
        self.pumpTimestamps();
        self.stats_data.draw_calls = 0;
        self.stats_data.render_passes = 0;
        self.stats_data.overlay_passes = 0;
        self.stats_data.pipeline_changes = 0;
        self.stats_data.bind_group_changes = 0;
        self.stats_data.vertex_count = 0;
        self.stats_data.upload_bytes = 0;
        self.stats_data.gpu_ns = self.gpu_ns_last;
        self.stats_data.gpu_passes = self.gpu_pass_count;
        self.stats_data.resources_created_frame = 0;
        self.scene_active = false;
        self.ts_cursor = 0;
    }

    /// Acquires the surface texture and keeps it until the present. This is
    /// where Fifo present mode blocks waiting for the display.
    fn acquireSurface(ptr: *anyopaque) void {
        const self: *Backend = @ptrCast(@alignCast(ptr));
        // Release the PREVIOUS frame's texture only now: Dawn's swapchain
        // does not keep a reference, and releasing it inside the same frame
        // lets a pending submit use a destroyed texture.
        if (self.surface_texture) |prev| wgpu.wgpuTextureRelease(prev);
        self.surface_acquires += 1;
        self.surface_texture = self.acquireTexture();
    }

    fn drawQuad(ptr: *anyopaque, mvp: *const [16]f32) void {
        const self: *Backend = @ptrCast(@alignCast(ptr));
        self.quads_drawn += 1;
        self.stats_data.draw_calls += 1;

        // MVP upload (fixed 64 bytes, boot-sized buffer; spec §3.6).
        wgpu.wgpuQueueWriteBuffer(self.queue, self.quad_uniform_buf, 0, mvp, 64);
        self.stats_data.upload_bytes += 64;

        // The frame must own exactly ONE acquire. Calling GetCurrentTexture
        // twice in a frame invalidates the first texture.
        const texture = self.surface_texture orelse return;
        const view = wgpu.wgpuTextureCreateView(texture, null) orelse return;
        defer wgpu.wgpuTextureViewRelease(view);

        // Encode: clear + draw the quad. No allocations: everything is
        // created and released inside this function (spec §3.1).
        const encoder = wgpu.wgpuDeviceCreateCommandEncoder(self.device, null) orelse return;
        defer wgpu.wgpuCommandEncoderRelease(encoder);
        const color_attachment = wgpu.RenderPassColorAttachment{
            .view = view,
            .loadOp = wgpu.LoadOp_Clear,
            .storeOp = wgpu.StoreOp_Store,
            .clearValue = .{ .r = 0.06, .g = 0.07, .b = 0.10, .a = 1.0 },
        };
        var timestamp_writes = self.timestampWrites();
        var pass_desc = wgpu.RenderPassDescriptor{
            .colorAttachmentCount = 1,
            .colorAttachments = @ptrCast(&color_attachment),
        };
        if (timestamp_writes) |*tw| pass_desc.timestampWrites = tw;
        const pass = wgpu.wgpuCommandEncoderBeginRenderPass(encoder, &pass_desc) orelse return;
        defer wgpu.wgpuRenderPassEncoderRelease(pass);
        self.stats_data.render_passes += 1;
        wgpu.wgpuRenderPassEncoderSetPipeline(pass, self.quad_pipeline);
        self.stats_data.pipeline_changes += 1;
        wgpu.wgpuRenderPassEncoderSetBindGroup(pass, 0, self.quad_bind_group, 0, null);
        self.stats_data.bind_group_changes += 1;
        wgpu.wgpuRenderPassEncoderSetVertexBuffer(pass, 0, self.quad_vertex_buf, 0, @sizeOf(@TypeOf(render.quad_vertices)));
        wgpu.wgpuRenderPassEncoderSetIndexBuffer(pass, self.quad_index_buf, wgpu.IndexFormat_Uint16, 0, @sizeOf(@TypeOf(render.quad_indices)));
        wgpu.wgpuRenderPassEncoderDrawIndexed(pass, 6, 1, 0, 0, 0);
        wgpu.wgpuRenderPassEncoderEnd(pass);

        const cmd = wgpu.wgpuCommandEncoderFinish(encoder, null) orelse return;
        defer wgpu.wgpuCommandBufferRelease(cmd);
        wgpu.wgpuQueueSubmit(self.queue, 1, @ptrCast(&cmd));
        self.acquired = true;
        self.submitTimestampResolve();
    }

    /// Builds a PassTimestampWrites for the NEXT instrumented pass, advancing
    /// the query-set cursor by 2. Returns null when timestamps are off or the
    /// cursor would overflow the query set.
    fn timestampWrites(self: *Backend) ?wgpu.PassTimestampWrites {
        if (!self.timestamps) return null;
        const qs = self.query_set orelse return null;
        if (self.ts_cursor + 2 > GPU_TIMESTAMP_SLOTS) return null;
        self.ts_cursor += 2;
        return .{
            .nextInChain = null,
            .querySet = qs,
            .beginningOfPassWriteIndex = self.ts_cursor - 2,
            .endOfPassWriteIndex = self.ts_cursor - 1,
        };
    }

    fn present(ptr: *anyopaque) void {
        const self: *Backend = @ptrCast(@alignCast(ptr));
        if (self.acquired) {
            _ = wgpu.wgpuSurfacePresent(self.surface);
            self.acquired = false;
        }
        self.frames += 1;
    }

    fn resize(ptr: *anyopaque, width: u32, height: u32) void {
        const self: *Backend = @ptrCast(@alignCast(ptr));
        const w = @max(1, width);
        const h = @max(1, height);
        if (w == self.width and h == self.height) return;
        self.width = w;
        self.height = h;
        self.configureSurface();
        // The UI pass maps RmlUi TARGET PIXELS to clip space with this uniform.
        // Leaving it at the boot size scales the entire editor chrome after a
        // window resize — the panels drift inward and the docks stop lining
        // up with the scene rectangle. Resize is outside the frame, so the
        // one 16-byte write belongs here.
        wgpu.wgpuQueueWriteBuffer(self.queue, self.ui_uniform, 0, &[_]f32{
            @floatFromInt(w), @floatFromInt(h), 0, 0,
        }, 16);
        // The offscreen target does not survive a resize. It is NOT recreated
        // here: `createOffscreenTarget` is the single owner and it replaces
        // the previous target. Doing both (as an earlier version did) meant
        // two destroys and a use-after-free on the GPU objects.
        self.offscreen_stale = self.offscreen != null;
    }

    fn stats(ptr: *anyopaque) *const render.FrameStats {
        const self: *Backend = @ptrCast(@alignCast(ptr));
        return &self.stats_data;
    }

    // ── M2: offscreen target ───────────────────────────────────────────────

    /// Null-guarded releases. See `destroyOffscreen` for why they exist; these are
/// helpers rather than eight `if (x != null)` lines so the guard cannot be
/// forgotten on the resource that arrives next.
fn releaseBind(h: *?wgpu.WGPUBindGroup) void {
    if (h.*) |v| {
        wgpu.wgpuBindGroupRelease(v);
        h.* = null;
    }
}

fn releaseView(v: *?wgpu.WGPUTextureView) void {
    if (v.*) |value| {
        wgpu.wgpuTextureViewRelease(value);
        v.* = null;
    }
}

fn releaseTexture(t: *?wgpu.WGPUTexture) void {
    if (t.*) |value| {
        wgpu.wgpuTextureRelease(value);
        t.* = null;
    }
}

fn destroyOffscreen(self: *Backend, o: *Offscreen) void {
        // EVERY release is null-guarded, and that is the fix for a crash that
        // only a real GPU produces.
        //
        // `createOffscreenTarget` bails out of a dozen creation steps with an
        // early `return`, and this function runs on whatever was built. Any step
        // that had not been reached left its handle UNINITIALISED -- `undefined`
        // is a promise about how the field is USED, not about what is in it -- and
        // releasing that is a refcount decrement on garbage, which Dawn aborts on
        // with "General protection exception" and no line number pointing at the
        // real mistake.
        //
        // Null is a valid "never created" for every one of these, because every
        // one of them is assigned from a `orelse return`, so null can only mean
        // the step did not run. Guarding costs nothing on the path that built
        // everything and turns a fatal abort into a clean partial teardown.
        releaseBind(&o.smaa_edge_bind);
        releaseBind(&o.smaa_weights_bind);
        releaseBind(&o.smaa_blend_bind);
        releaseBind(&o.post_bright_bind);
        releaseBind(&o.post_blur_h_bind);
        releaseBind(&o.post_blur_v_bind);
        releaseBind(&o.post_composite_bind);
        releaseBind(&o.lit_ao_bind);
        releaseBind(&o.lit_bleed_h_bind);
        releaseBind(&o.lit_bleed_v_bind);
        releaseBind(&o.lit_resolve_bind);
        if (o.smaa_post_edge_bind) |b| wgpu.wgpuBindGroupRelease(b);
        if (o.smaa_post_blend_bind) |b| wgpu.wgpuBindGroupRelease(b);
        releaseView(&o.color_view);
        releaseTexture(&o.color);
        releaseView(&o.layer_view);
        releaseTexture(&o.layer);
        releaseView(&o.depth_view);
        releaseTexture(&o.depth);
        releaseView(&o.edge_view);
        releaseTexture(&o.edge);
        releaseView(&o.weights_view);
        releaseTexture(&o.weights);
        releaseView(&o.post_view);
        releaseTexture(&o.post);
        releaseView(&o.bloom_a_view);
        releaseTexture(&o.bloom_a);
        releaseView(&o.bloom_b_view);
        releaseTexture(&o.bloom_b);
        releaseView(&o.normal_view);
        releaseTexture(&o.normal);
        releaseView(&o.light_view);
        releaseTexture(&o.light);
        releaseView(&o.ao_view);
        releaseTexture(&o.ao);
        releaseView(&o.bleed_a_view);
        releaseTexture(&o.bleed_a);
        releaseView(&o.bleed_b_view);
        releaseTexture(&o.bleed_b);
        releaseView(&o.lit_view);
        releaseTexture(&o.lit);
        self.allocator.destroy(o);
    }

    fn createOffscreenTarget(ptr: *anyopaque, width: u32, height: u32) render.OffscreenTarget {
        const self: *Backend = @ptrCast(@alignCast(ptr));
        const w = @max(1, width);
        const h = @max(1, height);
        const no_target = render.OffscreenTarget{ .width = w, .height = h };

        // Single owner: creating a target replaces the previous one. Without
        // this, a resize leaked the whole color+depth+2 scratch set.
        if (self.offscreen) |old| {
            self.destroyOffscreen(old);
            self.offscreen = null;
        }

        const o = self.allocator.create(Offscreen) catch {
            log.err("offscreen target allocation failed ({}x{})", .{ w, h });
            return no_target;
        };
        // Zeroed BEFORE anything is assigned, so every handle starts as a
        // defined "never created" rather than as whatever the allocator handed
        // back. `undefined` on the struct's fields is a statement about how they
        // are used, not a guarantee about what they contain, and this struct has
        // a dozen early returns between here and the last assignment.
        o.* = std.mem.zeroes(Offscreen);
        o.width = w;
        o.height = h;

        // Color: render target + sampled by SMAA.
        o.color = wgpu.wgpuDeviceCreateTexture(self.device, &.{
            .label = wgpu.StringView.from("offscreen.color"),
            .usage = wgpu.TextureUsage_RenderAttachment | wgpu.TextureUsage_TextureBinding,
            .dimension = wgpu.TextureDimension_2D,
            .size = .{ .width = w, .height = h },
            .format = self.format,
        }) orelse {
            log.err("offscreen color texture creation failed ({}x{})", .{ w, h });
            self.allocator.destroy(o);
            return no_target;
        };
        o.color_view = wgpu.wgpuTextureCreateView(o.color.?, null).?;
        o.layer = wgpu.wgpuDeviceCreateTexture(self.device, &.{
            .label = wgpu.StringView.from("offscreen.layer"),
            .usage = wgpu.TextureUsage_RenderAttachment | wgpu.TextureUsage_TextureBinding,
            .dimension = wgpu.TextureDimension_2D,
            .size = .{ .width = w, .height = h },
            .format = wgpu.TextureFormat_R8Unorm,
        }) orelse {
            log.err("offscreen layer texture creation failed ({}x{})", .{ w, h });
            self.destroyOffscreen(o);
            return no_target;
        };
        o.layer_view = wgpu.wgpuTextureCreateView(o.layer.?, null).?;
        // The layer texture view is used in atlas bind groups for item_cull_mask.
        // The layer target belongs to the light pass; keep the view for it.
        self.layer_atlas_view = o.layer_view;

        // Depth/stencil: the editor's gizmos and M7's 2D shadows need it, and
        // it lets the scene pass do early-Z (overdraw rule).
        o.depth = wgpu.wgpuDeviceCreateTexture(self.device, &.{
            .label = wgpu.StringView.from("offscreen.depth"),
            .usage = wgpu.TextureUsage_RenderAttachment | wgpu.TextureUsage_CopySrc,
            .dimension = wgpu.TextureDimension_2D,
            .size = .{ .width = w, .height = h },
            .format = wgpu.TextureFormat_Depth24PlusStencil8,
        }) orelse {
            releaseView(&o.color_view);
            releaseTexture(&o.color);
            self.allocator.destroy(o);
            return no_target;
        };
        o.depth_view = wgpu.wgpuTextureCreateView(o.depth.?, null).?;

        // SMAA scratch at half resolution: the edge detector and the weight
        // pass do not need full res (SMAA's own reference runs them at half).
        const hw = @max(1, w / 2);
        const hh = @max(1, h / 2);
        o.edge = wgpu.wgpuDeviceCreateTexture(self.device, &.{
            .label = wgpu.StringView.from("smaa.edge"),
            .usage = wgpu.TextureUsage_RenderAttachment | wgpu.TextureUsage_TextureBinding,
            .dimension = wgpu.TextureDimension_2D,
            .size = .{ .width = hw, .height = hh },
            .format = self.format,
        }).?;
        o.edge_view = wgpu.wgpuTextureCreateView(o.edge.?, null).?;
        o.weights = wgpu.wgpuDeviceCreateTexture(self.device, &.{
            .label = wgpu.StringView.from("smaa.weights"),
            .usage = wgpu.TextureUsage_RenderAttachment | wgpu.TextureUsage_TextureBinding,
            .dimension = wgpu.TextureDimension_2D,
            .size = .{ .width = hw, .height = hh },
            .format = self.format,
        }).?;
        o.weights_view = wgpu.wgpuTextureCreateView(o.weights.?, null).?;

        // ── M7: the post pass's targets ───────────────────────────────────
        //
        // `post` is full resolution; the two bloom buffers are HALF. Half is
        // not a saving, it is the point: bloom is a low-frequency effect, and
        // running it at a quarter of the pixels is indistinguishable once the
        // composite blurs it back up. It is also what makes the four-pass chain
        // affordable at all -- a full-resolution separable blur is five times
        // the bandwidth of this one.
        o.post = wgpu.wgpuDeviceCreateTexture(self.device, &.{
            .label = wgpu.StringView.from("offscreen.post"),
            .usage = wgpu.TextureUsage_RenderAttachment | wgpu.TextureUsage_TextureBinding,
            .dimension = wgpu.TextureDimension_2D,
            .size = .{ .width = w, .height = h },
            .format = self.format,
        }) orelse {
            self.destroyOffscreen(o);
            return no_target;
        };
        o.post_view = wgpu.wgpuTextureCreateView(o.post.?, null).?;

        const bw = @max(1, w / 2);
        const bh = @max(1, h / 2);
        inline for (.{ "a", "b" }) |which| {
            const tex = wgpu.wgpuDeviceCreateTexture(self.device, &.{
                .label = if (comptime std.mem.eql(u8, which, "a"))
                    wgpu.StringView.from("offscreen.bloom.a")
                else
                    wgpu.StringView.from("offscreen.bloom.b"),
                .usage = wgpu.TextureUsage_RenderAttachment | wgpu.TextureUsage_TextureBinding,
                .dimension = wgpu.TextureDimension_2D,
                .size = .{ .width = bw, .height = bh },
                .format = self.format,
            }) orelse {
                self.destroyOffscreen(o);
                return no_target;
            };
            const view = wgpu.wgpuTextureCreateView(tex, null).?;
            if (comptime std.mem.eql(u8, which, "a")) {
                o.bloom_a = tex;
                o.bloom_a_view = view;
            } else {
                o.bloom_b = tex;
                o.bloom_b_view = view;
            }
        }

        // ── The new lighting model's targets ────────────────────────────────
        // All created HERE, with the target, so a resize costs one rebuild and
        // a frame never creates a GPU object (spec §3.6).
        o.normal = wgpu.wgpuDeviceCreateTexture(self.device, &.{
            .label = wgpu.StringView.from("offscreen.normal"),
            .usage = wgpu.TextureUsage_RenderAttachment | wgpu.TextureUsage_TextureBinding,
            .dimension = wgpu.TextureDimension_2D,
            .size = .{ .width = w, .height = h },
            .format = wgpu.TextureFormat_RGBA8Unorm,
        }) orelse {
            self.destroyOffscreen(o);
            return no_target;
        };
        o.normal_view = wgpu.wgpuTextureCreateView(o.normal.?, null).?;
        // RGBA16F, not the swapchain format: additive lights can exceed 1 and
        // clipping them here would make the bleed blur scatter a clipped field.
        o.light = wgpu.wgpuDeviceCreateTexture(self.device, &.{
            .label = wgpu.StringView.from("offscreen.light"),
            .usage = wgpu.TextureUsage_RenderAttachment | wgpu.TextureUsage_TextureBinding,
            .dimension = wgpu.TextureDimension_2D,
            .size = .{ .width = w, .height = h },
            .format = wgpu.TextureFormat_RGBA16Float,
        }) orelse {
            self.destroyOffscreen(o);
            return no_target;
        };
        o.light_view = wgpu.wgpuTextureCreateView(o.light.?, null).?;
        o.ao = wgpu.wgpuDeviceCreateTexture(self.device, &.{
            .label = wgpu.StringView.from("offscreen.ao"),
            .usage = wgpu.TextureUsage_RenderAttachment | wgpu.TextureUsage_TextureBinding,
            .dimension = wgpu.TextureDimension_2D,
            .size = .{ .width = bw, .height = bh },
            .format = wgpu.TextureFormat_R8Unorm,
        }) orelse {
            self.destroyOffscreen(o);
            return no_target;
        };
        o.ao_view = wgpu.wgpuTextureCreateView(o.ao.?, null).?;
        inline for (.{ "a", "b" }) |which| {
            const tex = wgpu.wgpuDeviceCreateTexture(self.device, &.{
                .label = if (comptime std.mem.eql(u8, which, "a"))
                    wgpu.StringView.from("offscreen.bleed.a")
                else
                    wgpu.StringView.from("offscreen.bleed.b"),
                .usage = wgpu.TextureUsage_RenderAttachment | wgpu.TextureUsage_TextureBinding,
                .dimension = wgpu.TextureDimension_2D,
                .size = .{ .width = bw, .height = bh },
                .format = wgpu.TextureFormat_RGBA16Float,
            }) orelse {
                self.destroyOffscreen(o);
                return no_target;
            };
            const view = wgpu.wgpuTextureCreateView(tex, null).?;
            if (comptime std.mem.eql(u8, which, "a")) {
                o.bleed_a = tex;
                o.bleed_a_view = view;
            } else {
                o.bleed_b = tex;
                o.bleed_b_view = view;
            }
        }
        o.lit = wgpu.wgpuDeviceCreateTexture(self.device, &.{
            .label = wgpu.StringView.from("offscreen.lit"),
            .usage = wgpu.TextureUsage_RenderAttachment | wgpu.TextureUsage_TextureBinding,
            .dimension = wgpu.TextureDimension_2D,
            .size = .{ .width = w, .height = h },
            .format = self.format,
        }) orelse {
            self.destroyOffscreen(o);
            return no_target;
        };
        o.lit_view = wgpu.wgpuTextureCreateView(o.lit.?, null).?;

        // Four bind groups, all naming the same six-slot layout. The rule is
        // the same as post's: never bind the view a pass is about to write.
        // Unused slots point at the 1x1 white texture instead.
        o.lit_ao_bind = createBindGroup(self.device, self.lit_bgl, &[_]wgpu.BindGroupEntry{
            .{ .binding = 0, .buffer = self.lit_uniform_buf, .offset = 0, .size = LitUniformBytes },
            .{ .binding = 1, .textureView = o.normal_view },
            .{ .binding = 2, .sampler = @ptrCast(self.sampler) },
            .{ .binding = 3, .textureView = o.light_view },
            .{ .binding = 4, .textureView = self.white_view },
            .{ .binding = 5, .textureView = self.white_view },
        }, "lit.ao.bg") catch {
            self.destroyOffscreen(o);
            return no_target;
        };
        o.lit_bleed_h_bind = createBindGroup(self.device, self.lit_bgl, &[_]wgpu.BindGroupEntry{
            .{ .binding = 0, .buffer = self.lit_uniform_buf, .offset = 0, .size = LitUniformBytes },
            .{ .binding = 1, .textureView = o.light_view },
            .{ .binding = 2, .sampler = @ptrCast(self.sampler) },
            .{ .binding = 3, .textureView = o.light_view },
            .{ .binding = 4, .textureView = self.white_view },
            .{ .binding = 5, .textureView = o.ao_view },
        }, "lit.bleed.h.bg") catch {
            self.destroyOffscreen(o);
            return no_target;
        };
        o.lit_bleed_v_bind = createBindGroup(self.device, self.lit_bgl, &[_]wgpu.BindGroupEntry{
            .{ .binding = 0, .buffer = self.lit_uniform_buf, .offset = 0, .size = LitUniformBytes },
            .{ .binding = 1, .textureView = o.bleed_a_view },
            .{ .binding = 2, .sampler = @ptrCast(self.sampler) },
            .{ .binding = 3, .textureView = o.light_view },
            .{ .binding = 4, .textureView = self.white_view },
            .{ .binding = 5, .textureView = o.ao_view },
        }, "lit.bleed.v.bg") catch {
            self.destroyOffscreen(o);
            return no_target;
        };
        o.lit_resolve_bind = createBindGroup(self.device, self.lit_bgl, &[_]wgpu.BindGroupEntry{
            .{ .binding = 0, .buffer = self.lit_uniform_buf, .offset = 0, .size = LitUniformBytes },
            .{ .binding = 1, .textureView = o.color_view },
            .{ .binding = 2, .sampler = @ptrCast(self.sampler) },
            .{ .binding = 3, .textureView = o.light_view },
            .{ .binding = 4, .textureView = o.bleed_b_view },
            .{ .binding = 5, .textureView = o.ao_view },
        }, "lit.resolve.bg") catch {
            self.destroyOffscreen(o);
            return no_target;
        };

        // The four post bind groups. Every one binds the SAME layout, and each
        // names a `bloom_tex` even where the shader does not read it -- a layout
        // that made that slot conditional would need four layouts and four
        // pipelines' worth of state for no benefit.
        //
        // The rule each one obeys: never bind a view that is also the pass's
        // render attachment. Getting that wrong is not a validation error on
        // every backend, it is undefined behaviour and a frame of garbage.
        o.post_bright_bind = createBindGroup(self.device, self.post_bgl, &[_]wgpu.BindGroupEntry{
            .{ .binding = 0, .buffer = self.post_uniform_buf, .offset = 0, .size = PostUniformBytes },
            .{ .binding = 1, .textureView = o.lit_view },
            .{ .binding = 2, .sampler = @ptrCast(self.sampler) },
            .{ .binding = 3, .textureView = o.bloom_a_view },
        }, "post.bright.bg") catch {
            self.destroyOffscreen(o);
            return no_target;
        };
        o.post_blur_h_bind = createBindGroup(self.device, self.post_bgl, &[_]wgpu.BindGroupEntry{
            .{ .binding = 0, .buffer = self.post_uniform_buf, .offset = 0, .size = PostUniformBytes },
            .{ .binding = 1, .textureView = o.bloom_a_view },
            .{ .binding = 2, .sampler = @ptrCast(self.sampler) },
            .{ .binding = 3, .textureView = o.bloom_b_view },
        }, "post.blur.h.bg") catch {
            self.destroyOffscreen(o);
            return no_target;
        };
        o.post_blur_v_bind = createBindGroup(self.device, self.post_bgl, &[_]wgpu.BindGroupEntry{
            .{ .binding = 0, .buffer = self.post_uniform_buf, .offset = 0, .size = PostUniformBytes },
            .{ .binding = 1, .textureView = o.bloom_b_view },
            .{ .binding = 2, .sampler = @ptrCast(self.sampler) },
            .{ .binding = 3, .textureView = o.bloom_a_view },
        }, "post.blur.v.bg") catch {
            self.destroyOffscreen(o);
            return no_target;
        };
        o.post_composite_bind = createBindGroup(self.device, self.post_bgl, &[_]wgpu.BindGroupEntry{
            .{ .binding = 0, .buffer = self.post_uniform_buf, .offset = 0, .size = PostUniformBytes },
            .{ .binding = 1, .textureView = o.lit_view },
            .{ .binding = 2, .sampler = @ptrCast(self.sampler) },
            .{ .binding = 3, .textureView = o.bloom_a_view },
        }, "post.composite.bg") catch {
            self.destroyOffscreen(o);
            return no_target;
        };

        // Bind groups for the three SMAA passes. Same layout shape for all
        // three; only the views differ. Created once with the target, never
        // inside a frame (spec §3.6).
        o.smaa_edge_bind = createBindGroup(self.device, self.smaa_bgl, &[_]wgpu.BindGroupEntry{
            .{ .binding = 0, .textureView = o.lit_view },
            .{ .binding = 1, .sampler = @ptrCast(self.sampler) },
            .{ .binding = 2, .buffer = self.smaa_uniform_buf, .offset = 0, .size = SmaaUniformBytes },
            .{ .binding = 3, .textureView = o.weights_view },
        }, "smaa.edge.bg") catch {
            self.destroyOffscreen(o);
            return no_target;
        };
        // Pass 2 binds the EDGE view at slot 3, not the weights: this pass WRITES
        // the weights target, and a texture cannot be both a render attachment
        // and a sampled binding in the same pass. The slot is unused by the
        // shader anyway (pass 2 reads only `src_tex`).
        o.smaa_weights_bind = createBindGroup(self.device, self.smaa_bgl, &[_]wgpu.BindGroupEntry{
            .{ .binding = 0, .textureView = o.edge_view },
            .{ .binding = 1, .sampler = @ptrCast(self.sampler) },
            .{ .binding = 2, .buffer = self.smaa_uniform_buf, .offset = 0, .size = SmaaUniformBytes },
            .{ .binding = 3, .textureView = o.edge_view },
        }, "smaa.weights.bg") catch {
            self.destroyOffscreen(o);
            return no_target;
        };
        o.smaa_blend_bind = createBindGroup(self.device, self.smaa_bgl, &[_]wgpu.BindGroupEntry{
            .{ .binding = 0, .textureView = o.lit_view },
            .{ .binding = 1, .sampler = @ptrCast(self.sampler) },
            .{ .binding = 2, .buffer = self.smaa_blend_uniform_buf, .offset = 0, .size = SmaaUniformBytes },
            .{ .binding = 3, .textureView = o.weights_view },
        }, "smaa.blend.bg") catch {
            self.destroyOffscreen(o);
            return no_target;
        };

        self.offscreen = o;
        self.stats_data.resources_created_total += 12;
        return render.OffscreenTarget{ .width = w, .height = h, .handle = o };
    }

    /// Releases an offscreen target. Idempotent and ownership-checked: destroying
    /// a stale handle is a no-op instead of a double free.
    fn destroyOffscreenTarget(ptr: *anyopaque, target: render.OffscreenTarget) void {
        const self: *Backend = @ptrCast(@alignCast(ptr));
        const o: *Offscreen = @ptrCast(@alignCast(target.handle orelse return));
        if (self.offscreen != o) return; // not ours (or already gone)
        self.destroyOffscreen(o);
        self.offscreen = null;
    }

    fn setClearColor(ptr: *anyopaque, rgba: [4]f32) void {
        const self: *Backend = @ptrCast(@alignCast(ptr));
        self.clear_color = rgba;
    }

    fn beginScene(ptr: *anyopaque, target: render.OffscreenTarget, camera: render.Camera) void {
        const self: *Backend = @ptrCast(@alignCast(ptr));
        const o: *Offscreen = @ptrCast(@alignCast(target.handle orelse return));
        self.scene_target = o;
        self.scene_camera = camera;
        self.scene_active = true;

        // Publish the layer view and rebuild the light bind group if it moved.
        // Done HERE rather than in `createOffscreenTarget` because the light
        // bind group is built before any target exists, and rebuilding it on a
        // target swap is the only moment the view it names can change.
        if (self.light_layer_view == null or !sameView(self.light_layer_view, o.layer_view) or
            self.light_normal_view == null or !sameView(self.light_normal_view, o.normal_view))
        {
            self.light_layer_view = o.layer_view;
            self.light_normal_view = o.normal_view;
            self.rebuildLightBindGroup() catch {};
        }

        // Keep the layer view for the light pass, and refresh atlas bind
        // groups when the target changes. The sprite shader no longer samples
        // that view, so this is a bookkeeping refresh, not a dependency.
        if (self.layer_atlas_view == null or !sameView(self.layer_atlas_view, o.layer_view)) {
            self.layer_atlas_view = o.layer_view;
            self.rebuildAtlasBindGroups() catch {};
        }

        // Upload the camera + texel size once (fixed 96 bytes; spec §3.6).
        // Layout matches `Globals` in sprite.wgsl: mat4 (64 B) + 4 x f32 (16 B).
        // The array is uploaded as raw f32 — no repacking, no memcpy games.
        var globals: [24]f32 = undefined;
        @memcpy(globals[0..16], &camera.vp);
        const w: f32 = @floatFromInt(@max(1, o.width));
        const h: f32 = @floatFromInt(@max(1, o.height));
        globals[16] = w;
        globals[17] = h;
        globals[18] = 1.0 / w;
        globals[19] = 1.0 / h;
        globals[20] = 0;
        globals[21] = 0;
        wgpu.wgpuQueueWriteBuffer(self.queue, self.sprite_uniform_buf, 0, &globals, SpriteUniformBytes);
        self.stats_data.upload_bytes += SpriteUniformBytes;

        // M9: the camera's look-at point for the post pass's radial fog. Read
        // straight out of the view-projection: an ortho matrix's translation
        // column is the point the view is centred on, negated, which is exactly
        // "where the camera is looking" in 2D. A scene with no camera gets the
        // default camera, whose centre is the origin — and that is what the fog
        // has silently assumed since M7.
        self.focus_x = -camera.vp[12] / @max(camera.vp[0], 0.0001);
        self.focus_y = -camera.vp[13] / @max(camera.vp[5], 0.0001);

        // The light pass's own uniform, which used to never be written at all.
        //
        // That is worth stating plainly: `beginScene` filled the sprite uniform
        // and stopped, so every light pass read a `Globals` buffer that had
        // never been written since boot. Its `vp` was whatever the allocator
        // handed over, which for a uniform buffer is zeros -- and a zero
        // view-projection puts every light quad outside clip space, so the pass
        // drew nothing, drew everything, or drew noise, depending on the frame.
        //
        // It is a separate buffer rather than a longer shared one because the
        // two `Globals` structs are different (the light one carries the GI
        // rectangle and the sky), and a combined buffer would need an offset
        // that is one more number to keep correct.
        self.writeLightUniform(camera.vp, o.width, o.height);
        self.writePostUniform(o.width, o.height);
    }

    /// Writes `PostParams`. 96 bytes, fixed, every `beginScene`.
    ///
    /// The texel sizes live here rather than in the pipelines because the four
    /// passes disagree about what a texel IS — the bloom taps are half
    /// resolution — and baking either one into the shader would be a constant
    /// that is right for three passes and wrong for one.
    fn writePostUniform(self: *Backend, w: u32, h: u32) void {
        const fw: f32 = @floatFromInt(@max(1, w));
        const fh: f32 = @floatFromInt(@max(1, h));
        const bw: f32 = @floatFromInt(@max(1, w / 2));
        const bh: f32 = @floatFromInt(@max(1, h / 2));
        const env = self.environment;
        // 28 floats = 112 bytes, matching `PostParams` field for field.
        //
        // THE OFFSETS ARE WGSL'S ALIGNED ONES, NOT PACKED, and that is the fix
        // for a bug this file carried since M7: a `vec2f` after an `f32` aligns
        // to 8 and a `vec4f` to 16, so `fog` lives at byte 32 and `fog_color` at
        // 48 — not at 28 and 36 where the packed writes put them. Bloom's
        // intensity and threshold travelled in `flags` (aligned at 64, written
        // at 52), so every value the post pass READ was a float the pass had
        // never been given: fog read its own y and the red of its colour,
        // bloom's threshold read the tonemap flag. The chain ran, the cost was
        // measured, and the output was wrong. Tint validates the shader's
        // INTERNAL consistency and never sees the CPU's buffer, so nothing
        // caught it. These offsets are the shader's real ones; the `fade` vec4
        // at byte 96 is M9's.
        var p: [36]f32 = undefined;
        p[0] = 1.0 / fw;
        p[1] = 1.0 / fh;
        p[2] = fw;
        p[3] = fh;
        p[4] = 1.0 / bw;
        p[5] = 1.0 / bh;
        p[6] = 1.0;
        p[7] = 0; // pad: keeps `fog` at its 8-aligned offset
        // fog: vec2f @ 32
        p[8] = env.fog[0];
        p[9] = env.fog[1];
        p[10] = 0; // pad
        p[11] = 0; // pad
        // fog_color: vec4f @ 48
        p[12] = env.fog_color[0];
        p[13] = env.fog_color[1];
        p[14] = env.fog_color[2];
        p[15] = env.fog_color[3];
        // flags: vec4f @ 64
        p[16] = @intFromBool(env.tonemap);
        p[17] = env.bloom_intensity;
        p[18] = env.bloom_threshold;
        // The bloom chain's own on/off, which is NOT the same question as
        // whether bloom is configured. An Environment can carry a threshold and
        // an intensity and still not want the four passes run, and the flag is
        // what keeps a scene that never enabled bloom off paying for them.
        p[19] = @intFromBool(env.bloom_intensity > 0);
        // focus: vec2f @ 80, focus_pad: vec2f @ 88. The camera's look-at point
        // is what fog measures its radial falloff from; a scene with a camera
        // follows the camera, and a scene without one falls back to the centre
        // of the screen, which is what zeros read as.
        p[20] = self.focus_x;
        p[21] = self.focus_y;
        // grade: vec2f @ 88 — vignette and chromatic aberration. Both are
        // branch-disabled in the shader at zero, so an ungraded scene pays no
        // extra samples at all.
        p[22] = env.vignette;
        p[23] = env.chromatic;
        // fade: vec4f @ 96 — M9's scene-transition curtain. The amount is in the
        // alpha, and a zero amount must NOT be the reason a post pass runs:
        // `postActive` tests the same field for the same reason.
        p[24] = env.fade_color[0];
        p[25] = env.fade_color[1];
        p[26] = env.fade_color[2];
        p[27] = env.fade_color[3];
        // tint: vec4f @ 112 — M14's CanvasModulate, rgb + strength in alpha.
        p[28] = env.tint_color[0];
        p[29] = env.tint_color[1];
        p[30] = env.tint_color[2];
        p[31] = env.tint_color[3];
        // tint_mode: vec4f @ 128 — x is the mix (0 off, 1 multiply, 2 add,
        // 3 alpha); yzw spare, present so the struct stays 16-aligned.
        p[32] = @floatFromInt(env.tint_mode);
        // y = film grain, z/w spare. Grain runs AFTER tonemap and tint so the
        // noise is not itself tone-mapped into a coloured pattern.
        p[33] = env.grain;
        p[34] = 0;
        p[35] = 0;
        wgpu.wgpuQueueWriteBuffer(self.queue, self.post_uniform_buf, 0, &p, PostUniformBytes);
        self.stats_data.upload_bytes += PostUniformBytes;
    }

    /// Whether the post pass has anything to do this frame.
    ///
    /// One predicate for four pipelines. A scene with no fog, no tonemap and no
    /// bloom must not pay for a full-screen copy, and that is the whole reason
    /// this returns a bool instead of the pass running and testing three flags
    /// per pixel.
    fn postActive(self: *const Backend) bool {
        const e = self.environment;
        return e.tonemap or e.bloom_intensity > 0 or e.fog[1] > e.fog[0] or
            e.fade_color[3] > 0 or (e.tint_mode != 0 and e.tint_color[3] > 0) or
            e.vignette > 0 or e.grain > 0 or e.chromatic > 0;
    }

    /// Writes the light pass's `Globals`. 128 bytes, fixed, every `beginScene`.
    fn writeLightUniform(self: *Backend, vp: [16]f32, w: u32, h: u32) void {
        const fw: f32 = @floatFromInt(@max(1, w));
        const fh: f32 = @floatFromInt(@max(1, h));
        // 16 mat4 + 2 screen + 2 inverse screen + 4 ambient + 4 mask rect +
        // 4 surface = 32 floats = 128 bytes, matching `Globals` in light.wgsl
        // and `LightUniformBytes`.
        var g: [32]f32 = undefined;
        @memcpy(g[0..16], &vp);
        g[16] = fw;
        g[17] = fh;
        g[18] = 1.0 / fw;
        g[19] = 1.0 / fh;
        const env = self.environment;
        g[20] = env.ambient[0];
        g[21] = env.ambient[1];
        g[22] = env.ambient[2];
        g[23] = env.ambient[3];
        @memcpy(g[24..28], &self.light_mask_rect);
        // Phase 2: the specular amplitude. The rest stays zero — reserved, not
        // a place for the next dial to be smuggled in undocumented.
        g[28] = env.specular;
        g[29] = 0;
        g[30] = 0;
        g[31] = 0;
        // This used to ALSO write a GI rect, a sky colour and a bounce albedo
        // into g[24..32] — 32 floats into a 96-byte buffer, i.e. 32 bytes past
        // the end of the uniform the GPU read. The mask rect now legitimately
        // occupies g[24..28] because the buffer was grown with it; the removed
        // GI fields stay removed.
        wgpu.wgpuQueueWriteBuffer(self.queue, self.light_uniform_buf, 0, &g, LightUniformBytes);
        self.stats_data.upload_bytes += LightUniformBytes;
    }

    /// M14R: consumes the borrowed RmlUi draw list. Load pass on the current
    /// scene view, one scissor + non-indexed draw per command. No GPU objects
    /// are created here: the buffer and pipeline exist since boot.
    fn createUiTexture(ptr: *anyopaque, id: u32, width: u32, height: u32, pixels: []const u8) void {
        const self: *Backend = @ptrCast(@alignCast(ptr));
        if (id == 0 or id >= self.ui_bind_groups.len or width == 0 or height == 0) return;
        const texture = wgpu.wgpuDeviceCreateTexture(self.device, &.{
            .label = wgpu.StringView.from("ui.font.atlas"),
            .usage = wgpu.TextureUsage_TextureBinding | wgpu.TextureUsage_CopyDst,
            .dimension = wgpu.TextureDimension_2D,
            .size = .{ .width = width, .height = height },
            .format = wgpu.TextureFormat_RGBA8Unorm,
        }) orelse return;
        const dst = wgpu.TexelCopyTextureInfo{ .texture = texture };
        const layout = wgpu.TexelCopyBufferLayout{
            .bytesPerRow = width * 4,
            .rowsPerImage = height,
        };
        const size = wgpu.Extent3D{ .width = width, .height = height };
        wgpu.wgpuQueueWriteTexture(self.queue, &dst, pixels.ptr, pixels.len, &layout, &size);
        const view = wgpu.wgpuTextureCreateView(texture, null) orelse {
            wgpu.wgpuTextureRelease(texture);
            return;
        };
        const bind = wgpu.wgpuDeviceCreateBindGroup(self.device, &.{
            .label = wgpu.StringView.from("ui.font.bind"),
            .layout = self.ui_bgl,
            .entryCount = 3,
            .entries = @ptrCast(&[_]wgpu.BindGroupEntry{
                .{ .binding = 0, .buffer = self.ui_uniform, .offset = 0, .size = 16 },
                .{ .binding = 1, .textureView = view },
                .{ .binding = 2, .sampler = @ptrCast(self.sampler) },
            }),
        }) orelse {
            wgpu.wgpuTextureViewRelease(view);
            wgpu.wgpuTextureRelease(texture);
            return;
        };
        self.ui_textures[id] = texture;
        self.ui_views[id] = view;
        self.ui_bind_groups[id] = bind;
    }

fn captureMapCallback(_: c_uint, _: wgpu.StringView, _: ?*anyopaque, _: ?*anyopaque) callconv(.c) void {}

    /// Debug/verification only: reads the swapchain back into a PPM file.
    /// Not part of the frame path; callers invoke it from a CLI flag.
    fn captureFrame(ptr: *anyopaque, path: [*:0]const u8) void {
        log.info("frame capture begin: {s}", .{std.mem.span(path)});
        const self: *Backend = @ptrCast(@alignCast(ptr));
        const texture = self.surface_texture orelse {
            log.warn("frame capture: no surface texture", .{});
            return;
        };
        const width = self.width;
        const height = self.height;
        if (width == 0 or height == 0) {
            log.warn("frame capture: zero dimensions", .{});
            return;
        }
        const bpr: usize = (@as(usize, width) * 4 + 255) & ~@as(usize, 255);
        const buf = wgpu.wgpuDeviceCreateBuffer(self.device, &.{
            .label = wgpu.StringView.from("frame.capture"),
            .usage = wgpu.BufferUsage_CopyDst | wgpu.BufferUsage_MapRead,
            .size = bpr * height,
        }) orelse return;
        defer wgpu.wgpuBufferRelease(buf);

        const encoder = wgpu.wgpuDeviceCreateCommandEncoder(self.device, null) orelse return;
        defer wgpu.wgpuCommandEncoderRelease(encoder);
        const src = wgpu.TexelCopyTextureInfo{ .texture = texture };
        const dst = wgpu.TexelCopyBufferInfo{
            .layout = .{ .bytesPerRow = @intCast(bpr), .rowsPerImage = height },
            .buffer = buf,
        };
        const extent = wgpu.Extent3D{ .width = width, .height = height };
        wgpu.wgpuCommandEncoderCopyTextureToBuffer(encoder, &src, &dst, &extent);
        const cmd = wgpu.wgpuCommandEncoderFinish(encoder, null) orelse return;
        defer wgpu.wgpuCommandBufferRelease(cmd);
        wgpu.wgpuQueueSubmit(self.queue, 1, @ptrCast(&cmd));

        const future = wgpu.wgpuBufferMapAsync(buf, wgpu.MapMode_Read, 0, bpr * height, .{
            .mode = wgpu.CallbackMode_WaitAnyOnly,
            .callback = captureMapCallback,
        });
        var wait = [_]wgpu.FutureWaitInfo{.{ .future = future }};
        if (wgpu.wgpuInstanceWaitAny(self.instance, 1, &wait, 1_000_000_000) != wgpu.WaitStatus_Success) {
            log.warn("frame capture: map wait timed out", .{});
            return;
        }
        const mapped = wgpu.wgpuBufferGetConstMappedRange(buf, 0, bpr * height) orelse return;
        defer wgpu.wgpuBufferUnmap(buf);

        const io = std.Io.Threaded.global_single_threaded.io();
        var file = std.Io.Dir.cwd().createFile(io, std.mem.span(path), .{}) catch |err| {
            log.err("frame capture open failed: {s}", .{@errorName(err)});
            return;
        };
        defer file.close(io);
        var header: [64]u8 = undefined;
        const head = std.fmt.bufPrint(&header, "P6\n{d} {d}\n255\n", .{ width, height }) catch return;
        std.Io.File.writeStreamingAll(file, io, head) catch |err| {
            log.err("frame capture header write failed: {s}", .{@errorName(err)});
            return;
        };
        const bytes: [*]const u8 = @ptrCast(mapped);
        var y: usize = 0;
        while (y < height) : (y += 1) {
            // BGRA8 swapchain -> RGB for the PPM reader.
            const row = bytes[y * bpr ..][0 .. width * 4];
            var rgb: [3 * 8192]u8 = undefined;
            if (width * 3 > rgb.len) return;
            var x: usize = 0;
            while (x < width) : (x += 1) {
                const src_i = x * 4;
                const dst_i = x * 3;
                rgb[dst_i] = row[src_i + 2];
                rgb[dst_i + 1] = row[src_i + 1];
                rgb[dst_i + 2] = row[src_i];
            }
            std.Io.File.writeStreamingAll(file, io, rgb[0 .. width * 3]) catch |err| {
                log.err("frame capture write failed: {s}", .{@errorName(err)});
                return;
            };
        }
        std.Io.File.sync(file, io) catch |err| {
            log.err("frame capture sync failed: {s}", .{@errorName(err)});
        };
        log.info("frame capture wrote {s} ({d}x{d})", .{ std.mem.span(path), width, height });
    }

    fn drawUiOverlay(ptr: *anyopaque, source: render.UiDrawSource) void {
        const self: *Backend = @ptrCast(@alignCast(ptr));
        self.ui_source = source;
        const texture = self.surface_texture orelse return;
        const view = wgpu.wgpuTextureCreateView(texture, null) orelse return;
        defer wgpu.wgpuTextureViewRelease(view);
        const encoder = wgpu.wgpuDeviceCreateCommandEncoder(self.device, null) orelse return;
        defer wgpu.wgpuCommandEncoderRelease(encoder);
        self.drawUi(encoder, view);
        const cmd = wgpu.wgpuCommandEncoderFinish(encoder, null) orelse return;
        defer wgpu.wgpuCommandBufferRelease(cmd);
        wgpu.wgpuQueueSubmit(self.queue, 1, @ptrCast(&cmd));
    }

    fn setUiSource(ptr: *anyopaque, source: render.UiDrawSource) void {
        const self: *Backend = @ptrCast(@alignCast(ptr));
        self.ui_source = source;
    }

    fn drawUi(self: *Backend, encoder: wgpu.WGPUCommandEncoder, view: wgpu.WGPUTextureView) void {
        const src = &self.ui_source;
        const count_fn = src.command_count orelse return;
        const data_fn = src.command_data orelse return;
        const vcount_fn = src.vertex_count orelse return;
        const vdata_fn = src.vertex_data orelse return;
        const count = count_fn(src.ctx);
        if (count == 0) return;
        const raw_cmds = data_fn(src.ctx) orelse return;
        const cmds: [*]const render.UiCommand = @ptrCast(@alignCast(raw_cmds));
        const raw_vertices = vdata_fn(src.ctx) orelse return;
        const vertex_count = vcount_fn(src.ctx);
        if (vertex_count == 0 or vertex_count > self.ui_vertex_capacity) return;
        const vertices: [*]const render.UiVertex = @ptrCast(@alignCast(raw_vertices));

        // One bounded upload, no allocation; the buffer was sized at boot.
        wgpu.wgpuQueueWriteBuffer(
            self.queue, self.ui_vertex_buf, 0,
            @ptrCast(vertices), vertex_count * @sizeOf(render.UiVertex),
        );

        const attachment = wgpu.RenderPassColorAttachment{
            .view = view,
            .loadOp = wgpu.LoadOp_Load,
            .storeOp = wgpu.StoreOp_Store,
            .clearValue = .{ .r = 0, .g = 0, .b = 0, .a = 0 },
        };
        var pass_desc = wgpu.RenderPassDescriptor{
            .colorAttachmentCount = 1,
            .colorAttachments = @ptrCast(&attachment),
        };
        const pass = wgpu.wgpuCommandEncoderBeginRenderPass(encoder, &pass_desc) orelse return;
        wgpu.wgpuRenderPassEncoderSetPipeline(pass, self.ui_pipeline);
        // Per-draw atlas: font glyphs and images get their own bind group;
        // untextured geometry uses the boot-time white texture.
        var last_bind: ?wgpu.WGPUBindGroup = null;
        wgpu.wgpuRenderPassEncoderSetVertexBuffer(pass, 0, self.ui_vertex_buf, 0, vertex_count * @sizeOf(render.UiVertex));

        ui_log_tick += 1;
        if (ui_log_tick % 30 == 0) {
            log.info("ui pass: {d} cmds, {d} verts, first scissor {d},{d} {d}x{d}, target {d}x{d}", .{
                count, vertex_count, cmds[0].scissor_x, cmds[0].scissor_y,
                cmds[0].scissor_w, cmds[0].scissor_h, self.width, self.height,
            });
        }
        for (cmds[0..count]) |cmd| {
            if (cmd.vertex_count == 0) continue;
            // A zero-sized scissor means "no scissor" in RmlUi; draw full target.
            if (cmd.scissor_w > 0 and cmd.scissor_h > 0) {
                // RmlUi's context can be a frame behind a window resize; a
                // scissor outside the render target invalidates the whole
                // command buffer (and blanks the frame), so clamp here.
                const sx: i32 = @min(@max(cmd.scissor_x, 0), @as(i32, @intCast(self.width)));
                const sy: i32 = @min(@max(cmd.scissor_y, 0), @as(i32, @intCast(self.height)));
                const sw: i32 = @min(cmd.scissor_w, @as(i32, @intCast(self.width)) - sx);
                const sh: i32 = @min(cmd.scissor_h, @as(i32, @intCast(self.height)) - sy);
                if (sw > 0 and sh > 0) {
                    wgpu.wgpuRenderPassEncoderSetScissorRect(
                        pass,
                        @intCast(sx), @intCast(sy), @intCast(sw), @intCast(sh),
                    );
                }
            }
            const bind = if (cmd.texture_id < self.ui_bind_groups.len)
                (self.ui_bind_groups[cmd.texture_id] orelse self.ui_bind_group)
            else
                self.ui_bind_group;
            if (last_bind == null or last_bind.? != bind) {
                wgpu.wgpuRenderPassEncoderSetBindGroup(pass, 0, bind, 0, null);
                last_bind = bind;
            }
            wgpu.wgpuRenderPassEncoderDraw(
                pass, cmd.vertex_count, 1, cmd.vertex_offset, 0,
            );
        }
        wgpu.wgpuRenderPassEncoderEnd(pass);
        wgpu.wgpuRenderPassEncoderRelease(pass);
        self.stats_data.draw_calls += count;
        self.stats_data.render_passes += 1;
    }

    fn endScene(ptr: *anyopaque, enable_smaa: bool, smaa_quality: render.SMAAQuality) void {
        const self: *Backend = @ptrCast(@alignCast(ptr));
        const o = self.scene_target orelse return;
        self.smaa_quality = smaa_quality;

        const texture = self.surface_texture orelse return;
        const surface_view = wgpu.wgpuTextureCreateView(texture, null) orelse return;
        defer wgpu.wgpuTextureViewRelease(surface_view);

        const encoder = wgpu.wgpuDeviceCreateCommandEncoder(self.device, null) orelse return;
        defer wgpu.wgpuCommandEncoderRelease(encoder);

        // Post BEFORE the resolve, not after it. Antialiasing then runs on the
        // final image rather than on an image that is about to be bloomed and
        // fogged, which is the only order in which the edge filter sees the
        // edges the viewer actually sees.
        //
        // And it decides what SMAA reads: with post on, the composite's output
        // is the frame, not `color`. Getting that backwards is not a crash —
        // it is bloom and fog that render perfectly and are then thrown away
        // by a resolve that copied the pre-post image to the screen.
        // The post chain reads the RESOLVED frame, not raw albedo. Getting this
        // backwards is not a crash — bloom and fog render perfectly and are then
        // thrown away by a blit of the pre-light image.
        const source_view = if (self.postActive())
            (self.runPost(encoder, o) orelse o.lit_view.?)
        else
            o.lit_view.?;

        // M14R: UI after post (so fog/bloom do not touch it), before SMAA so
        // text gets the same edge treatment as the rest of the frame.
        self.drawUi(encoder, source_view);

        if (enable_smaa and self.smaa_enabled) {
            self.runSmaa(encoder, o, surface_view, &texture, source_view);
        } else {
            // Direct blit: the frame → swapchain.
            self.blitColor(encoder, source_view, surface_view, &texture);
        }
        const cmd = wgpu.wgpuCommandEncoderFinish(encoder, null) orelse return;
        defer wgpu.wgpuCommandBufferRelease(cmd);
        wgpu.wgpuQueueSubmit(self.queue, 1, @ptrCast(&cmd));
        self.acquired = true;
        self.submitTimestampResolve();
    }

    /// M5: draws the editor's UI over the swapchain, after SMAA has resolved
    /// into it.
    ///
    /// One pass, `LoadOp_Load`, its own encoder and submit. The obvious
    /// alternative — encoding into the command buffer `endScene` already has —
    /// would save one encoder and one submit per frame and would ALSO mean the
    /// UI is not drawn at all whenever endScene bails early (no offscreen
    /// target yet, no surface texture, SMAA disabled paths), which is exactly
    /// the boot frame and every frame of a resized window. A UI that vanishes
    /// for one frame at 60 Hz is a visible flicker; one extra submit is not
    /// measurable.
    fn drawOverlay(ptr: *anyopaque, ctx: ?*anyopaque, draw: render.OverlayFn) void {
        const self: *Backend = @ptrCast(@alignCast(ptr));
        // Nothing to draw onto without an acquired texture. Swallowing it is
        // correct: `acquireSurface` returning nothing is a backend that has
        // lost the surface (minimised, device lost), and the right behaviour
        // for a frame of UI is to skip it, not to assert.
        const texture = self.surface_texture orelse return;
        const view = wgpu.wgpuTextureCreateView(texture, null) orelse return;
        defer wgpu.wgpuTextureViewRelease(view);

        const encoder = wgpu.wgpuDeviceCreateCommandEncoder(self.device, null) orelse return;
        defer wgpu.wgpuCommandEncoderRelease(encoder);

        // Load, never Clear: this pass shares the swapchain with the frame that
        // was just resolved into it.
        const attachment = wgpu.RenderPassColorAttachment{
            .view = view,
            .loadOp = wgpu.LoadOp_Load,
            .storeOp = wgpu.StoreOp_Store,
            .clearValue = .{ .r = 0, .g = 0, .b = 0, .a = 0 },
        };
        var pass_desc = wgpu.RenderPassDescriptor{
            .colorAttachmentCount = 1,
            .colorAttachments = @ptrCast(&attachment),
        };
        const pass = wgpu.wgpuCommandEncoderBeginRenderPass(encoder, &pass_desc) orelse return;
        // `draw` borrows the encoder for the length of the call and must not
        // keep it: the very next line ends the pass, and an End on a released
        // encoder is a Dawn error that poisons the rest of the frame.
        draw(ctx, pass);
        wgpu.wgpuRenderPassEncoderEnd(pass);
        wgpu.wgpuRenderPassEncoderRelease(pass);

        // Counted as its own pass and NOT as a draw call: the frame budget in
        // spec §4 is four calls for the GAME, and a UI that silently consumed
        // two of them would make the scene look like it broke the budget the
        // moment the editor opened.
        self.stats_data.overlay_passes += 1;

        const cmd = wgpu.wgpuCommandEncoderFinish(encoder, null) orelse return;
        defer wgpu.wgpuCommandBufferRelease(cmd);
        wgpu.wgpuQueueSubmit(self.queue, 1, @ptrCast(&cmd));
    }

    /// Runs the 3 SMAA passes. Edge and weights go to the half-res scratch
    /// targets; the neighborhood blend writes the swapchain.
    fn runSmaa(self: *Backend, encoder: wgpu.WGPUCommandEncoder, o: *Offscreen, dst_view: wgpu.WGPUTextureView, dst_texture: *const wgpu.WGPUTexture, src_view: wgpu.WGPUTextureView) void {
        _ = dst_texture;
        // The source may be the post pass's output rather than the raw scene.
        // `smaa_edge_bind` and `smaa_blend_bind` name `o.color_view` at slot 0,
        // so a run against the post output needs its own groups -- see
        // `smaaBindFor`, which picks between them by view identity.
        const edge_bind = self.smaaBindFor(o, o.smaa_edge_bind.?, o.lit_view.?, src_view);
        const blend_bind = self.smaaBindFor(o, o.smaa_blend_bind.?, o.lit_view.?, src_view);
        const threshold: f32 = switch (self.smaa_quality) {
            .Low => 0.05,
            .Medium => 0.10,
            .High => 0.15,
        };
        const hw = @max(1, o.width / 2);
        const hh = @max(1, o.height / 2);

        // Uniform for passes 1 and 2: half-res texel (xy) + threshold (z).
        // Sized to SmaaUniformBytes: uploading 24 bytes from a 16-byte array
        // reads 8 bytes past it (the corruption that crashed the first run).
        const half: [6]f32 = .{
            1.0 / @as(f32, @floatFromInt(hw)),
            1.0 / @as(f32, @floatFromInt(hh)),
            threshold,
            0,
            0,
            0,
        };
        wgpu.wgpuQueueWriteBuffer(self.queue, self.smaa_uniform_buf, 0, &half, SmaaUniformBytes);
        // Pass 3 uniform: FULL-res texel (xy) + edge direction (zw). The edge
        // direction must be full-res: the blend pass reads the color target at
        // full resolution (the weights come from the half-res scratch).
        const p: [6]f32 = .{
            1.0 / @as(f32, @floatFromInt(o.width)),
            1.0 / @as(f32, @floatFromInt(o.height)),
            0.0,
            1.0,
            0,
            0,
        };
        wgpu.wgpuQueueWriteBuffer(self.queue, self.smaa_blend_uniform_buf, 0, &p, SmaaUniformBytes);

        // Pass 1: edge detection (full-res src → half-res edge).
        self.smaaPass(encoder, self.smaa_pipeline_edge, edge_bind, o.edge_view.?, 0);
        // Pass 2: blend weights (edge → weights).
        self.smaaPass(encoder, self.smaa_pipeline_weights, o.smaa_weights_bind.?, o.weights_view.?, 1);
        // Pass 3: neighborhood blend (color + weights → swapchain).
        self.smaaPass(encoder, self.smaa_pipeline_blend, blend_bind, dst_view, 2);
    }

    /// The bind group a SMAA pass should use for `src_view`.
    ///
    /// The two groups created with the target both name `o.color_view` at slot
    /// 0, so they are correct and complete only for the raw scene. After the
    /// post pass the frame lives in `o.post_view`, and reusing those groups
    /// would antialias an image the viewer never sees.
    ///
    /// Cached rather than created per frame: the choice depends only on which
    /// view the post pass produced, which is once per frame at most, and a
    /// `createBindGroup` inside a frame violates spec §3.6.
    fn smaaBindFor(
        self: *Backend,
        o: *Offscreen,
        scene_bind: wgpu.WGPUBindGroup,
        scene_view: wgpu.WGPUTextureView,
        src_view: wgpu.WGPUTextureView,
    ) wgpu.WGPUBindGroup {
        if (src_view == scene_view) return scene_bind;
        const uniform = if (o.smaa_blend_bind == scene_bind)
            self.smaa_blend_uniform_buf
        else
            self.smaa_uniform_buf;
        const cached = if (o.smaa_blend_bind == scene_bind) &o.smaa_post_blend_bind else &o.smaa_post_edge_bind;
        if (cached.*) |existing| return existing;
        const made = createBindGroup(self.device, self.smaa_bgl, &[_]wgpu.BindGroupEntry{
            .{ .binding = 0, .textureView = src_view },
            .{ .binding = 1, .sampler = @ptrCast(self.sampler) },
            .{ .binding = 2, .buffer = uniform, .offset = 0, .size = SmaaUniformBytes },
            .{ .binding = 3, .textureView = o.weights_view },
        }, "smaa.post.bg") catch return scene_bind;
        cached.* = made;
        return made;
    }

    /// M7: the post chain. `color -> bloom_a -> bloom_b -> bloom_a -> post`.
    ///
    /// Returns the view holding the finished frame, or null on failure — in
    /// which case `endScene` falls back to the raw scene, so a post pass that
    /// cannot run degrades to "no post" rather than to a black screen.
    ///
    /// The chain's order is not arbitrary: bloom is a LOW-frequency effect, so
    /// blurring before compositing is both cheaper and better-looking than
    /// blurring after. Compositing first would also need a second full-res blur.
    // NOTE: the radiance-cascade compute pass and its `radiance.wgsl` are GONE.
    // The `Radiance` CPU type was removed with them, so the comments that used
    // to live here described a pass nobody dispatched and a shader that is not
    // in the tree. The fake bounce (`Lighting.addBounceLights`) is what stands
    // in for GI; a real cascade pass is a later, separately measured feature.

    fn runPost(self: *Backend, encoder: wgpu.WGPUCommandEncoder, o: *Offscreen) ?wgpu.WGPUTextureView {
        const bloom_on = self.environment.bloom_intensity > 0;
        // One attachment, reused for each pass in the chain. Declared once
        // rather than per pass because the chain is a loop over the SAME
        // attachment with a different view, and four of them would be four
        // structs where one is meant.
        var attachment = wgpu.RenderPassColorAttachment{
            .view = undefined,
            .loadOp = wgpu.LoadOp_Clear,
            .storeOp = wgpu.StoreOp_Store,
            .clearValue = .{ .r = 0.0, .g = 0.0, .b = 0.0, .a = 1.0 },
        };

        // One named type, not two anonymous ones: Zig gives the two arms of an
        // `if` expression DIFFERENT anonymous types, and a `[_]T` of each is
        // not a `[_]T`. Naming it once is the whole fix.
        const Run = struct {
            pipeline: wgpu.WGPURenderPipeline,
            bind: wgpu.WGPUBindGroup,
            view: wgpu.WGPUTextureView,
        };
        const runs: []const Run = if (bloom_on)
            &.{
                .{ .pipeline = self.post_pipeline_bright, .bind = o.post_bright_bind.?, .view = o.bloom_a_view.? },
                .{ .pipeline = self.post_pipeline_blur_h, .bind = o.post_blur_h_bind.?, .view = o.bloom_b_view.? },
                .{ .pipeline = self.post_pipeline_blur_v, .bind = o.post_blur_v_bind.?, .view = o.bloom_a_view.? },
                .{ .pipeline = self.post_pipeline_composite, .bind = o.post_composite_bind.?, .view = o.post_view.? },
            }
        else
            &.{
                // Fog and tonemap alone: one pass, no bloom, no half-res round
                // trip. This is the common case and it costs one full-screen
                // read and one write.
                .{ .pipeline = self.post_pipeline_composite, .bind = o.post_composite_bind.?, .view = o.post_view.? },
            };

        // The chain is a VARIABLE number of passes, and `timestampWrites()`
        // hands out two slots per call -- it was written for the one-pass case.
        // Reserving the whole chain's slots up front is what keeps pass N's
        // indices from colliding with pass N+1's.
        const qs = if (self.timestamps) self.query_set else null;
        const timed = qs != null and self.ts_cursor + @as(u32, @intCast(runs.len)) * 2 <= GPU_TIMESTAMP_SLOTS;
        const ts_base = self.ts_cursor;
        if (timed) self.ts_cursor += @as(u32, @intCast(runs.len)) * 2;

        for (runs, 0..) |run, n| {
            attachment.view = run.view;
            var desc = wgpu.RenderPassDescriptor{
                .colorAttachmentCount = 1,
                .colorAttachments = @ptrCast(&attachment),
            };
            if (timed) {
                var tw = wgpu.PassTimestampWrites{
                    .nextInChain = null,
                    .querySet = qs.?,
                    .beginningOfPassWriteIndex = ts_base + @as(u32, @intCast(n)) * 2,
                    .endOfPassWriteIndex = ts_base + @as(u32, @intCast(n)) * 2 + 1,
                };
                desc.timestampWrites = &tw;
            }
            const pass = wgpu.wgpuCommandEncoderBeginRenderPass(encoder, &desc) orelse return null;
            wgpu.wgpuRenderPassEncoderSetPipeline(pass, run.pipeline);
            wgpu.wgpuRenderPassEncoderSetBindGroup(pass, 0, run.bind, 0, null);
            // Three vertices, not four: the fullscreen triangle. `fs_main` in the
            // sprite shader draws 4 for the same shape because it is a strip
            // there, and this is a list.
            wgpu.wgpuRenderPassEncoderDraw(pass, 3, 1, 0, 0);
            wgpu.wgpuRenderPassEncoderEnd(pass);
            // Released HERE and not with a `defer`: a defer inside a loop runs
            // at the end of the FUNCTION, so four passes would stay open for the
            // whole chain. That is a resource leak the driver tolerates until it
            // does not.
            wgpu.wgpuRenderPassEncoderRelease(pass);
            self.stats_data.render_passes += 1;
            self.stats_data.draw_calls += 1;
        }
        self.post_passes += @intCast(runs.len);
        self.stats_data.post_passes = self.post_passes;
        return o.post_view;
    }

    fn smaaPass(
        self: *Backend,
        encoder: wgpu.WGPUCommandEncoder,
        pipeline: wgpu.WGPURenderPipeline,
        bind_group: wgpu.WGPUBindGroup,
        target_view: wgpu.WGPUTextureView,
        which: u32,
    ) void {
        var timestamp_writes = self.timestampWrites();
        const color_attachment = wgpu.RenderPassColorAttachment{
            .view = target_view,
            .loadOp = wgpu.LoadOp_Clear,
            .storeOp = wgpu.StoreOp_Store,
            .clearValue = .{ .r = 0, .g = 0, .b = 0, .a = 1 },
        };
        var pass_desc = wgpu.RenderPassDescriptor{
            .colorAttachmentCount = 1,
            .colorAttachments = @ptrCast(&color_attachment),
        };
        if (timestamp_writes) |*tw| pass_desc.timestampWrites = tw;
        const pass = wgpu.wgpuCommandEncoderBeginRenderPass(encoder, &pass_desc) orelse return;
        defer wgpu.wgpuRenderPassEncoderRelease(pass);
        self.stats_data.render_passes += 1;
        wgpu.wgpuRenderPassEncoderSetPipeline(pass, pipeline);
        self.stats_data.pipeline_changes += 1;
        wgpu.wgpuRenderPassEncoderSetBindGroup(pass, 0, bind_group, 0, null);
        self.stats_data.bind_group_changes += 1;
        // Fullscreen triangle: 3 vertices.
        wgpu.wgpuRenderPassEncoderDraw(pass, 3, 1, 0, 0);
        self.stats_data.draw_calls += 1;
        wgpu.wgpuRenderPassEncoderEnd(pass);
        _ = which;
    }

    /// Direct scene-color → destination composition (SMAA off). One fullscreen
    /// triangle sampling the offscreen color: this is the pass the editor
    /// viewport reuses in M5 to composite the game into the editor UI.
    fn blitColor(self: *Backend, encoder: wgpu.WGPUCommandEncoder, src_view: wgpu.WGPUTextureView, dst_view: wgpu.WGPUTextureView, dst_texture: *const wgpu.WGPUTexture) void {
        _ = dst_texture;
        const o = self.offscreen orelse return;
        // texel must be the FULL-RES size of the color target: fs_copy indexes
        // the src texture with full-res uvs.
        const t: [6]f32 = .{
            1.0 / @as(f32, @floatFromInt(@max(1, o.width))),
            1.0 / @as(f32, @floatFromInt(@max(1, o.height))),
            0,
            1,
            0,
            0,
        };
        // Into the BLEND uniform — the one the copy pass actually binds.
        //
        // It went into the EDGE uniform instead, which is a different buffer
        // that only the SMAA's first pass writes. With the SMAA on, the blend
        // uniform had been written by the SMAA's own passes, so the copy
        // happened to read a valid texel size and the frame appeared. With the
        // SMAA off — which is what the editor wants — nothing ever wrote it,
        // the copy read zeros, and the scene was composed from garbage: an
        // editor with a perfectly good viewport and nothing in it.
        wgpu.wgpuQueueWriteBuffer(self.queue, self.smaa_blend_uniform_buf, 0, &t, SmaaUniformBytes);

        // The blit reads whichever view the post pass produced. Binding the raw
        // scene unconditionally is the bug that makes bloom and fog render
        // correctly into a texture nobody ever looks at.
        const blend_bind = self.smaaBindFor(o, o.smaa_blend_bind.?, o.lit_view.?, src_view);
        self.smaaPass(encoder, self.smaa_pipeline_copy, blend_bind, dst_view, 0);
    }

    // ── M2: sprite batch submission ────────────────────────────────────────

    // ── M7: the light pass ─────────────────────────────────────────────────────

    /// The light pass: ONE instanced quad per light, additively into the scene
    /// target.
    ///
    /// A light is drawn on the target the sprite pass drew on, with the LOAD op
    /// left as Clear because the sprite pass already submitted its own encoder
    /// for this surface — WebGPU serializes submits on the same queue, so the
    /// ordering is the ordering of the submit calls, and `endScene` composites
    /// afterwards. A light drawn before the sprites would be overwritten by the
    /// sprite pass's Clear, which is why the caller runs `drawLights` second.
    fn drawLights(ptr: *anyopaque, instances: []const render.light_mod.LightInstance, count: usize) void {
        const self: *Backend = @ptrCast(@alignCast(ptr));
        if (count == 0 or !self.scene_active) {
            self.lights_drawn = 0;
            return;
        }
        const o = self.scene_target orelse return;
        if (instances.len < count or count > self.light_instance_capacity) {
            log.warn("light batch of {d} exceeds the boot capacity of {d} — clipped", .{
                count, self.light_instance_capacity,
            });
            return;
        }

        self.lights_drawn = @intCast(count);

        // 68 B per light. Uploading all `count`, not the whole buffer: the rest
        // of the buffer is a capacity, and a frame that uploaded all of it would
        // commit stale lights and pay the bandwidth for them.
        const bytes = @as(usize, count) * LightInstanceBytes;
        wgpu.wgpuQueueWriteBuffer(self.queue, self.light_instance_buf, 0, instances.ptr, bytes);
        self.stats_data.upload_bytes += bytes;

        const encoder = wgpu.wgpuDeviceCreateCommandEncoder(self.device, null) orelse return;
        defer wgpu.wgpuCommandEncoderRelease(encoder);

        var timestamp_writes = self.timestampWrites();
        const color_attachment = wgpu.RenderPassColorAttachment{
            // Lights accumulate into their OWN buffer now. Clearing it is right:
            // the albedo is untouched and the ambient is added at resolve time.
            .view = o.light_view.?,
            .loadOp = wgpu.LoadOp_Clear,
            .storeOp = wgpu.StoreOp_Store,
            .clearValue = .{ .r = 0.0, .g = 0.0, .b = 0.0, .a = 0.0 },
        };
        var pass_desc = wgpu.RenderPassDescriptor{
            .colorAttachmentCount = 1,
            .colorAttachments = @ptrCast(&color_attachment),
        };
        if (timestamp_writes) |*tw| pass_desc.timestampWrites = tw;
        const pass = wgpu.wgpuCommandEncoderBeginRenderPass(encoder, &pass_desc) orelse return;
        defer wgpu.wgpuRenderPassEncoderRelease(pass);
        self.stats_data.render_passes += 1;
        self.stats_data.draw_calls += 1;

        // Group by blend mode, so a scene of mixed lights is three draws at
        // most and not one per light. The CPU gathers them already grouped,
        // because `collect` walks the query in order, so this is a scan not a
        // sort.
        var i: usize = 0;
        while (i < count) {
            const mode = instances[i].blend();
            var j = i + 1;
            while (j < count and instances[j].blend() == mode) : (j += 1) {}
            const pipeline = switch (mode) {
                .add => self.light_pipeline_add,
                .subtract => self.light_pipeline_sub,
                .mix => self.light_pipeline_mix,
            };
            wgpu.wgpuRenderPassEncoderSetPipeline(pass, pipeline);
            wgpu.wgpuRenderPassEncoderSetBindGroup(pass, 0, self.light_bind_group, 0, null);
            wgpu.wgpuRenderPassEncoderSetVertexBuffer(pass, 0, self.light_instance_buf, (@as(u64, @intCast(i)) * LightInstanceBytes), bytes - @as(usize, i) * LightInstanceBytes);
            // Four corners, one per instance. No index buffer.
            wgpu.wgpuRenderPassEncoderDraw(pass, 4, @intCast(j - i), 0, 0);
            i = j;
        }

        wgpu.wgpuRenderPassEncoderEnd(pass);
        const cmd = wgpu.wgpuCommandEncoderFinish(encoder, null) orelse return;
        defer wgpu.wgpuCommandBufferRelease(cmd);
        wgpu.wgpuQueueSubmit(self.queue, 1, @ptrCast(&cmd));
    }

    /// The shadow map, ONCE. `submitLights` calls this every frame, so the whole
    /// function is a cache lookup in the steady state.
    ///
    /// It used to destroy and recreate the texture on every call, immediately
    /// above a comment saying it reuses it. Two consequences, and the second is
    /// the one that matters:
    ///
    ///   - a `createTexture` + a `release` per frame, which spec §3.6 forbids
    ///     and which stalls the driver;
    ///   - the new VIEW was never stored in `light_shadow_texture` and the
    ///     light pass's BIND GROUP was never rebuilt, so it kept pointing at the
    ///     view that had just been released. From the second frame on, every
    ///     shadow lookup read freed memory.
    ///
    /// A use-after-free that only shows up once the scene has shadows in it, and
    /// a null texture field that made `destroyOffscreen`'s cleanup a no-op.
    fn createShadowMap(ptr: *anyopaque, angles: u32) ?*anyopaque {
        const self: *Backend = @ptrCast(@alignCast(ptr));
        if (angles == 0 or angles > 1024) return null;

        // The steady state. One branch, no GPU object, no bind group.
        if (self.light_shadow_angles == angles) {
            if (self.light_shadow_texture) |t| return @ptrCast(t);
            return null;
        }

        // Changing the ANGLE COUNT genuinely needs a new texture, a new view and
        // a new bind group — the bind group holds the view, so replacing the view
        // without replacing the group is what made the old code read freed
        // memory. This is the only path that creates anything, and a quality
        // change is what reaches it.
        if (self.light_shadow_texture) |t| wgpu.wgpuTextureRelease(t);
        if (self.light_shadow_view) |v| wgpu.wgpuTextureViewRelease(v);
        self.light_shadow_texture = null;
        self.light_shadow_view = null;

        const created = wgpu.wgpuDeviceCreateTexture(self.device, &.{
            .label = wgpu.StringView.from("light.shadow"),
            .usage = wgpu.TextureUsage_TextureBinding | wgpu.TextureUsage_CopyDst,
            .dimension = wgpu.TextureDimension_2D,
            .size = .{ .width = angles, .height = 4, .depthOrArrayLayers = 1 },
            .format = wgpu.TextureFormat_RG16Float,
            .mipLevelCount = 1,
            .sampleCount = 1,
        }) orelse return null;
        const view = wgpu.wgpuTextureCreateView(created, null) orelse {
            wgpu.wgpuTextureRelease(created);
            return null;
        };

        self.light_shadow_texture = created;
        self.light_shadow_view = view;
        self.light_shadow_angles = angles;
        self.shadow_map_creations += 1;
        self.rebuildLightBindGroup() catch return null;
        return @ptrCast(created);
    }

    /// Whether two texture views are the same object.
    ///
    /// Pointer equality on the opaque handle, which is all Dawn gives us. It
    /// answers the only question the caller has — "did the target change?" — and
    /// a target that changes every frame would rebuild the bind group every
    /// frame, which is exactly what the shadow map's cache exists to prevent.
    fn sameView(a: ?wgpu.WGPUTextureView, b: ?wgpu.WGPUTextureView) bool {
        if (a == null or b == null) return false;
        return @intFromPtr(a.?) == @intFromPtr(b.?);
    }

    /// Rebuilds the light pass's bind group from the CURRENT shadow, layer and
    /// normal views.
    ///
    /// One function, because all three views can change and getting the pairing
    /// wrong is the same bug: a bind group naming a released view (a
    /// use-after-free) or one naming a placeholder forever (a feature that
    /// silently never arrives).
    fn rebuildLightBindGroup(self: *Backend) !void {
        const shadow = self.light_shadow_view orelse return error.NoShadowMap;
        const layer = self.light_layer_view orelse return error.NoLayerTarget;
        // The boot bind group is built before any offscreen target exists, so a
        // 1x1 flat normal stands in until beginScene rebuilds it.
        const normal = if (self.scene_target) |o| (o.normal_view orelse self.white_view) else self.white_view;
        wgpu.wgpuBindGroupRelease(self.light_bind_group);
        self.light_bind_group = try createBindGroup(self.device, self.light_bgl, &[_]wgpu.BindGroupEntry{
            .{ .binding = 0, .buffer = self.light_uniform_buf, .offset = 0, .size = LightUniformBytes },
            .{ .binding = 1, .textureView = shadow },
            .{ .binding = 2, .textureView = layer },
            .{ .binding = 3, .textureView = normal },
            // Boot-sized and never replaced, but it still belongs here: a bind
            // group rebuilt without it is a validation error on the next draw.
            .{ .binding = 4, .textureView = self.light_dir_view },
        }, "light.bind");
    }

    /// Rebuilds all atlas bind groups after a texture change.
    ///
    /// The sprite layout has three bindings (globals, atlas, sampler) — the
    /// layer view used to be a fourth one for `item_cull_mask`, but the sprite
    /// shader no longer declares it, and neither this rebuild nor the upload
    /// path should require a layer target just to bind an atlas.
    fn rebuildAtlasBindGroups(self: *Backend) !void {
        // The list is a slot array (`?AtlasTexture`): a destroyed slot is null,
        // and the old bind group of a LIVE one is released before it is replaced,
        // which is what keeps a resize from leaking one bind group per atlas.
        for (self.atlases.items) |*slot| {
            if (slot.*) |*atlas| {
                wgpu.wgpuBindGroupRelease(atlas.bind_group);
                atlas.bind_group = try createBindGroup(self.device, self.sprite_bgl, &[_]wgpu.BindGroupEntry{
                    .{ .binding = 0, .buffer = self.sprite_uniform_buf, .offset = 0, .size = SpriteUniformBytes },
                    .{ .binding = 1, .textureView = atlas.view },
                    .{ .binding = 2, .sampler = @ptrCast(self.sampler) },
                    .{ .binding = 3, .textureView = atlas.normal_view orelse self.white_normal_view },
                }, "atlas.bg");
            }
        }
    }

    /// The four 1D shadow maps, as rows of `angles` bytes each. One write per
    /// frame, at most `4 * angles` — 512 bytes at the default, which is nothing.
    fn uploadShadowMap(ptr: *anyopaque, data: []const u8) void {
        const self: *Backend = @ptrCast(@alignCast(ptr));
        const texture = self.light_shadow_texture orelse return;
        if (data.len == 0) return;
        const cols = self.light_shadow_angles;
        // Each texel is an [start, end] pair of u16, so a row is four bytes per
        // angle. 64 angles is 256 bytes, which is exactly wgpu's row-alignment
        // floor; every supported angle count is a multiple of it.
        const row_bytes = @as(usize, cols) * 4;
        const rows = data.len / row_bytes;
        if (rows == 0 or rows > 4 or data.len % row_bytes != 0) return;
        const dst = wgpu.TexelCopyTextureInfo{ .texture = texture };
        const layout = wgpu.TexelCopyBufferLayout{
            .bytesPerRow = @intCast(row_bytes),
            .rowsPerImage = @intCast(rows),
        };
        const size = wgpu.Extent3D{ .width = cols, .height = @intCast(rows) };
        wgpu.wgpuQueueWriteTexture(self.queue, &dst, data.ptr, data.len, &layout, &size);
    }

    /// Uploads ONE layer of the projected sun shadow.
    ///
    /// A layer and not the whole array: a static scene builds nothing, so the
    /// call is skipped entirely, and when the sun does move only the channels
    /// that actually rebuilt are written.
    fn uploadDirectionalShadow(
        ptr: *anyopaque,
        layer: u32,
        data: []const u8,
        w: u32,
        h: u32,
    ) void {
        const self: *Backend = @ptrCast(@alignCast(ptr));
        if (layer >= 4 or w == 0 or h == 0) return;
        // The texture is boot-sized; a mask of another size is a CPU setting the
        // GPU does not have, and silently stretching it would be worse than not
        // uploading it.
        if (w != DirShadowSize or h != DirShadowSize) return;
        if (data.len < @as(usize, w) * h) return;
        const dst = wgpu.TexelCopyTextureInfo{
            .texture = self.light_dir_texture,
            .origin = .{ .x = 0, .y = 0, .z = layer },
        };
        const layout = wgpu.TexelCopyBufferLayout{
            .bytesPerRow = w, // 512, already a multiple of wgpu's 256 floor
            .rowsPerImage = h,
        };
        const size = wgpu.Extent3D{ .width = w, .height = h, .depthOrArrayLayers = 1 };
        wgpu.wgpuQueueWriteTexture(self.queue, &dst, data.ptr, @as(usize, w) * h, &layout, &size);
        self.directional_uploads += 1;
        self.stats_data.upload_bytes += w * h;
    }

    /// Publishes the occluder mask's world rectangle.
    ///
    /// Four floats into the tail of the light uniform, which is why it is a
    /// queue write and not a new GPU object. Called once per submitted frame,
    /// after `beginScene` has written the rest of the uniform and before
    /// `drawLights` reads it.
    fn setLightMaskRect(ptr: *anyopaque, min: [2]f32, size: [2]f32) void {
        const self: *Backend = @ptrCast(@alignCast(ptr));
        self.light_mask_rect = .{ min[0], min[1], size[0], size[1] };
        wgpu.wgpuQueueWriteBuffer(self.queue, self.light_uniform_buf, 96, &self.light_mask_rect, 16);
    }

    /// Writes `lit.wgsl`'s 32-byte Params. The texel size is the SOURCE's: the
    /// bleed passes read a full-res light buffer first and a half-res one
    /// second, so one uniform cannot serve both — it is rewritten between the
    /// two passes, which is a queue write, not a GPU object creation.
    fn writeLitParams(self: *Backend, w: u32, h: u32) void {
        const env = self.environment;
        const p: [8]f32 = .{
            1.0 / @as(f32, @floatFromInt(@max(1, w))),
            1.0 / @as(f32, @floatFromInt(@max(1, h))),
            env.bleed,
            env.ao_strength,
            env.ambient[0],
            env.ambient[1],
            env.ambient[2],
            env.ambient[3],
        };
        wgpu.wgpuQueueWriteBuffer(self.queue, self.lit_uniform_buf, 0, &p, LitUniformBytes);
        self.stats_data.upload_bytes += LitUniformBytes;
    }

    /// AO blur → light bleed blur → resolve, in that order and in ONE encoder.
    /// A zero dial skips its pass inside here rather than at the call site, so
    /// every backend agrees on what "off" costs.
    fn resolveLighting(ptr: *anyopaque) void {
        const self: *Backend = @ptrCast(@alignCast(ptr));
        const o = self.scene_target orelse return;
        const env = self.environment;
        const encoder = wgpu.wgpuDeviceCreateCommandEncoder(self.device, null) orelse return;
        defer wgpu.wgpuCommandEncoderRelease(encoder);

        var passes: u32 = 0;
        if (env.ao_strength > 0) {
            self.writeLitParams(o.width, o.height);
            self.smaaPass(encoder, self.lit_pipeline_ao, o.lit_ao_bind.?, o.ao_view.?, 0);
            passes += 1;
        }
        if (env.bleed > 0) {
            self.writeLitParams(o.width, o.height);
            self.smaaPass(encoder, self.lit_pipeline_blur_h, o.lit_bleed_h_bind.?, o.bleed_a_view.?, 0);
            self.writeLitParams(@max(1, o.width / 2), @max(1, o.height / 2));
            self.smaaPass(encoder, self.lit_pipeline_blur_v, o.lit_bleed_v_bind.?, o.bleed_b_view.?, 0);
            passes += 2;
        }
        self.writeLitParams(o.width, o.height);
        self.smaaPass(encoder, self.lit_pipeline_resolve, o.lit_resolve_bind.?, o.lit_view.?, 0);
        passes += 1;
        self.lit_passes = passes;

        const cmd = wgpu.wgpuCommandEncoderFinish(encoder, null) orelse return;
        defer wgpu.wgpuCommandBufferRelease(cmd);
        wgpu.wgpuQueueSubmit(self.queue, 1, @ptrCast(&cmd));
    }

    fn setEnvironment(ptr: *anyopaque, env: render.SceneEnvironment) void {
        const self: *Backend = @ptrCast(@alignCast(ptr));
        self.environment = env;
        // The uniform is written in `beginScene`, which is once per frame and
        // not once per environment. Writing it here too would be a second
        // 96-byte upload for a value that usually did not change.
    }


    /// A real Dawn instanced draw: upload model matrices, bind the scene's
    /// camera uniform and draw 36 generated cube corners per instance. The
    /// layer/normal attachments are LOAD (the sprites already wrote them);
    /// a mesh writes the wildcard layer for the pixels it covers.
    fn drawSprites(ptr: *anyopaque, instances: []const render.SpriteInstance, count: usize, materials: []const u8) void {
        const self: *Backend = @ptrCast(@alignCast(ptr));
        if (count == 0 or !self.scene_active) return;
        const o = self.scene_target orelse return;

        self.sprites_drawn += count;
        const use_mats = materials.len >= count and count > 0;

        // Upload the instance slice once per frame (32 B per sprite: 50k
        // sprites = 1.6 MB, inside the spec §4 ceiling of 2 MB).
        if (count > self.sprite_instance_capacity) {
            log.warn("sprite batch of {d} exceeds the boot capacity of {d} — clipped", .{
                count, self.sprite_instance_capacity,
            });
            return;
        }
        // Stable counting sort BY LAYER FIRST, then by atlas slot inside each
        // layer. A global slot sort would have made overlapping sprites repaint
        // in atlas order: a floor in slot 0 could cover a player in slot 3 even
        // when the player's layer is higher. Layer order is the contract (the
        // renderer's painter's order and the editor's pick rule both use it),
        // and slot order is only a batching optimisation WITHIN a layer.
        // Source is the caller's const slice; destination is boot-owned scratch.
        var group_start: usize = 0;
        while (group_start < count) {
            const layer = instances[group_start].layer;
            var group_end = group_start + 1;
            while (group_end < count and instances[group_end].layer == layer) : (group_end += 1) {}

            var slot_counts: [256]u32 = @splat(0);
            for (instances[group_start..group_end]) |inst| slot_counts[inst.slot] += 1;
            var offset: u32 = @intCast(group_start);
            for (&slot_counts) |*c| {
                const v = c.*;
                c.* = offset;
                offset += v;
            }
            for (instances[group_start..group_end], group_start..) |inst, src_i| {
                const at = slot_counts[inst.slot];
                slot_counts[inst.slot] += 1;
                self.sort_scratch[at] = inst;
                if (use_mats) self.sort_mats[at] = materials[src_i];
            }
            if (use_mats) {
                // Stable material counting sort inside the layer group, so
                // painter order survives and material runs become draws.
                var mat_counts: [64]u32 = @splat(0);
                for (self.sort_mats[group_start..group_end]) |m| mat_counts[@min(m, 63)] += 1;
                var moff: u32 = @intCast(group_start);
                for (&mat_counts) |*c| {
                    const v = c.*;
                    c.* = moff;
                    moff += v;
                }
                for (group_start..group_end) |src_i| {
                    const m = @min(self.sort_mats[src_i], 63);
                    const at = mat_counts[m];
                    mat_counts[m] += 1;
                    self.sort_scratch2[at] = self.sort_scratch[src_i];
                    self.sort_mats2[at] = self.sort_mats[src_i];
                }
                @memcpy(self.sort_scratch[group_start..group_end], self.sort_scratch2[group_start..group_end]);
                @memcpy(self.sort_mats[group_start..group_end], self.sort_mats2[group_start..group_end]);
            }
            group_start = group_end;
        }
        const ordered = self.sort_scratch[0..count];

        const bytes = @as(usize, count) * SpriteInstanceBytes;
        wgpu.wgpuQueueWriteBuffer(self.queue, self.sprite_instance_buf, 0, ordered.ptr, bytes);
        self.stats_data.upload_bytes += bytes;

        const encoder = wgpu.wgpuDeviceCreateCommandEncoder(self.device, null) orelse return;
        defer wgpu.wgpuCommandEncoderRelease(encoder);

        var timestamp_writes = self.timestampWrites();
        const color_attachment = wgpu.RenderPassColorAttachment{
            .view = o.color_view.?,
            .loadOp = wgpu.LoadOp_Clear,
            .storeOp = wgpu.StoreOp_Store,
            .clearValue = .{
                .r = self.clear_color[0],
                .g = self.clear_color[1],
                .b = self.clear_color[2],
                .a = self.clear_color[3],
            },
        };
        // The layer target, cleared to the WILDCARD. Every pixel with no sprite
        // on it therefore reads as "lit by every light", which is what a layer
        // mask means: it is about which SPRITES a light touches, and the empty
        // background belongs to everyone. Clearing to layer 0 instead would mean
        // a masked light left the whole background black.
        const layer_attachment = wgpu.RenderPassColorAttachment{
            .view = o.layer_view.?,
            .loadOp = wgpu.LoadOp_Clear,
            .storeOp = wgpu.StoreOp_Store,
            .clearValue = .{ .r = 1.0, .g = 0.0, .b = 0.0, .a = 1.0 },
        };
        // Normal attachment: cleared to a flat normal with zero strength. The
        // sprite pass replaces it wherever a sprite covers a pixel, so the
        // clear value is also the answer for the empty background.
        const normal_attachment = wgpu.RenderPassColorAttachment{
            .view = o.normal_view.?,
            .loadOp = wgpu.LoadOp_Clear,
            .storeOp = wgpu.StoreOp_Store,
            .clearValue = .{ .r = 0.5, .g = 0.5, .b = 0.0, .a = 0.0 },
        };
        const attachments = [_]wgpu.RenderPassColorAttachment{ color_attachment, layer_attachment, normal_attachment };
        var pass_desc = wgpu.RenderPassDescriptor{
            .colorAttachmentCount = 3,
            .colorAttachments = @ptrCast(&attachments),
        };
        if (timestamp_writes) |*tw| pass_desc.timestampWrites = tw;
        const pass = wgpu.wgpuCommandEncoderBeginRenderPass(encoder, &pass_desc) orelse return;
        defer wgpu.wgpuRenderPassEncoderRelease(pass);
        self.stats_data.render_passes += 1;

        // Group by atlas slot: consecutive instances with the same slot are
        // ONE instanced draw (the CPU batcher already ordered them this way,
        // so this is a single linear scan).
        var i: u32 = 0;
        var current: ?u8 = null;
        var current_mat: u8 = 0;
        var run_start: u32 = 0;
        while (i < count) : (i += 1) {
            const slot = ordered[i].slot;
            const mat: u8 = if (use_mats) self.sort_mats[i] else 0;
            if (current == null) {
                current = slot;
                current_mat = mat;
                run_start = i;
            } else if (slot != current.? or mat != current_mat) {
                self.emitInstancedDraw(pass, run_start, i - run_start, current.?, current_mat);
                run_start = i;
                current = slot;
                current_mat = mat;
            }
        }
        if (current) |slot| self.emitInstancedDraw(pass, run_start, @as(u32, @intCast(count)) - run_start, slot, current_mat);

        wgpu.wgpuRenderPassEncoderEnd(pass);
        const cmd = wgpu.wgpuCommandEncoderFinish(encoder, null) orelse return;
        defer wgpu.wgpuCommandBufferRelease(cmd);
        wgpu.wgpuQueueSubmit(self.queue, 1, @ptrCast(&cmd));
    }

    /// M9 (GPU): runs the particle simulation on the GPU.
    ///
    /// The recipes go up, and two dispatches come down: the spawn pass (one
    /// thread per emitter) and the simulation (one thread per particle). They
    /// share a compute pass, so the second sees the first's writes — which is
    /// what lets a particle spawned this tick be integrated this tick.
    fn gpuParticlesSimulate(ptr: *anyopaque, dt: f32, params: []const u8, emitter_count: u32) void {
        const self: *Backend = @ptrCast(@alignCast(ptr));
        if (emitter_count == 0) return;
        if (params.len == 0) return;

        // The recipes.
        const bytes = @min(params.len, ParticleParamsBytes);
        wgpu.wgpuQueueWriteBuffer(self.queue, self.particle_params_buf, 0, params.ptr, bytes);
        self.stats_data.upload_bytes += bytes;

        // The frame's uniforms: the timestep, the time and how many emitters
        // there are.
        // Four floats: the timestep, the time, the emitter count and the
        // padding the shader's struct declares.
        const uniforms = [_]f32{ dt, @floatFromInt(self.frames), @floatFromInt(emitter_count), 0 };
        wgpu.wgpuQueueWriteBuffer(self.queue, self.particle_sim_uniform_buf, 0, &uniforms, 16);

        const encoder = wgpu.wgpuDeviceCreateCommandEncoder(self.device, null) orelse return;
        defer wgpu.wgpuCommandEncoderRelease(encoder);
        var pass_desc = wgpu.ComputePassDescriptor{};
        const pass = wgpu.wgpuCommandEncoderBeginComputePass(encoder, &pass_desc) orelse return;
        defer wgpu.wgpuComputePassEncoderRelease(pass);
        wgpu.wgpuComputePassEncoderSetBindGroup(pass, 0, self.particle_sim_bind_group, 0, null);

        // The spawn: one thread per emitter.
        wgpu.wgpuComputePassEncoderSetPipeline(pass, self.particle_spawn_pipeline);
        wgpu.wgpuComputePassEncoderDispatchWorkgroups(pass, (emitter_count + 63) / 64, 1, 1);

        // The simulation: one thread per particle.
        wgpu.wgpuComputePassEncoderSetPipeline(pass, self.particle_sim_pipeline);
        wgpu.wgpuComputePassEncoderDispatchWorkgroups(pass, @intCast(ParticlePoolBytes / ParticleBytes / 64), 1, 1);

        wgpu.wgpuComputePassEncoderEnd(pass);
        const cmd = wgpu.wgpuCommandEncoderFinish(encoder, null) orelse return;
        defer wgpu.wgpuCommandBufferRelease(cmd);
        wgpu.wgpuQueueSubmit(self.queue, 1, @ptrCast(&cmd));
    }

    /// M9 (GPU): draws the particles out of the storage buffer.
    ///
    /// One instanced draw over the whole pool: the vertex shader reads the
    /// particle by its index, and a dead one produces a degenerate quad that
    /// the rasteriser throws away. It is not a compaction pass — it is the
    /// trade that makes the CPU never touch a particle.
    fn gpuParticlesDraw(ptr: *anyopaque) void {
        const self: *Backend = @ptrCast(@alignCast(ptr));
        if (!self.scene_active) return;
        const o = self.scene_target orelse return;

        const encoder = wgpu.wgpuDeviceCreateCommandEncoder(self.device, null) orelse return;
        defer wgpu.wgpuCommandEncoderRelease(encoder);

        // ONE attachment: the particles do not write the light-layer target.
        // They are lit by whatever layer is under them, which is a documented
        // simplification and not a bug: a particle has no layer of its own.
        const color_attachment = wgpu.RenderPassColorAttachment{
            .view = o.color_view.?,
            // LOAD, not CLEAR: the scene is already in this target.
            .loadOp = wgpu.LoadOp_Load,
            .storeOp = wgpu.StoreOp_Store,
        };
        var pass_desc = wgpu.RenderPassDescriptor{
            .colorAttachmentCount = 1,
            .colorAttachments = @ptrCast(&color_attachment),
        };
        const pass = wgpu.wgpuCommandEncoderBeginRenderPass(encoder, &pass_desc) orelse return;
        defer wgpu.wgpuRenderPassEncoderRelease(pass);
        self.stats_data.render_passes += 1;

        wgpu.wgpuRenderPassEncoderSetPipeline(pass, self.particle_draw_pipeline);
        self.stats_data.pipeline_changes += 1;
        wgpu.wgpuRenderPassEncoderSetBindGroup(pass, 0, self.particle_draw_bind_group, 0, null);
        self.stats_data.bind_group_changes += 1;
        // 4 vertices per particle as a triangle strip, one instance per
        // particle in the pool.
        wgpu.wgpuRenderPassEncoderDraw(pass, 4, @intCast(ParticlePoolBytes / ParticleBytes), 0, 0);
        self.stats_data.draw_calls += 1;
        self.stats_data.vertex_count += ParticlePoolBytes / ParticleBytes * 4;

        wgpu.wgpuRenderPassEncoderEnd(pass);
        const cmd = wgpu.wgpuCommandEncoderFinish(encoder, null) orelse return;
        defer wgpu.wgpuCommandBufferRelease(cmd);
        wgpu.wgpuQueueSubmit(self.queue, 1, @ptrCast(&cmd));
    }

    /// One instanced draw: 4 corners (triangle strip) x `n` instances.
    fn emitInstancedDraw(self: *Backend, pass: wgpu.WGPURenderPassEncoder, first: u32, n: u32, slot: u8, material: u8) void {
        if (n == 0) return;
        const atlas = if (slot < self.atlases.items.len) self.atlases.items[slot] else null;
        const bind_group = if (atlas) |a| a.bind_group else self.white_bind_group;

        // A registered user material swaps pipeline + group 1; anything
        // unregistered (or slot 0) draws stock — the fallback is per-run,
        // never a failed frame.
        const user_pipeline = if (material >= 1 and material <= 63) self.material_pipelines[material] else null;
        wgpu.wgpuRenderPassEncoderSetPipeline(pass, user_pipeline orelse self.sprite_pipeline_textured);
        self.stats_data.pipeline_changes += 1;
        wgpu.wgpuRenderPassEncoderSetBindGroup(pass, 0, bind_group, 0, null);
        self.stats_data.bind_group_changes += 1;
        if (user_pipeline != null) {
            if (self.material_bind_groups[material]) |mbg| {
                wgpu.wgpuRenderPassEncoderSetBindGroup(pass, 1, mbg, 0, null);
                self.stats_data.bind_group_changes += 1;
            }
        }
        wgpu.wgpuRenderPassEncoderSetVertexBuffer(
            pass,
            0,
            self.sprite_instance_buf,
            @as(u64, first) * SpriteInstanceBytes,
            @as(u64, n) * SpriteInstanceBytes,
        );
        // 4 vertices per quad as a triangle strip, n instances of it.
        wgpu.wgpuRenderPassEncoderDraw(pass, 4, n, 0, 0);
        self.stats_data.draw_calls += 1;
        self.stats_data.vertex_count += @as(u64, n) * 4;
    }

    // ── M2: texture creation ───────────────────────────────────────────────

    fn writeMaterialParams(self: *Backend, slot: usize, params: []const f32) void {
        const buf = self.material_uniforms[slot] orelse return;
        var block: [16]f32 = @splat(0);
        for (params[0..@min(params.len, 16)], 0..) |v, i| block[i] = v;
        wgpu.wgpuQueueWriteBuffer(self.queue, buf, 0, @ptrCast(&block), 64);
    }

    /// F2: builds the user pipeline for `slot` from assembled WGSL. The
    /// targets and vertex layout are the stock sprite ones (the ABI
    /// prelude guarantees the same three-attachment contract); only the
    /// layout gains group 1. Load-time only — a pipeline created inside a
    /// frame would break spec §3.6, and callers register at startup.
    fn registerMaterial(ptr: *anyopaque, slot_u32: u32, assembled_wgsl: []const u8, params: []const f32) bool {
        const self: *Backend = @ptrCast(@alignCast(ptr));
        if (slot_u32 == 0 or slot_u32 > 63) return false;
        const slot: usize = @intCast(slot_u32);
        const module = createShader(self.device, assembled_wgsl, "user.material") catch return false;
        var blend = wgpu.BlendState{
            .color = .{ .operation = wgpu.BlendOperation_Add, .srcFactor = wgpu.BlendFactor_SrcAlpha, .dstFactor = wgpu.BlendFactor_OneMinusSrcAlpha },
            .alpha = .{ .operation = wgpu.BlendOperation_Add, .srcFactor = wgpu.BlendFactor_One, .dstFactor = wgpu.BlendFactor_OneMinusSrcAlpha },
        };
        const targets = [_]wgpu.ColorTargetState{
            .{ .format = self.surface_format, .blend = @ptrCast(&blend) },
            .{ .format = wgpu.TextureFormat_R8Unorm },
            .{ .format = wgpu.TextureFormat_RGBA8Unorm },
        };
        const fragment = wgpu.FragmentState{
            .module = module,
            .entryPoint = wgpu.StringView.from("fs_main"),
            .targetCount = 3,
            .targets = &targets,
        };
        const vlayout = wgpu.VertexBufferLayout{
            .stepMode = wgpu.VertexStepMode_Instance,
            .arrayStride = SpriteInstanceBytes,
            .attributeCount = 9,
            .attributes = &self.sprite_attrs,
        };
        const pipeline = wgpu.wgpuDeviceCreateRenderPipeline(self.device, &.{
            .label = wgpu.StringView.from("user.material.pipeline"),
            .layout = self.material_layout,
            .primitive_topology = wgpu.PrimitiveTopology_TriangleStrip,
            .vertex_module = module,
            .vertex_entryPoint = wgpu.StringView.from("vs_main"),
            .vertex_bufferCount = 1,
            .vertex_buffers = @ptrCast(&vlayout),
            .fragment = &fragment,
        }) orelse {
            wgpu.wgpuShaderModuleRelease(module);
            return false;
        };
        if (self.material_pipelines[slot]) |old| wgpu.wgpuRenderPipelineRelease(old);
        self.material_pipelines[slot] = pipeline;
        self.writeMaterialParams(slot, params);
        return true;
    }

    fn setMaterialParams(ptr: *anyopaque, slot_u32: u32, params: []const f32) void {
        const self: *Backend = @ptrCast(@alignCast(ptr));
        if (slot_u32 == 0 or slot_u32 > 63) return;
        self.writeMaterialParams(@intCast(slot_u32), params);
    }

    /// F2: replaces a slot's tex1 (bind group rebuilt; the old custom
    /// texture/view/group are released after swap-in).
    fn setMaterialTexture(ptr: *anyopaque, slot_u32: u32, width: u32, height: u32, pixels: []const u8) bool {
        const self: *Backend = @ptrCast(@alignCast(ptr));
        if (slot_u32 == 0 or slot_u32 > 63) return false;
        const slot: usize = @intCast(slot_u32);
        const ubuf = self.material_uniforms[slot] orelse return false;
        const w = @max(1, width);
        const h = @max(1, height);
        const texture = wgpu.wgpuDeviceCreateTexture(self.device, &.{
            .label = wgpu.StringView.from("material.tex1"),
            .usage = wgpu.TextureUsage_TextureBinding | wgpu.TextureUsage_CopyDst,
            .dimension = wgpu.TextureDimension_2D,
            .size = .{ .width = w, .height = h },
            .format = wgpu.TextureFormat_RGBA8Unorm,
        }) orelse return false;
        const view = wgpu.wgpuTextureCreateView(texture, null) orelse {
            wgpu.wgpuTextureRelease(texture);
            return false;
        };
        {
            const dst = wgpu.TexelCopyTextureInfo{ .texture = texture };
            const layout = wgpu.TexelCopyBufferLayout{
                .bytesPerRow = w * 4,
                .rowsPerImage = h,
            };
            const size = wgpu.Extent3D{ .width = w, .height = h };
            const data_len = @min(pixels.len, @as(usize, w) * @as(usize, h) * 4);
            wgpu.wgpuQueueWriteTexture(self.queue, &dst, pixels.ptr, data_len, &layout, &size);
        }
        const bg = createBindGroup(self.device, self.material_bgl, &[_]wgpu.BindGroupEntry{
            .{ .binding = 0, .buffer = ubuf, .offset = 0, .size = 64 },
            .{ .binding = 1, .textureView = view },
            .{ .binding = 2, .sampler = @ptrCast(self.sampler) },
        }, "material.bg") catch {
            wgpu.wgpuTextureViewRelease(view);
            wgpu.wgpuTextureRelease(texture);
            return false;
        };
        if (self.material_textures[slot] != null) {
            if (self.material_bind_groups[slot]) |old| wgpu.wgpuBindGroupRelease(old);
            if (self.material_views[slot]) |old| wgpu.wgpuTextureViewRelease(old);
            if (self.material_textures[slot]) |old| wgpu.wgpuTextureRelease(old);
        }
        self.material_textures[slot] = texture;
        self.material_views[slot] = view;
        self.material_bind_groups[slot] = bg;
        return true;
    }

    fn createTexture(ptr: *anyopaque, width: u32, height: u32, pixels: []const u8) ?*anyopaque {
        const self: *Backend = @ptrCast(@alignCast(ptr));
        const w = @max(1, width);
        const h = @max(1, height);

        const texture = wgpu.wgpuDeviceCreateTexture(self.device, &.{
            .label = wgpu.StringView.from("atlas"),
            .usage = wgpu.TextureUsage_TextureBinding | wgpu.TextureUsage_CopyDst,
            .dimension = wgpu.TextureDimension_2D,
            .size = .{ .width = w, .height = h },
            .format = wgpu.TextureFormat_RGBA8Unorm,
        }) orelse return null;
        const view = wgpu.wgpuTextureCreateView(texture, null) orelse {
            wgpu.wgpuTextureRelease(texture);
            return null;
        };

        // Upload the RGBA8 pixels.
        {
            const dst = wgpu.TexelCopyTextureInfo{ .texture = texture };
            const layout = wgpu.TexelCopyBufferLayout{
                .bytesPerRow = w * 4,
                .rowsPerImage = h,
            };
            const size = wgpu.Extent3D{ .width = w, .height = h };
            const data_len = @min(pixels.len, @as(usize, w) * @as(usize, h) * 4);
            wgpu.wgpuQueueWriteTexture(self.queue, &dst, pixels.ptr, data_len, &layout, &size);
        }

        const bind_group = createBindGroup(self.device, self.sprite_bgl, &[_]wgpu.BindGroupEntry{
            .{ .binding = 0, .buffer = self.sprite_uniform_buf, .offset = 0, .size = SpriteUniformBytes },
            .{ .binding = 1, .textureView = view },
            .{ .binding = 2, .sampler = @ptrCast(self.sampler) },
            // No authored page yet; the flat texel keeps the shader's fallback.
            .{ .binding = 3, .textureView = self.white_normal_view },
        }, "atlas.bg") catch {
            wgpu.wgpuTextureViewRelease(view);
            wgpu.wgpuTextureRelease(texture);
            return null;
        };

        // Store in the atlas table (append with the boot allocator).
        const idx = self.atlases.items.len;
        self.atlases.append(self.atlas_allocator, .{
            .texture = texture,
            .view = view,
            .bind_group = bind_group,
            .width = w,
            .height = h,
        }) catch {
            wgpu.wgpuBindGroupRelease(bind_group);
            wgpu.wgpuTextureViewRelease(view);
            wgpu.wgpuTextureRelease(texture);
            return null;
        };

        self.stats_data.resources_created_total += 3;
        return @ptrFromInt(idx + 1); // +1: 0 = "no texture"
    }

        fn destroyTexture(ptr: *anyopaque, texture: ?*anyopaque) void {
        const self: *Backend = @ptrCast(@alignCast(ptr));
        const raw = @intFromPtr(texture orelse return);
        if (raw == 0) return;

        const idx = raw - 1;
        if (idx >= self.atlases.items.len) return;
        const a = &self.atlases.items[idx].?;
        wgpu.wgpuBindGroupRelease(a.bind_group);
        if (a.normal_view) |v| wgpu.wgpuTextureViewRelease(v);
        if (a.normal_texture) |t| wgpu.wgpuTextureRelease(t);
        wgpu.wgpuTextureViewRelease(a.view);
        wgpu.wgpuTextureRelease(a.texture);
        self.atlases.items[idx] = null;
    }

    /// Phase 2: binds an authored normal page to an atlas slot.
    ///
    /// The page is the same size and rect layout as the albedo, so the sprite
    /// shader samples it with the uv it already has. Replacing an existing
    /// normal texture rebuilds the slot's bind group, which is load-time work
    /// (a normal map arrives with the atlas) and never frame work.
    fn setAtlasNormal(ptr: *anyopaque, texture: ?*anyopaque, width: u32, height: u32, pixels: []const u8) bool {
        const self: *Backend = @ptrCast(@alignCast(ptr));
        const raw = @intFromPtr(texture orelse return false);
        if (raw == 0 or raw > self.atlases.items.len) return false;
        const slot = &(self.atlases.items[raw - 1] orelse return false);
        if (pixels.len == 0) return false;

        const w = @max(1, width);
        const h = @max(1, height);
        const tex = wgpu.wgpuDeviceCreateTexture(self.device, &.{
            .label = wgpu.StringView.from("atlas.normal"),
            .usage = wgpu.TextureUsage_TextureBinding | wgpu.TextureUsage_CopyDst,
            .dimension = wgpu.TextureDimension_2D,
            .size = .{ .width = w, .height = h },
            .format = wgpu.TextureFormat_RGBA8Unorm,
        }) orelse return false;
        const view = wgpu.wgpuTextureCreateView(tex, null) orelse {
            wgpu.wgpuTextureRelease(tex);
            return false;
        };
        {
            const dst = wgpu.TexelCopyTextureInfo{ .texture = tex };
            const layout = wgpu.TexelCopyBufferLayout{ .bytesPerRow = w * 4, .rowsPerImage = h };
            const size = wgpu.Extent3D{ .width = w, .height = h };
            const data_len = @min(pixels.len, @as(usize, w) * @as(usize, h) * 4);
            wgpu.wgpuQueueWriteTexture(self.queue, &dst, pixels.ptr, data_len, &layout, &size);
        }

        const bind_group = createBindGroup(self.device, self.sprite_bgl, &[_]wgpu.BindGroupEntry{
            .{ .binding = 0, .buffer = self.sprite_uniform_buf, .offset = 0, .size = SpriteUniformBytes },
            .{ .binding = 1, .textureView = slot.view },
            .{ .binding = 2, .sampler = @ptrCast(self.sampler) },
            .{ .binding = 3, .textureView = view },
        }, "atlas.bg") catch {
            wgpu.wgpuTextureViewRelease(view);
            wgpu.wgpuTextureRelease(tex);
            return false;
        };

        wgpu.wgpuBindGroupRelease(slot.bind_group);
        if (slot.normal_view) |v| wgpu.wgpuTextureViewRelease(v);
        if (slot.normal_texture) |t| wgpu.wgpuTextureRelease(t);
        slot.bind_group = bind_group;
        slot.normal_texture = tex;
        slot.normal_view = view;
        self.stats_data.resources_created_total += 3;
        return true;
    }

    // ── Atlas bridge (M3) ──────────────────────────────────────────────────
    //
    // Three calls, load time only, in the order a caller uses them: create a
    // packer, pack images into it, upload the packed page as one texture. The
    // packing is CPU-side work (`atlas.zig`'s shelf packer); only `uploadAtlas`
    // touches the GPU, and it goes through `createTexture`, which already owns
    // the "upload RGBA8, build the bind group, record it" path.

    /// Returns an opaque handle: the manager's index + 1, so 0 stays "none".
    fn createAtlasManager(ptr: *anyopaque, width: u32, height: u32) ?*anyopaque {
        const self: *Backend = @ptrCast(@alignCast(ptr));
        // Padding 2: a one-pixel gutter on each side is what stops bilinear
        // sampling from bleeding one sprite into its neighbour.
        const manager = render.atlas_bridge.AtlasManager.init(self.atlas_managers_allocator, width, height, 2) catch return null;
        const idx = self.atlas_managers.items.len;
        self.atlas_managers.append(self.atlas_managers_allocator, manager) catch {
            var m = manager;
            m.deinit(self.atlas_managers_allocator);
            return null;
        };
        return @ptrFromInt(idx + 1);
    }

    /// Packs one RGBA8 image and returns its UVs, or null when it does not fit
    /// or the handle is stale. The manager copies the pixels into its page, so
    /// the caller's buffer may die the moment this returns.
    fn addImageToAtlas(
        ptr: *anyopaque,
        atlas: ?*anyopaque,
        path: []const u8,
        width: u32,
        height: u32,
        pixels: []const u8,
    ) ?[4]f32 {
        const self: *Backend = @ptrCast(@alignCast(ptr));
        const manager = self.atlasManagerOf(atlas) orelse return null;

        const image = assets.Image{
            .width = width,
            .height = height,
            .channels = 4,
            // The bridge only READS these bytes (it blits them into its page),
            // but `Image` declares them mutable because that is what the decoder
            // allocates. The cast is here, at the one boundary between the two,
            // and it is load-time only.
            .pixels = @constCast(pixels),
        };
        _ = manager.addImage(self.atlas_managers_allocator, path, image) catch return null;
        // Null rather than `.?`: a path that is not in the atlas is a bug to
        // report, not a panic inside whatever asked.
        return manager.getUV(path) orelse null;
    }

    /// Uploads the packer's current page as a texture and returns the texture
    /// handle (an index + 1 into `atlases`), which is what a drawing call wants.
    fn uploadAtlas(ptr: *anyopaque, atlas: ?*anyopaque) ?*anyopaque {
        const self: *Backend = @ptrCast(@alignCast(ptr));
        const manager = self.atlasManagerOf(atlas) orelse return null;

        const handle = createTexture(ptr, manager.width, manager.height, manager.getPagePixels()) orelse return null;
        manager.setTextureHandle(manager.getCurrentPageIndex(), handle);
        // The authored normal page, if this atlas has one. Same rects, same
        // size, so the sprite shader reuses the albedo uv unchanged.
        if (manager.getPageNormalPixels()) |norm| {
            _ = setAtlasNormal(ptr, handle, manager.width, manager.height, norm);
        }
        manager.markUploaded();
        return handle;
    }

    /// Writes page-sized RGBA8 pixels over a texture that already exists.
    ///
    /// This is the reload path. `createTexture` allocates, and an allocation here
    /// would give the page a SECOND texture while the sprites that draw from it
    /// still hold the first one's slot — the edit would reach the GPU and never
    /// reach the screen. Handling is the same layout `createTexture` writes:
    /// tightly packed rows, one mip, RGBA8.
    fn writeTexture(ptr: *anyopaque, texture: ?*anyopaque, width: u32, height: u32, pixels: []const u8) bool {
        const self: *Backend = @ptrCast(@alignCast(ptr));
        const target = texture orelse return false;
        const idx = @intFromPtr(target);
        if (idx == 0 or idx > self.atlases.items.len) return false;
        const existing = self.atlases.items[idx - 1] orelse return false;

        const w = @max(1, width);
        const h = @max(1, height);
        const dst = wgpu.TexelCopyTextureInfo{ .texture = existing.texture };
        const layout = wgpu.TexelCopyBufferLayout{ .bytesPerRow = w * 4, .rowsPerImage = h };
        const size = wgpu.Extent3D{ .width = w, .height = h };
        const data_len = @min(pixels.len, @as(usize, w) * @as(usize, h) * 4);
        if (data_len == 0) return false;
        wgpu.wgpuQueueWriteTexture(self.queue, &dst, pixels.ptr, data_len, &layout, &size);
        return true;
    }

    /// M6: swaps an already-packed image's pixels. See `render.AtlasUpdate`.
    fn updateImageInAtlas(
        ptr: *anyopaque,
        atlas: ?*anyopaque,
        path: []const u8,
        width: u32,
        height: u32,
        pixels: []const u8,
    ) ?render.AtlasUpdate {
        const self: *Backend = @ptrCast(@alignCast(ptr));
        const manager = self.atlasManagerOf(atlas) orelse return null;

        const image = assets.Image{
            .width = width,
            .height = height,
            .channels = 4,
            // Read-only here, same cast and for the same reason as
            // `addImageToAtlas`: the bytes are copied into the page, and a
            // reload's source is a decoded image the asset pipeline owns.
            .pixels = @constCast(pixels),
        };
        const replaced = manager.replaceImage(self.atlas_managers_allocator, path, image) catch return null;
        return .{ .uv = replaced.uv, .repositioned = replaced.repositioned };
    }

    /// M6: re-uploads the atlas's dirty pages, writing over a page's existing
    /// texture so the texture slot a sprite stores never changes.
    fn refreshAtlas(ptr: *anyopaque, atlas: ?*anyopaque) ?*anyopaque {
        const self: *Backend = @ptrCast(@alignCast(ptr));
        const manager = self.atlasManagerOf(atlas) orelse return null;

        _ = render.atlas_bridge.refreshAtlas(self, manager, createTexture, writeTexture) catch return null;

        // A reload can be the first time a normal page exists (the artist just
        // added one), so the attach runs here as well as on a first upload.
        const page_handle = manager.getTextureHandle(manager.getCurrentPageIndex());
        if (manager.getPageNormalPixels()) |norm| {
            _ = setAtlasNormal(ptr, page_handle, manager.width, manager.height, norm);
        }

        // The handle the caller wants is the one for the page it is drawing from,
        // which is not necessarily the page that just changed — a multi-page
        // atlas reloads whichever page the edited image lives on.
        return manager.getTextureHandle(manager.getCurrentPageIndex());
    }

    /// Phase 2: packs an authored normal map beside the albedo it belongs to
    /// and binds it to the page's texture.
    ///
    /// The atlas key is the ALBEDO path; the normal is stored at that image's
    /// rect so the sprite shader can reuse the uv. If the page has not reached
    /// the GPU yet the map is packed and the upload attaches it — a caller that
    /// reloads before the first upload still ends up with it bound.
    fn setNormalInAtlas(
        ptr: *anyopaque,
        atlas: ?*anyopaque,
        path: []const u8,
        width: u32,
        height: u32,
        pixels: []const u8,
        roughness: f32,
    ) bool {
        const self: *Backend = @ptrCast(@alignCast(ptr));
        const manager = self.atlasManagerOf(atlas) orelse return false;
        const image = assets.Image{
            .width = width,
            .height = height,
            .channels = 4,
            .pixels = @constCast(pixels),
        };
        manager.setNormalImage(self.atlas_managers_allocator, path, image, roughness) catch return false;

        const page = manager.pageOf(path) orelse return false;
        // Not uploaded yet: the normal page rides along with the next upload.
        const handle = manager.getTextureHandle(page) orelse return true;
        const norm = manager.getPageNormalPixelsOf(page) orelse return true;
        return setAtlasNormal(ptr, handle, manager.width, manager.height, norm);
    }

    /// The manager behind a handle, or null for 0, a stale index, or a handle
    /// from any other backend.
    fn atlasManagerOf(self: *Backend, atlas: ?*anyopaque) ?*render.atlas_bridge.AtlasManager {
        const raw = @intFromPtr(atlas orelse return null);
        if (raw == 0) return null;
        const idx = raw - 1;
        if (idx >= self.atlas_managers.items.len) return null;
        return &self.atlas_managers.items[idx];
    }

    pub fn deinit(ptr: *anyopaque) void {
        const self: *Backend = @ptrCast(@alignCast(ptr));
        if (self.timestamps) {
            // Drain the maps still in flight BEFORE releasing the instance.
            for (&self.slots) |*slot| {
                if (slot.state != .mapping) continue;
                var wait = [_]wgpu.FutureWaitInfo{.{ .future = slot.future }};
                if (wgpu.wgpuInstanceWaitAny(self.instance, 1, &wait, std.time.ns_per_s) == wgpu.WaitStatus_Success) {
                    slot.state = .ready;
                }
            }
            if (self.query_set) |qs| wgpu.wgpuQuerySetRelease(qs);
            for (&self.slots) |*slot| {
                if (slot.state == .ready) wgpu.wgpuBufferUnmap(slot.readback_buf);
                wgpu.wgpuBufferRelease(slot.resolve_buf);
                wgpu.wgpuBufferRelease(slot.readback_buf);
            }
        }
        // Release atlases.
        for (self.atlases.items) |maybe| {
            if (maybe) |a| {
                wgpu.wgpuBindGroupRelease(a.bind_group);
                wgpu.wgpuTextureViewRelease(a.view);
                wgpu.wgpuTextureRelease(a.texture);
            }
        }
        self.allocator.free(self.sort_scratch);
        self.allocator.free(self.sort_scratch2);
        self.allocator.free(self.sort_mats);
        self.allocator.free(self.sort_mats2);
        self.atlases.deinit(self.atlas_allocator);
        // The packers own their page pixels, and the managers own the paths
        // they interned: both are released with the backend, not with the
        // process (a long editor session creates and drops these).
        for (self.atlas_managers.items) |*manager| manager.deinit(self.atlas_managers_allocator);
        self.atlas_managers.deinit(self.atlas_managers_allocator);
        if (self.offscreen) |o| self.destroyOffscreen(o);

        if (self.surface_texture) |t| wgpu.wgpuTextureRelease(t);
        wgpu.wgpuSurfaceUnconfigure(self.surface);
        wgpu.wgpuBindGroupRelease(self.quad_bind_group);
        wgpu.wgpuRenderPipelineRelease(self.quad_pipeline);
        wgpu.wgpuPipelineLayoutRelease(self.quad_layout);
        wgpu.wgpuBindGroupLayoutRelease(self.quad_bgl);
        wgpu.wgpuShaderModuleRelease(self.quad_shader);
        wgpu.wgpuBufferRelease(self.quad_uniform_buf);
        wgpu.wgpuBufferRelease(self.quad_vertex_buf);
        wgpu.wgpuBufferRelease(self.quad_index_buf);
        // M2 sprites
        wgpu.wgpuBindGroupRelease(self.white_bind_group);
        wgpu.wgpuTextureViewRelease(self.white_view);
        wgpu.wgpuTextureRelease(self.white_tex);
        wgpu.wgpuTextureViewRelease(self.white_normal_view);
        wgpu.wgpuTextureRelease(self.white_normal_tex);
        wgpu.wgpuRenderPipelineRelease(self.sprite_pipeline_textured);
        wgpu.wgpuRenderPipelineRelease(self.sprite_pipeline_solid);
        wgpu.wgpuRenderPipelineRelease(self.sprite_pipeline_additive);
        wgpu.wgpuPipelineLayoutRelease(self.sprite_layout);
        wgpu.wgpuBindGroupLayoutRelease(self.sprite_bgl);
        wgpu.wgpuShaderModuleRelease(self.sprite_shader);
        // F2 user materials: pipelines, per-slot uniforms/groups/textures.
        for (&self.material_pipelines) |*p| if (p.*) |pipe| wgpu.wgpuRenderPipelineRelease(pipe);
        for (&self.material_bind_groups) |*b| if (b.*) |bg| wgpu.wgpuBindGroupRelease(bg);
        for (&self.material_views) |*v| if (v.*) |view| wgpu.wgpuTextureViewRelease(view);
        for (&self.material_textures) |*t| if (t.*) |tex| wgpu.wgpuTextureRelease(tex);
        for (&self.material_uniforms) |*b| if (b.*) |buf| wgpu.wgpuBufferRelease(buf);
        wgpu.wgpuPipelineLayoutRelease(self.material_layout);
        wgpu.wgpuBindGroupLayoutRelease(self.material_bgl);
        wgpu.wgpuBufferRelease(self.sprite_uniform_buf);
        wgpu.wgpuBufferRelease(self.sprite_instance_buf);
        // 3D-ready mesh pipeline
        // M9: the GPU particle resources.
        wgpu.wgpuBindGroupRelease(self.particle_sim_bind_group);
        wgpu.wgpuBindGroupRelease(self.particle_draw_bind_group);
        wgpu.wgpuComputePipelineRelease(self.particle_sim_pipeline);
        wgpu.wgpuComputePipelineRelease(self.particle_spawn_pipeline);
        wgpu.wgpuRenderPipelineRelease(self.particle_draw_pipeline);
        wgpu.wgpuPipelineLayoutRelease(self.particle_sim_layout);
        wgpu.wgpuPipelineLayoutRelease(self.particle_draw_layout);
        wgpu.wgpuBindGroupLayoutRelease(self.particle_sim_bgl);
        wgpu.wgpuBindGroupLayoutRelease(self.particle_draw_bgl);
        wgpu.wgpuBufferRelease(self.particle_buf);
        wgpu.wgpuBufferRelease(self.particle_state_buf);
        wgpu.wgpuBufferRelease(self.particle_params_buf);
        wgpu.wgpuBufferRelease(self.particle_sim_uniform_buf);
        wgpu.wgpuSamplerRelease(self.sampler);
        // M14R: RmlUI UI pass, everything created at boot.
        wgpu.wgpuRenderPipelineRelease(self.ui_pipeline);
        wgpu.wgpuPipelineLayoutRelease(self.ui_layout);
        wgpu.wgpuBindGroupRelease(self.ui_bind_group);
        wgpu.wgpuBindGroupLayoutRelease(self.ui_bgl);
        wgpu.wgpuBufferRelease(self.ui_uniform);
        wgpu.wgpuBufferRelease(self.ui_vertex_buf);
        for (&self.ui_bind_groups) |*bind| if (bind.*) |b| wgpu.wgpuBindGroupRelease(b);
        for (&self.ui_views) |*view| if (view.*) |v| wgpu.wgpuTextureViewRelease(v);
        for (&self.ui_textures) |*tex| if (tex.*) |t| wgpu.wgpuTextureRelease(t);
        wgpu.wgpuShaderModuleRelease(self.ui_shader);
        // M2 SMAA
        wgpu.wgpuRenderPipelineRelease(self.smaa_pipeline_edge);
        wgpu.wgpuRenderPipelineRelease(self.smaa_pipeline_weights);
        wgpu.wgpuRenderPipelineRelease(self.smaa_pipeline_blend);
        wgpu.wgpuRenderPipelineRelease(self.smaa_pipeline_copy);
        wgpu.wgpuPipelineLayoutRelease(self.smaa_layout);
        wgpu.wgpuBindGroupLayoutRelease(self.smaa_bgl);
        wgpu.wgpuShaderModuleRelease(self.smaa_shader);
        wgpu.wgpuBufferRelease(self.smaa_uniform_buf);
        wgpu.wgpuBufferRelease(self.smaa_blend_uniform_buf);
        // M7-new: the resolve chain.
        wgpu.wgpuRenderPipelineRelease(self.lit_pipeline_ao);
        wgpu.wgpuRenderPipelineRelease(self.lit_pipeline_blur_h);
        wgpu.wgpuRenderPipelineRelease(self.lit_pipeline_blur_v);
        wgpu.wgpuRenderPipelineRelease(self.lit_pipeline_resolve);
        wgpu.wgpuPipelineLayoutRelease(self.lit_layout);
        wgpu.wgpuBindGroupLayoutRelease(self.lit_bgl);
        wgpu.wgpuBufferRelease(self.lit_uniform_buf);
        wgpu.wgpuShaderModuleRelease(self.lit_shader);
        wgpu.wgpuSurfaceRelease(self.surface);
        wgpu.wgpuQueueRelease(self.queue);
        wgpu.wgpuDeviceRelease(self.device);
        wgpu.wgpuAdapterRelease(self.adapter);
        wgpu.wgpuInstanceRelease(self.instance);
        const allocator = self.allocator;
        allocator.destroy(self);
    }
};

fn containsMode(modes: []const c_uint, want: c_uint) bool {
    for (modes) |m| {
        if (m == want) return true;
    }
    return false;
}

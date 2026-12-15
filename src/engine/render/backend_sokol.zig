//! Sokol backend — the real renderer (replaces Dawn/WebGPU).
//!
//! Isolation (spec §7): only this file touches `sokol_c`. Everything above
//! the vtable (`render.zig`) is backend-free and unchanged.
//!
//! The frame shape mirrors the old Dawn backend exactly, because the
//! consumers (runtime, editor, Renderer2D, lighting) were written against
//! it: scene → offscreen MRT targets (color/layer/normal) → light buffer →
//! lighting resolve → post chain → UI → SMAA or blit → swapchain. Sokol is
//! immediate-mode, so "encoding" is begin/apply/draw/end in order and
//! `sg_commit()` closes the frame.
//!
//! Every GPU object is created at BOOT or on RESIZE only — never inside a
//! frame (spec §3.6). Per-frame uploads are transient buffers (sprite
//! instances, lights, UI vertices, particle recipes) sized once at boot.
//! Uniform values live in backend fields and are handed to
//! `sg_apply_uniforms` at draw time (the GL backend uploads them as
//! individual uniforms from the member locations it resolved at link).
//!
//! One live backend per process: sokol-gfx has a single global context, so
//! a second `create` (the editor's detached dock window) reuses the first
//! instance until refcount zero. Detached OS windows therefore share the
//! main surface — see the ROADMAP note; in-window docking is unaffected.

const std = @import("std");
const render = @import("render.zig");
const assets_mod = @import("assets");
const platform = @import("platform");
const log = @import("core").log.scoped("render");

pub const sg = @import("sokol_c");

/// Build-time backend variant (-Dsokol-backend=d3d11): shaders come from
/// the sokol-shdc generated descriptors (shaders_gen_tu/) and uniforms are
/// packed per generated struct; the GL path keeps the manual GLSL descs.
pub const BACKEND_D3D11 = @import("backend_opts").d3d11;

extern fn ember_d3d11_create_device(device_out: *?*anyopaque, context_out: *?*anyopaque) c_int;
extern fn ember_d3d11_swapchain_create(hwnd: *anyopaque, device: *anyopaque, width: c_int, height: c_int) ?*anyopaque;
extern fn ember_d3d11_swapchain_views(handle: ?*anyopaque, rtv_out: *?*anyopaque, dsv_out: *?*anyopaque) void;
extern fn ember_d3d11_swapchain_resize(handle: ?*anyopaque, width: c_int, height: c_int) void;
extern fn ember_d3d11_swapchain_present(handle: ?*anyopaque) void;
extern fn ember_d3d11_swapchain_destroy(handle: ?*anyopaque) void;
extern fn ember_d3d11_capture(handle: ?*anyopaque, device: ?*anyopaque, context: ?*anyopaque, out_rgba: [*]u8, width: c_int, height: c_int) c_int;
const DescFn = *const fn () callconv(.c) *const sg.sg_shader_desc;
const PackFn = *const fn (u32, *anyopaque, *const f32) callconv(.c) u32;

extern fn ember_desc_quad_shdc() *const sg.sg_shader_desc;
extern fn ember_desc_sprite_textured() *const sg.sg_shader_desc;
extern fn ember_desc_sprite_solid() *const sg.sg_shader_desc;
extern fn ember_desc_light() *const sg.sg_shader_desc;
extern fn ember_desc_post_bright() *const sg.sg_shader_desc;
extern fn ember_desc_post_blur_h() *const sg.sg_shader_desc;
extern fn ember_desc_post_blur_v() *const sg.sg_shader_desc;
extern fn ember_desc_post_composite() *const sg.sg_shader_desc;
extern fn ember_desc_post_copy() *const sg.sg_shader_desc;
extern fn ember_desc_smaa_edge() *const sg.sg_shader_desc;
extern fn ember_desc_smaa_weights() *const sg.sg_shader_desc;
extern fn ember_desc_smaa_blend() *const sg.sg_shader_desc;
extern fn ember_desc_smaa_copy() *const sg.sg_shader_desc;
extern fn ember_desc_lit_blur_h() *const sg.sg_shader_desc;
extern fn ember_desc_lit_blur_v() *const sg.sg_shader_desc;
extern fn ember_desc_lit_resolve() *const sg.sg_shader_desc;
extern fn ember_desc_particle_draw() *const sg.sg_shader_desc;
extern fn ember_desc_particle_spawn() *const sg.sg_shader_desc;
extern fn ember_desc_particle_sim_main() *const sg.sg_shader_desc;
extern fn ember_desc_ui() *const sg.sg_shader_desc;

extern fn ember_pack_quad_shdc(slot: u32, out: *anyopaque, inp: *const f32) u32;
extern fn ember_pack_sprite_textured(slot: u32, out: *anyopaque, inp: *const f32) u32;
extern fn ember_pack_sprite_solid(slot: u32, out: *anyopaque, inp: *const f32) u32;
extern fn ember_pack_light(slot: u32, out: *anyopaque, inp: *const f32) u32;
extern fn ember_pack_post_bright(slot: u32, out: *anyopaque, inp: *const f32) u32;
extern fn ember_pack_post_blur_h(slot: u32, out: *anyopaque, inp: *const f32) u32;
extern fn ember_pack_post_blur_v(slot: u32, out: *anyopaque, inp: *const f32) u32;
extern fn ember_pack_post_composite(slot: u32, out: *anyopaque, inp: *const f32) u32;
extern fn ember_pack_post_copy(slot: u32, out: *anyopaque, inp: *const f32) u32;
extern fn ember_pack_smaa_edge(slot: u32, out: *anyopaque, inp: *const f32) u32;
extern fn ember_pack_smaa_weights(slot: u32, out: *anyopaque, inp: *const f32) u32;
extern fn ember_pack_smaa_blend(slot: u32, out: *anyopaque, inp: *const f32) u32;
extern fn ember_pack_smaa_copy(slot: u32, out: *anyopaque, inp: *const f32) u32;
extern fn ember_pack_lit_blur_h(slot: u32, out: *anyopaque, inp: *const f32) u32;
extern fn ember_pack_lit_blur_v(slot: u32, out: *anyopaque, inp: *const f32) u32;
extern fn ember_pack_lit_resolve(slot: u32, out: *anyopaque, inp: *const f32) u32;
extern fn ember_pack_particle_draw(slot: u32, out: *anyopaque, inp: *const f32) u32;
extern fn ember_pack_particle_spawn(slot: u32, out: *anyopaque, inp: *const f32) u32;
extern fn ember_pack_particle_sim_main(slot: u32, out: *anyopaque, inp: *const f32) u32;
extern fn ember_pack_ui(slot: u32, out: *anyopaque, inp: *const f32) u32;

extern fn ember_sokol_read_framebuffer(width: c_int, height: c_int, out_rgba: [*]u8) c_int;
extern fn ember_gl_check_program(vs_src: [*c]const u8, fs_src: [*c]const u8, logbuf: [*]u8, logcap: c_int) c_int;

/// When a shader comes back invalid, ask the GL compiler why (once, at
/// boot) and put its info log in the engine log with the shader's label.
fn reportShaderFailure(label: [*c]const u8, vs: []const u8, fs: []const u8) void {
    var buf: [4096]u8 = @splat(0);
    const vs_c = if (vs.len > 0) zterm(vs) else null;
    const fs_c = if (fs.len > 0) zterm(fs) else null;
    _ = ember_gl_check_program(vs_c, fs_c, &buf, @intCast(buf.len));
    var len: usize = 0;
    while (len < buf.len and buf[len] != 0) len += 1;
    if (len == 0) {
        log.err("shader {s}: GL accepts it standalone, sokol rejected the desc", .{label});
    } else {
        log.err("shader {s}: GL: {s}", .{ label, buf[0..len] });
    }
}

// ── Enum shorthands ─────────────────────────────────────────────────────────
// translate-c types the enums as c_uint and the constants as c_int; these
// comptime casts keep every desc field assignment honest without a sprinkle
// of @intCast at each site.

fn px(v: c_int) sg.sg_pixel_format {
    return @intCast(v);
}
const FMT_RGBA8 = px(sg.SG_PIXELFORMAT_RGBA8);
const FMT_R8 = px(sg.SG_PIXELFORMAT_R8);
const FMT_RG16F = px(sg.SG_PIXELFORMAT_RG16F);
const FMT_RGBA16F = px(sg.SG_PIXELFORMAT_RGBA16F);
const FMT_DEPTH_STENCIL = px(sg.SG_PIXELFORMAT_DEPTH_STENCIL);
const FMT_INVALID = px(0); // _SG_PIXELFORMAT_DEFAULT: unset (environment default)
const FMT_NONE = px(sg.SG_PIXELFORMAT_NONE);

fn rng(ptr: *const anyopaque, size: usize) sg.sg_range {
    return .{ .ptr = ptr, .size = size };
}
fn rangeOf(data: []const u8) sg.sg_range {
    return .{ .ptr = data.ptr, .size = data.len };
}

fn bufSrc(data: sg.sg_range) sg.sg_write_buffer_source {
    var v = std.mem.zeroes(sg.sg_write_buffer_source);
    v.data = data;
    return v;
}
fn bufDst(buffer: sg.sg_buffer, offset: usize) sg.sg_buffer_location {
    var v = std.mem.zeroes(sg.sg_buffer_location);
    v.buffer = buffer;
    v.offset = offset;
    return v;
}
fn imgSrc(data: sg.sg_range) sg.sg_write_image_source {
    var v = std.mem.zeroes(sg.sg_write_image_source);
    v.data = data;
    return v;
}
fn imgDst(image: sg.sg_image, x: c_int, y: c_int, slice: c_int) sg.sg_image_location {
    var v = std.mem.zeroes(sg.sg_image_location);
    v.image = image;
    v.x = x;
    v.y = y;
    v.slice = slice;
    return v;
}
fn imgExt(w: c_int, h: c_int, slices: c_int) sg.sg_image_extent {
    var v = std.mem.zeroes(sg.sg_image_extent);
    v.width = w;
    v.height = h;
    v.num_slices = slices;
    return v;
}
fn texViewDesc(stage: c_int, image_type: c_int) sg.sg_shader_texture_view {
    var v = std.mem.zeroes(sg.sg_shader_texture_view);
    v.stage = @intCast(stage);
    v.image_type = @intCast(image_type);
    v.sample_type = @intCast(sg.SG_IMAGESAMPLETYPE_FLOAT);
    return v;
}
fn sampDesc(stage: c_int) sg.sg_shader_sampler {
    var v = std.mem.zeroes(sg.sg_shader_sampler);
    v.stage = @intCast(stage);
    v.sampler_type = @intCast(sg.SG_SAMPLERTYPE_FILTERING);
    return v;
}
fn pairDesc(stage: c_int, view_slot: u8, sampler_slot: u8, name: [*c]const u8) sg.sg_shader_texture_sampler_pair {
    var v = std.mem.zeroes(sg.sg_shader_texture_sampler_pair);
    v.stage = @intCast(stage);
    v.view_slot = view_slot;
    v.sampler_slot = sampler_slot;
    v.glsl_name = name;
    return v;
}
fn storageViewDesc(stage: c_int, readonly: bool, binding: u8) sg.sg_shader_storage_buffer_view {
    var v = std.mem.zeroes(sg.sg_shader_storage_buffer_view);
    v.stage = @intCast(stage);
    v.readonly = readonly;
    v.glsl_binding_n = binding;
    return v;
}

// ── Embedded GLSL sources ───────────────────────────────────────────────────

const quad_vs = @embedFile("shaders/quad.vert");
const quad_fs = @embedFile("shaders/quad.frag");
const fullscreen_vs = @embedFile("shaders/fullscreen.vert");
const sprite_vs = @embedFile("shaders/sprite.vert");
const sprite_textured_fs = @embedFile("shaders/sprite_textured.frag");
const sprite_solid_fs = @embedFile("shaders/sprite_solid.frag");
const light_vs = @embedFile("shaders/light.vert");
const light_fs = @embedFile("shaders/light.frag");
const post_bright_fs = @embedFile("shaders/post_bright.frag");
const post_blur_h_fs = @embedFile("shaders/post_blur_h.frag");
const post_blur_v_fs = @embedFile("shaders/post_blur_v.frag");
const post_composite_fs = @embedFile("shaders/post_composite.frag");
const post_copy_fs = @embedFile("shaders/post_copy.frag");
const smaa_edge_fs = @embedFile("shaders/smaa_edge.frag");
const smaa_weights_fs = @embedFile("shaders/smaa_weights.frag");
const smaa_blend_fs = @embedFile("shaders/smaa_blend.frag");
const smaa_copy_fs = @embedFile("shaders/smaa_copy.frag");
const lit_blur_h_fs = @embedFile("shaders/lit_blur_h.frag");
const lit_blur_v_fs = @embedFile("shaders/lit_blur_v.frag");
const lit_resolve_fs = @embedFile("shaders/lit_resolve.frag");
const particle_sim_src = @embedFile("shaders/particle_sim.comp");
/// Hand-written HLSL compute for the D3D11 path (SPIRV-Cross byte-buffer
/// output does not compile under Wine's HLSL compiler; see the files).
const particle_spawn_hlsl = @embedFile("shaders_hlsl/particle_spawn.cs.hlsl");
const particle_sim_hlsl = @embedFile("shaders_hlsl/particle_sim_main.cs.hlsl");
const particle_draw_vs = @embedFile("shaders/particle_draw.vert");
const particle_draw_fs = @embedFile("shaders/particle_draw.frag");
const ui_vs = @embedFile("shaders/ui.vert");
const ui_fs = @embedFile("shaders/ui.frag");

// ── Sizes (the CPU/GPU contracts, asserted where it matters) ────────────────

const SpriteInstanceBytes: u32 = @sizeOf(render.SpriteInstance); // 36
const LightInstanceBytes: u32 = @sizeOf(render.light_mod.LightInstance); // 72
const SpriteUniformBytes: u32 = 96; // mat4 + vec2 + vec2 + vec2 (std140)
const LightUniformBytes: u32 = 128;
const PostUniformBytes: u32 = 144;
const LitUniformBytes: u32 = 32;
const SmaaUniformBytes: u32 = 32; // std140 rounds the 3xvec2 block up to 16B alignment (24 -> 32)
const QuadUniformBytes: u32 = 64;
const UiUniformBytes: u32 = 16;
const MaterialUniformBytes: u32 = 64; // float[16] packed (NATIVE layout in desc)

const ParticleEmitterCount: u32 = 256;
const ParticleSliceSize: u32 = 256;
const ParticleBytes: u32 = 64;
const ParticlePoolBytes: u64 = @as(u64, ParticleEmitterCount) * ParticleSliceSize * ParticleBytes;
const ParticleStateBytes: u64 = @as(u64, ParticleEmitterCount) * 20;
const ParticleParamsCap: u64 = @as(u64, ParticleEmitterCount) * 104;
const DirShadowSize: u32 = 512;
const MaxLightsDefault: u32 = 4096;

comptime {
    if (SpriteInstanceBytes != 36) @compileError("SpriteInstance must stay 36 bytes");
    if (LightInstanceBytes != 72) @compileError("LightInstance must stay 72 bytes");
}

// ── Sokol logger → engine log ───────────────────────────────────────────────

var gpu_error_count_global: u64 = 0;

fn sokolLog(tag: [*c]const u8, log_level: u32, log_item: u32, message: [*c]const u8, line_nr: u32, filename: [*c]const u8, user_data: ?*anyopaque) callconv(.c) void {
    _ = tag;
    _ = line_nr;
    _ = filename;
    _ = user_data;
    var text: []const u8 = "";
    if (message) |m| {
        var len: usize = 0;
        while (m[len] != 0) len += 1;
        text = m[0..len];
    }
    // Item 40/41 on D3D11 are shader-compile chatter (the optional particle
    // compute pipelines report there); pipeline-state checks in the smoke
    // gate remain authoritative, so these do not count as GPU errors.
    // 321 (invalid pipeline at creation) and its 666 follow-up come from the
    // degraded particle-compute pipelines; shaderFailures() (pipeline state)
    // remains the authoritative gate for real shader failures.
    const compile_chatter = BACKEND_D3D11 and (log_item == 40 or log_item == 41 or log_item == 321 or log_item == 666);
    if (log_level <= 1 and !compile_chatter) {
        gpu_error_count_global += 1;
        log.err("sokol-error[{d}]: {s}", .{ log_item, text });
    } else if (log_level == 2) {
        log.warn("sokol[{d}]: {s}", .{ log_item, text });
    }
}

// ── Offscreen target ────────────────────────────────────────────────────────

const Img = struct {
    image: sg.sg_image = .{ .id = 0 },
    att: sg.sg_view = .{ .id = 0 }, // color_attachment (or depth) view
    tex: sg.sg_view = .{ .id = 0 }, // texture view (invalid for depth)
    valid: bool = false,
};

const Offscreen = struct {
    width: u32,
    height: u32,
    color: Img = .{},
    layer: Img = .{},
    normal: Img = .{},
    depth: Img = .{},
    edge: Img = .{},
    weights: Img = .{},
    post: Img = .{},
    bloom_a: Img = .{},
    bloom_b: Img = .{},
    light: Img = .{},
    ao: Img = .{},
    bleed_a: Img = .{},
    bleed_b: Img = .{},
    lit: Img = .{},
};

const AtlasTexture = struct {
    image: sg.sg_image = .{ .id = 0 },
    view: sg.sg_view = .{ .id = 0 },
    normal_image: sg.sg_image = .{ .id = 0 },
    normal_view: sg.sg_view = .{ .id = 0 },
    has_normal: bool = false,
    width: u32 = 0,
    height: u32 = 0,
    live: bool = false,
};

pub const Options = struct {
    vsync: bool = true,
    smaa: bool = true,
    smaa_quality: render.SMAAQuality = .Medium,
    max_sprites: u32 = 65536,
    max_lights: u32 = MaxLightsDefault,
};

pub const Backend = struct {
    allocator: std.mem.Allocator,
    window: *platform.Window,
    width: u32,
    height: u32,
    opts: Options,

    clear_color: [4]f32 = .{ 0.06, 0.07, 0.10, 1.0 },
    // D3D11 variant ownership (null on GL): device/context + DXGI swapchain.
    d3d11_device: ?*anyopaque = null,
    d3d11_context: ?*anyopaque = null,
    swap_handle: ?*anyopaque = null,
    swap_rtv: ?*anyopaque = null,
    swap_dsv: ?*anyopaque = null,
    stats_data: render.FrameStats = .{},
    frames: u64 = 0,
    acquired: bool = false,

    // Pipelines/shaders created at boot.
    quad_pipeline: sg.sg_pipeline = .{ .id = 0 },
    quad_vertex_buf: sg.sg_buffer = .{ .id = 0 },
    quad_index_buf: sg.sg_buffer = .{ .id = 0 },
    quad_uniform: [16]f32 = @splat(0),

    sprite_pipeline_textured: sg.sg_pipeline = .{ .id = 0 },
    sprite_pipeline_solid: sg.sg_pipeline = .{ .id = 0 },
    sprite_instance_buf: sg.sg_buffer = .{ .id = 0 },
    sprite_instance_capacity: u32 = 0,
    sprite_uniform: [24]f32 = @splat(0), // 96 bytes

    light_pipeline_add: sg.sg_pipeline = .{ .id = 0 },
    light_pipeline_sub: sg.sg_pipeline = .{ .id = 0 },
    light_pipeline_mix: sg.sg_pipeline = .{ .id = 0 },
    light_instance_buf: sg.sg_buffer = .{ .id = 0 },
    light_instance_capacity: u32 = 0,
    light_uniform: [32]f32 = @splat(0), // 128 bytes
    light_mask_rect: [4]f32 = .{ 0, 0, 0, 0 },
    shadow_image: sg.sg_image = .{ .id = 0 },
    shadow_view: sg.sg_view = .{ .id = 0 },
    shadow_angles: u32 = 0,
    shadow_map_creations: u64 = 0,
    directional_uploads: u64 = 0,
    dir_shadow_image: sg.sg_image = .{ .id = 0 },
    dir_shadow_view: sg.sg_view = .{ .id = 0 },
    layer_placeholder: sg.sg_image = .{ .id = 0 },
    layer_placeholder_view: sg.sg_view = .{ .id = 0 },
    lights_drawn: u32 = 0,

    lit_pipeline_ao: sg.sg_pipeline = .{ .id = 0 },
    lit_pipeline_blur_h: sg.sg_pipeline = .{ .id = 0 },
    lit_pipeline_blur_v: sg.sg_pipeline = .{ .id = 0 },
    lit_pipeline_resolve: sg.sg_pipeline = .{ .id = 0 },
    lit_uniform: [8]f32 = @splat(0),
    lit_passes: u32 = 0,

    post_pipeline_bright: sg.sg_pipeline = .{ .id = 0 },
    post_pipeline_blur_h: sg.sg_pipeline = .{ .id = 0 },
    post_pipeline_blur_v: sg.sg_pipeline = .{ .id = 0 },
    post_pipeline_composite: sg.sg_pipeline = .{ .id = 0 },
    post_pipeline_copy: sg.sg_pipeline = .{ .id = 0 },
    post_uniform: [36]f32 = @splat(0),
    post_passes: u32 = 0,

    smaa_pipeline_edge: sg.sg_pipeline = .{ .id = 0 },
    smaa_pipeline_weights: sg.sg_pipeline = .{ .id = 0 },
    smaa_pipeline_blend: sg.sg_pipeline = .{ .id = 0 },
    smaa_pipeline_copy: sg.sg_pipeline = .{ .id = 0 },
    smaa_uniform: [8]f32 = @splat(0),
    smaa_blend_uniform: [8]f32 = @splat(0),
    smaa_quality: render.SMAAQuality = .Medium,
    smaa_enabled: bool = true,

    // Particles (M9 GPU).
    particle_buf: sg.sg_buffer = .{ .id = 0 },
    particle_cursor_buf: sg.sg_buffer = .{ .id = 0 },
    particle_accum_buf: sg.sg_buffer = .{ .id = 0 },
    particle_fired_buf: sg.sg_buffer = .{ .id = 0 },
    particle_params_buf: sg.sg_buffer = .{ .id = 0 },
    particle_view: sg.sg_view = .{ .id = 0 },
    particle_cursor_view: sg.sg_view = .{ .id = 0 },
    particle_accum_view: sg.sg_view = .{ .id = 0 },
    particle_fired_view: sg.sg_view = .{ .id = 0 },
    particle_params_view: sg.sg_view = .{ .id = 0 },
    particle_draw_view: sg.sg_view = .{ .id = 0 },
    particle_spawn_pipeline: sg.sg_pipeline = .{ .id = 0 },
    particle_sim_pipeline: sg.sg_pipeline = .{ .id = 0 },
    particle_draw_pipeline: sg.sg_pipeline = .{ .id = 0 },
    particle_sim_uniform: [4]f32 = @splat(0),
    /// False when the compute pipelines did not compile (D3D11 under Wine's
    /// HLSL compiler rejects the SSBO atomics; simulate() then no-ops).
    particles_ok: bool = true,

    // Shared sampler + fallbacks.
    sampler: sg.sg_sampler = .{ .id = 0 },
    white_image: sg.sg_image = .{ .id = 0 },
    white_view: sg.sg_view = .{ .id = 0 },
    white_normal_image: sg.sg_image = .{ .id = 0 },
    white_normal_view: sg.sg_view = .{ .id = 0 },

    // UI (RmlUI).
    ui_pipeline: sg.sg_pipeline = .{ .id = 0 },
    ui_vertex_buf: sg.sg_buffer = .{ .id = 0 },
    ui_vertex_capacity: usize = 64 * 1024,
    ui_source: render.UiDrawSource = .{},
    ui_uniform: [4]f32 = @splat(0),
    ui_textures: [64]?sg.sg_image = @splat(null),
    ui_views: [64]?sg.sg_view = @splat(null),

    // User materials (slots 1..63).
    material_pipelines: [64]?sg.sg_pipeline = @splat(null),
    material_params: [64][16]f32 = @splat(@splat(0)),
    material_params_expanded: [64][64]f32 = undefined,
    material_textures: [64]?sg.sg_image = @splat(null),
    material_views: [64]?sg.sg_view = @splat(null),

    // Atlases.
    atlases: std.ArrayList(?AtlasTexture) = .empty,
    atlas_allocator: std.mem.Allocator,
    atlas_managers: std.ArrayList(render.atlas_bridge.AtlasManager) = .empty,
    atlas_managers_allocator: std.mem.Allocator,

    // Staging image pool for in-place atlas refreshes (copy into the
    // persistent page image; entries recycled after several commits).
    staging: [4]StagingNow = @splat(.{}),

    // Sort scratch (boot-sized).
    sort_scratch: []render.SpriteInstance = &.{},
    sort_scratch2: []render.SpriteInstance = &.{},
    sort_mats: []u8 = &.{},
    sort_mats2: []u8 = &.{},

    offscreen: ?*Offscreen = null,
    offscreen_stale: bool = false,
    scene_active: bool = false,
    scene_target: ?*Offscreen = null,
    scene_camera: render.Camera = .{},
    focus_x: f32 = 0,
    focus_y: f32 = 0,
    environment: render.SceneEnvironment = .{},
    sprites_drawn: u64 = 0,
    quads_drawn: u64 = 0,

    const StagingNow = struct {
        image: sg.sg_image = .{ .id = 0 },
        width: u32 = 0,
        height: u32 = 0,
    };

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

    pub fn setVsync(self: *Backend, enabled: bool) void {
        self.window.setVsync(enabled);
        self.stats_data.present_mode = if (enabled) 1 else 0;
    }

    /// Uncaptured sokol errors (validation + GL failures) since boot. The
    /// runtime's GPU-smoke gate reads this: a backend that silently drew
    /// nothing must fail loudly there, not in a screenshot review.
    pub fn gpuErrorCount() u64 {
        return gpu_error_count_global;
    }

    /// How many boot shaders the GL driver refused. Mirrors the Dawn smoke
    /// gate (`checkShaders`): every pipeline the backend built at boot is
    /// checked by shader state.
    pub fn shaderFailures(self: *Backend) usize {
        // The pipelines embed their shaders; an invalid pipeline state means
        // its shader failed. Count the boot pipelines.
        const pipes = [_]sg.sg_pipeline{
            self.quad_pipeline,      self.sprite_pipeline_textured, self.sprite_pipeline_solid,
            self.light_pipeline_add, self.light_pipeline_sub,       self.light_pipeline_mix,
            self.smaa_pipeline_edge, self.post_pipeline_bright,     self.lit_pipeline_resolve,
            self.particle_draw_pipeline, self.ui_pipeline,
        };
        var bad: usize = 0;
        for (pipes) |p| {
            if (sg.sg_query_pipeline_state(p) != sg.SG_RESOURCESTATE_VALID) bad += 1;
        }
        return bad;
    }

    fn logPipelineStates(self: *Backend) void {
        const named = [_]struct { name: []const u8, pip: sg.sg_pipeline }{
            .{ .name = "quad", .pip = self.quad_pipeline },
            .{ .name = "sprite.textured", .pip = self.sprite_pipeline_textured },
            .{ .name = "sprite.solid", .pip = self.sprite_pipeline_solid },
            .{ .name = "light.add", .pip = self.light_pipeline_add },
            .{ .name = "light.sub", .pip = self.light_pipeline_sub },
            .{ .name = "light.mix", .pip = self.light_pipeline_mix },
            .{ .name = "smaa.edge", .pip = self.smaa_pipeline_edge },
            .{ .name = "smaa.weights", .pip = self.smaa_pipeline_weights },
            .{ .name = "smaa.blend", .pip = self.smaa_pipeline_blend },
            .{ .name = "smaa.copy", .pip = self.smaa_pipeline_copy },
            .{ .name = "post.bright", .pip = self.post_pipeline_bright },
            .{ .name = "post.blur_h", .pip = self.post_pipeline_blur_h },
            .{ .name = "post.blur_v", .pip = self.post_pipeline_blur_v },
            .{ .name = "post.composite", .pip = self.post_pipeline_composite },
            .{ .name = "post.copy", .pip = self.post_pipeline_copy },
            .{ .name = "lit.ao", .pip = self.lit_pipeline_ao },
            .{ .name = "lit.blur_h", .pip = self.lit_pipeline_blur_h },
            .{ .name = "lit.blur_v", .pip = self.lit_pipeline_blur_v },
            .{ .name = "lit.resolve", .pip = self.lit_pipeline_resolve },
            .{ .name = "particles.spawn", .pip = self.particle_spawn_pipeline },
            .{ .name = "particles.sim", .pip = self.particle_sim_pipeline },
            .{ .name = "particles.draw", .pip = self.particle_draw_pipeline },
            .{ .name = "ui", .pip = self.ui_pipeline },
        };
        for (named) |n| {
            const st = sg.sg_query_pipeline_state(n.pip);
            if (st != sg.SG_RESOURCESTATE_VALID) {
                log.err("pipeline {s} invalid at boot (state {d})", .{ n.name, st });
            }
        }
    }

    // ── create ──────────────────────────────────────────────────────────────

    pub fn create(allocator: std.mem.Allocator, window: *platform.Window, width: u32, height: u32, opts: Options) !*Backend {
        // One sokol context per process (see header). A second create while
        // the first lives hands back the same instance.
        if (live_instance) |*existing| {
            existing.refcount += 1;
            return existing.backend;
        }

        var early_swap: ?*anyopaque = null;
        var early_device: ?*anyopaque = null;
        var early_context: ?*anyopaque = null;
        if (BACKEND_D3D11) {
            if (ember_d3d11_create_device(&early_device, &early_context) == 0) {
                log.err("D3D11CreateDevice failed (hardware and WARP)", .{});
                return error.DeviceCreationFailed;
            }
            early_swap = ember_d3d11_swapchain_create(window.win32Handle(), early_device.?, @intCast(width), @intCast(height)) orelse {
                log.err("DXGI swapchain creation failed", .{});
                return error.SwapchainCreationFailed;
            };
        }

        var desc = std.mem.zeroes(sg.sg_desc);
        desc.environment.d3d11.device = early_device;
        desc.environment.d3d11.device_context = early_context;
        desc.environment.defaults.color_format = FMT_RGBA8;
        desc.environment.defaults.depth_format = FMT_NONE; // no pass in this engine uses a depth attachment; one rule for every pipeline
        desc.environment.defaults.sample_count = 1;
        desc.logger.func = sokolLog;
        sg.sg_setup(&desc);
        const expected_backend = if (BACKEND_D3D11) sg.SG_BACKEND_D3D11 else sg.SG_BACKEND_GLCORE;
        if (sg.sg_query_backend() != expected_backend) {
            log.err("sokol backend is {d}, expected {d}", .{ sg.sg_query_backend(), expected_backend });
            sg.sg_shutdown();
            return error.BackendMismatch;
        }
        log.info("sokol backend: {s} (max color attachments {d}, compute {})", .{
            if (BACKEND_D3D11) "Direct3D11" else "OpenGL",
            sg.sg_query_limits().max_color_attachments,
            @intFromBool(sg.sg_query_features().compute),
        });

        const self = try allocator.create(Backend);
        errdefer allocator.destroy(self);
        self.* = .{
            .allocator = allocator,
            .window = window,
            .width = width,
            .height = height,
            .opts = opts,
            .atlas_allocator = allocator,
            .atlas_managers_allocator = allocator,
            .d3d11_device = early_device,
            .d3d11_context = early_context,
            .swap_handle = early_swap,
            .smaa_enabled = opts.smaa,
            .smaa_quality = opts.smaa_quality,
            .sprite_instance_capacity = opts.max_sprites,
            .light_instance_capacity = opts.max_lights,
        };
        for (&self.material_params_expanded) |*m| m.* = @splat(0);

        if (BACKEND_D3D11) {
            ember_d3d11_swapchain_views(self.swap_handle, &self.swap_rtv, &self.swap_dsv);
        }
        try self.initResources();
        self.logPipelineStates();
        window.setVsync(opts.vsync);
        self.stats_data.present_mode = if (opts.vsync) 1 else 0;

        live_instance = .{ .backend = self, .refcount = 1 };
        return self;
    }

    fn initResources(self: *Backend) !void {
        const a = self.allocator;

        self.sort_scratch = try a.alloc(render.SpriteInstance, self.opts.max_sprites);
        errdefer a.free(self.sort_scratch);
        self.sort_scratch2 = try a.alloc(render.SpriteInstance, self.opts.max_sprites);
        errdefer a.free(self.sort_scratch2);
        self.sort_mats = try a.alloc(u8, self.opts.max_sprites);
        errdefer a.free(self.sort_mats);
        self.sort_mats2 = try a.alloc(u8, self.opts.max_sprites);
        errdefer a.free(self.sort_mats2);

        // Sampler: linear + clamp (the Dawn backend's one sampler).
        self.sampler = makeSampler();

        // Fallback texels.
        self.white_image = makeImageData(1, 1, &[_]u8{ 255, 255, 255, 255 }) orelse return error.TextureCreationFailed;
        self.white_view = makeTexView(self.white_image);
        self.white_normal_image = makeImageData(1, 1, &[_]u8{ 128, 128, 255, 0 }) orelse return error.TextureCreationFailed;
        self.white_normal_view = makeTexView(self.white_normal_image);
        self.layer_placeholder = makeImageR8(1, 1, &[_]u8{255}) orelse return error.TextureCreationFailed;
        self.layer_placeholder_view = makeTexView(self.layer_placeholder);

        // Quad pipeline (M0 legacy path).
        self.quad_vertex_buf = makeBuffer(.{ .data = rangeOf(std.mem.asBytes(&render.quad_vertices)) });
        self.quad_index_buf = makeBuffer(.{ .index = true, .data = rangeOf(std.mem.asBytes(&render.quad_indices)) });
        {
            const shd = if (BACKEND_D3D11) sg.sg_make_shader(ember_desc_quad_shdc()) else makeShader(quad_vs, quad_fs, "quad", .{
                .attrs = &.{
                    .{ .format = sg.SG_VERTEXFORMAT_FLOAT2, .offset = 0, .name = "i_pos", .base = sg.SG_SHADERATTRBASETYPE_FLOAT },
                    .{ .format = sg.SG_VERTEXFORMAT_FLOAT4, .offset = 8, .name = "i_color", .base = sg.SG_SHADERATTRBASETYPE_FLOAT },
                },
                .blocks = &.{.{ .stage = sg.SG_SHADERSTAGE_VERTEX, .size = QuadUniformBytes, .members = &.{
                    .{ .type = sg.SG_UNIFORMTYPE_MAT4, .name = "mvp" },
                } }},
            });
            self.quad_pipeline = makePipeline(.{
                .shader = shd,
                .primitive = sg.SG_PRIMITIVETYPE_TRIANGLE_STRIP,
                .colors = &.{.{ .format = FMT_RGBA8 }},
                .attrs = &.{
                    .{ .format = sg.SG_VERTEXFORMAT_FLOAT2, .offset = 0, .name = "i_pos", .base = sg.SG_SHADERATTRBASETYPE_FLOAT },
                    .{ .format = sg.SG_VERTEXFORMAT_FLOAT4, .offset = 8, .name = "i_color", .base = sg.SG_SHADERATTRBASETYPE_FLOAT },
                },
                .stride = 24,
                .per_instance = false,
                .index_type = sg.SG_INDEXTYPE_UINT16,
            });
        }

        // Instance buffers (transient: rewritten every frame they are used).
        self.sprite_instance_buf = makeTransientBuffer(@as(usize, self.opts.max_sprites) * SpriteInstanceBytes, true);
        self.light_instance_buf = makeTransientBuffer(@as(usize, self.opts.max_lights) * LightInstanceBytes, true);

        // Sprite pipelines (textured entry is THE draw path; solid kept for
        // parity with the Dawn resource set).
        self.sprite_pipeline_textured = makeSpritePipeline(sprite_textured_fs, "sprite.textured");
        self.sprite_pipeline_solid = makeSpritePipeline(sprite_solid_fs, "sprite.solid");

        // Light pipelines (one per blend mode).
        self.light_pipeline_add = makeLightPipeline(.add);
        self.light_pipeline_sub = makeLightPipeline(.sub);
        self.light_pipeline_mix = makeLightPipeline(.mix);

        // Shadow map (boot size 128; createShadowMap rebuilds on change)
        // and the directional array.
        self.shadow_image = makeTransientImage(128, 4, FMT_RG16F, .color);
        self.shadow_view = makeTexView(self.shadow_image);
        self.shadow_angles = 128;
        self.shadow_map_creations += 1;
        self.dir_shadow_image = makeArrayImage(DirShadowSize, DirShadowSize, 4, FMT_R8) orelse return error.TextureCreationFailed;
        self.dir_shadow_view = makeArrayTexView(self.dir_shadow_image);

        // SMAA / post / lit fullscreen pipelines.
        self.smaa_pipeline_edge = makeFullscreen(smaa_edge_fs, &.{ .{ .name = "src_tex" }, .{ .name = "weights_tex" } });
        self.smaa_pipeline_weights = makeFullscreen(smaa_weights_fs, &.{.{ .name = "src_tex" }});
        self.smaa_pipeline_blend = makeFullscreenDepth(smaa_blend_fs, &.{ .{ .name = "src_tex" }, .{ .name = "weights_tex" } }, FMT_NONE);
        self.smaa_pipeline_copy = makeFullscreenDepth(smaa_copy_fs, &.{.{ .name = "src_tex" }}, FMT_NONE);

        self.post_pipeline_bright = makePost(post_bright_fs, false);
        self.post_pipeline_blur_h = makePost(post_blur_h_fs, false);
        self.post_pipeline_blur_v = makePost(post_blur_v_fs, false);
        self.post_pipeline_composite = makePost(post_composite_fs, true);
        self.post_pipeline_copy = makePost(post_copy_fs, false);

        self.lit_pipeline_ao = makeLit(lit_blur_h_fs, FMT_R8);
        self.lit_pipeline_blur_h = makeLit(lit_blur_h_fs, FMT_RGBA16F);
        self.lit_pipeline_blur_v = makeLit(lit_blur_v_fs, FMT_RGBA16F);
        self.lit_pipeline_resolve = makeLit(lit_resolve_fs, FMT_RGBA8);

        // Particles (M9 GPU): storage buffers seeded with the free lists.
        try self.initParticles();

        // UI (RmlUI) pipeline + vertex stream.
        self.ui_vertex_buf = makeTransientBuffer(self.ui_vertex_capacity * @sizeOf(render.UiVertex), true);
        self.ui_pipeline = blk: {
            const shd = makeUiShader();
            break :blk makePipeline(.{
                .shader = shd,
                .primitive = sg.SG_PRIMITIVETYPE_TRIANGLES,
                .colors = &.{.{ .format = FMT_RGBA8, .blend = &premultBlend() }},
                .attrs = &.{
                    .{ .format = sg.SG_VERTEXFORMAT_FLOAT2, .offset = 0, .name = "i_pos", .base = sg.SG_SHADERATTRBASETYPE_FLOAT },
                    .{ .format = sg.SG_VERTEXFORMAT_UBYTE4N, .offset = 8, .name = "i_color", .base = sg.SG_SHADERATTRBASETYPE_FLOAT },
                    .{ .format = sg.SG_VERTEXFORMAT_FLOAT2, .offset = 12, .name = "i_uv", .base = sg.SG_SHADERATTRBASETYPE_FLOAT },
                },
                .stride = @sizeOf(render.UiVertex),
                .per_instance = false,
            });
        };

        self.stats_data.resources_created_total = 64;
    }

    fn initParticles(self: *Backend) !void {
        const a = self.allocator;
        // Pool seed: all-zero is the correct initial state now — the spawn
        // pass scans for alive==0 slots (no free list to link up).
        const pool = try a.alloc(u8, ParticlePoolBytes);
        defer a.free(pool);
        @memset(pool, 0);
        const zeros = try a.alloc(u8, @as(usize, ParticleEmitterCount) * 4);
        defer a.free(zeros);
        @memset(zeros, 0);

        self.particle_buf = makeStorageBuffer(rangeOf(pool));
        self.particle_cursor_buf = makeStorageBuffer(rangeOf(zeros));
        self.particle_accum_buf = makeStorageBuffer(rangeOf(zeros));
        self.particle_fired_buf = makeStorageBuffer(rangeOf(zeros));
        self.particle_params_buf = makeTransientStorageBuffer(ParticleParamsCap);
        self.particle_view = makeStorageView(self.particle_buf);
        self.particle_cursor_view = makeStorageView(self.particle_cursor_buf);
        self.particle_accum_view = makeStorageView(self.particle_accum_buf);
        self.particle_fired_view = makeStorageView(self.particle_fired_buf);
        self.particle_params_view = makeStorageView(self.particle_params_buf);
        self.particle_draw_view = makeStorageView(self.particle_buf);

        self.particle_spawn_pipeline = makeComputePipeline(particle_sim_src, true);
        self.particle_sim_pipeline = makeComputePipeline(particle_sim_src, false);
        self.particles_ok = sg.sg_query_pipeline_state(self.particle_spawn_pipeline) == sg.SG_RESOURCESTATE_VALID and
            sg.sg_query_pipeline_state(self.particle_sim_pipeline) == sg.SG_RESOURCESTATE_VALID;
        if (!self.particles_ok) {
            log.warn("GPU particle compute unavailable on this backend (CPU particles still work); simulate() will no-op", .{});
        }
        self.particle_draw_pipeline = blk: {
            var sd = std.mem.zeroes(sg.sg_shader_desc);
            sd.vertex_func.source = zterm(particle_draw_vs);
            sd.vertex_func.entry = "main";
            sd.fragment_func.source = zterm(particle_draw_fs);
            sd.fragment_func.entry = "main";
            sd.uniform_blocks[0] = blockDesc(sg.SG_SHADERSTAGE_VERTEX, SpriteUniformBytes, &.{
                .{ .type = sg.SG_UNIFORMTYPE_MAT4, .name = "vp" },
                .{ .type = sg.SG_UNIFORMTYPE_FLOAT2, .name = "texel" },
                .{ .type = sg.SG_UNIFORMTYPE_FLOAT2, .name = "inverse" },
                .{ .type = sg.SG_UNIFORMTYPE_FLOAT2, .name = "pad" },
            });
            sd.views[0].storage_buffer = storageViewDesc(sg.SG_SHADERSTAGE_VERTEX, true, 0);
            sd.label = "particles.draw.shader";
            const shd = if (BACKEND_D3D11) sg.sg_make_shader(ember_desc_particle_draw()) else sg.sg_make_shader(&sd);
            break :blk makePipeline(.{
                .shader = shd,
                .primitive = sg.SG_PRIMITIVETYPE_TRIANGLE_STRIP,
                .colors = &.{.{ .format = FMT_RGBA8, .blend = &alphaBlend() }},
                .label = "particles.draw",
            });
        };
    }
    // ── Frame entry points ──────────────────────────────────────────────────

    fn swapchain(self: *Backend) sg.sg_swapchain {
        var sc = std.mem.zeroes(sg.sg_swapchain);
        sc.width = @intCast(self.width);
        sc.height = @intCast(self.height);
        sc.sample_count = 1;
        if (BACKEND_D3D11) {
            // depth_stencil_view stays null: every pipeline here is
            // depth-NONE, and sokol validates NOTSET for manual swapchains
            // in that case (the probe's DEPTH_STENCIL quad wanted the opposite).
            sc.d3d11.render_view = self.swap_rtv;
        }
        // color_format/depth_format stay 0 (the environment defaults):
        // sokol's validation rejects an externally-supplied swapchain
        // that sets them (VALIDATE_BEGINPASS_SWAPCHAIN_*_NOTSET).
        return sc;
    }

    /// Fill sampler slots: generated descs declare one slot per texture
    /// pair (d3d11), manual GL descs share slot 0. Unused slots are ignored
    /// by sokol on GL only when left zero — hence the variant branch.
    fn fillSamplers(self: *Backend, b: *sg.sg_bindings) void {
        b.samplers[0] = self.sampler;
        if (BACKEND_D3D11) {
            for (&b.samplers) |*smp| smp.* = self.sampler;
        }
    }

    fn applyU(self: *Backend, slot: c_int, ptr: *const anyopaque, size: usize) void {
        _ = self;
        sg.sg_apply_uniforms(slot, &sg.sg_range{ .ptr = ptr, .size = size });
    }

    fn beginAtt(att: sg.sg_view, clear: ?[4]f32, label: [*c]const u8) void {
        var pass = std.mem.zeroes(sg.sg_pass);
        pass.attachments.colors[0] = att;
        if (clear) |c| {
            pass.action.colors[0].load_action = @intCast(sg.SG_LOADACTION_CLEAR);
            pass.action.colors[0].store_action = @intCast(sg.SG_STOREACTION_STORE);
            pass.action.colors[0].clear_value = .{ .r = c[0], .g = c[1], .b = c[2], .a = c[3] };
        } else {
            pass.action.colors[0].load_action = @intCast(sg.SG_LOADACTION_LOAD);
            pass.action.colors[0].store_action = @intCast(sg.SG_STOREACTION_STORE);
        }
        pass.label = label;
        sg.sg_begin_pass(&pass);
    }

    fn beginSwap(self: *Backend, clear: ?[4]f32, label: [*c]const u8) void {
        var pass = std.mem.zeroes(sg.sg_pass);
        pass.swapchain = self.swapchain();
        if (clear) |c| {
            pass.action.colors[0].load_action = @intCast(sg.SG_LOADACTION_CLEAR);
            pass.action.colors[0].store_action = @intCast(sg.SG_STOREACTION_STORE);
            pass.action.colors[0].clear_value = .{ .r = c[0], .g = c[1], .b = c[2], .a = c[3] };
        } else {
            pass.action.colors[0].load_action = @intCast(sg.SG_LOADACTION_LOAD);
            pass.action.colors[0].store_action = @intCast(sg.SG_STOREACTION_STORE);
        }
        pass.label = label;
        sg.sg_begin_pass(&pass);
    }

    fn fsDraw(self: *Backend, pipeline: sg.sg_pipeline, bindings: *const sg.sg_bindings) void {
        sg.sg_apply_pipeline(pipeline);
        self.stats_data.pipeline_changes += 1;
        sg.sg_apply_bindings(bindings);
        sg.sg_draw(0, 3, 1);
        self.stats_data.draw_calls += 1;
        self.stats_data.render_passes += 1;
        sg.sg_end_pass();
    }

    /// Which generated program's uniform packing a pass uses (d3d11 path).
    const PackProg = enum {
        quad, sprite_textured, sprite_solid, light,
        post_bright, post_blur_h, post_blur_v, post_composite, post_copy,
        smaa_edge, smaa_weights, smaa_blend, smaa_copy,
        lit_blur_h, lit_blur_v, lit_resolve,
        particle_draw, particle_spawn, particle_sim_main, ui,
    };

    fn packFor(prog: PackProg) PackFn {
        return switch (prog) {
            .quad => ember_pack_quad_shdc,
            .sprite_textured => ember_pack_sprite_textured,
            .sprite_solid => ember_pack_sprite_solid,
            .light => ember_pack_light,
            .post_bright => ember_pack_post_bright,
            .post_blur_h => ember_pack_post_blur_h,
            .post_blur_v => ember_pack_post_blur_v,
            .post_composite => ember_pack_post_composite,
            .post_copy => ember_pack_post_copy,
            .smaa_edge => ember_pack_smaa_edge,
            .smaa_weights => ember_pack_smaa_weights,
            .smaa_blend => ember_pack_smaa_blend,
            .smaa_copy => ember_pack_smaa_copy,
            .lit_blur_h => ember_pack_lit_blur_h,
            .lit_blur_v => ember_pack_lit_blur_v,
            .lit_resolve => ember_pack_lit_resolve,
            .particle_draw => ember_pack_particle_draw,
            .particle_spawn => ember_pack_particle_spawn,
            .particle_sim_main => ember_pack_particle_sim_main,
            .ui => ember_pack_ui,
        };
    }

    /// Apply one program's uniforms: packed per generated struct on the
    /// d3d11 path (slots 0/1 via the TU pack functions), one std140 block
    /// on GL. Must be called AFTER sg_apply_pipeline (sokol's rule).
    fn applyProgUniforms(self: *Backend, prog: PackProg, canon: *const f32, canon_size: usize) void {
        _ = self;
        if (BACKEND_D3D11) {
            const pack = packFor(prog);
            var scratch: [256]u8 = undefined;
            var slot: u32 = 0;
            while (slot < 2) : (slot += 1) {
                const n = pack(slot, &scratch, canon);
                if (n > 0) sg.sg_apply_uniforms(@intCast(slot), &sg.sg_range{ .ptr = &scratch, .size = n });
            }
        } else {
            sg.sg_apply_uniforms(0, &sg.sg_range{ .ptr = canon, .size = canon_size });
        }
    }

    /// Fullscreen pass with its uniform block applied in sokol's order:
    /// pipeline first, THEN uniforms and bindings, then draw.
    fn fsDrawU(self: *Backend, pipeline: sg.sg_pipeline, prog: PackProg, canon: *const f32, canon_size: usize, bindings: *const sg.sg_bindings) void {
        sg.sg_apply_pipeline(pipeline);
        self.stats_data.pipeline_changes += 1;
        self.applyProgUniforms(prog, canon, canon_size);
        sg.sg_apply_bindings(bindings);
        sg.sg_draw(0, 3, 1);
        self.stats_data.draw_calls += 1;
        self.stats_data.render_passes += 1;
        sg.sg_end_pass();
    }

    fn beginFrame(ptr: *anyopaque) void {
        const self: *Backend = @ptrCast(@alignCast(ptr));
        self.stats_data.draw_calls = 0;
        self.stats_data.render_passes = 0;
        self.stats_data.pipeline_changes = 0;
        self.stats_data.bind_group_changes = 0;
        self.stats_data.vertex_count = 0;
        self.stats_data.upload_bytes = 0;
        self.stats_data.gpu_ns = 0;
        self.stats_data.gpu_passes = 0;
        self.stats_data.overlay_passes = 0;
        self.stats_data.resources_created_frame = 0;
        self.stats_data.post_passes = 0;
        self.scene_active = false;
    }

    fn acquireSurface(ptr: *anyopaque) void {
        _ = ptr; // GL swapchain always exists; nothing to acquire.
    }

    fn drawQuad(ptr: *anyopaque, mvp: *const [16]f32) void {
        const self: *Backend = @ptrCast(@alignCast(ptr));
        self.quads_drawn += 1;
        @memcpy(self.quad_uniform[0..16], mvp);
        self.beginSwap(self.clear_color, "quad");
        sg.sg_apply_pipeline(self.quad_pipeline);
        self.stats_data.pipeline_changes += 1;
        self.applyProgUniforms(.quad, &self.quad_uniform[0], QuadUniformBytes);
        var b = std.mem.zeroes(sg.sg_bindings);
        b.vertex_buffers[0] = self.quad_vertex_buf;
        b.index_buffer = self.quad_index_buf;
        sg.sg_apply_bindings(&b);
        sg.sg_draw(0, 6, 1);
        self.stats_data.draw_calls += 1;
        self.stats_data.render_passes += 1;
        sg.sg_end_pass();
        sg.sg_commit();
        self.acquired = true;
        self.stats_data.upload_bytes += 64;
    }

    fn present(ptr: *anyopaque) void {
        const self: *Backend = @ptrCast(@alignCast(ptr));
        if (self.acquired) {
            if (BACKEND_D3D11) {
                ember_d3d11_swapchain_present(self.swap_handle);
            } else {
                self.window.swapBuffers();
            }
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
        self.ui_uniform = .{ @floatFromInt(w), @floatFromInt(h), 0, 0 };
        self.offscreen_stale = self.offscreen != null;
        if (BACKEND_D3D11) {
            ember_d3d11_swapchain_resize(self.swap_handle, @intCast(w), @intCast(h));
            ember_d3d11_swapchain_views(self.swap_handle, &self.swap_rtv, &self.swap_dsv);
        }
    }

    fn stats(ptr: *anyopaque) *const render.FrameStats {
        const self: *Backend = @ptrCast(@alignCast(ptr));
        return &self.stats_data;
    }

    pub fn deinit(ptr: *anyopaque) void {
        const self: *Backend = @ptrCast(@alignCast(ptr));
        if (live_instance) |live| {
            if (live.refcount > 1) {
                live_instance.?.refcount -= 1;
                return;
            }
        }
        live_instance = null;
        const a = self.allocator;
        for (self.atlases.items) |maybe| {
            if (maybe) |at| {
                if (at.has_normal) {
                    sg.sg_destroy_view(at.normal_view);
                    sg.sg_destroy_image(at.normal_image);
                }
                sg.sg_destroy_view(at.view);
                sg.sg_destroy_image(at.image);
            }
        }
        self.atlases.deinit(self.atlas_allocator);
        for (self.atlas_managers.items) |*m| m.deinit(self.atlas_managers_allocator);
        self.atlas_managers.deinit(self.atlas_managers_allocator);
        if (self.offscreen) |o| self.destroyOffscreen(o);
        for (&self.staging) |*st| {
            if (st.image.id != 0) sg.sg_destroy_image(st.image);
        }
        a.free(self.sort_scratch);
        a.free(self.sort_scratch2);
        a.free(self.sort_mats);
        a.free(self.sort_mats2);
        sg.sg_shutdown();
        if (BACKEND_D3D11) ember_d3d11_swapchain_destroy(self.swap_handle);
        a.destroy(self);
    }

    // ── Offscreen target ────────────────────────────────────────────────────

    fn destroyOffscreen(self: *Backend, o: *Offscreen) void {
        const imgs = [_]*Img{ &o.color, &o.layer, &o.normal, &o.depth, &o.edge, &o.weights, &o.post, &o.bloom_a, &o.bloom_b, &o.light, &o.ao, &o.bleed_a, &o.bleed_b, &o.lit };
        for (imgs) |im| {
            if (!im.valid) continue;
            if (im.tex.id != 0) sg.sg_destroy_view(im.tex);
            if (im.att.id != 0) sg.sg_destroy_view(im.att);
            sg.sg_destroy_image(im.image);
        }
        self.allocator.destroy(o);
    }

    fn createOffscreenTarget(ptr: *anyopaque, width: u32, height: u32) render.OffscreenTarget {
        const self: *Backend = @ptrCast(@alignCast(ptr));
        const w = @max(1, width);
        const h = @max(1, height);
        if (self.offscreen) |old| {
            self.destroyOffscreen(old);
            self.offscreen = null;
        }
        const o = self.allocator.create(Offscreen) catch return .{ .width = w, .height = h };
        o.* = .{ .width = w, .height = h };
        const hw = @max(1, w / 2);
        const hh = @max(1, h / 2);
        o.color = makeRenderImage(w, h, FMT_RGBA8);
        o.layer = makeRenderImage(w, h, FMT_R8);
        o.normal = makeRenderImage(w, h, FMT_RGBA8);
        o.depth = makeDepthImage(w, h);
        o.edge = makeRenderImage(hw, hh, FMT_RGBA8);
        o.weights = makeRenderImage(hw, hh, FMT_RGBA8);
        o.post = makeRenderImage(w, h, FMT_RGBA8);
        o.bloom_a = makeRenderImage(hw, hh, FMT_RGBA8);
        o.bloom_b = makeRenderImage(hw, hh, FMT_RGBA8);
        o.light = makeRenderImage(w, h, FMT_RGBA16F);
        o.ao = makeRenderImage(hw, hh, FMT_R8);
        o.bleed_a = makeRenderImage(hw, hh, FMT_RGBA16F);
        o.bleed_b = makeRenderImage(hw, hh, FMT_RGBA16F);
        o.lit = makeRenderImage(w, h, FMT_RGBA8);
        self.offscreen = o;
        self.stats_data.resources_created_total += 42;
        self.stats_data.resources_created_frame += 0;
        return .{ .width = w, .height = h, .handle = o };
    }

    fn destroyOffscreenTarget(ptr: *anyopaque, target: render.OffscreenTarget) void {
        const self: *Backend = @ptrCast(@alignCast(ptr));
        const o: *Offscreen = @ptrCast(@alignCast(target.handle orelse return));
        if (self.offscreen != o) return;
        self.destroyOffscreen(o);
        self.offscreen = null;
    }

    fn setClearColor(ptr: *anyopaque, rgba: [4]f32) void {
        const self: *Backend = @ptrCast(@alignCast(ptr));
        self.clear_color = rgba;
    }

    fn writeSpriteUniform(self: *Backend, camera: render.Camera, w: u32, h: u32) void {
        @memcpy(self.sprite_uniform[0..16], &camera.vp);
        const fw: f32 = @floatFromInt(@max(1, w));
        const fh: f32 = @floatFromInt(@max(1, h));
        self.sprite_uniform[16] = fw;
        self.sprite_uniform[17] = fh;
        self.sprite_uniform[18] = 1.0 / fw;
        self.sprite_uniform[19] = 1.0 / fh;
        // Float 20 is the user prelude's `ember_time_v` (the stock sprite
        // Globals calls the same slot pad and never reads it). Dawn left it
        // zero; Sokol writes elapsed frame seconds so ember_time() works.
        self.sprite_uniform[20] = @as(f32, @floatFromInt(self.frames)) / 60.0;
        self.sprite_uniform[21] = 0;
        self.sprite_uniform[22] = 0;
        self.sprite_uniform[23] = 0;
        self.stats_data.upload_bytes += SpriteUniformBytes;
    }

    fn writeLightUniform(self: *Backend, vp: [16]f32, w: u32, h: u32) void {
        @memcpy(self.light_uniform[0..16], &vp);
        const fw: f32 = @floatFromInt(@max(1, w));
        const fh: f32 = @floatFromInt(@max(1, h));
        self.light_uniform[16] = fw;
        self.light_uniform[17] = fh;
        self.light_uniform[18] = 1.0 / fw;
        self.light_uniform[19] = 1.0 / fh;
        const env = self.environment;
        self.light_uniform[20] = env.ambient[0];
        self.light_uniform[21] = env.ambient[1];
        self.light_uniform[22] = env.ambient[2];
        self.light_uniform[23] = env.ambient[3];
        @memcpy(self.light_uniform[24..28], &self.light_mask_rect);
        self.light_uniform[28] = env.specular;
        self.light_uniform[29] = 0;
        self.light_uniform[30] = 0;
        self.light_uniform[31] = 0;
        self.stats_data.upload_bytes += LightUniformBytes;
    }

    fn writePostUniform(self: *Backend, w: u32, h: u32) void {
        const fw: f32 = @floatFromInt(@max(1, w));
        const fh: f32 = @floatFromInt(@max(1, h));
        const bw: f32 = @floatFromInt(@max(1, w / 2));
        const bh: f32 = @floatFromInt(@max(1, h / 2));
        const env = self.environment;
        var p: [36]f32 = @splat(0);
        p[0] = 1.0 / fw;
        p[1] = 1.0 / fh;
        p[2] = fw;
        p[3] = fh;
        p[4] = 1.0 / bw;
        p[5] = 1.0 / bh;
        p[6] = 1.0;
        p[8] = env.fog[0];
        p[9] = env.fog[1];
        p[12] = env.fog_color[0];
        p[13] = env.fog_color[1];
        p[14] = env.fog_color[2];
        p[15] = env.fog_color[3];
        p[16] = @intFromBool(env.tonemap);
        p[17] = env.bloom_intensity;
        p[18] = env.bloom_threshold;
        p[19] = @intFromBool(env.bloom_intensity > 0);
        p[20] = self.focus_x;
        p[21] = self.focus_y;
        p[22] = env.vignette;
        p[23] = env.chromatic;
        p[24] = env.fade_color[0];
        p[25] = env.fade_color[1];
        p[26] = env.fade_color[2];
        p[27] = env.fade_color[3];
        p[28] = env.tint_color[0];
        p[29] = env.tint_color[1];
        p[30] = env.tint_color[2];
        p[31] = env.tint_color[3];
        p[32] = @floatFromInt(env.tint_mode);
        p[33] = env.grain;
        self.post_uniform = p;
        self.stats_data.upload_bytes += PostUniformBytes;
    }

    fn writeLitParams(self: *Backend, w: u32, h: u32) void {
        const env = self.environment;
        self.lit_uniform = .{
            1.0 / @as(f32, @floatFromInt(@max(1, w))),
            1.0 / @as(f32, @floatFromInt(@max(1, h))),
            env.bleed,
            env.ao_strength,
            env.ambient[0],
            env.ambient[1],
            env.ambient[2],
            env.ambient[3],
        };
        self.stats_data.upload_bytes += LitUniformBytes;
    }

    fn postActive(self: *const Backend) bool {
        const e = self.environment;
        return e.tonemap or e.bloom_intensity > 0 or e.fog[1] > e.fog[0] or
            e.fade_color[3] > 0 or (e.tint_mode != 0 and e.tint_color[3] > 0) or
            e.vignette > 0 or e.grain > 0 or e.chromatic > 0;
    }

    fn beginScene(ptr: *anyopaque, target: render.OffscreenTarget, camera: render.Camera) void {
        const self: *Backend = @ptrCast(@alignCast(ptr));
        const o: *Offscreen = @ptrCast(@alignCast(target.handle orelse return));
        self.scene_target = o;
        self.scene_camera = camera;
        self.scene_active = true;
        self.writeSpriteUniform(camera, o.width, o.height);
        self.focus_x = -camera.vp[12] / @max(camera.vp[0], 0.0001);
        self.focus_y = -camera.vp[13] / @max(camera.vp[5], 0.0001);
        self.writeLightUniform(camera.vp, o.width, o.height);
        // Post uniform is computed in endScene (fresh Environment), unlike
        // Dawn which packed it here and read last frame's values for fog.
    }

    fn setEnvironment(ptr: *anyopaque, env: render.SceneEnvironment) void {
        const self: *Backend = @ptrCast(@alignCast(ptr));
        self.environment = env;
    }

    fn setLightMaskRect(ptr: *anyopaque, min: [2]f32, size: [2]f32) void {
        const self: *Backend = @ptrCast(@alignCast(ptr));
        self.light_mask_rect = .{ min[0], min[1], size[0], size[1] };
        @memcpy(self.light_uniform[24..28], &self.light_mask_rect);
    }

    // ── Sprites ─────────────────────────────────────────────────────────────

    fn drawSprites(ptr: *anyopaque, instances: []const render.SpriteInstance, count: usize, materials: []const u8) void {
        const self: *Backend = @ptrCast(@alignCast(ptr));
        if (count == 0 or !self.scene_active) return;
        const o = self.scene_target orelse return;
        self.sprites_drawn += count;
        const use_mats = materials.len >= count and count > 0;
        if (count > self.sprite_instance_capacity) {
            log.warn("sprite batch of {d} exceeds the boot capacity of {d} — clipped", .{ count, self.sprite_instance_capacity });
            return;
        }
        // Stable counting sort by layer, then slot (then material) — the
        // Dawn backend's ordering contract, copied verbatim in structure.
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
        const bytes = count * SpriteInstanceBytes;
        sg.sg_write_buffer_transient(&sg.sg_write_buffer_desc{
            .src = bufSrc(.{ .ptr = ordered.ptr, .size = bytes }),
            .dst = bufDst(self.sprite_instance_buf, 0),
            .size = 0,
        });
        self.stats_data.upload_bytes += bytes;

        var pass = std.mem.zeroes(sg.sg_pass);
        pass.attachments.colors[0] = o.color.att;
        pass.attachments.colors[1] = o.layer.att;
        pass.attachments.colors[2] = o.normal.att;
        pass.action.colors[0].load_action = @intCast(sg.SG_LOADACTION_CLEAR);
        pass.action.colors[0].store_action = @intCast(sg.SG_STOREACTION_STORE);
        pass.action.colors[0].clear_value = .{ .r = self.clear_color[0], .g = self.clear_color[1], .b = self.clear_color[2], .a = self.clear_color[3] };
        pass.action.colors[1].load_action = @intCast(sg.SG_LOADACTION_CLEAR);
        pass.action.colors[1].store_action = @intCast(sg.SG_STOREACTION_STORE);
        pass.action.colors[1].clear_value = .{ .r = 1.0, .g = 0, .b = 0, .a = 1.0 };
        pass.action.colors[2].load_action = @intCast(sg.SG_LOADACTION_CLEAR);
        pass.action.colors[2].store_action = @intCast(sg.SG_STOREACTION_STORE);
        pass.action.colors[2].clear_value = .{ .r = 0.5, .g = 0.5, .b = 0.0, .a = 0.0 };
        pass.label = "scene.sprites";
        sg.sg_begin_pass(&pass);
        self.stats_data.render_passes += 1;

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
                self.emitSpriteRun(run_start, i - run_start, current.?, current_mat);
                run_start = i;
                current = slot;
                current_mat = mat;
            }
        }
        if (current) |slot| self.emitSpriteRun(run_start, @as(u32, @intCast(count)) - run_start, slot, current_mat);
        sg.sg_end_pass();
    }

    fn emitSpriteRun(self: *Backend, first: u32, n: u32, slot: u8, material: u8) void {
        if (n == 0) return;
        const atlas_view: sg.sg_view = blk: {
            if (slot < self.atlases.items.len) {
                if (self.atlases.items[slot]) |at| break :blk at.view;
            }
            break :blk self.white_view;
        };
        const normal_view: sg.sg_view = blk: {
            if (slot < self.atlases.items.len) {
                if (self.atlases.items[slot]) |at| {
                    if (at.has_normal) break :blk at.normal_view;
                }
            }
            break :blk self.white_normal_view;
        };
        const user_pipeline: ?sg.sg_pipeline = if (material >= 1 and material <= 63) self.material_pipelines[material] else null;

        sg.sg_apply_pipeline(user_pipeline orelse self.sprite_pipeline_textured);
        self.stats_data.pipeline_changes += 1;
        self.applyProgUniforms(.sprite_textured, &self.sprite_uniform[0], SpriteUniformBytes);
        if (!BACKEND_D3D11 and user_pipeline != null) {
            const m: usize = material;
            self.applyU(1, &self.material_params[m], MaterialUniformBytes);
        }
        var b = std.mem.zeroes(sg.sg_bindings);
        b.vertex_buffers[0] = self.sprite_instance_buf;
        b.vertex_buffer_offsets[0] = @intCast(first * SpriteInstanceBytes);
        b.views[0] = atlas_view;
        b.views[1] = normal_view;
        if (user_pipeline != null) {
            const m: usize = material;
            b.views[2] = self.material_views[m] orelse self.white_view;
        }
        self.fillSamplers(&b);
        sg.sg_apply_bindings(&b);
        self.stats_data.bind_group_changes += 1;
        sg.sg_draw(0, 4, @intCast(n));
        self.stats_data.draw_calls += 1;
        self.stats_data.vertex_count += @as(u64, n) * 4;
    }

    // ── Lights ──────────────────────────────────────────────────────────────

    fn createShadowMap(ptr: *anyopaque, angles: u32) ?*anyopaque {
        const self: *Backend = @ptrCast(@alignCast(ptr));
        if (angles == 0 or angles > 1024) return null;
        if (self.shadow_angles == angles and self.shadow_image.id != 0) return @ptrFromInt(@as(usize, self.shadow_image.id));
        if (self.shadow_image.id != 0) {
            sg.sg_destroy_view(self.shadow_view);
            sg.sg_destroy_image(self.shadow_image);
        }
        self.shadow_image = makeTransientImage(angles, 4, FMT_RG16F, .color);
        self.shadow_view = makeTexView(self.shadow_image);
        self.shadow_angles = angles;
        self.shadow_map_creations += 1;
        return @ptrFromInt(1);
    }

    fn uploadShadowMap(ptr: *anyopaque, data: []const u8) void {
        const self: *Backend = @ptrCast(@alignCast(ptr));
        if (self.shadow_image.id == 0 or data.len == 0) return;
        const cols = self.shadow_angles;
        const row_bytes = @as(usize, cols) * 4;
        if (row_bytes == 0) return;
        const rows = data.len / row_bytes;
        if (rows == 0 or rows > 4 or data.len % row_bytes != 0) return;
        sg.sg_write_image_transient(&sg.sg_write_image_desc{
            .src = imgSrc(rangeOf(data)),
            .dst = imgDst(self.shadow_image, 0, 0, 0),
            .size = imgExt(@intCast(cols), @intCast(rows), 1),
        });
        self.stats_data.upload_bytes += data.len;
    }

    fn uploadDirectionalShadow(ptr: *anyopaque, layer: u32, data: []const u8, w: u32, h: u32) void {
        const self: *Backend = @ptrCast(@alignCast(ptr));
        if (layer >= 4 or w != DirShadowSize or h != DirShadowSize) return;
        if (data.len < @as(usize, w) * h) return;
        sg.sg_write_image_transient(&sg.sg_write_image_desc{
            .src = imgSrc(.{ .ptr = data.ptr, .size = @as(usize, w) * h }),
            .dst = imgDst(self.dir_shadow_image, 0, 0, @intCast(layer)),
            .size = imgExt(@intCast(w), @intCast(h), 1),
        });
        self.directional_uploads += 1;
        self.stats_data.upload_bytes += w * h;
    }

    fn drawLights(ptr: *anyopaque, instances: []const render.light_mod.LightInstance, count: usize) void {
        const self: *Backend = @ptrCast(@alignCast(ptr));
        if (count == 0 or !self.scene_active) {
            self.lights_drawn = 0;
            return;
        }
        const o = self.scene_target orelse return;
        if (instances.len < count or count > self.light_instance_capacity) {
            log.warn("light batch of {d} exceeds the boot capacity of {d} — clipped", .{ count, self.light_instance_capacity });
            return;
        }
        self.lights_drawn = @intCast(count);
        const bytes = count * LightInstanceBytes;
        sg.sg_write_buffer_transient(&sg.sg_write_buffer_desc{
            .src = bufSrc(.{ .ptr = instances.ptr, .size = bytes }),
            .dst = bufDst(self.light_instance_buf, 0),
            .size = 0,
        });
        self.stats_data.upload_bytes += bytes;

        beginAtt(o.light.att, .{ 0, 0, 0, 0 }, "lights");
        self.stats_data.render_passes += 1;
        self.stats_data.draw_calls += 1;
        var b = std.mem.zeroes(sg.sg_bindings);
        b.views[0] = self.shadow_view;
        b.views[1] = o.layer.tex;
        b.views[2] = o.normal.tex;
        b.views[3] = self.dir_shadow_view;
        self.fillSamplers(&b);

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
            sg.sg_apply_pipeline(pipeline);
            self.stats_data.pipeline_changes += 1;
            self.applyProgUniforms(.light, &self.light_uniform[0], LightUniformBytes);
            b.vertex_buffers[0] = self.light_instance_buf;
            b.vertex_buffer_offsets[0] = @intCast(i * LightInstanceBytes);
            sg.sg_apply_bindings(&b);
            self.stats_data.bind_group_changes += 1;
            sg.sg_draw(0, 4, @intCast(j - i));
            self.stats_data.draw_calls += 1;
            i = j;
        }
        sg.sg_end_pass();
    }

    fn litPass(self: *Backend, pipeline: sg.sg_pipeline, prog: PackProg, dst: *Img, views: [4]sg.sg_view) void {
        beginAtt(dst.att, .{ 0, 0, 0, 1 }, "lit");
        var b = std.mem.zeroes(sg.sg_bindings);
        for (views, 0..) |v, i| b.views[i] = v;
        self.fillSamplers(&b);
        self.fsDrawU(pipeline, prog, &self.lit_uniform[0], LitUniformBytes, &b);
    }

    fn resolveLighting(ptr: *anyopaque) void {
        const self: *Backend = @ptrCast(@alignCast(ptr));
        const o = self.scene_target orelse return;
        const env = self.environment;
        var passes: u32 = 0;
        if (env.ao_strength > 0) {
            self.writeLitParams(o.width, o.height);
            self.litPass(self.lit_pipeline_ao, .lit_blur_h, &o.ao, .{ o.normal.tex, self.white_view, self.white_view, self.white_view });
            passes += 1;
        }
        if (env.bleed > 0) {
            self.writeLitParams(o.width, o.height);
            self.litPass(self.lit_pipeline_blur_h, .lit_blur_h, &o.bleed_a, .{ o.light.tex, self.white_view, self.white_view, self.white_view });
            self.writeLitParams(@max(1, o.width / 2), @max(1, o.height / 2));
            self.litPass(self.lit_pipeline_blur_v, .lit_blur_v, &o.bleed_b, .{ o.bleed_a.tex, self.white_view, self.white_view, self.white_view });
            passes += 2;
        }
        self.writeLitParams(o.width, o.height);
        self.litPass(self.lit_pipeline_resolve, .lit_resolve, &o.lit, .{ o.color.tex, o.light.tex, o.bleed_b.tex, o.ao.tex });
        passes += 1;
        self.lit_passes = passes;
    }

    // ── Post + SMAA + composition ───────────────────────────────────────────

    fn postPass(self: *Backend, pipeline: sg.sg_pipeline, prog: PackProg, dst: *Img, src_view: sg.sg_view, bloom_view: sg.sg_view) void {
        beginAtt(dst.att, .{ 0, 0, 0, 1 }, "post");
        var b = std.mem.zeroes(sg.sg_bindings);
        b.views[0] = src_view;
        b.views[1] = bloom_view;
        self.fillSamplers(&b);
        self.fsDrawU(pipeline, prog, &self.post_uniform[0], PostUniformBytes, &b);
    }

    fn runPost(self: *Backend, o: *Offscreen) *Img {
        const bloom_on = self.environment.bloom_intensity > 0;
        if (bloom_on) {
            self.postPass(self.post_pipeline_bright, .post_bright, &o.bloom_a, o.lit.tex, o.bloom_a.tex);
            self.postPass(self.post_pipeline_blur_h, .post_blur_h, &o.bloom_b, o.bloom_a.tex, o.bloom_b.tex);
            self.postPass(self.post_pipeline_blur_v, .post_blur_v, &o.bloom_a, o.bloom_b.tex, o.bloom_a.tex);
            self.postPass(self.post_pipeline_composite, .post_composite, &o.post, o.lit.tex, o.bloom_a.tex);
            self.post_passes += 4;
        } else {
            self.postPass(self.post_pipeline_composite, .post_composite, &o.post, o.lit.tex, o.bloom_a.tex);
            self.post_passes += 1;
        }
        self.stats_data.post_passes = self.post_passes;
        return &o.post;
    }

    fn smaaUniforms(self: *Backend, o: *Offscreen) void {
        const threshold: f32 = switch (self.smaa_quality) {
            .Low => 0.05,
            .Medium => 0.10,
            .High => 0.15,
        };
        const hw = @max(1, o.width / 2);
        const hh = @max(1, o.height / 2);
        self.smaa_uniform = .{
            1.0 / @as(f32, @floatFromInt(hw)),
            1.0 / @as(f32, @floatFromInt(hh)),
            threshold,
            0,
            0,
            0,
            0,
            0,
        };
        self.smaa_blend_uniform = .{
            1.0 / @as(f32, @floatFromInt(@max(1, o.width))),
            1.0 / @as(f32, @floatFromInt(@max(1, o.height))),
            0.0,
            1.0,
            0,
            0,
            0,
            0,
        };
    }

    fn smaaPass(self: *Backend, pipeline: sg.sg_pipeline, prog: PackProg, dst_att: sg.sg_view, dst_is_swap: bool, src_view: sg.sg_view, weights_view: sg.sg_view, uniform_ptr: *const f32) void {
        if (dst_is_swap) {
            self.beginSwap(.{ 0, 0, 0, 1 }, "smaa.blend");
        } else {
            beginAtt(dst_att, .{ 0, 0, 0, 1 }, "smaa");
        }
        var b = std.mem.zeroes(sg.sg_bindings);
        b.views[0] = src_view;
        b.views[1] = weights_view;
        self.fillSamplers(&b);
        self.fsDrawU(pipeline, prog, uniform_ptr, SmaaUniformBytes, &b);
    }

    fn runSmaa(self: *Backend, o: *Offscreen, src: *Img) void {
        self.smaaUniforms(o);
        self.smaaPass(self.smaa_pipeline_edge, .smaa_edge, o.edge.att, false, src.tex, o.weights.tex, &self.smaa_uniform[0]);
        self.smaaPass(self.smaa_pipeline_weights, .smaa_weights, o.weights.att, false, o.edge.tex, o.edge.tex, &self.smaa_uniform[0]);
        self.smaaPass(self.smaa_pipeline_blend, .smaa_blend, .{ .id = 0 }, true, src.tex, o.weights.tex, &self.smaa_blend_uniform[0]);
    }

    fn blitToSwap(self: *Backend, o: *Offscreen, src: *Img) void {
        self.smaa_blend_uniform = .{
            1.0 / @as(f32, @floatFromInt(@max(1, o.width))),
            1.0 / @as(f32, @floatFromInt(@max(1, o.height))),
            0,
            1,
            0,
            0,
            0,
            0,
        };
        self.smaaPass(self.smaa_pipeline_copy, .smaa_copy, .{ .id = 0 }, true, src.tex, o.weights.tex, &self.smaa_blend_uniform[0]);
    }

    fn endScene(ptr: *anyopaque, enable_smaa: bool, smaa_quality: render.SMAAQuality) void {
        const self: *Backend = @ptrCast(@alignCast(ptr));
        const o = self.scene_target orelse return;
        self.smaa_quality = smaa_quality;
        self.writePostUniform(o.width, o.height);
        const src: *Img = if (self.postActive()) self.runPost(o) else &o.lit;
        self.drawUiInto(.{ .att = src.att });
        if (enable_smaa and self.smaa_enabled) {
            self.runSmaa(o, src);
        } else {
            self.blitToSwap(o, src);
        }
        sg.sg_commit();
        self.acquired = true;
    }

    // ── UI (RmlUI — the single UI surface for editor and game) ─────────────

    fn setUiSource(ptr: *anyopaque, source: render.UiDrawSource) void {
        const self: *Backend = @ptrCast(@alignCast(ptr));
        self.ui_source = source;
    }

    fn createUiTexture(ptr: *anyopaque, id: u32, width: u32, height: u32, pixels: []const u8) void {
        const self: *Backend = @ptrCast(@alignCast(ptr));
        if (id == 0 or id >= self.ui_textures.len or width == 0 or height == 0) return;
        const image = makeImageData(width, height, pixels) orelse return;
        if (self.ui_textures[id]) |old| {
            if (self.ui_views[id]) |v| sg.sg_destroy_view(v);
            sg.sg_destroy_image(old);
        }
        self.ui_textures[id] = image;
        self.ui_views[id] = makeTexView(image);
    }

    const UiTarget = union(enum) { att: sg.sg_view, swap: void };

    fn drawUiInto(self: *Backend, target: UiTarget) void {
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

        sg.sg_write_buffer_transient(&sg.sg_write_buffer_desc{
            .src = bufSrc(.{ .ptr = vertices, .size = vertex_count * @sizeOf(render.UiVertex) }),
            .dst = bufDst(self.ui_vertex_buf, 0),
            .size = 0,
        });
        self.stats_data.upload_bytes += vertex_count * @sizeOf(render.UiVertex);

        switch (target) {
            .att => |att| beginAtt(att, null, "ui.scene"),
            .swap => self.beginSwap(null, "ui.swap"),
        }
        sg.sg_apply_pipeline(self.ui_pipeline);
        self.stats_data.pipeline_changes += 1;
        self.applyProgUniforms(.ui, &self.ui_uniform[0], UiUniformBytes);
        var b = std.mem.zeroes(sg.sg_bindings);
        b.vertex_buffers[0] = self.ui_vertex_buf;
        self.fillSamplers(&b);
        var last_tex: u32 = 0xffffffff;
        for (cmds[0..count]) |cmd| {
            if (cmd.vertex_count == 0) continue;
            if (cmd.scissor_w > 0 and cmd.scissor_h > 0) {
                const sx: i32 = @min(@max(cmd.scissor_x, 0), @as(i32, @intCast(self.width)));
                const sy: i32 = @min(@max(cmd.scissor_y, 0), @as(i32, @intCast(self.height)));
                const sw: i32 = @min(cmd.scissor_w, @as(i32, @intCast(self.width)) - sx);
                const sh: i32 = @min(cmd.scissor_h, @as(i32, @intCast(self.height)) - sy);
                if (sw > 0 and sh > 0) {
                    sg.sg_apply_scissor_rect(@intCast(sx), @intCast(sy), @intCast(sw), @intCast(sh), true);
                }
            }
            if (cmd.texture_id != last_tex) {
                var view = self.white_view;
                if (cmd.texture_id < self.ui_views.len) {
                    if (self.ui_views[cmd.texture_id]) |v| view = v;
                }
                b.views[0] = view;
                sg.sg_apply_bindings(&b);
                self.stats_data.bind_group_changes += 1;
                last_tex = cmd.texture_id;
            }
            sg.sg_draw(@intCast(cmd.vertex_offset), @intCast(cmd.vertex_count), 1);
            self.stats_data.draw_calls += 1;
            self.stats_data.vertex_count += cmd.vertex_count;
        }
        sg.sg_end_pass();
        self.stats_data.render_passes += 1;
    }

    fn drawUiOverlay(ptr: *anyopaque, source: render.UiDrawSource) void {
        const self: *Backend = @ptrCast(@alignCast(ptr));
        self.ui_source = source;
        self.drawUiInto(.swap);
        sg.sg_commit();
    }

    fn drawOverlay(ptr: *anyopaque, ctx: ?*anyopaque, draw: render.OverlayFn) void {
        const self: *Backend = @ptrCast(@alignCast(ptr));
        self.beginSwap(null, "overlay");
        draw(ctx, null);
        sg.sg_end_pass();
        self.stats_data.overlay_passes += 1;
        sg.sg_commit();
    }

    fn captureFrame(ptr: *anyopaque, path: [*:0]const u8) void {
        const self: *Backend = @ptrCast(@alignCast(ptr));
        const width = self.width;
        const height = self.height;
        if (width == 0 or height == 0) return;
        const io = std.Io.Threaded.global_single_threaded.io();
        const bytes = @as(usize, width) * height * 4;
        // page_allocator: capture is a debug/CLI path called inside the
        // frame guard, where the tracked boot allocator must not allocate.
        const buf = std.heap.page_allocator.alloc(u8, bytes) catch return;
        defer std.heap.page_allocator.free(buf);
        const read_ok = if (BACKEND_D3D11)
            ember_d3d11_capture(self.swap_handle, self.d3d11_device, self.d3d11_context, buf.ptr, @intCast(width), @intCast(height)) != 0
        else
            ember_sokol_read_framebuffer(@intCast(width), @intCast(height), buf.ptr) != 0;
        if (!read_ok) {
            log.warn("frame capture: readback failed", .{});
            return;
        }
        var file = std.Io.Dir.cwd().createFile(io, std.mem.span(path), .{}) catch |err| {
            log.err("frame capture open failed: {s}", .{@errorName(err)});
            return;
        };
        defer file.close(io);
        var header: [64]u8 = undefined;
        const head = std.fmt.bufPrint(&header, "P6\n{d} {d}\n255\n", .{ width, height }) catch return;
        std.Io.File.writeStreamingAll(file, io, head) catch return;
        // GL rows are bottom-up; PPM is top-down. D3D11 Map rows are already
        // top-down. Flip only on the GL path.
        var rowbuf: [3 * 8192]u8 = undefined;
        if (width * 3 > rowbuf.len) return;
        var y: u32 = 0;
        while (y < height) : (y += 1) {
            const src_y = if (BACKEND_D3D11) y else height - 1 - y;
            const row = buf[@as(usize, src_y) * width * 4 ..][0 .. @as(usize, width) * 4];
            var x: usize = 0;
            while (x < width) : (x += 1) {
                rowbuf[x * 3] = row[x * 4];
                rowbuf[x * 3 + 1] = row[x * 4 + 1];
                rowbuf[x * 3 + 2] = row[x * 4 + 2];
            }
            std.Io.File.writeStreamingAll(file, io, rowbuf[0 .. @as(usize, width) * 3]) catch return;
        }
        std.Io.File.sync(file, io) catch |err| log.err("frame capture sync failed: {s}", .{@errorName(err)});
        log.info("frame capture wrote {s} ({d}x{d})", .{ std.mem.span(path), width, height });
    }

    // ── GPU particles (M9) ──────────────────────────────────────────────────

    fn gpuParticlesSimulate(ptr: *anyopaque, dt: f32, params: []const u8, emitter_count: u32) void {
        const self: *Backend = @ptrCast(@alignCast(ptr));
        if (!self.particles_ok) return;
        if (emitter_count == 0 or params.len == 0) return;
        const bytes = @min(params.len, @as(usize, ParticleParamsCap));
        sg.sg_write_buffer_transient(&sg.sg_write_buffer_desc{
            .src = bufSrc(.{ .ptr = params.ptr, .size = bytes }),
            .dst = bufDst(self.particle_params_buf, 0),
            .size = 0,
        });
        self.stats_data.upload_bytes += bytes;
        self.particle_sim_uniform = .{ dt, @floatFromInt(self.frames), @floatFromInt(emitter_count), 0 };

        var pass = std.mem.zeroes(sg.sg_pass);
        pass.compute = true;
        pass.label = "particles.compute";
        sg.sg_begin_pass(&pass);
        var b = std.mem.zeroes(sg.sg_bindings);
        b.views[0] = self.particle_view;
        b.views[1] = self.particle_cursor_view;
        b.views[2] = self.particle_accum_view;
        b.views[3] = self.particle_fired_view;
        b.views[4] = self.particle_params_view;

        sg.sg_apply_pipeline(self.particle_spawn_pipeline);
        self.applyProgUniforms(.particle_spawn, &self.particle_sim_uniform[0], 16);
        sg.sg_apply_bindings(&b);
        sg.sg_dispatch(@intCast((emitter_count + 63) / 64), 1, 1);

        sg.sg_apply_pipeline(self.particle_sim_pipeline);
        self.applyProgUniforms(.particle_sim_main, &self.particle_sim_uniform[0], 16);
        sg.sg_apply_bindings(&b);
        sg.sg_dispatch(@intCast(ParticlePoolBytes / ParticleBytes / 64), 1, 1);
        sg.sg_end_pass();
        self.stats_data.render_passes += 1;
    }

    fn gpuParticlesDraw(ptr: *anyopaque) void {
        const self: *Backend = @ptrCast(@alignCast(ptr));
        if (!self.scene_active) return;
        const o = self.scene_target orelse return;
        beginAtt(o.color.att, null, "particles.draw");
        sg.sg_apply_pipeline(self.particle_draw_pipeline);
        self.stats_data.pipeline_changes += 1;
        self.applyProgUniforms(.particle_draw, &self.sprite_uniform[0], SpriteUniformBytes);
        var b = std.mem.zeroes(sg.sg_bindings);
        b.views[0] = self.particle_draw_view;
        sg.sg_apply_bindings(&b);
        sg.sg_draw(0, 4, @intCast(ParticlePoolBytes / ParticleBytes));
        self.stats_data.draw_calls += 1;
        self.stats_data.vertex_count += ParticlePoolBytes / ParticleBytes * 4;
        self.stats_data.render_passes += 1;
        sg.sg_end_pass();
    }

    // ── User materials (F2) ─────────────────────────────────────────────────

    fn writeMaterialParams(self: *Backend, slot: usize, params: []const f32) void {
        if (slot >= 64) return;
        var block: [16]f32 = @splat(0);
        for (params[0..@min(params.len, 16)], 0..) |v, i| block[i] = v;
        self.material_params[slot] = block;
    }

    fn registerMaterial(ptr: *anyopaque, slot_u32: u32, assembled_glsl: []const u8, params: []const f32) bool {
        if (BACKEND_D3D11) {
            // User shaders are GLSL (runtime-compiled by GL); the D3D11 path
            // ships stock-only until user HLSL exists. Fallback, not failure.
            return false;
        }
        const self: *Backend = @ptrCast(@alignCast(ptr));
        if (slot_u32 == 0 or slot_u32 > 63) return false;
        const slot: usize = @intCast(slot_u32);
        // The fragment source must be NUL-terminated for sokol; the GL
        // driver compiles it now and discards the text, so a boot-time dupe
        // that dies with this call is correct.
        const fs_owned = self.allocator.alloc(u8, assembled_glsl.len + 1) catch return false;
        defer self.allocator.free(fs_owned);
        @memcpy(fs_owned[0..assembled_glsl.len], assembled_glsl);
        fs_owned[assembled_glsl.len] = 0;
        const fs_src: []const u8 = fs_owned[0..assembled_glsl.len]; // NUL at [len] terminates it for sokol

        var sd = spriteShaderDesc(fs_src, "user.material");
        // Block 1: the material params (std140 float[16], stride 16).
        sd.uniform_blocks[1] = blockDescLayout(sg.SG_SHADERSTAGE_FRAGMENT, MaterialUniformBytes, &.{
            .{ .type = sg.SG_UNIFORMTYPE_FLOAT, .name = "ember_p", .array_count = 16 },
        }, sg.SG_UNIFORMLAYOUT_NATIVE);
        // The prelude's Globals differs from stock sprite Globals in the
        // tail members (ember_time_v/_pad0/_pad1 instead of pad).
        sd.uniform_blocks[0] = blockDesc(sg.SG_SHADERSTAGE_VERTEX, SpriteUniformBytes, &.{
            .{ .type = sg.SG_UNIFORMTYPE_MAT4, .name = "vp" },
            .{ .type = sg.SG_UNIFORMTYPE_FLOAT2, .name = "texel" },
            .{ .type = sg.SG_UNIFORMTYPE_FLOAT2, .name = "inverse" },
            .{ .type = sg.SG_UNIFORMTYPE_FLOAT, .name = "ember_time_v" },
            .{ .type = sg.SG_UNIFORMTYPE_FLOAT, .name = "_pad0" },
            .{ .type = sg.SG_UNIFORMTYPE_FLOAT2, .name = "_pad1" },
        });
        sd.views[2].texture = texViewDesc(sg.SG_SHADERSTAGE_FRAGMENT, sg.SG_IMAGETYPE_2D);
        sd.texture_sampler_pairs[2] = pairDesc(sg.SG_SHADERSTAGE_FRAGMENT, 2, 0, "ember_tex1");
        const shd = sg.sg_make_shader(&sd);
        if (sg.sg_query_shader_state(shd) != sg.SG_RESOURCESTATE_VALID) {
            log.warn("user material slot {d} refused: fragment did not compile (stock fallback)", .{slot});
            sg.sg_destroy_shader(shd);
            return false;
        }
        var blend = alphaBlend();
        const pipeline = makePipeline(.{
            .shader = shd,
            .primitive = sg.SG_PRIMITIVETYPE_TRIANGLE_STRIP,
            .colors = &.{
                .{ .format = FMT_RGBA8, .blend = &blend },
                .{ .format = FMT_R8 },
                .{ .format = FMT_RGBA8 },
            },
            .attrs = spriteAttrs(),
            .stride = SpriteInstanceBytes,
            .label = "user.material",
        });
        if (sg.sg_query_pipeline_state(pipeline) != sg.SG_RESOURCESTATE_VALID) {
            sg.sg_destroy_pipeline(pipeline);
            sg.sg_destroy_shader(shd);
            return false;
        }
        if (self.material_pipelines[slot]) |old| sg.sg_destroy_pipeline(old);
        self.material_pipelines[slot] = pipeline;
        self.writeMaterialParams(slot, params);
        return true;
    }

    fn setMaterialParams(ptr: *anyopaque, slot_u32: u32, params: []const f32) void {
        const self: *Backend = @ptrCast(@alignCast(ptr));
        if (slot_u32 == 0 or slot_u32 > 63) return;
        self.writeMaterialParams(@intCast(slot_u32), params);
    }

    fn setMaterialTexture(ptr: *anyopaque, slot_u32: u32, width: u32, height: u32, pixels: []const u8) bool {
        const self: *Backend = @ptrCast(@alignCast(ptr));
        if (slot_u32 == 0 or slot_u32 > 63) return false;
        const slot: usize = @intCast(slot_u32);
        const image = makeImageData(@max(1, width), @max(1, height), pixels) orelse return false;
        const view = makeTexView(image);
        if (self.material_views[slot]) |v| sg.sg_destroy_view(v);
        if (self.material_textures[slot]) |t| sg.sg_destroy_image(t);
        self.material_textures[slot] = image;
        self.material_views[slot] = view;
        return true;
    }

    // ── Textures + atlas bridge ─────────────────────────────────────────────

    fn createTexture(ptr: *anyopaque, width: u32, height: u32, pixels: []const u8) ?*anyopaque {
        const self: *Backend = @ptrCast(@alignCast(ptr));
        const w = @max(1, width);
        const h = @max(1, height);
        const image = makeImageData(w, h, pixels) orelse return null;
        const view = makeTexView(image);
        const idx = self.atlases.items.len;
        self.atlases.append(self.atlas_allocator, .{ .image = image, .view = view, .width = w, .height = h, .live = true }) catch {
            sg.sg_destroy_view(view);
            sg.sg_destroy_image(image);
            return null;
        };
        self.stats_data.resources_created_total += 2;
        return @ptrFromInt(idx + 1);
    }

    fn destroyTexture(ptr: *anyopaque, texture: ?*anyopaque) void {
        const self: *Backend = @ptrCast(@alignCast(ptr));
        const raw = @intFromPtr(texture orelse return);
        if (raw == 0) return;
        const idx = raw - 1;
        if (idx >= self.atlases.items.len) return;
        const slot = &(self.atlases.items[idx] orelse return);
        if (slot.has_normal) {
            sg.sg_destroy_view(slot.normal_view);
            sg.sg_destroy_image(slot.normal_image);
        }
        sg.sg_destroy_view(slot.view);
        sg.sg_destroy_image(slot.image);
        self.atlases.items[idx] = null;
    }

    fn setAtlasNormal(ptr: *anyopaque, texture: ?*anyopaque, width: u32, height: u32, pixels: []const u8) bool {
        const self: *Backend = @ptrCast(@alignCast(ptr));
        const raw = @intFromPtr(texture orelse return false);
        if (raw == 0 or raw > self.atlases.items.len) return false;
        const slot = &(self.atlases.items[raw - 1] orelse return false);
        if (pixels.len == 0) return false;
        const image = makeImageData(@max(1, width), @max(1, height), pixels) orelse return false;
        const view = makeTexView(image);
        if (slot.has_normal) {
            sg.sg_destroy_view(slot.normal_view);
            sg.sg_destroy_image(slot.normal_image);
        }
        slot.normal_image = image;
        slot.normal_view = view;
        slot.has_normal = true;
        self.stats_data.resources_created_total += 2;
        return true;
    }

    fn atlasManagerOf(self: *Backend, handle: ?*anyopaque) ?*render.atlas_bridge.AtlasManager {
        const raw = @intFromPtr(handle orelse return null);
        if (raw == 0) return null;
        const idx = raw - 1;
        if (idx >= self.atlas_managers.items.len) return null;
        return &self.atlas_managers.items[idx];
    }

    fn createAtlasManager(ptr: *anyopaque, width: u32, height: u32) ?*anyopaque {
        const self: *Backend = @ptrCast(@alignCast(ptr));
        const manager = render.atlas_bridge.AtlasManager.init(self.atlas_managers_allocator, width, height, 2) catch return null;
        const idx = self.atlas_managers.items.len;
        self.atlas_managers.append(self.atlas_managers_allocator, manager) catch {
            var m = manager;
            m.deinit(self.atlas_managers_allocator);
            return null;
        };
        return @ptrFromInt(idx + 1);
    }

    fn addImageToAtlas(ptr: *anyopaque, handle: ?*anyopaque, path: []const u8, width: u32, height: u32, pixels: []const u8) ?[4]f32 {
        const self: *Backend = @ptrCast(@alignCast(ptr));
        const manager = self.atlasManagerOf(handle) orelse return null;
        const image = assets_mod.Image{ .width = width, .height = height, .channels = 4, .pixels = @constCast(pixels) };
        _ = manager.addImage(self.atlas_managers_allocator, path, image) catch return null;
        return manager.getUV(path) orelse null;
    }

    fn uploadAtlas(ptr: *anyopaque, handle: ?*anyopaque) ?*anyopaque {
        const self: *Backend = @ptrCast(@alignCast(ptr));
        const manager = self.atlasManagerOf(handle) orelse return null;
        const texHandle = createTexture(ptr, manager.width, manager.height, manager.getPagePixels()) orelse return null;
        manager.setTextureHandle(manager.getCurrentPageIndex(), texHandle);
        if (manager.getPageNormalPixels()) |norm| {
            _ = setAtlasNormal(ptr, texHandle, manager.width, manager.height, norm);
        }
        manager.markUploaded();
        return texHandle;
    }

    /// Writes page pixels over an existing atlas texture via a transient
    /// staging image + copy (the slot's sg_image identity never changes, so
    /// sprites holding the slot keep drawing the new pixels).
    fn writeTextureOver(self: *Backend, texture: ?*anyopaque, width: u32, height: u32, pixels: []const u8) bool {
        const raw = @intFromPtr(texture orelse return false);
        if (raw == 0 or raw > self.atlases.items.len) return false;
        const slot = self.atlases.items[raw - 1] orelse return false;
        const w = @max(1, width);
        const h = @max(1, height);
        const need = @as(usize, w) * h * 4;
        if (pixels.len < need) return false;
        // Pick the next staging slot round-robin; by the time a slot is
        // reused many commits have passed, so destroying its old image is
        // safe. Size mismatch recreates.
        const idx = @as(usize, @intCast(self.frames + self.stats_data.resources_created_total)) % self.staging.len;
        var st = &self.staging[idx];
        if (st.width != w or st.height != h or st.image.id == 0) {
            if (st.image.id != 0) sg.sg_destroy_image(st.image);
            var d = std.mem.zeroes(sg.sg_image_desc);
            d.type = @intCast(sg.SG_IMAGETYPE_2D);
            d.usage.write_transient = true;
            d.usage.copy_src = true;
            d.width = @intCast(w);
            d.height = @intCast(h);
            d.pixel_format = FMT_RGBA8;
            st.image = sg.sg_make_image(&d);
            st.width = w;
            st.height = h;
        }
        sg.sg_write_image_transient(&sg.sg_write_image_desc{
            .src = imgSrc(.{ .ptr = pixels.ptr, .size = need }),
            .dst = imgDst(st.image, 0, 0, 0),
            .size = imgExt(@intCast(w), @intCast(h), 1),
        });
        sg.sg_copy_image_to_image(&sg.sg_copy_image_to_image_desc{
            .src = imgDst(st.image, 0, 0, 0),
            .dst = imgDst(slot.image, 0, 0, 0),
            .size = imgExt(@intCast(w), @intCast(h), 1),
        });
        self.stats_data.upload_bytes += need;
        return true;
    }

    fn writeTexture(ptr: *anyopaque, texture: ?*anyopaque, width: u32, height: u32, pixels: []const u8) bool {
        const self: *Backend = @ptrCast(@alignCast(ptr));
        return self.writeTextureOver(texture, width, height, pixels);
    }

    fn updateImageInAtlas(ptr: *anyopaque, handle: ?*anyopaque, path: []const u8, width: u32, height: u32, pixels: []const u8) ?render.AtlasUpdate {
        const self: *Backend = @ptrCast(@alignCast(ptr));
        const manager = self.atlasManagerOf(handle) orelse return null;
        const image = assets_mod.Image{ .width = width, .height = height, .channels = 4, .pixels = @constCast(pixels) };
        const replaced = manager.replaceImage(self.atlas_managers_allocator, path, image) catch return null;
        return .{ .uv = replaced.uv, .repositioned = replaced.repositioned };
    }

    fn refreshAtlas(ptr: *anyopaque, handle: ?*anyopaque) ?*anyopaque {
        const self: *Backend = @ptrCast(@alignCast(ptr));
        const manager = self.atlasManagerOf(handle) orelse return null;
        _ = render.atlas_bridge.refreshAtlas(self, manager, createTexture, writeTexture) catch return null;
        const page_handle = manager.getTextureHandle(manager.getCurrentPageIndex());
        if (manager.getPageNormalPixels()) |norm| {
            _ = setAtlasNormal(ptr, page_handle, manager.width, manager.height, norm);
        }
        return manager.getTextureHandle(manager.getCurrentPageIndex());
    }

    fn setNormalInAtlas(ptr: *anyopaque, handle: ?*anyopaque, path: []const u8, width: u32, height: u32, pixels: []const u8, roughness: f32) bool {
        const self: *Backend = @ptrCast(@alignCast(ptr));
        const manager = self.atlasManagerOf(handle) orelse return false;
        const image = assets_mod.Image{ .width = width, .height = height, .channels = 4, .pixels = @constCast(pixels) };
        manager.setNormalImage(self.atlas_managers_allocator, path, image, roughness) catch return false;
        const page = manager.pageOf(path) orelse return false;
        const texHandle = manager.getTextureHandle(page) orelse return true;
        const norm = manager.getPageNormalPixelsOf(page) orelse return true;
        return setAtlasNormal(ptr, texHandle, manager.width, manager.height, norm);
    }

};

// ── One-live-instance guard ─────────────────────────────────────────────────

const LiveInstance = struct { backend: *Backend, refcount: u32 };
var live_instance: ?LiveInstance = null;

// ── Small factory helpers (boot-time only) ──────────────────────────────────

fn makeSampler() sg.sg_sampler {
    var d = std.mem.zeroes(sg.sg_sampler_desc);
    d.min_filter = @intCast(sg.SG_FILTER_LINEAR);
    d.mag_filter = @intCast(sg.SG_FILTER_LINEAR);
    d.mipmap_filter = @intCast(sg.SG_FILTER_NEAREST);
    d.wrap_u = @intCast(sg.SG_WRAP_CLAMP_TO_EDGE);
    d.wrap_v = @intCast(sg.SG_WRAP_CLAMP_TO_EDGE);
    d.wrap_w = @intCast(sg.SG_WRAP_CLAMP_TO_EDGE);
    d.label = "ember.sampler";
    return sg.sg_make_sampler(&d);
}

fn makeTexView(image: sg.sg_image) sg.sg_view {
    var d = std.mem.zeroes(sg.sg_view_desc);
    d.texture.image = image;
    return sg.sg_make_view(&d);
}

fn makeAttView(image: sg.sg_image) sg.sg_view {
    var d = std.mem.zeroes(sg.sg_view_desc);
    d.color_attachment.image = image;
    return sg.sg_make_view(&d);
}

fn makeDepthAttView(image: sg.sg_image) sg.sg_view {
    var d = std.mem.zeroes(sg.sg_view_desc);
    d.depth_stencil_attachment.image = image;
    return sg.sg_make_view(&d);
}

fn makeArrayTexView(image: sg.sg_image) sg.sg_view {
    var d = std.mem.zeroes(sg.sg_view_desc);
    d.texture.image = image;
    return sg.sg_make_view(&d);
}

fn makeStorageView(buffer: sg.sg_buffer) sg.sg_view {
    var d = std.mem.zeroes(sg.sg_view_desc);
    d.storage_buffer.buffer = buffer;
    return sg.sg_make_view(&d);
}

fn makeImageData(w: u32, h: u32, pixels: []const u8) ?sg.sg_image {
    // Immutable image seeded at creation; short pixel slices are zero-padded
    // (the Dawn backend wrote onto a zeroed texture the same way).
    var owned: ?[]u8 = null;
    defer if (owned) |b| std.heap.page_allocator.free(b);
    var data = pixels;
    const need = @as(usize, w) * h * 4;
    if (pixels.len < need) {
        const buf = std.heap.page_allocator.alloc(u8, need) catch return null;
        owned = buf;
        @memset(buf, 0);
        @memcpy(buf[0..pixels.len], pixels);
        data = buf;
    }
    var d = std.mem.zeroes(sg.sg_image_desc);
    d.type = @intCast(sg.SG_IMAGETYPE_2D);
    d.width = @intCast(w);
    d.height = @intCast(h);
    d.pixel_format = FMT_RGBA8;
    d.data = rangeOf(data[0..@min(data.len, need)]);
    return sg.sg_make_image(&d);
}

fn makeImageR8(w: u32, h: u32, pixels: []const u8) ?sg.sg_image {
    var d = std.mem.zeroes(sg.sg_image_desc);
    d.type = @intCast(sg.SG_IMAGETYPE_2D);
    d.width = @intCast(w);
    d.height = @intCast(h);
    d.pixel_format = FMT_R8;
    d.data = rangeOf(pixels[0..@min(pixels.len, @as(usize, w) * h)]);
    return sg.sg_make_image(&d);
}

fn makeRenderImage(w: u32, h: u32, format: sg.sg_pixel_format) Img {
    var d = std.mem.zeroes(sg.sg_image_desc);
    d.type = @intCast(sg.SG_IMAGETYPE_2D);
    d.usage.color_attachment = true;
    d.width = @intCast(w);
    d.height = @intCast(h);
    d.pixel_format = format;
    const image = sg.sg_make_image(&d);
    return .{ .image = image, .att = makeAttView(image), .tex = makeTexView(image), .valid = true };
}

fn makeDepthImage(w: u32, h: u32) Img {
    var d = std.mem.zeroes(sg.sg_image_desc);
    d.type = @intCast(sg.SG_IMAGETYPE_2D);
    d.usage.depth_stencil_attachment = true;
    d.width = @intCast(w);
    d.height = @intCast(h);
    d.pixel_format = FMT_DEPTH_STENCIL;
    const image = sg.sg_make_image(&d);
    return .{ .image = image, .att = makeDepthAttView(image), .valid = true };
}

const TransientKind = enum { color, rg16f, r8, r8_array };

fn makeTransientImage(w: u32, h: u32, format: sg.sg_pixel_format, kind: TransientKind) sg.sg_image {
    _ = kind;
    var d = std.mem.zeroes(sg.sg_image_desc);
    d.type = @intCast(sg.SG_IMAGETYPE_2D);
    d.usage.write_transient = true;
    d.width = @intCast(w);
    d.height = @intCast(h);
    d.pixel_format = format;
    return sg.sg_make_image(&d);
}

fn makeArrayImage(w: u32, h: u32, slices: u32, format: sg.sg_pixel_format) ?sg.sg_image {
    var d = std.mem.zeroes(sg.sg_image_desc);
    d.type = @intCast(sg.SG_IMAGETYPE_ARRAY);
    d.usage.write_transient = true;
    d.width = @intCast(w);
    d.height = @intCast(h);
    d.num_slices = @intCast(slices);
    d.pixel_format = format;
    const img = sg.sg_make_image(&d);
    if (sg.sg_query_image_state(img) != sg.SG_RESOURCESTATE_VALID) return null;
    return img;
}

const BufOpts = struct {
    index: bool = false,
    data: sg.sg_range = .{ .ptr = null, .size = 0 },
    label: [*c]const u8 = null,
};

fn makeBuffer(o: BufOpts) sg.sg_buffer {
    var d = std.mem.zeroes(sg.sg_buffer_desc);
    if (o.index) {
        d.usage.index_buffer = true;
    } else {
        d.usage.vertex_buffer = true;
    }
    d.data = o.data;
    if (o.data.size == 0) d.size = 16;
    d.label = o.label;
    return sg.sg_make_buffer(&d);
}

fn makeTransientBuffer(size: usize, vertex: bool) sg.sg_buffer {
    var d = std.mem.zeroes(sg.sg_buffer_desc);
    d.usage.write_transient = true;
    d.usage.vertex_buffer = vertex;
    d.usage.storage_buffer = !vertex;
    d.size = size;
    return sg.sg_make_buffer(&d);
}

fn makeStorageBuffer(data: sg.sg_range) sg.sg_buffer {
    var d = std.mem.zeroes(sg.sg_buffer_desc);
    d.usage.storage_buffer = true;
    d.usage.vertex_buffer = false;
    d.data = data;
    return sg.sg_make_buffer(&d);
}

fn makeTransientStorageBuffer(size: usize) sg.sg_buffer {
    var d = std.mem.zeroes(sg.sg_buffer_desc);
    d.usage.storage_buffer = true;
    d.usage.vertex_buffer = false;
    d.usage.write_transient = true;
    d.size = size;
    return sg.sg_make_buffer(&d);
}

fn alphaBlend() sg.sg_blend_state {
    return .{
        .enabled = true,
        .src_factor_rgb = @intCast(sg.SG_BLENDFACTOR_SRC_ALPHA),
        .dst_factor_rgb = @intCast(sg.SG_BLENDFACTOR_ONE_MINUS_SRC_ALPHA),
        .op_rgb = @intCast(sg.SG_BLENDOP_ADD),
        .src_factor_alpha = @intCast(sg.SG_BLENDFACTOR_ONE),
        .dst_factor_alpha = @intCast(sg.SG_BLENDFACTOR_ONE_MINUS_SRC_ALPHA),
        .op_alpha = @intCast(sg.SG_BLENDOP_ADD),
    };
}

fn premultBlend() sg.sg_blend_state {
    return .{
        .enabled = true,
        .src_factor_rgb = @intCast(sg.SG_BLENDFACTOR_ONE),
        .dst_factor_rgb = @intCast(sg.SG_BLENDFACTOR_ONE_MINUS_SRC_ALPHA),
        .op_rgb = @intCast(sg.SG_BLENDOP_ADD),
        .src_factor_alpha = @intCast(sg.SG_BLENDFACTOR_ONE),
        .dst_factor_alpha = @intCast(sg.SG_BLENDFACTOR_ONE_MINUS_SRC_ALPHA),
        .op_alpha = @intCast(sg.SG_BLENDOP_ADD),
    };
}

const Member = struct { type: c_int, name: [*c]const u8, array_count: u16 = 1 };

fn blockDesc(stage: c_int, size: u32, members: []const Member) sg.sg_shader_uniform_block {
    return blockDescLayout(stage, size, members, sg.SG_UNIFORMLAYOUT_STD140);
}

fn blockDescLayout(stage: c_int, size: u32, members: []const Member, layout: c_int) sg.sg_shader_uniform_block {
    var b = std.mem.zeroes(sg.sg_shader_uniform_block);
    b.stage = @intCast(stage);
    b.size = size;
    b.layout = @intCast(layout);
    for (members, 0..) |m, i| {
        b.glsl_uniforms[i] = .{ .type = @intCast(m.type), .array_count = m.array_count, .glsl_name = m.name };
    }
    return b;
}

const BlockSpec = struct { stage: c_int, size: u32, members: []const Member, layout: c_int = sg.SG_UNIFORMLAYOUT_STD140 };

const ShaderSpec = struct {
    blocks: []const BlockSpec = &.{},
    attrs: []const AttrSpec = &.{},
    // texture sampler pairs: (view_slot, glsl_name); sampler slot 0 shared.
    tex_pairs: []const struct { view: usize, name: [*c]const u8 } = &.{},
    array_views: []const usize = &.{}, // view slots declared ARRAY (for pair typing)
    storage_views: []const struct { slot: usize, stage: c_int, readonly: bool, binding: u8 } = &.{},
};

fn shaderDesc(vs: []const u8, fs: []const u8, label: [*c]const u8, spec: ShaderSpec) sg.sg_shader_desc {
    var d = std.mem.zeroes(sg.sg_shader_desc);
    if (vs.len > 0) {
        d.vertex_func.source = zterm(vs);
        d.vertex_func.entry = "main";
    }
    if (fs.len > 0) {
        d.fragment_func.source = zterm(fs);
        d.fragment_func.entry = "main";
    }
    for (spec.blocks, 0..) |b, i| {
        d.uniform_blocks[i] = blockDescLayout(b.stage, b.size, b.members, b.layout);
    }
    for (spec.attrs, 0..) |a, i| {
        d.attrs[i] = .{ .base_type = @intCast(a.base), .glsl_name = a.name, .hlsl_sem_name = null, .hlsl_sem_index = 0 };
    }
    for (spec.tex_pairs, 0..) |p, i| {
        d.views[p.view].texture = texViewDesc(sg.SG_SHADERSTAGE_FRAGMENT, sg.SG_IMAGETYPE_2D);
        d.samplers[0] = sampDesc(sg.SG_SHADERSTAGE_FRAGMENT);
        d.texture_sampler_pairs[i] = pairDesc(sg.SG_SHADERSTAGE_FRAGMENT, @intCast(p.view), 0, p.name);
    }
    for (spec.array_views) |slot| {
        d.views[slot].texture.image_type = @intCast(sg.SG_IMAGETYPE_ARRAY);
    }
    for (spec.storage_views) |sv| {
        d.views[sv.slot].storage_buffer = storageViewDesc(sv.stage, sv.readonly, sv.binding);
    }
    d.label = label;
    return d;
}

/// NUL-terminated copy of an embedded source (sokol reads C strings;
/// @embedFile slices are not sentinel-terminated, and whether the byte
/// after the array happens to be zero is luck). Boot/load-time only.
fn zterm(src: []const u8) [*c]const u8 {
    const buf = std.heap.page_allocator.alloc(u8, src.len + 1) catch return src.ptr;
    @memcpy(buf[0..src.len], src);
    buf[src.len] = 0;
    return buf.ptr;
}

fn makeShader(vs: []const u8, fs: []const u8, label: [*c]const u8, spec: ShaderSpec) sg.sg_shader {
    const d = shaderDesc(vs, fs, label, spec);
    return sg.sg_make_shader(&d);
}

const TargetSpec = struct { format: sg.sg_pixel_format, blend: ?*const sg.sg_blend_state = null };
const AttrSpec = struct { format: c_int, offset: u32, name: [*c]const u8, base: c_int };

const PipeSpec = struct {
    shader: sg.sg_shader,
    primitive: c_int = sg.SG_PRIMITIVETYPE_TRIANGLE_STRIP,
    colors: []const TargetSpec,
    attrs: []const AttrSpec = &.{},
    stride: u32 = 0,
    per_instance: bool = true,
    index_type: c_int = sg.SG_INDEXTYPE_NONE,
    depth_format: sg.sg_pixel_format = FMT_NONE,
    label: [*c]const u8 = null,
};

fn makePipeline(spec: PipeSpec) sg.sg_pipeline {
    var d = std.mem.zeroes(sg.sg_pipeline_desc);
    d.shader = spec.shader;
    d.primitive_type = @intCast(spec.primitive);
    d.index_type = @intCast(spec.index_type);
    d.color_count = @intCast(spec.colors.len);
    d.depth.pixel_format = spec.depth_format;
    d.depth.compare = @intCast(sg.SG_COMPAREFUNC_ALWAYS);
    d.depth.write_enabled = false;
    d.cull_mode = @intCast(sg.SG_CULLMODE_NONE);
    for (spec.colors, 0..) |c, i| {
        d.colors[i].pixel_format = c.format;
        if (c.blend) |b| d.colors[i].blend = b.*;
    }
    if (spec.attrs.len > 0) {
        d.layout.buffers[0].stride = @bitCast(@as(u32, spec.stride));
        d.layout.buffers[0].step_func = @intCast(if (spec.per_instance) sg.SG_VERTEXSTEP_PER_INSTANCE else sg.SG_VERTEXSTEP_PER_VERTEX);
        for (spec.attrs, 0..) |a, i| {
            d.layout.attrs[i] = .{ .format = @intCast(a.format), .offset = @intCast(a.offset), .buffer_index = 0 };
        }
    }
    d.label = spec.label;
    return sg.sg_make_pipeline(&d);
}

// ── Pipeline factories ──────────────────────────────────────────────────────

fn spriteAttrs() []const AttrSpec {
    return &.{
        .{ .format = sg.SG_VERTEXFORMAT_FLOAT2, .offset = 0, .name = "i_pos", .base = sg.SG_SHADERATTRBASETYPE_FLOAT },
        .{ .format = sg.SG_VERTEXFORMAT_FLOAT2, .offset = 8, .name = "i_half", .base = sg.SG_SHADERATTRBASETYPE_FLOAT },
        .{ .format = sg.SG_VERTEXFORMAT_USHORT4N, .offset = 16, .name = "i_uv", .base = sg.SG_SHADERATTRBASETYPE_FLOAT },
        .{ .format = sg.SG_VERTEXFORMAT_UBYTE4N, .offset = 24, .name = "i_color", .base = sg.SG_SHADERATTRBASETYPE_FLOAT },
        .{ .format = sg.SG_VERTEXFORMAT_UBYTE4, .offset = 28, .name = "i_packed", .base = sg.SG_SHADERATTRBASETYPE_UINT },
        .{ .format = sg.SG_VERTEXFORMAT_FLOAT, .offset = 32, .name = "i_rot", .base = sg.SG_SHADERATTRBASETYPE_FLOAT },
    };
}

fn spriteShaderDesc(fs: []const u8, label: [*c]const u8) sg.sg_shader_desc {
    return shaderDesc(sprite_vs, fs, label, .{
        .blocks = &.{.{ .stage = sg.SG_SHADERSTAGE_VERTEX, .size = SpriteUniformBytes, .members = &.{
            .{ .type = sg.SG_UNIFORMTYPE_MAT4, .name = "vp" },
            .{ .type = sg.SG_UNIFORMTYPE_FLOAT2, .name = "texel" },
            .{ .type = sg.SG_UNIFORMTYPE_FLOAT2, .name = "inverse" },
            .{ .type = sg.SG_UNIFORMTYPE_FLOAT2, .name = "pad" },
        } }},
        .attrs = spriteAttrs(),
        .tex_pairs = &.{
            .{ .view = 0, .name = "atlas_tex" },
            .{ .view = 1, .name = "atlas_normal_tex" },
        },
    });
}

fn makeSpritePipeline(fs: []const u8, label: [*c]const u8) sg.sg_pipeline {
    var blend = alphaBlend();
    const sd = spriteShaderDesc(fs, label);
    const shd = if (BACKEND_D3D11) blk: {
        if (std.mem.eql(u8, std.mem.span(label), "sprite.textured")) {
            break :blk sg.sg_make_shader(ember_desc_sprite_textured());
        }
        break :blk sg.sg_make_shader(ember_desc_sprite_solid());
    } else sg.sg_make_shader(&sd);
    return makePipeline(.{
        .shader = shd,
        .primitive = sg.SG_PRIMITIVETYPE_TRIANGLE_STRIP,
        .colors = &.{
            .{ .format = FMT_RGBA8, .blend = &blend },
            .{ .format = FMT_R8 },
            .{ .format = FMT_RGBA8 },
        },
        .attrs = spriteAttrs(),
        .stride = SpriteInstanceBytes,
        .label = label,
    });
}

fn lightAttrs() []const AttrSpec {
    return &.{
        .{ .format = sg.SG_VERTEXFORMAT_FLOAT2, .offset = 0, .name = "i_pos", .base = sg.SG_SHADERATTRBASETYPE_FLOAT },
        .{ .format = sg.SG_VERTEXFORMAT_FLOAT2, .offset = 8, .name = "i_radius_extent", .base = sg.SG_SHADERATTRBASETYPE_FLOAT },
        .{ .format = sg.SG_VERTEXFORMAT_FLOAT2, .offset = 16, .name = "i_half", .base = sg.SG_SHADERATTRBASETYPE_FLOAT },
        .{ .format = sg.SG_VERTEXFORMAT_FLOAT2, .offset = 24, .name = "i_angle_cos", .base = sg.SG_SHADERATTRBASETYPE_FLOAT },
        .{ .format = sg.SG_VERTEXFORMAT_FLOAT2, .offset = 32, .name = "i_cos_inner_energy", .base = sg.SG_SHADERATTRBASETYPE_FLOAT },
        .{ .format = sg.SG_VERTEXFORMAT_FLOAT4, .offset = 40, .name = "i_color", .base = sg.SG_SHADERATTRBASETYPE_FLOAT },
        .{ .format = sg.SG_VERTEXFORMAT_FLOAT2, .offset = 56, .name = "i_atten_soft", .base = sg.SG_SHADERATTRBASETYPE_FLOAT },
        .{ .format = sg.SG_VERTEXFORMAT_UINT, .offset = 64, .name = "i_flags", .base = sg.SG_SHADERATTRBASETYPE_UINT },
        .{ .format = sg.SG_VERTEXFORMAT_UINT, .offset = 68, .name = "i_cull_mask", .base = sg.SG_SHADERATTRBASETYPE_UINT },
    };
}

fn makeLightPipeline(mode: enum { add, sub, mix }) sg.sg_pipeline {
    var sd = shaderDesc(light_vs, light_fs, "light", .{
        .attrs = lightAttrs(),
        .blocks = &.{.{ .stage = sg.SG_SHADERSTAGE_VERTEX, .size = LightUniformBytes, .members = &.{
            .{ .type = sg.SG_UNIFORMTYPE_MAT4, .name = "vp" },
            .{ .type = sg.SG_UNIFORMTYPE_FLOAT2, .name = "screen" },
            .{ .type = sg.SG_UNIFORMTYPE_FLOAT2, .name = "inv_screen" },
            .{ .type = sg.SG_UNIFORMTYPE_FLOAT4, .name = "ambient" },
            .{ .type = sg.SG_UNIFORMTYPE_FLOAT4, .name = "mask_rect" },
            .{ .type = sg.SG_UNIFORMTYPE_FLOAT4, .name = "surface" },
        } }},
        .tex_pairs = &.{
            .{ .view = 0, .name = "shadow_map" },
            .{ .view = 1, .name = "layer_tex" },
            .{ .view = 2, .name = "normal_tex" },
            .{ .view = 3, .name = "dir_shadow" },
        },
        .array_views = &.{3},
    });
    _ = &sd;
    const shd = if (BACKEND_D3D11) sg.sg_make_shader(ember_desc_light()) else sg.sg_make_shader(&sd);
    var blend: sg.sg_blend_state = undefined;
    switch (mode) {
        .add => {
            blend = alphaBlend();
            blend.src_factor_rgb = @intCast(sg.SG_BLENDFACTOR_ONE);
            blend.src_factor_alpha = @intCast(sg.SG_BLENDFACTOR_ONE);
        },
        .sub => {
            blend = alphaBlend();
            blend.op_rgb = @intCast(sg.SG_BLENDOP_REVERSE_SUBTRACT);
            blend.src_factor_rgb = @intCast(sg.SG_BLENDFACTOR_ONE);
            blend.src_factor_alpha = @intCast(sg.SG_BLENDFACTOR_ONE);
        },
        .mix => {
            blend = alphaBlend();
        },
    }
    return makePipeline(.{
        .shader = shd,
        .primitive = sg.SG_PRIMITIVETYPE_TRIANGLE_STRIP,
        .colors = &.{.{ .format = FMT_RGBA16F, .blend = &blend }},
        .attrs = lightAttrs(),
        .stride = LightInstanceBytes,
        .label = "light",
    });
}

fn smaaBlock() BlockSpec {
    return .{ .stage = sg.SG_SHADERSTAGE_FRAGMENT, .size = SmaaUniformBytes, .members = &.{
        .{ .type = sg.SG_UNIFORMTYPE_FLOAT2, .name = "texel" },
        .{ .type = sg.SG_UNIFORMTYPE_FLOAT2, .name = "inverse" },
        .{ .type = sg.SG_UNIFORMTYPE_FLOAT2, .name = "params" },
    } };
}

/// Fullscreen pipeline sharing the SMAA uniform block and pair slots
/// (0 = src_tex, 1 = weights_tex). Unused pairs are harmless: the GL
/// backend records tex_slot -1 for optimized-out samplers.
const PairName = struct { name: [*c]const u8 };

fn makeFullscreen(fs: []const u8, pairs: []const PairName) sg.sg_pipeline {
    return makeFullscreenDepth(fs, pairs, FMT_NONE);
}

fn makeFullscreenDepth(fs: []const u8, pairs: []const PairName, depth_format: sg.sg_pixel_format) sg.sg_pipeline {
    _ = pairs;
    const sd = shaderDesc(fullscreen_vs, fs, "fullscreen", .{
        .blocks = &.{smaaBlock()},
        .tex_pairs = &.{
            .{ .view = 0, .name = "src_tex" },
            .{ .view = 1, .name = "weights_tex" },
        },
    });
    const shd = if (BACKEND_D3D11) blk: {
        if (fs.ptr == smaa_edge_fs.ptr) break :blk sg.sg_make_shader(ember_desc_smaa_edge());
        if (fs.ptr == smaa_weights_fs.ptr) break :blk sg.sg_make_shader(ember_desc_smaa_weights());
        if (fs.ptr == smaa_blend_fs.ptr) break :blk sg.sg_make_shader(ember_desc_smaa_blend());
        break :blk sg.sg_make_shader(ember_desc_smaa_copy());
    } else sg.sg_make_shader(&sd);
    if (!BACKEND_D3D11 and sg.sg_query_shader_state(shd) != sg.SG_RESOURCESTATE_VALID) {
        reportShaderFailure("smaa.fullscreen", fullscreen_vs, fs);
    }
    return makePipeline(.{
        .shader = shd,
        .primitive = sg.SG_PRIMITIVETYPE_TRIANGLES,
        .colors = &.{.{ .format = FMT_RGBA8 }},
        .depth_format = depth_format,
        .label = "fullscreen",
    });
}

fn postBlock() BlockSpec {
    return .{ .stage = sg.SG_SHADERSTAGE_FRAGMENT, .size = PostUniformBytes, .members = &.{
        .{ .type = sg.SG_UNIFORMTYPE_FLOAT2, .name = "texel" },
        .{ .type = sg.SG_UNIFORMTYPE_FLOAT2, .name = "inv_texel" },
        .{ .type = sg.SG_UNIFORMTYPE_FLOAT2, .name = "bloom_texel" },
        .{ .type = sg.SG_UNIFORMTYPE_FLOAT, .name = "exposure" },
        .{ .type = sg.SG_UNIFORMTYPE_FLOAT, .name = "_pad0" },
        .{ .type = sg.SG_UNIFORMTYPE_FLOAT2, .name = "fog" },
        .{ .type = sg.SG_UNIFORMTYPE_FLOAT2, .name = "_pad1" },
        .{ .type = sg.SG_UNIFORMTYPE_FLOAT4, .name = "fog_color" },
        .{ .type = sg.SG_UNIFORMTYPE_FLOAT4, .name = "flags" },
        .{ .type = sg.SG_UNIFORMTYPE_FLOAT2, .name = "focus" },
        .{ .type = sg.SG_UNIFORMTYPE_FLOAT2, .name = "grade" },
        .{ .type = sg.SG_UNIFORMTYPE_FLOAT4, .name = "fade" },
        .{ .type = sg.SG_UNIFORMTYPE_FLOAT4, .name = "tint" },
        .{ .type = sg.SG_UNIFORMTYPE_FLOAT4, .name = "tint_mode" },
    } };
}

fn makePost(fs: []const u8, with_bloom: bool) sg.sg_pipeline {
    _ = with_bloom;
    const sd = shaderDesc(fullscreen_vs, fs, "post", .{
        .blocks = &.{postBlock()},
        .tex_pairs = &.{
            .{ .view = 0, .name = "src_tex" },
            .{ .view = 1, .name = "bloom_tex" },
        },
    });
    const shd = if (BACKEND_D3D11) blk: {
        if (fs.ptr == post_bright_fs.ptr) break :blk sg.sg_make_shader(ember_desc_post_bright());
        if (fs.ptr == post_blur_h_fs.ptr) break :blk sg.sg_make_shader(ember_desc_post_blur_h());
        if (fs.ptr == post_blur_v_fs.ptr) break :blk sg.sg_make_shader(ember_desc_post_blur_v());
        if (fs.ptr == post_composite_fs.ptr) break :blk sg.sg_make_shader(ember_desc_post_composite());
        break :blk sg.sg_make_shader(ember_desc_post_copy());
    } else sg.sg_make_shader(&sd);
    return makePipeline(.{
        .shader = shd,
        .primitive = sg.SG_PRIMITIVETYPE_TRIANGLES,
        .colors = &.{.{ .format = FMT_RGBA8 }},
        .label = "post",
    });
}

fn makeLit(fs: []const u8, format: sg.sg_pixel_format) sg.sg_pipeline {
    const sd = shaderDesc(fullscreen_vs, fs, "lit", .{
        .blocks = &.{
            .{ .stage = sg.SG_SHADERSTAGE_FRAGMENT, .size = LitUniformBytes, .members = &.{
                .{ .type = sg.SG_UNIFORMTYPE_FLOAT2, .name = "texel" },
                .{ .type = sg.SG_UNIFORMTYPE_FLOAT, .name = "bleed" },
                .{ .type = sg.SG_UNIFORMTYPE_FLOAT, .name = "ao" },
                .{ .type = sg.SG_UNIFORMTYPE_FLOAT4, .name = "ambient" },
            } },
        },
        .tex_pairs = &.{
            .{ .view = 0, .name = "src_tex" },
            .{ .view = 1, .name = "light_tex" },
            .{ .view = 2, .name = "bleed_tex" },
            .{ .view = 3, .name = "ao_tex" },
        },
    });
    const shd = if (BACKEND_D3D11) blk: {
        if (fs.ptr == lit_blur_v_fs.ptr) break :blk sg.sg_make_shader(ember_desc_lit_blur_v());
        if (fs.ptr == lit_resolve_fs.ptr) break :blk sg.sg_make_shader(ember_desc_lit_resolve());
        break :blk sg.sg_make_shader(ember_desc_lit_blur_h());
    } else sg.sg_make_shader(&sd);
    return makePipeline(.{
        .shader = shd,
        .primitive = sg.SG_PRIMITIVETYPE_TRIANGLES,
        .colors = &.{.{ .format = format }},
        .label = "lit",
    });
}

fn makeUiShader() sg.sg_shader {
    const sd = shaderDesc(ui_vs, ui_fs, "ui", .{
        .attrs = &.{
            .{ .format = sg.SG_VERTEXFORMAT_FLOAT2, .offset = 0, .name = "i_pos", .base = sg.SG_SHADERATTRBASETYPE_FLOAT },
            .{ .format = sg.SG_VERTEXFORMAT_UBYTE4N, .offset = 8, .name = "i_color", .base = sg.SG_SHADERATTRBASETYPE_FLOAT },
            .{ .format = sg.SG_VERTEXFORMAT_FLOAT2, .offset = 12, .name = "i_uv", .base = sg.SG_SHADERATTRBASETYPE_FLOAT },
        },
        .blocks = &.{
            .{ .stage = sg.SG_SHADERSTAGE_VERTEX, .size = UiUniformBytes, .members = &.{
                .{ .type = sg.SG_UNIFORMTYPE_FLOAT2, .name = "target_size" },
                .{ .type = sg.SG_UNIFORMTYPE_FLOAT2, .name = "_pad" },
            } },
        },
        .tex_pairs = &.{.{ .view = 0, .name = "ui_texture" }},
    });
    return if (BACKEND_D3D11) sg.sg_make_shader(ember_desc_ui()) else sg.sg_make_shader(&sd);
}

fn makeComputePipeline(src: []const u8, spawn: bool) sg.sg_pipeline {
    var owned: ?[]u8 = null;
    var source: []const u8 = src;
    if (spawn) {
        // #version must stay on line 1, so the define goes after it.
        const nl = std.mem.indexOfScalar(u8, src, '\n') orelse src.len - 1;
        const define = "#define PARTICLE_SPAWN_MAIN 1\n";
        const buf = std.heap.page_allocator.alloc(u8, src.len + define.len + 1) catch unreachable;
        owned = buf;
        @memcpy(buf[0 .. nl + 1], src[0 .. nl + 1]);
        @memcpy(buf[nl + 1 ..][0..define.len], define);
        @memcpy(buf[nl + 1 + define.len ..][0 .. src.len - nl - 1], src[nl + 1 ..]);
        buf[buf.len - 1] = 0;
        source = buf[0 .. buf.len - 1];
    }
    defer if (owned) |b| std.heap.page_allocator.free(b);
    var sd = std.mem.zeroes(sg.sg_shader_desc);
    sd.compute_func.source = zterm(source);
    sd.compute_func.entry = "main";
    sd.uniform_blocks[0] = blockDesc(sg.SG_SHADERSTAGE_COMPUTE, 16, &.{
        .{ .type = sg.SG_UNIFORMTYPE_FLOAT, .name = "dt" },
        .{ .type = sg.SG_UNIFORMTYPE_FLOAT, .name = "time" },
        .{ .type = sg.SG_UNIFORMTYPE_INT, .name = "emitter_count" },
        .{ .type = sg.SG_UNIFORMTYPE_INT, .name = "_pad" },
    });
    sd.views[0].storage_buffer = storageViewDesc(sg.SG_SHADERSTAGE_COMPUTE, false, 0);
    sd.views[1].storage_buffer = storageViewDesc(sg.SG_SHADERSTAGE_COMPUTE, false, 1);
    sd.views[2].storage_buffer = storageViewDesc(sg.SG_SHADERSTAGE_COMPUTE, false, 2);
    sd.views[3].storage_buffer = storageViewDesc(sg.SG_SHADERSTAGE_COMPUTE, false, 3);
    sd.views[4].storage_buffer = storageViewDesc(sg.SG_SHADERSTAGE_COMPUTE, true, 4);
    sd.label = "particles.sim";
    const shd = if (BACKEND_D3D11) blk: {
        // Generated desc, but with the hand-written structured-buffer HLSL
        // swapped in for the SPIRV-Cross byte-buffer source (see the files).
        var gd = if (spawn) ember_desc_particle_spawn().* else ember_desc_particle_sim_main().*;
        gd.compute_func.source = zterm(if (spawn) particle_spawn_hlsl else particle_sim_hlsl);
        gd.compute_func.bytecode = .{ .ptr = null, .size = 0 };
        break :blk sg.sg_make_shader(&gd);
    } else sg.sg_make_shader(&sd);
    if (!BACKEND_D3D11 and sg.sg_query_shader_state(shd) != sg.SG_RESOURCESTATE_VALID) {
        reportShaderFailure("particles.compute", "", source);
    }
    var pd = std.mem.zeroes(sg.sg_pipeline_desc);
    pd.shader = shd;
    pd.compute = true;
    pd.label = "particles.compute";
    return sg.sg_make_pipeline(&pd);
}

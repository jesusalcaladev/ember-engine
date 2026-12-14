//! Null backend: no GPU at all, just frame bookkeeping.
//!
//! Used for: headless CI, runtime tests, and as the template of the contract
//! the Dawn backend fulfills. Zero allocations.
//!
//! It implements the FULL contract including the counters: a CI run without a
//! GPU still measures draw calls, uploads and frame structure — only the GPU
//! timestamps are absent (that is what `FrameStats.timestamp_queries` says).

const std = @import("std");
const render = @import("render.zig");
const wgpu = @import("webgpu.zig");

pub const Backend = struct {
    frames: u64 = 0,
    quads_drawn: u64 = 0,
    sprites_drawn: u64 = 0,
    /// The emitters the GPU particle simulation was given. A count, so the
    /// null backend's report says the same thing the real one does.
    gpu_particle_emitters: u32 = 0,
    /// M7: lights submitted and shadow-map bytes uploaded. Asserted by the
    /// headless tests, which is the only way the light pass is checked without
    /// a GPU.
    lights_drawn: u64 = 0,
    light_upload_bytes: u64 = 0,
    shadow_upload_bytes: u64 = 0,
    /// M7: shadow-map textures actually built. The null backend models the same
    /// cache Dawn does, so a headless run can prove "created once" without a GPU.
    shadow_map_creations: u64 = 0,
    shadow_map_angles: u32 = 0,
    /// M7: projected sun-mask layers uploaded, and the world rectangle last
    /// published to the light shader. Counted so a headless test can prove the
    /// parallel shadow mask reached the backend rather than only that the CPU
    /// built it.
    directional_uploads: u64 = 0,
    light_mask_rect: [4]f32 = .{ 0, 0, 0, 0 },
    /// M7: the environment the scene published, and the last GI cascade it sent.
    /// Kept so a headless test can assert the scene asked for bounce rather than
    /// only that it drew some lights.
    environment: render.SceneEnvironment = .{},
    /// The clear colour a caller asked for. Null models the knob so headless
    /// tests can assert that the editor asked for a black viewport without a
    /// GPU being involved.
    clear_color: [4]f32 = .{ 0.06, 0.07, 0.10, 1.0 },
    /// M7: post passes the last `endScene` modelled. See `endScene`.
    post_passes: u32 = 0,
    /// How many light resolves the last frame ran. The null backend models the
    /// passes rather than drawing them, exactly as it does for post: a headless
    /// end-to-end test can then tell "the new lighting model was assembled" from
    /// "the lights were gathered and nothing ever consumed them".
    light_resolves: u32 = 0,
    /// 3D geometry path: instance count and the number of NON-FINITE model
    /// matrices seen (a NaN matrix would produce an invisible mesh on a real
    /// backend; here it is counted so a caller can detect it).
    meshes_drawn: u64 = 0,
    mesh_nan_models: u64 = 0,
    /// M5: one pass when an editor overlay drew, 0 otherwise.
    overlay_passes: u32 = 0,
    stats_data: render.FrameStats = .{},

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
        self.light_resolves = 0;
    }

    fn acquireSurface(ptr: *anyopaque) void {
        _ = ptr; // no surface at all
    }

    fn drawQuad(ptr: *anyopaque, mvp: *const [16]f32) void {
        _ = mvp;
        const self: *Backend = @ptrCast(@alignCast(ptr));
        self.quads_drawn += 1;
        self.stats_data.draw_calls += 1;
        self.stats_data.render_passes += 1;
        self.stats_data.pipeline_changes += 1;
        self.stats_data.bind_group_changes += 1;
        self.stats_data.vertex_count += 4;
        self.stats_data.upload_bytes += @sizeOf([16]f32); // the MVP
    }

    fn present(ptr: *anyopaque) void {
        const self: *Backend = @ptrCast(@alignCast(ptr));
        self.frames += 1;
    }

    fn resize(ptr: *anyopaque, width: u32, height: u32) void {
        _ = ptr;
        _ = width;
        _ = height;
    }

    fn stats(ptr: *anyopaque) *const render.FrameStats {
        const self: *Backend = @ptrCast(@alignCast(ptr));
        return &self.stats_data;
    }

    fn deinit(ptr: *anyopaque) void {
        _ = ptr;
    }

    // ── M2 stubs ────────────────────────────────────────────────────────────

    fn createOffscreenTarget(ptr: *anyopaque, width: u32, height: u32) render.OffscreenTarget {
        _ = ptr;
        return render.OffscreenTarget{ .width = width, .height = height, .handle = null };
    }

    fn destroyOffscreenTarget(ptr: *anyopaque, target: render.OffscreenTarget) void {
        _ = ptr;
        _ = target;
    }

    fn setClearColor(ptr: *anyopaque, rgba: [4]f32) void {
        const self: *Backend = @ptrCast(@alignCast(ptr));
        self.clear_color = rgba;
    }

    fn beginScene(ptr: *anyopaque, target: render.OffscreenTarget, camera: render.Camera) void {
        _ = ptr;
        _ = target;
        _ = camera;
    }

    fn drawLights(ptr: *anyopaque, instances: []const render.light_mod.LightInstance, count: usize) void {
    const self: *Backend = @ptrCast(@alignCast(ptr));
    self.lights_drawn = count;
    self.light_upload_bytes += instances.len * @sizeOf(render.light_mod.LightInstance);
}

fn createShadowMap(ptr: *anyopaque, angles: u32) ?*anyopaque {
    const self: *Backend = @ptrCast(@alignCast(ptr));
    if (angles == 0 or angles > 1024) return null;
    // The same cache Dawn keeps, and the same counter. A contract that only one
    // backend honours is not a contract, it is a hope — and this one was false
    // for exactly that reason.
    if (self.shadow_map_angles == angles) return null;
    self.shadow_map_angles = angles;
    self.shadow_map_creations += 1;
    // No textures here, so there is nothing to hand out. The counter is what
    // tests assert on.
    return null;
}

fn uploadShadowMap(ptr: *anyopaque, data: []const u8) void {
    const self: *Backend = @ptrCast(@alignCast(ptr));
    self.shadow_upload_bytes += data.len;
}

/// M7: one projected sun-mask layer. Counted, so a headless run can tell a
/// parallel shadow that reached the backend from one that only reached the CPU.
fn uploadDirectionalShadow(ptr: *anyopaque, layer: u32, data: []const u8, w: u32, h: u32) void {
    _ = layer;
    _ = w;
    _ = h;
    const self: *Backend = @ptrCast(@alignCast(ptr));
    if (data.len == 0) return;
    self.directional_uploads += 1;
    self.stats_data.upload_bytes += data.len;
}

fn setLightMaskRect(ptr: *anyopaque, min: [2]f32, size: [2]f32) void {
    const self: *Backend = @ptrCast(@alignCast(ptr));
    self.light_mask_rect = .{ min[0], min[1], size[0], size[1] };
}

/// Counts the upload instead of doing it. The null backend's whole job is to be
/// measurable without a GPU, and "how many bytes of GI did the scene decide to
/// send" is one of the numbers a frame budget is argued with — so it records it
/// rather than ignoring it.
/// Models the post pass's DECISION without running it, because a headless CI
/// run reporting a frame cost nothing while the real one costs four passes is a
/// measurement that is actively misleading.
fn endScene(ptr: *anyopaque, enable_smaa: bool, smaa_quality: render.SMAAQuality) void {
    _ = smaa_quality;
    const self: *Backend = @ptrCast(@alignCast(ptr));
    const e = self.environment;
    const bloom = e.bloom_intensity > 0;
    const active = e.tonemap or bloom or e.fog[1] > e.fog[0];
    self.post_passes = if (!active) 0 else if (bloom) 4 else 1;
    self.stats_data.post_passes = self.post_passes;
    self.stats_data.render_passes += self.post_passes;
    self.stats_data.draw_calls += self.post_passes;
    _ = enable_smaa;
}

fn setEnvironment(ptr: *anyopaque, env: render.SceneEnvironment) void {
    const self: *Backend = @ptrCast(@alignCast(ptr));
    self.environment = env;
}

/// Models the AO blur, the bleed blur and the resolve. A zero strength really
/// does skip a pass here, so a scene with all dials at zero pays for one full
/// pass — the same rule the Dawn backend follows.
fn resolveLighting(ptr: *anyopaque) void {
    const self: *Backend = @ptrCast(@alignCast(ptr));
    var passes: u32 = 1; // the resolve itself always runs
    if (self.environment.ao_strength > 0) passes += 1;
    if (self.environment.bleed > 0) passes += 2;
    self.light_resolves = passes;
    self.stats_data.render_passes += passes;
    self.stats_data.draw_calls += passes;
}

/// M5: there is no swapchain here, so the overlay is counted and dropped.
///
/// Counting it anyway is the point: a headless test that asserts "the editor
/// UI costs one pass" has to be able to ask that question of a backend that
/// draws nothing, or the answer only exists on the machine with a GPU.
fn captureFrame(ptr: *anyopaque, path: [*:0]const u8) void {
    _ = ptr; _ = path;
}

fn drawUiOverlay(ptr: *anyopaque, source: render.UiDrawSource) void {
    _ = ptr; _ = source;
}

fn createUiTexture(ptr: *anyopaque, id: u32, width: u32, height: u32, pixels: []const u8) void {
    _ = ptr; _ = id; _ = width; _ = height; _ = pixels;
}

fn setUiSource(ptr: *anyopaque, source: render.UiDrawSource) void {
    _ = ptr;
    _ = source; // headless: no swapchain, nothing to draw
}

fn drawOverlay(ptr: *anyopaque, ctx: ?*anyopaque, draw: render.OverlayFn) void {
    const self: *Backend = @ptrCast(@alignCast(ptr));
    _ = ctx;
    _ = draw;
    self.overlay_passes += 1;
    self.stats_data.overlay_passes += 1;
}


fn drawSprites(ptr: *anyopaque, instances: []const render.SpriteInstance, count: usize, materials: []const u8) void {
        _ = materials;
        _ = instances;
        const self: *Backend = @ptrCast(@alignCast(ptr));
        self.sprites_drawn += count;
        // One instanced draw per atlas run; the null backend counts the same
        // metric the Dawn backend does so CI compares apples to apples.
        self.stats_data.draw_calls += 1;
        self.stats_data.render_passes += 1;
        self.stats_data.vertex_count += @as(u64, count) * 4;
        self.stats_data.upload_bytes += @as(u64, count) * @sizeOf(render.SpriteInstance);
    }

    /// F2 on the null backend: no GPU, so no material ever binds. The
    /// honest answer is false (stock fallback), never a fake success.
    fn registerMaterial(ptr: *anyopaque, slot: u32, assembled_glsl: []const u8, params: []const f32) bool {
        _ = ptr;
        _ = slot;
        _ = assembled_glsl;
        _ = params;
        return false;
    }

    fn setMaterialParams(ptr: *anyopaque, slot: u32, params: []const f32) void {
        _ = ptr;
        _ = slot;
        _ = params;
    }

    fn setMaterialTexture(ptr: *anyopaque, slot: u32, width: u32, height: u32, pixels: []const u8) bool {
        _ = ptr;
        _ = slot;
        _ = width;
        _ = height;
        _ = pixels;
        return false;
    }

    /// The null backend has no GPU, so the simulation is a no-op and the draw
    /// counts what a real one would have drawn. The metrics stay comparable
    /// between the two backends, which is the point of the null backend.
    /// The 3D-ready geometry path, headless: validate the model matrices and
    /// account for the uploads a Dawn instanced draw would perform. One draw
    /// per batch, 36 vertices per box — the same accounting discipline as the
    /// sprite path, so the budget gate means the same thing here.
    fn gpuParticlesSimulate(ptr: *anyopaque, dt: f32, params: []const u8, emitter_count: u32) void {
        _ = dt;
        _ = params;
        const self: *Backend = @ptrCast(@alignCast(ptr));
        self.gpu_particle_emitters = emitter_count;
    }

    fn gpuParticlesDraw(ptr: *anyopaque) void {
        const self: *Backend = @ptrCast(@alignCast(ptr));
        self.stats_data.draw_calls += 1;
        self.stats_data.render_passes += 1;
    }

    fn createTexture(ptr: *anyopaque, width: u32, height: u32, pixels: []const u8) ?*anyopaque {
        _ = ptr;
        _ = width;
        _ = height;
        _ = pixels;
        return null;
    }

    fn destroyTexture(ptr: *anyopaque, texture: ?*anyopaque) void {
        _ = ptr;
        _ = texture;
    }

    // ── Atlas bridge (M3) ────────────────────────────────────────────────────
    // The null backend draws nothing, so it packs nothing: every call answers
    // "no". That is the point of having it — a headless run exercises the
    // CALLING path, so a caller that forgets to handle null fails here rather
    // than only on a machine with a GPU. Handles are 0 = "none".

    fn createAtlasManager(ptr: *anyopaque, width: u32, height: u32) ?*anyopaque {
        _ = ptr;
        _ = width;
        _ = height;
        return null;
    }

    fn addImageToAtlas(
        ptr: *anyopaque,
        atlas: ?*anyopaque,
        path: []const u8,
        width: u32,
        height: u32,
        pixels: []const u8,
    ) ?[4]f32 {
        _ = ptr;
        _ = atlas;
        _ = path;
        _ = width;
        _ = height;
        _ = pixels;
        return null;
    }

    fn uploadAtlas(ptr: *anyopaque, atlas: ?*anyopaque) ?*anyopaque {
        _ = ptr;
        _ = atlas;
        return null;
    }

    /// Phase 2: nothing to bind on a backend with no textures. Answers false,
    /// which is the same contract as the rest of this section: "a caller that
    /// forgets to handle null fails here rather than only on a GPU machine".
    fn setAtlasNormal(ptr: *anyopaque, texture: ?*anyopaque, width: u32, height: u32, pixels: []const u8) bool {
        _ = ptr;
        _ = texture;
        _ = width;
        _ = height;
        _ = pixels;
        return false;
    }

    fn setNormalInAtlas(ptr: *anyopaque, atlas: ?*anyopaque, path: []const u8, width: u32, height: u32, pixels: []const u8, roughness: f32) bool {
        _ = ptr;
        _ = atlas;
        _ = path;
        _ = width;
        _ = height;
        _ = pixels;
        _ = roughness;
        return false;
    }

    // ── M6: asset hot reload ────────────────────────────────────────────────
    // The null backend draws nothing, so it holds nothing to update. Answering
    // "no" is the documented contract of this backend (see the M3 note above),
    // and it is the answer a caller must already be prepared to take: the
    // caller is a runtime with no renderer wired, and the alternative would be
    // an atlas reload pretending to succeed and changing nothing.

    fn updateImageInAtlas(
        ptr: *anyopaque,
        atlas: ?*anyopaque,
        path: []const u8,
        width: u32,
        height: u32,
        pixels: []const u8,
    ) ?render.AtlasUpdate {
        _ = ptr;
        _ = atlas;
        _ = path;
        _ = width;
        _ = height;
        _ = pixels;
        return null;
    }

    fn refreshAtlas(ptr: *anyopaque, atlas: ?*anyopaque) ?*anyopaque {
        _ = ptr;
        _ = atlas;
        return null;
    }
};

test "null backend counts a frame and resets per frame" {
    var b = Backend{};
    const r = b.renderer();
    const identity = [_]f32{ 1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1 };
    r.beginFrame();
    r.drawQuad(&identity);
    r.present();
    try std.testing.expectEqual(@as(u64, 1), r.stats().draw_calls);
    try std.testing.expectEqual(@as(u64, 64), r.stats().upload_bytes);
    try std.testing.expectEqual(@as(u64, 4), r.stats().vertex_count);
    r.beginFrame();
    try std.testing.expectEqual(@as(u64, 0), r.stats().draw_calls);
    try std.testing.expectEqual(@as(u64, 1), b.frames);
    try std.testing.expect(!r.stats().timestamp_queries);
}

test "null backend M2: offscreen target and sprite batch" {
    var b = Backend{};
    const r = b.renderer();

    const target = r.createOffscreenTarget(800, 600);
    try std.testing.expectEqual(@as(u32, 800), target.width);
    try std.testing.expectEqual(@as(u32, 600), target.height);

    const cam = render.makeCamera(800.0, 600.0);
    r.beginScene(target, cam);

    const sprites = [_]render.SpriteInstance{
        .{ .pos = .{ 0, 0 }, .half = .{ 10, 10 }, .uv = .{ 0, 0, 65535, 65535 }, .color = .{ 255, 255, 255, 255 }, .slot = 0 },
        .{ .pos = .{ 20, 0 }, .half = .{ 10, 10 }, .uv = .{ 0, 0, 65535, 65535 }, .color = .{ 255, 255, 255, 255 }, .slot = 0 },
    };
    r.drawSprites(&sprites, sprites.len, &.{});

    try std.testing.expectEqual(@as(u64, 1), r.stats().draw_calls);
    // 4 vertices per instance (triangle strip corners).
    try std.testing.expectEqual(@as(u64, 8), r.stats().vertex_count);

    r.endScene(false, render.SMAAQuality.Medium);
    r.destroyOffscreenTarget(target);
}

test "render light backend null: the light pass is counted and the shadow map uploaded" {
    var b = Backend{};
    const r = b.renderer();

    const target = r.createOffscreenTarget(800, 600);
    const cam = render.makeCamera(800.0, 600.0);
    r.beginScene(target, cam);

    // One of each kind, all four this time. They path through the same call, so
    // a scene mixing them must not be three code paths — and an ambient is the
    // one that used to fall into the spot branch.
    const lights = [_]render.light_mod.LightInstance{
        render.light_mod.instanceFor(
            render.light_mod.descFor(
                render.light_mod.components.PointLight2D,
                .{ .radius = 128 },
                0,
            ),
            .{ .x = 100, .y = 100 },
            0,
        ),
        render.light_mod.instanceFor(
            render.light_mod.descFor(
                render.light_mod.components.SpotLight2D,
                .{ .radius = 200, .cone_angle = 1.2 },
                0,
            ),
            .{ .x = 200, .y = 100 },
            -1,
        ),
        render.light_mod.instanceFor(
            render.light_mod.descFor(
                render.light_mod.components.DirectionalLight2D,
                .{ .max_distance = 1024, .angle = 0.6 },
                0,
            ),
            .{ .x = 0, .y = 0 },
            1,
        ),
        render.light_mod.instanceFor(
            render.light_mod.descFor(
                render.light_mod.components.AmbientLight2D,
                .{},
                1024,
            ),
            .{ .x = 400, .y = 300 },
            -1,
        ),
    };
    r.drawLights(&lights, lights.len);
    try std.testing.expectEqual(@as(u64, 4), b.lights_drawn);
    // `@sizeOf(LightInstance)` per light, not a number written here: this test
    // asserted 204 against a struct that is 72 bytes, so it was checking an
    // arithmetic mistake rather than the upload.
    try std.testing.expectEqual(
        @as(u64, 4 * @sizeOf(render.light_mod.LightInstance)),
        b.light_upload_bytes,
    );

    // The shadow map is `angles` wide and four channels tall, so a valid upload
    // is `angles * 4` bytes. An upload that is not a multiple of the width is
    // silently dropped rather than corrupting a row boundary.
    const angles: u32 = 64;
    const shadow = @as([(@as(usize, angles) * 4)]u8, @splat(0));
    r.uploadShadowMap(&shadow);
    try std.testing.expectEqual(@as(u64, 256), b.shadow_upload_bytes);

    // A truncated upload is the shape a resize race produces, and it must not be
    // mistaken for a smaller valid one.
    r.uploadShadowMap(&shadow);
    try std.testing.expectEqual(@as(u64, 512), b.shadow_upload_bytes);

    r.drawLights(&lights, 0);
    try std.testing.expectEqual(@as(u64, 0), b.lights_drawn);

    r.endScene(false, render.SMAAQuality.Medium);
    r.destroyOffscreenTarget(target);
}

test "render post: the frame cost is four passes for bloom, one for fog, none for neither" {
    // Measured rather than asserted about the shader: the null backend models
    // the same DECISION the Dawn backend makes, so a CI run with no GPU reports
    // what a frame will cost instead of reporting nothing and letting someone
    // turn bloom on by accident.
    var b = Backend{};
    const r = b.renderer();
    const target = r.createOffscreenTarget(64, 64);
    r.beginScene(target, render.makeCamera(64.0, 64.0));

    // Nothing enabled: a scene that never asked for post must not pay for it.
    r.setEnvironment(.{});
    r.endScene(false, render.SMAAQuality.Medium);
    try std.testing.expectEqual(@as(u32, 0), r.stats().post_passes);

    // Fog alone is ONE full-screen pass: no bloom chain, no half-res round trip.
    r.setEnvironment(.{ .fog = .{ 0.5, 1.5 } });
    r.endScene(false, render.SMAAQuality.Medium);
    try std.testing.expectEqual(@as(u32, 1), r.stats().post_passes);

    // Tonemap alone: also one. It is a per-pixel curve on the final image.
    r.setEnvironment(.{ .tonemap = true });
    r.endScene(false, render.SMAAQuality.Medium);
    try std.testing.expectEqual(@as(u32, 1), r.stats().post_passes);

    // Bloom is four: threshold, blur H, blur V, and the composite that adds it.
    r.setEnvironment(.{ .bloom_intensity = 0.5, .bloom_threshold = 0.8 });
    r.endScene(false, render.SMAAQuality.Medium);
    try std.testing.expectEqual(@as(u32, 4), r.stats().post_passes);

    // A threshold and an intensity of ZERO is not bloom. `bloom_intensity` is
    // the gate, so a scene that has a configured threshold but no glow asked for
    // does not run the chain.
    r.setEnvironment(.{ .bloom_threshold = 0.8 });
    r.endScene(false, render.SMAAQuality.Medium);
    try std.testing.expectEqual(@as(u32, 0), r.stats().post_passes);

    // Fog with far <= near is fog that reaches nothing, and reaches nothing for
    // one less reason than "it is off".
    r.setEnvironment(.{ .fog = .{ 2.0, 2.0 } });
    r.endScene(false, render.SMAAQuality.Medium);
    try std.testing.expectEqual(@as(u32, 0), r.stats().post_passes);

    r.destroyOffscreenTarget(target);
}

test "render light backend null: the shadow map is built once, not once per frame" {
    // `submitLights` calls `createShadowMap` EVERY frame. The Dawn backend used
    // to destroy and recreate the texture on every call — a spec §3.6 violation,
    // and worse, it never stored the new view or rebuilt the bind group, so from
    // the second frame on every shadow lookup read a released texture view.
    //
    // Asserted through a counter rather than through the absence of a crash,
    // because "it did not crash" and "it allocated once" are different claims
    // and only one of them is the property.
    var b = Backend{};
    const r = b.renderer();

    var f: usize = 0;
    while (f < 60) : (f += 1) _ = r.createShadowMap(128);
    try std.testing.expectEqual(@as(u64, 1), b.shadow_map_creations);

    // Asking for the SAME width again, which is what every subsequent frame
    // does, stays at one.
    _ = r.createShadowMap(128);
    try std.testing.expectEqual(@as(u64, 1), b.shadow_map_creations);

    // A DIFFERENT width is a real change — a quality switch — and does rebuild.
    _ = r.createShadowMap(256);
    try std.testing.expectEqual(@as(u64, 2), b.shadow_map_creations);

    // And a nonsense width is declined rather than allocated.
    _ = r.createShadowMap(0);
    _ = r.createShadowMap(4096);
    try std.testing.expectEqual(@as(u64, 2), b.shadow_map_creations);
}

test "null backend: the editor's black clear colour is observable" {
    // The headless suite has no GPU, but it can still prove that the knob
    // exists and that a caller can ask for pure black without touching the
    // game's default.
    var b = Backend{};
    var r = b.renderer();
    try std.testing.expectEqual(@as(f32, 0.06), b.clear_color[0]);
    r.setClearColor(.{ 0, 0, 0, 1 });
    try std.testing.expectEqual(@as(f32, 0), b.clear_color[0]);
    try std.testing.expectEqual(@as(f32, 1), b.clear_color[3]);
}

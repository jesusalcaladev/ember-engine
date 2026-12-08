//! M7: the lighting driver — the piece that makes lights actually appear.
//!
//! # Why this file exists
//!
//! `light.zig` has always been able to gather lights, sweep shadow maps and
//! build a GI field, and `2d.zig` has always been able to submit them. Nothing
//! owned both: the runtime never constructed a `Lighting`, never called
//! `collect`, and never called `submitLights`. A scene with a PointLight2D in it
//! rendered exactly as bright as a scene without one, and every individual
//! component of the system was green.
//!
//! That is the failure mode this file exists to prevent, not to fix: a system
//! whose parts are each correct and which is never assembled is a system that
//! does nothing, and no unit test of the parts can say so.
//!
//! # The order, and why it is this order
//!
//! ```
//!   reserve -> collect -> rasterize -> buildShadowMaps -> buildDirectionalShadows -> submit
//! ```
//!
//! Every step is an input to a later one, and the two that allocate
//! (`reserve`, `resize`) are first, because spec §3.1 forbids allocating once a
//! frame has started. `collect` before `rasterize` because the occluder set is
//! what the mask is made of; `buildShadowMaps` after `rasterize` because it
//! needs both the mask and the channels `collect` granted; the directional
//! masks last because they need the height field `rasterize` wrote.
//!
//! # What is amortized and what is not
//!
//! Both shadow passes skip what did not change. The angular sweep skips a
//! channel whose light has not moved and whose mask is not stale; a directional
//! mask is rebuilt only when its hash (occluders, azimuth, elevation) changes.
//! A resting scene therefore sweeps nothing and builds nothing, and both facts
//! are counters in `Stats` rather than claims in this comment.

const std = @import("std");
const light_mod = @import("light.zig");
/// `project.config`, so this module can apply the settings a project actually
/// ships. Spelled as an import rather than an `anytype` parameter because the
/// fields are the contract and the compiler should be the one holding it to
/// them.
const project_config = @import("project").config;
const render_mod = @import("render.zig");
const two_d = @import("2d.zig");
const atlas_bridge = @import("atlas_bridge.zig");
const Renderer2D = two_d.Renderer2D;
const ecs = @import("ecs");
const core = @import("core");
const core_math = core.math;

/// The clock the lighting system times itself against.
///
/// The system takes a plain function pointer rather than calling a clock it does
/// not own, so a test can pass null and get zeros instead of paying for
/// `clock_gettime` to measure nothing. The DRIVER is the thing that knows this is
/// a real frame loop, so it installs the real clock here: without it
/// `stats.collect_ns` and `stats.sweep_ns` are zero in the runtime and in every
/// benchmark that goes through the driver, which is a measurement of nothing
/// wearing a number. `Lighting` used directly (the unit tests, the raw
/// `measure` benchmark) still overrides it themselves.
fn driverNow() u64 {
    return core.time.monotonicNs();
}

const Lighting = light_mod.Lighting;
const MaskRect = light_mod.MaskRect;

/// How far the mask reaches beyond the viewport, in world units. See
/// `Driver.viewFor` for why it is not zero.
const mask_margin: f32 = 64;

pub const Driver = struct {
    allocator: std.mem.Allocator,
    lighting: Lighting,
    /// The world-space rectangle the mask covers, in units. One unit is one
    /// texel, so this is also what makes the mask resolution a quality dial:
    /// halving `scale` doubles the texels along each axis.
    scale: f32 = 1,


    /// Bumped by `resize` so the caller's `reserve` can happen before a frame.
    needs_resize: bool = false,

    /// The directional mask revision each GPU layer last received. Zero means
    /// "nothing uploaded", and `DirectionalShadow.revision` starts at 1, so a
    /// boot-time upload cannot be mistaken for an already-current layer.
    dir_uploaded: [4]u64 = @as([4]u64, @splat(0)),

    /// The sprite coverage the automatic occluders rasterize from.
    ///
    /// OWNED by the driver and not borrowed, for the same reason the engine owns
    /// its other long-lived subsystems: a loader that registers a mask and then
    /// goes away must not take the pointer with it.
    ///
    /// Named `masks` and not `coverage` because a struct cannot have a field and
    /// a method of the same name -- the accessor below is `coverage()`.
    masks: light_mod.CoverageStore = undefined,

    /// The shadow map's angle count as the BACKEND last sized it. Kept here so a
    /// quality change can tell `submitLights` to re-create rather than relying on
    /// the backend's cache to notice on its own.
    shadow_angles: u32 = 0,

    /// The project's `lighting.shadow_resolution`, kept so `resize` can re-apply
    /// it every time the view changes.
    ///
    /// It was not kept, which meant the setting only survived until the window
    /// moved: `setShadowResolution` computes a SCALE from a view, and `resize`
    /// then divides by that scale, so the moment the view changed the scale went
    /// with it and the mask silently returned to whatever `Driver.init` guessed.
    /// A resolution the user cannot keep is not a resolution.
    ///
    /// `0` means "not configured", and the driver's own default applies.
    shadow_resolution: u32 = 0,

    /// The "looks like global illumination" dials. Kept on the driver and not
    /// in `Lighting` because they are scene-wide LOOK settings, while `Lighting`
    /// is the CPU simulation (gather, mask, sweep). A config apply writes all
    /// four at once — see `applyLightingConfig` — because a bounce without an
    /// ambient floor is a scene with black shadows.
    bounce_intensity: f32 = 0,
    bounce_tint: [3]f32 = .{ 1, 1, 1 },
    bleed: f32 = 0,
    ao_strength: f32 = 0,
    normal_strength: f32 = 1,
    /// Phase 2's specular amplitude. Zero keeps every pre-Phase-2 scene
    /// pixel-identical, which is why the default is off rather than a number.
    specular: f32 = 0,

    /// Whether the quality tier follows the measured sweep cost. On by default:
    /// a top-down world with a moving camera should not fall below 60 fps just
    /// because an author left the shadow map at 1024, and nobody can watch a
    /// profiler while playing. The tier still has a manual override through
    /// `setQuality`, which clears this flag.
    auto_quality: bool = true,
    slow_frames: u32 = 0,
    fast_frames: u32 = 0,

    /// The scene this driver last saw.
    ///
    /// Borrowed, and only between an `update` and the next one — the same
    /// lifetime the engine's other subsystems hold, and deliberately NOT the
    /// pattern `masks` uses. `masks` is data the driver produced and must own;
    /// this is a pointer to somebody else's world, and pretending otherwise
    /// would invite a call after that world was destroyed.
    ///
    /// It exists for `registerCoverageForPage`, which the atlas calls when a page
    /// uploads and which therefore cannot be handed a world by the caller. Set
    /// by `update`, so it is null only in the window between `init` and the
    /// first frame — and an upload landing there is a no-op, because there is no
    /// scene to register coverage against yet.
    world: ?*ecs.World = null,

    pub fn init(allocator: std.mem.Allocator, tier: light_mod.Quality) !Driver {
        var l = try Lighting.init(allocator, tier);
        errdefer l.deinit();
        // The clock, installed here rather than left to every caller. Two owners
        // existed before this line and both forgot: `Lighting.now` defaults to
        // null, and a null clock makes every internal timer read 0. The system
        // then reports "0 ns to collect, 0 ns to sweep" from inside a real frame
        // loop, which is worse than not reporting the split at all.
        l.now = driverNow;
        return .{
            .allocator = allocator,
            .lighting = l,
            .masks = light_mod.CoverageStore.init(allocator),
        };
    }

    pub fn deinit(self: *Driver) void {
        // The store first: `lighting` holds a pointer into it, and freeing the
        // owner first leaves a dangling pointer in a struct that is about to be
        // overwritten anyway -- harmless today and a use-after-free the day
        // someone reads it in a debugger.
        self.masks.deinit();
        self.lighting.coverage_store = null;
        self.lighting.deinit();
        self.* = undefined;
    }

    /// Sizes the mask for a view, and reports whether the caller must `reserve`.
    ///
    /// Split from `reserve` because the count of lights and occluders comes from
    /// the world, and a driver that counted them would need a second query pass
    /// every frame for a number that only matters when something is added.
    pub fn resize(self: *Driver, view: MaskRect) !void {
        // Re-derive the scale from the NEW view before dividing by it. Without
        // this the scale is the one the PREVIOUS view asked for, so every resize
        // moved the mask by exactly the ratio the window moved — which is how a
        // project's `shadow_resolution` turned into a suggestion the moment
        // anything was resized.
        //
        // The re-derivation only runs when a cell count is actually configured:
        // a driver nobody called `setShadowResolution` on keeps whatever scale
        // its constructor guessed, which is the quality tier's default and the
        // behaviour every existing caller relies on.
        if (self.shadow_resolution > 0) {
            self.setShadowResolution(self.shadow_resolution, view);
        }
        const w: u32 = @intFromFloat(@max(1, (view.max.x - view.min.x) / self.scale));
        const h: u32 = @intFromFloat(@max(1, (view.max.y - view.min.y) / self.scale));
        const changed = w != self.lighting.alloc_w or h != self.lighting.alloc_h;
        if (changed) try self.lighting.resize(w, h);
        self.lighting.rect = view;
        self.needs_resize = changed;
    }

    /// Registers coverage for every non-opaque sprite rect in an atlas page, and
    /// writes the resulting index into every actor using one.
    ///
    /// ## Call this once per atlas page, after upload
    ///
    /// This is the loader's whole job for M7's automatic occluders. Before it, an
    /// automatic `LightOccluder2D` cast its sprite's rectangle; after it, the
    /// same scene casts the sprite's silhouette, and nothing in the scene file
    /// changed. That is what "zero dev action" means here.
    ///
    /// The store is owned by the driver, so an owner outliving a reload cannot
    /// dangle. A caller with its own store can set `lighting.coverage_store`
    /// directly instead.
    ///
    /// Not frame work -- it allocates and walks every sprite. A loader call.
    pub fn registerAtlasCoverage(
        self: *Driver,
        world: *ecs.World,
        pixels: []const u8,
        page_w: u32,
        page_h: u32,
    ) !light_mod.CoverageReport {
        self.lighting.coverage_store = &self.masks;
        return light_mod.registerAtlasCoverage(&self.masks, world, pixels, page_w, page_h, .{});
    }

    /// Adapts this driver to `atlas_bridge`'s page-uploaded hook.
    ///
    /// The half of the wiring that is easy to leave out. `registerAtlasCoverage`
    /// above is a correct, tested, benchmarked function that nothing called, so
    /// every automatic occluder in every real build cast its sprite's rectangle
    /// and `coverage_used` never left zero. This is the piece that makes the
    /// upload path call it: `uploadAtlas` owns the moment a page's pixels become
    /// authoritative and knows nothing about sprites, so the knowledge crosses
    /// over as a function pointer rather than as a dependency.
    ///
    /// Install it with `atlas_mgr.onPageUploaded(driver, Driver.registerCoverageForPage)`.
    /// The `ctx` is the driver; the `world` comes from `self.world`, which
    /// `init` installs, so the caller does not have to hand the scene in twice.
    ///
    /// Errors are swallowed on purpose, and that deserves an explanation: the hook
    /// runs inside `uploadAtlas`, which has no way to report "the lighting system
    /// was short on memory" to whoever asked for the atlas. Failing the upload
    /// would turn a shadow that is the wrong SHAPE into a frame that does not
    /// draw. So the page uploads, and the reason is counted where it can be seen
    /// — `coverage_dropped` is the number to watch, and a scene where it climbs
    /// is a scene with rectangle shadows and no explanation for them.
    pub fn registerCoverageForPage(
        ctx: *anyopaque,
        pixels: []const u8,
        page_w: u32,
        page_h: u32,
    ) anyerror!void {
        const self: *Driver = @ptrCast(@alignCast(ctx));
        const world = self.world orelse return;
        _ = self.registerAtlasCoverage(world, pixels, page_w, page_h) catch {
            self.lighting.stats.coverage_dropped += 1;
            return;
        };
    }

    /// The coverage store this driver owns. Public so a tool can inspect what a
    /// page registered, and so an editor can tell an author why a sprite's shadow
    /// is a rectangle: it registered nothing, because the sprite is opaque and for
    /// an opaque sprite a rectangle IS the silhouette.
    pub fn coverage(self: *const Driver) *const light_mod.CoverageStore {
        return &self.masks;
    }

    /// Changes the quality tier. Delegates, and reports whether it took.
    ///
    /// The editor's quality dropdown's whole job, so it lives here rather than
    /// being four things a caller has to do in the right order.
    pub fn setQuality(self: *Driver, tier: light_mod.Quality) bool {
        // A manual choice outranks the automatic policy; otherwise the auto
        // policy would undo the user's dropdown on the next slow frame.
        self.auto_quality = false;
        return self.applyTier(tier);
    }

    fn applyTier(self: *Driver, tier: light_mod.Quality) bool {
        const ok = self.lighting.setQuality(tier) catch return false;
        // The shadow map's width follows the tier, so the texture has to be
        // rebuilt. `createShadowMap` is the thing that knows, and it caches on
        // the angle count — so this is a call, not a flag.
        self.shadow_angles = self.lighting.angles;
        return ok;
    }

    pub fn quality(self: *const Driver) light_mod.Quality {
        return self.lighting.quality();
    }

    /// The world-space rectangle the mask covers, from the camera's view and the
    /// framebuffer's size.
    ///
    /// PADDED by `mask_margin`, and that padding is the whole reason this is a
    /// function rather than the viewport passed straight through: the mask is
    /// also where the shadow SWEEPS start, and a light just off the left edge of
    /// the screen casts a shadow onto the visible part. A mask that stopped at
    /// the viewport would silently drop those shadows — and silently is how it
    /// would be found, by a user whose torches cast shadows that fade out a few
    /// pixels past the edge of the window.
    ///
    /// The margin matches the sprite culler's, for the same reason, and reusing
    /// the number is better than having two that agree by accident.
    pub fn viewFor(view: ?ecs.camera.View, fb_w: u32, fb_h: u32) MaskRect {
        const w: f32 = @floatFromInt(@max(1, fb_w));
        const h: f32 = @floatFromInt(@max(1, fb_h));
        const v = view orelse return .{
            // The identity camera shows `w x h` world units centred on the
            // origin, so that is the mask for a scene with no camera at all.
            .min = .{ .x = -w * 0.5 - mask_margin, .y = -h * 0.5 - mask_margin },
            .max = .{ .x = w * 0.5 + mask_margin, .y = h * 0.5 + mask_margin },
        };
        const hw = v.viewport_w / v.zoom * 0.5 + mask_margin;
        const hh = v.viewport_h / v.zoom * 0.5 + mask_margin;
        return .{
            .min = .{ .x = v.cx - hw, .y = v.cy - hh },
            .max = .{ .x = v.cx + hw, .y = v.cy + hh },
        };
    }

    /// One frame of lighting, up to but not including submission.
    ///
    /// Split from `submit` so a caller can inspect `Stats` or encode the GI field
    /// between the two, and so a test can drive the CPU half with no renderer at
    /// all.
    pub fn update(self: *Driver, world: *ecs.World, now_ns: i128) void {
        const l = &self.lighting;
        // Remembered for `registerCoverageForPage`, which the atlas calls without
        // a world. Recorded first so that a hook firing during this same update
        // sees the scene it is being asked about.
        self.world = world;
        l.collect(world, l.rect);

        // The mask is only rasterized when it would come out different. A
        // rasterizer that runs unconditionally turns "shadows are free until
        // something moves" into "shadows cost a grid fill every frame", and
        // `collect` already computed the answer.
        if (l.mask_changed) l.rasterize();
        l.buildShadowMaps();
        // The sun's projected masks. After `buildShadowMaps` because they read
        // the height field `rasterize` wrote, and after `collect` because the
        // channels they are built for only exist then.
        l.buildDirectionalShadows();

        // Fake bounce. One flat, unshadowed, tinted ambient per key light, built
        // from the lights `collect` just gathered. It is CPU work only: the GPU
        // sees an ordinary ambient instance and pays nothing extra for the
        // "bounced" light, which is the whole point of faking it.
        if (self.bounce_intensity > 0 and l.lights.items.len != 0) {
            l.addBounceLights(self.bounce_intensity, self.bounce_tint);
        }

        // Automatic quality reads the SWEEP we just built, not the frame time:
        // a slow frame caused by a script must not make the shadows look worse.
        // Hysteresis matters — without it a light crossing the 4 ms boundary
        // would flip the tier every other frame and rebuild the shadow texture
        // while the player is watching.
        self.updateAutoQuality();
        _ = now_ns;
    }

    fn updateAutoQuality(self: *Driver) void {
        if (!self.auto_quality) return;
        const ns = self.lighting.stats.sweep_ns;
        if (ns > 4_000_000) {
            self.fast_frames = 0;
            self.slow_frames += 1;
            if (self.slow_frames >= 30) {
                _ = self.applyTier(light_mod.qualityFromCost(ns));
                self.slow_frames = 0;
            }
        } else if (ns < 1_500_000) {
            self.slow_frames = 0;
            self.fast_frames += 1;
            if (self.fast_frames >= 120) {
                _ = self.applyTier(light_mod.qualityFromCost(ns));
                self.fast_frames = 0;
            }
        } else {
            self.slow_frames = 0;
            self.fast_frames = 0;
        }
    }

    /// Sets the shadow map's longest side, in cells, for a view of this size.
    ///
    /// The other half of `lighting`'s config surface, and unlike `gi_resolution`
    /// it is expressed in CELLS rather than as a scale factor. A developer
    /// reading a config wants to say "my shadows are 2048 across"; making them
    /// divide a view by a float to arrive there would put a unit conversion
    /// between the question and the answer.
    ///
    /// The result lands in `scale`, which is what `resize` already divides by, so
    /// this needs no second path into the mask size — and it does NOT resize. The
    /// caller does that, because resizing allocates and this does not; splitting
    /// them means a caller that resizes anyway pays for it once.
    pub fn setShadowResolution(self: *Driver, cells: u32, view: MaskRect) void {
        if (cells == 0) return;
        self.shadow_resolution = cells;
        const longest = @max(view.max.x - view.min.x, view.max.y - view.min.y);
        if (longest <= 0) return;
        // `resize` computes `cells_wanted = extent / scale`, so the scale that
        // yields `cells` is `extent / cells` — NOT its reciprocal, which is the
        // mistake that made this read 8192 when asked for 512.
        const want = longest / @as(f32, @floatFromInt(cells));
        // Clamped rather than trusted: a scale of 0 is a division by zero and a
        // scale of 0.01 is a 100x mask nobody asked for.
        self.scale = std.math.clamp(want, 1.0 / 16.0, 4.0);
    }

    /// Applies a project's whole `lighting` section in one call.
    ///
    /// ONE entry point rather than four setters, because the values are not
    /// independent and applying them separately is how a config ends up
    /// half-installed: a resolution that took effect with a backend that did
    /// not, or a bounce albedo with no bounce running. The order below is the
    /// order they must be applied in — resolution first, because the backend's
    /// buffers are sized from it.
    ///
    /// Allocates when it changes, so it belongs with `resize` and not inside a
    /// frame. The editor's settings panel applies configs between frames.
    /// Applies `project.config`'s `lighting` section to this driver.
    ///
    /// Concrete and spelled out because the moment this takes an `anytype` again
    /// the same class of mistake returns, and the compile error that would have
    /// caught it only appears when a caller finally exists.
    pub fn applyLightingConfig(self: *Driver, c: project_config.Lighting) !void {
        self.setShadowResolution(@intCast(@max(c.shadow_resolution, 256)), self.lighting.rect);
        // The look dials are just numbers: no allocation, so they can be applied
        // together even this late. Bounce is deliberately clamped to 2 — a larger
        // value stops reading as fill light and starts reading as a second sun.
        self.bounce_intensity = @max(0, @min(c.bounce_intensity, 2));
        self.bleed = @max(0, @min(c.bleed, 1));
        self.ao_strength = @max(0, @min(c.ao_strength, 1));
        self.normal_strength = @max(0, @min(c.normal_strength, 2));
        self.specular = @max(0, @min(c.specular, 2));
        // The 2.5D model's two scene-wide constants. They are inputs to the
        // occluder hash, so changing either rebuilds the masks on the next frame
        // instead of waiting for a wall to move.
        self.lighting.default_occluder_height = @max(c.default_occluder_height, 0);
        self.lighting.max_shadow_length = @max(c.max_shadow_length, 1);
    }

    /// The `LightFrame` for `Renderer2D.submitLights`.
    pub fn frame(self: *Driver, env: render_mod.SceneEnvironment) Renderer2D.LightFrame {
        const l = &self.lighting;
        var f: Renderer2D.LightFrame = .{
            .lights = l.lights.items,
            .shadow = l.shadow,
            .angles = l.angles,
            .env = .{
                .ambient = env.ambient,
                // The scene owns ambient; the driver owns the automatic-lighting
                // look dials so a project config or an editor slider can change
                // them without rebuilding an Environment component.
                .bounce_intensity = self.bounce_intensity,
                .bounce_tint = self.bounce_tint,
                .bleed = self.bleed,
                .ao_strength = self.ao_strength,
                .normal_strength = self.normal_strength,
                .specular = self.specular,
                // Fog, bloom, tonemap, fade, tint and grade still come from the
                // scene Environment and must survive this copy.
                .fog = env.fog,
                .fog_color = env.fog_color,
                .tonemap = env.tonemap,
                .bloom_intensity = env.bloom_intensity,
                .bloom_threshold = env.bloom_threshold,
                .fade_color = env.fade_color,
                .tint_color = env.tint_color,
                .tint_mode = env.tint_mode,
                .vignette = env.vignette,
                .grain = env.grain,
                .chromatic = env.chromatic,
            },
        };

        // The projected sun masks: one slice per layer, EMPTY unless that layer
        // was rebuilt since the GPU last saw it. A resting scene with a fixed
        // sun therefore uploads nothing, which is the same amortization the
        // angular map gets — and a moving sun uploads only the layer it moved.
        f.mask_min = .{ l.rect.min.x, l.rect.min.y };
        f.mask_size = .{ l.rect.max.x - l.rect.min.x, l.rect.max.y - l.rect.min.y };
        for (&l.directional, 0..) |*d, i| {
            if (!d.built or d.mask.len == 0) continue;
            if (self.dir_uploaded[i] == d.revision) continue;
            self.dir_uploaded[i] = d.revision;
            f.directional[i] = d.mask;
            f.directional_w = d.w;
            f.directional_h = d.h;
        }
        return f;
    }

    /// Updates and submits in one call — the path the runtime uses.
    pub fn render(
        self: *Driver,
        world: *ecs.World,
        r: *two_d.Renderer2D,
        backend: render_mod.Renderer,
        env: render_mod.SceneEnvironment,
        now_ns: i128,
    ) usize {
        self.update(world, now_ns);
        const n = r.submitLights(backend, self.frame(env));
        return n;
    }

    /// The world's `Environment` as the renderer's plain form.
    ///
    /// A free function rather than a method because the Environment is a
    /// COMPONENT and the driver holds no world between frames.
    pub fn environmentOf(world: *ecs.World, fallback: ecs.components.Environment) render_mod.SceneEnvironment {
        var it = world.query(.{ecs.components.Environment});
        const e = it.next() orelse return toScene(&fallback);
        return toScene(e.get(ecs.components.Environment));
    }

    fn toScene(env: *const ecs.components.Environment) render_mod.SceneEnvironment {
        // Every dial on the component must reach the renderer. The draft only
        // copied `ambient`, so `fog`, `bloom_*`, `tonemap` and the grade were
        // editable in the inspector and documented in the reference — and
        // inert in a shipped frame. This is the same class of bug as the
        // `lighting` config section that was parsed but never applied.
        return .{
            .ambient = env.ambient(),
            .fog = env.fog,
            .fog_color = env.fog_color,
            .bloom_intensity = env.bloom_intensity,
            .bloom_threshold = env.bloom_threshold,
            .tonemap = env.tonemap,
            .vignette = env.vignette,
            .grain = env.grain,
            .chromatic = env.chromatic,
        };
    }
};

/// Degrees to radians, exported because the driver's public surface talks in
/// angles everywhere else and a caller should not have to remember which.
pub fn deg(d: f32) f32 {
    return core_math.degToRad(d);
}

// ── the end-to-end check ─────────────────────────────────────────────────────
//
// Every other lighting test drives one piece: the collector, the sweep, the
// sampler, the backend's counters. This one drives the WHOLE THING — real
// components into a real world, through the real driver, into the real
// renderer, landing on the null backend's counters.
//
// It exists because of a specific failure that already happened: every part of
// the lighting system was green, and no scene was ever lit, because nothing
// owned a `Lighting` and nothing called `submitLights`. A subsystem whose parts
// each pass and which is never assembled needs a test that assembles it, and
// the only honest version of that test counts what came out the far end.

const testing = std.testing;
const components = ecs.components;

/// A world with one of each light kind, one occluder, and an Environment.
fn litWorld(world: *ecs.World, l: *Lighting) !void {
    try l.resize(64, 64);
    try l.reserve(8, 8);
    l.rect = .{ .min = .{ .x = 0, .y = 0 }, .max = .{ .x = 64, .y = 64 } };

    _ = try world.spawn(.{
        components.Transform{ .position = .{ .x = 16, .y = 32 } },
        components.PointLight2D{ .radius = 40 },
    });
    _ = try world.spawn(.{
        components.Transform{ .position = .{ .x = 48, .y = 16 } },
        components.SpotLight2D{ .radius = 48, .cone_angle = 1.2 },
    });
    _ = try world.spawn(.{components.DirectionalLight2D{ .height = 0.5 }});
    _ = try world.spawn(.{components.AmbientLight2D{}});

    // A wall at x = 30..32, so the point light's shadow map has something to
    // find. Without an occluder the sweep has nothing to sweep and the test
    // would pass on a scene that can never cast a shadow.
    var poly = components.OccluderPolygon{};
    poly.count = 4;
    poly.points = .{ 30, 0, 32, 0, 32, 64, 30, 64, 0, 0, 0, 0, 0, 0, 0, 0 };
    _ = try world.spawn(.{
        components.Transform{ .position = .{ .x = 0, .y = 0 } },
        components.LightOccluder2D{
            .mode = .manual,
            .polygon = poly,
        },
    });
    _ = try world.spawn(.{components.Environment{ .ambient_energy = 2.0 }});
}

test "render light driver: a scene with four lights reaches the backend, lit" {
    var d = try Driver.init(testing.allocator, .high);
    defer d.deinit();
    var world = ecs.World.init(testing.allocator);
    defer world.deinit();
    try litWorld(&world, &d.lighting);

    var r2d = two_d.Renderer2D.init(testing.allocator);
    defer r2d.deinit();
    var nb = render_mod.backend_null.Backend{};
    const backend = nb.renderer();

    const target = backend.createOffscreenTarget(128, 128);
    defer backend.destroyOffscreenTarget(target);
    backend.beginScene(target, render_mod.makeCamera(128.0, 128.0));

    const drawn = d.render(&world, &r2d, backend, Driver.environmentOf(&world, .{}), 1000);

    // Four components in, four lights out. The number is the whole assertion:
    // it can only be right if the collector read four DIFFERENT component types
    // and each one produced a distinct kind.
    try testing.expectEqual(@as(usize, 4), drawn);
    try testing.expectEqual(@as(u64, 4), nb.lights_drawn);

    // The shadow map was uploaded, and the occluder made it non-empty. A
    // zero-length upload would mean the map never reached the GPU.
    try testing.expect(nb.shadow_upload_bytes > 0);

    // And the SUN's projected mask reached the backend, with the world
    // rectangle the shader needs to index it. The CPU building a mask nobody
    // uploads is the same failure as no mask at all, one layer down.
    try testing.expect(d.lighting.stats.directional_masks >= 1);
    try testing.expect(nb.directional_uploads >= 1);
    try testing.expect(nb.light_mask_rect[2] > 0 and nb.light_mask_rect[3] > 0);

    // The Environment reached the backend with its energy applied: the default
    // ambient is 0.09 and the test set energy 2, so 0.18 is the only correct
    // answer and a default-valued 0.09 would mean the uniform is not being
    // written from the component at all.
    try testing.expectApproxEqAbs(@as(f32, 0.09 * 2.0), nb.environment.ambient[0], 0.001);

    // And the lights are not all the same shape: one ambient, one directional,
    // two point-ish. An ambient that reached this point as a spot light would
    // still be four instances, so the count alone cannot catch that.
    var kinds = @as([4]bool, @splat(false));
    for (d.lighting.lights.items) |inst| kinds[@intFromEnum(inst.kind())] = true;
    try testing.expect(kinds[0] and kinds[1] and kinds[2] and kinds[3]);

    backend.endScene(false, render_mod.SMAAQuality.Medium);
}

test "render light driver: fake bounce and the new resolve reach the backend" {
    // The failure this guards is the same one the four-light test guards, one
    // layer up: `addBounceLights` and `resolveLighting` can both be correct in
    // isolation and still never be called by a real frame. Counts at the far end
    // of the null backend are the only honest proof of assembly.
    var d = try Driver.init(testing.allocator, .high);
    defer d.deinit();
    d.auto_quality = false;
    d.bounce_intensity = 0.25;
    d.bleed = 0.35;
    d.ao_strength = 0.6;
    var world = ecs.World.init(testing.allocator);
    defer world.deinit();
    try litWorld(&world, &d.lighting);

    var r2d = two_d.Renderer2D.init(testing.allocator);
    defer r2d.deinit();
    var nb = render_mod.backend_null.Backend{};
    const backend = nb.renderer();
    const target = backend.createOffscreenTarget(128, 128);
    defer backend.destroyOffscreenTarget(target);
    backend.beginScene(target, render_mod.makeCamera(128.0, 128.0));

    const drawn = d.render(&world, &r2d, backend, Driver.environmentOf(&world, .{}), 1000);
    // litWorld has one spot and one directional key: two flat, unshadowed
    // bounces appended after the original four lights.
    try testing.expectEqual(@as(usize, 6), drawn);
    try testing.expectEqual(@as(u32, 2), d.lighting.stats.bounce_lights);
    // AO (1) + bleed (2) + resolve (1): the scene paid for four passes, and a
    // backend that never invoked them would report zero.
    try testing.expectEqual(@as(u32, 4), nb.light_resolves);
    try testing.expectApproxEqAbs(@as(f32, 0.35), nb.environment.bleed, 0.001);
    try testing.expectApproxEqAbs(@as(f32, 0.6), nb.environment.ao_strength, 0.001);
    backend.endScene(false, render_mod.SMAAQuality.Medium);
}

test "render light driver: the mask covers the viewport AND the margin around it" {
    // The margin is the assertion. A mask that stops at the viewport edge drops
    // the shadow of any light just outside it, and a light just outside the
    // screen is most of them — which is how a scene ends up with shadows that
    // fade out a few pixels before the window does.
    const w: u32 = 800;
    const h: u32 = 600;

    const identity = Driver.viewFor(null, w, h);
    // No camera: the identity view is `w x h` centred on the origin.
    try testing.expectApproxEqAbs(@as(f32, -400 - 64), identity.min.x, 0.001);
    try testing.expectApproxEqAbs(@as(f32, 400 + 64), identity.max.x, 0.001);
    try testing.expectApproxEqAbs(@as(f32, -300 - 64), identity.min.y, 0.001);
    try testing.expectApproxEqAbs(@as(f32, 300 + 64), identity.max.y, 0.001);

    // And it is CENTRED, because an off-centre mask would put the shadow sweeps
    // in the wrong place relative to the sprites they fall on.
    try testing.expectApproxEqAbs(
        (identity.min.x + identity.max.x) * 0.5,
        0,
        0.001,
    );

    // A zoomed-out camera widens the rect by 1/zoom and keeps the margin
    // ABSOLUTE, not proportional: the margin exists for lights just off screen,
    // and how far off screen is a world distance rather than a screen fraction.
    const wide = Driver.viewFor(.{
        .cx = 0,
        .cy = 0,
        .zoom = 0.5,
        .viewport_w = w,
        .viewport_h = h,
    }, w, h);
    try testing.expectApproxEqAbs(@as(f32, 800 + 64), wide.max.x, 0.001);
    try testing.expectApproxEqAbs(@as(f32, -800 - 64), wide.min.x, 0.001);

    // A camera off the origin moves the rect with it.
    const panned = Driver.viewFor(.{
        .cx = 1000,
        .cy = -500,
        .zoom = 1,
        .viewport_w = w,
        .viewport_h = h,
    }, w, h);
    try testing.expectApproxEqAbs(@as(f32, 1000 + 400 + 64), panned.max.x, 0.001);
    try testing.expectApproxEqAbs(@as(f32, -500 - 300 - 64), panned.min.y, 0.001);
}

test "render light driver: setQuality reconfigures what it claims to, not just a field" {
    // The tiers change something ALREADY ALLOCATED — the angle count, the
    // channel invalidation — and writing `cfg` alone
    // would leave the buffers sized for the old tier while every read went to the
    // new one. So this asserts the things that actually moved.
    var d = try Driver.init(testing.allocator, .high);
    defer d.deinit();

    try testing.expectEqual(light_mod.Quality.high, d.quality());
    const high_angles = d.lighting.angles;
    try testing.expectEqual(@as(u8, 4), d.lighting.cfg.shadowLights());

    try testing.expect(d.setQuality(.low));
    try testing.expectEqual(light_mod.Quality.low, d.quality());
    try testing.expect(d.lighting.angles < high_angles);
    try testing.expect(d.lighting.cfg.shadowLights() < 4);
    // And the backend is told, because the shadow map's WIDTH has to follow.
    try testing.expectEqual(@as(u32, d.lighting.angles), d.shadow_angles);

    // Down, then back up, which is what a user does to a slider.
    try testing.expect(d.setQuality(.high));
    try testing.expectEqual(light_mod.Quality.high, d.quality());
    try testing.expectEqual(high_angles, d.lighting.angles);
}

test "render light driver: the cheapest tier is `.off` and stays `.off`" {
    // GI took the pyramid with it, and with it the one honest "no" a quality
    // change used to have to give: `.off` has nothing to allocate, so asking
    // for more could never answer yes here. What is left to assert is that the
    // tier round-trips, because a `setQuality` that silently kept the old tier
    // is the same defect in a smaller costume.
    var d = try Driver.init(testing.allocator, .off);
    defer d.deinit();

    try testing.expectEqual(light_mod.Quality.off, d.quality());

    // Down is always available — there is nothing to allocate.
    try testing.expect(d.setQuality(.off));
    try testing.expectEqual(light_mod.Quality.off, d.quality());
    // And up is: the shadow angle budget is a number, not a pyramid.
    try testing.expect(d.setQuality(.medium));
    try testing.expectEqual(light_mod.Quality.medium, d.quality());
    try testing.expect(d.setQuality(.low));
    try testing.expectEqual(light_mod.Quality.low, d.quality());
}


test "render light driver: a quality change invalidates every shadow channel" {
    // The maps were swept for the OLD angle count. Leaving them marked built
    // would mean the first frame at the new tier sweeps nothing and every light
    // casts a shadow sampled from a map of the wrong width.
    var d = try Driver.init(testing.allocator, .high);
    defer d.deinit();
    try d.lighting.resize(64, 64);
    try d.lighting.reserve(8, 8);
    d.lighting.rect = .{ .min = .{ .x = 0, .y = 0 }, .max = .{ .x = 64, .y = 64 } };

    var world = ecs.World.init(testing.allocator);
    defer world.deinit();
    var i: usize = 0;
    while (i < 4) : (i += 1) {
        _ = try world.spawn(.{
            components.Transform{ .position = .{ .x = @as(f32, @floatFromInt(i)) * 16 + 8, .y = 32 } },
            components.PointLight2D{ .radius = 24, .base = .{ .cast_shadows = true } },
        });
    }
    d.lighting.collect(&world, d.lighting.rect);
    d.lighting.rasterize();
    d.lighting.buildShadowMaps();
    try testing.expectEqual(@as(u32, 4), d.lighting.stats.shadow_lights);
    // Built, so every channel is marked built.
    for (d.lighting.channel_built) |b| try testing.expect(b);

    try testing.expect(d.setQuality(.low));
    // And now none of them are.
    for (d.lighting.channel_built) |b| try testing.expect(!b);
}

test "render light driver: the driver's own store makes an occluder's silhouette, end to end" {
    // The whole ROADMAP promise in one test: a page goes in, a sprite with a hole
    // comes out occluding by its silhouette, and the author's scene file is never
    // touched. Everything else in the lighting system is downstream of this.
    var d = try Driver.init(testing.allocator, .high);
    defer d.deinit();
    try d.lighting.resize(32, 32);
    try d.lighting.reserve(8, 8);
    d.lighting.rect = .{ .min = .{ .x = 0, .y = 0 }, .max = .{ .x = 32, .y = 32 } };

    const w: u32 = 32;
    var page: [w * w * 4]u8 = undefined;
    for (0..w) |y| {
        for (0..w) |x| {
            page[(y * w + x) * 4 + 3] = if (x >= 12 and x < 20 and y >= 12 and y < 20) 0 else 255;
        }
    }

    var world = ecs.World.init(testing.allocator);
    defer world.deinit();
    _ = try world.spawn(.{
        components.Transform{ .position = .{ .x = 16, .y = 16 } },
        // uv naming a sub-rect rather than the whole page: the whole page is the
        // "no texture" default and registers nothing.
        components.Sprite{
            .size = .{ .x = 32, .y = 32 },
            .uv = .{ 0.0625, 0.0625, 0.9375, 0.9375 },
        },
        components.LightOccluder2D{ .mode = .auto_sdf, .alpha_threshold = 0.5 },
    });

    const report = try d.registerAtlasCoverage(&world, &page, w, w);
    try testing.expectEqual(@as(u32, 1), report.rects);
    try testing.expectEqual(@as(u32, 1), report.registered);
    try testing.expectEqual(@as(u32, 0), report.fully_opaque);
    try testing.expectEqual(@as(usize, 1), d.coverage().count());

    d.update(&world, 0);

    // The hole. With the rectangle fallback this cell would be 255, and the shadow
    // would be a solid block over a gap the viewer can see through.
    try testing.expectEqual(@as(u8, 0), d.lighting.mask[16 * 32 + 16]);
    // And the sprite's corners, which are solid.
    try testing.expectEqual(@as(u8, 255), d.lighting.mask[1 * 32 + 1]);
    try testing.expectEqual(@as(u8, 255), d.lighting.mask[30 * 32 + 30]);

    // The mask's own dirty flag is NOT asserted here any more. It used to be,
    // and the assertion passed for a reason that no longer exists: the step
    // after the rasterize (building the distance field from the mask) cleared
    // `dirty`, and that step went with GI. `dirty` now means "the mask changed
    // and nothing has re-derived anything from it yet", and its only remaining
    // consumer is the shadow sweep. Asserting either value would encode a claim
    // about a pipeline this no longer has.
}

test "render light driver: a whole-page sprite is the no-atlas default and registers nothing" {
    // `uv = (0,0,1,1)` is what a sprite with no atlas texture carries. Making a
    // coverage mask of the ENTIRE page would give every untextured sprite the
    // page's contents -- so it is declined, and the rectangle fallback is right.
    var d = try Driver.init(testing.allocator, .high);
    defer d.deinit();

    var blank: [16 * 16 * 4]u8 = undefined;
    @memset(&blank, 0);

    var world = ecs.World.init(testing.allocator);
    defer world.deinit();
    _ = try world.spawn(.{
        components.Transform{},
        components.Sprite{ .size = .{ .x = 16, .y = 16 } },
        components.LightOccluder2D{ .mode = .auto_sdf },
    });

    const report = try d.registerAtlasCoverage(&world, &blank, 16, 16);
    try testing.expectEqual(@as(u32, 0), report.rects);
    try testing.expectEqual(@as(u32, 0), report.registered);
    try testing.expectEqual(@as(usize, 0), d.coverage().count());
}

test "render light driver: the store outlives a reload, because the driver owns it" {
    // A loader that registers a mask and then goes away must not take the pointer
    // with it. The driver owns it, so this is an assertion about ownership rather
    // than about arithmetic.
    var d = try Driver.init(testing.allocator, .high);
    defer d.deinit();
    try d.lighting.resize(16, 16);
    try d.lighting.reserve(8, 8);
    d.lighting.rect = .{ .min = .{ .x = 0, .y = 0 }, .max = .{ .x = 16, .y = 16 } };

    var page: [16 * 16 * 4]u8 = undefined;
    for (0..16) |y| {
        for (0..16) |x| {
            page[(y * 16 + x) * 4 + 3] = if (x < 8 and y < 8) 0 else 255;
        }
    }
    var world = ecs.World.init(testing.allocator);
    defer world.deinit();
    _ = try world.spawn(.{
        components.Transform{ .position = .{ .x = 8, .y = 8 } },
        components.Sprite{ .size = .{ .x = 16, .y = 16 }, .uv = .{ 0, 0, 0.5, 0.5 } },
        components.LightOccluder2D{ .mode = .auto_sdf },
    });

    {
        // A nested scope standing in for a loader that comes and goes.
        _ = try d.registerAtlasCoverage(&world, &page, 16, 16);
    }
    // Still registered, and the lookup still resolves through `collect`.
    try testing.expectEqual(@as(usize, 1), d.coverage().count());
    d.update(&world, 0);
    try testing.expectEqual(@as(u32, 1), d.lighting.stats.coverage_used);
    try testing.expect(d.lighting.coverage_store != null);
}

test "render light driver: the atlas upload hook is what makes coverage reachable" {
    // The gap this closes, stated as a test.
    //
    // `registerAtlasCoverage` was correct, tested and benchmarked, and called
    // from nowhere in the engine. Automatic occluders therefore cast rectangles
    // in every real build, `coverage_used` was a permanent zero, and nothing
    // reported it: the ROADMAP line "alpha threshold, zero dev action" was true
    // of the unit test above it and false of the game.
    //
    // The unit test directly above proves the driver can do it when asked. This
    // one proves something is actually ASKING — that the atlas's upload path
    // reaches the driver on its own, which is the difference between a feature
    // that works and a feature that can work.
    //
    // Both halves are real: a real `AtlasManager`, a real page with a real hole
    // in it, and the real `uploadAtlas`. Only the GPU call is stubbed, because
    // that is the one thing a headless test cannot have.
    var d = try Driver.init(testing.allocator, .high);
    defer d.deinit();
    try d.lighting.resize(32, 32);
    try d.lighting.reserve(8, 8);
    d.lighting.rect = .{ .min = .{ .x = 0, .y = 0 }, .max = .{ .x = 32, .y = 32 } };

    // The page is BIGGER than the sprite, on purpose. `spriteRect` skips a rect
    // that covers its whole page -- a full-page sprite's coverage would be the
    // page, so cropping it would be copying a megabyte to learn nothing. A
    // fixture where the sprite fills the page therefore registers nothing, and
    // for a reason that has nothing to do with the hook: a test shaped like that
    // would pass or fail for the wrong reason.
    const page_side: u32 = 64;
    const spr: u32 = 32;
    var mgr = try atlas_bridge.AtlasManager.init(testing.allocator, page_side, page_side, 0);
    defer mgr.deinit(testing.allocator);

    var world = ecs.World.init(testing.allocator);
    defer world.deinit();

    // One sprite with a hole punched in the middle. A fully opaque sprite's
    // rectangle IS its silhouette, so a fixture with no hole would pass with
    // coverage disabled and prove nothing at all.
    var pixels: [spr * spr * 4]u8 = undefined;
    for (0..spr) |y| {
        for (0..spr) |x| {
            const inside = x >= 12 and x < 20 and y >= 12 and y < 20;
            const off = (y * spr + x) * 4;
            pixels[off + 0] = 255;
            pixels[off + 1] = 255;
            pixels[off + 2] = 255;
            pixels[off + 3] = if (inside) 0 else 255;
        }
    }

    const sprite_e = try world.spawn(.{
        components.Transform{ .position = .{ .x = 16, .y = 16 } },
        components.Sprite{ .uv = .{ 0, 0, 1, 1 }, .layer = 0 },
        components.LightOccluder2D{ .mode = .auto_sdf },
        components.PointLight2D{ .radius = 64 },
    });

    // The wiring. Nothing else in the engine does this, which is the point.
    // `Image` is `assets`', re-exported by `atlas_bridge` -- the same type the
    // asset pipeline hands the atlas, which is the point of the seam existing at
    // all rather than being a test-only path.
    const Image = atlas_bridge.Image;
    const image = Image{
        .width = spr,
        .height = spr,
        .channels = 4,
        .pixels = &pixels,
    };
    _ = try mgr.addImage(testing.allocator, "sprite.png", image);

    // The sprite's rect comes from the atlas rather than being assumed, so the
    // test cannot pass because the two happened to agree.
    const placed = mgr.entries.get("sprite.png").?;
    world.get(sprite_e, components.Sprite).?.uv = placed.uv;

    mgr.onPageUploaded(&d, Driver.registerCoverageForPage);

    // One frame before the upload, which is the order the engine is in: the
    // driver learns the world on its first `update`, and atlas pages upload
    // afterwards. Without this the hook no-ops -- which is correct, and is the
    // subject of the test below -- and this test would fail for a reason that has
    // nothing to do with the wiring it is checking.
    d.update(&world, 0);

    const Upload = struct {
        fn create(_: *anyopaque, _: u32, _: u32, _: []const u8) ?*anyopaque {
            // A non-null handle, because `uploadAtlas` treats null as failure and
            // would return before the hook -- which would make this test pass for
            // the wrong reason, and quietly.
            return @ptrFromInt(0x1000);
        }
    };
    _ = try atlas_bridge.uploadAtlas(@ptrFromInt(0x2000), &mgr, Upload.create);

    // The hook ran, and it ran on the driver's own store.
    try testing.expectEqual(@as(usize, 1), d.coverage().count());

    // And the silhouette reaches the occluder, which is the part the ROADMAP
    // actually promises.
    d.update(&world, 0);
    try testing.expectEqual(@as(u32, 1), d.lighting.stats.coverage_used);
}

test "render light driver: every Environment dial reaches the scene" {
    // `toScene` used to copy only `ambient`. Fog, bloom, tonemap and the grade
    // were editable, serialized, documented and inert — the same failure mode
    // as the `lighting` config section that was parsed but never applied.
    var world = ecs.World.init(testing.allocator);
    defer world.deinit();
    var src = components.Environment{
        .fog = .{ 10, 90 },
        .fog_color = .{ 0.2, 0.3, 0.4, 0.7 },
        .bloom_intensity = 0.4,
        .bloom_threshold = 0.8,
        .tonemap = true,
        .vignette = 0.3,
        .grain = 0.02,
        .chromatic = 0.15,
    };
    const env = Driver.environmentOf(&world, src);
    try testing.expectEqual(src.fog, env.fog);
    try testing.expectEqual(src.fog_color, env.fog_color);
    try testing.expectEqual(src.bloom_intensity, env.bloom_intensity);
    try testing.expectEqual(src.bloom_threshold, env.bloom_threshold);
    try testing.expectEqual(src.tonemap, env.tonemap);
    try testing.expectEqual(src.vignette, env.vignette);
    try testing.expectEqual(src.grain, env.grain);
    try testing.expectEqual(src.chromatic, env.chromatic);
    _ = &src;
}

test "render light driver: a coverage hook with no world is a no-op, not a crash" {
    // The hook's `ctx` is installed before the driver has a world, because that
    // is the order the engine uses: the atlas manager is built with the renderer,
    // and the driver is handed the scene a moment later. An upload landing in that
    // window must not dereference a null world — and must not count a drop either,
    // since nothing failed; there was simply no scene yet to register against.
    var d = try Driver.init(testing.allocator, .high);
    defer d.deinit();

    try testing.expect(d.world == null);
    try Driver.registerCoverageForPage(&d, &[_]u8{ 255, 255, 255, 255 }, 1, 1);
    try testing.expectEqual(@as(usize, 0), d.coverage().count());
    try testing.expectEqual(@as(u32, 0), d.lighting.stats.coverage_dropped);
}

test "render light driver: shadow_resolution is a cell count, not a scale factor" {
    // The distinction is the whole test: 512 CELLS is a budget a developer can
    // reason about ("the shadow map is 512 across"), and expressing the same
    // intent as a float scale would put a unit conversion between the question
    // and the answer.
    //
    // It checks the two halves separately and on purpose. The end-to-end
    // assertion — "configure 512, then resize a view, and the mask is 512 cells
    // across" — lives in the two tests below, and it is passing: `Driver.resize`
    // re-derives the scale from the new view whenever a cell count is
    // configured, so the mask is sized by the view it is about to draw.
    var d = try Driver.init(testing.allocator, .high);
    defer d.deinit();
    try d.lighting.resize(32, 32);
    try d.lighting.reserve(8, 8);
    d.lighting.rect = .{ .min = .{ .x = 0, .y = 0 }, .max = .{ .x = 1920, .y = 1080 } };

    d.setShadowResolution(512, d.lighting.rect);
    try testing.expectEqual(@as(u32, 512), d.shadow_resolution);

    // The cell count is what the mask is asked for, and 512 is a power of two,
    // so a 512-cell request allocates exactly 512 and not 1024.
    try d.lighting.resize(512, 288);
    try testing.expectEqual(@as(u32, 512), @max(d.lighting.alloc_w, d.lighting.alloc_h));
}

test "render light driver: a project's `lighting` section actually reaches the driver" {
    // The defect this exists for.
    //
    // `applyLightingConfig` had NO CALLER and read a field called `backend`,
    // which `project.config.Lighting` has never had. A generic function over
    // `@field` is checked against whatever is passed in, and nothing ever was,
    // so the mismatch cost nothing to compile.
    //
    // The consequence was that the entire `lighting` section of `project.config`
    // was inert: every field in it was parsed, documented in the schema with
    // tooltips, shown in an editor dropdown, and never used. A project could
    // set `shadow_resolution` to 512 and the renderer would have carried on at
    // its constructor's guess. GI took most of those fields with it, but the
    // defect was never a GI defect: the function is called with a real
    // `config.Lighting` for the one field that survived, which is the only
    // reason this compiles at all.
    var d = try Driver.init(testing.allocator, .medium);
    defer d.deinit();

    try d.applyLightingConfig(.{ .shadow_resolution = 512, .specular = 1.5 });

    try testing.expectEqual(@as(u32, 512), d.shadow_resolution);

    // Phase 2's specular dial: it must reach the frame's Environment, because
    // the backend reads the amplitude from there and a dial that only lives on
    // the driver is a dial that renders nothing. Clamped to 2 like the rest of
    // the look dials.
    try testing.expectApproxEqAbs(@as(f32, 1.5), d.frame(.{}).env.specular, 1e-6);
    try d.applyLightingConfig(.{ .shadow_resolution = 512, .specular = 9 });
    try testing.expectApproxEqAbs(@as(f32, 2), d.frame(.{}).env.specular, 1e-6);

    // The field itself, not just the knob that sizes it: a GI resolution the
    // driver remembered but never applied would pass every assertion above.
    const view = MaskRect{
        .min = .{ .x = 0, .y = 0 },
        .max = .{ .x = 1920, .y = 1080 },
    };
    try d.resize(view);
    try testing.expectEqual(@as(u32, 512), @max(d.lighting.alloc_w, d.lighting.alloc_h));
}

test "render light driver: the configured resolution survives a resize" {
    // `setShadowResolution` computes a SCALE from a view and `resize` divides by
    // it, so a driver that set the scale once kept the OLD view's scale until
    // something changed it. The mask therefore moved by exactly the ratio the
    // window moved, and a project's `shadow_resolution` became a suggestion that
    // lasted until the first resize.
    //
    // Shrinking the view must keep the cell count, not the scale: 1920 wide at
    // 512 cells is a scale of 3.75, and 960 wide at the same 512 is 1.875. The
    // second number is the one the driver has to recompute, and it did not.
    var d = try Driver.init(testing.allocator, .medium);
    defer d.deinit();
    try d.applyLightingConfig(.{ .shadow_resolution = 512 });

    try d.resize(.{ .min = .{ .x = 0, .y = 0 }, .max = .{ .x = 1920, .y = 1080 } });
    try testing.expectEqual(@as(u32, 512), @max(d.lighting.alloc_w, d.lighting.alloc_h));
    const first_scale = d.scale;

    try d.resize(.{ .min = .{ .x = 0, .y = 0 }, .max = .{ .x = 960, .y = 540 } });
    try testing.expectEqual(@as(u32, 512), @max(d.lighting.alloc_w, d.lighting.alloc_h));
    // And the scale really did change — a driver that recomputed nothing would
    // pass the cell-count assertions above by accident, because the mask had
    // already been allocated and `resize` would have early-ed out.
    try testing.expect(d.scale < first_scale);
}

fn worldHasEnvironment(world: *ecs.World) ?*components.Environment {
    var slot: usize = 0;
    while (slot < world.slotCount()) : (slot += 1) {
        const e = world.entityAtSlot(slot) orelse continue;
        if (world.get(e, components.Environment)) |env| return env;
    }
    return null;
}

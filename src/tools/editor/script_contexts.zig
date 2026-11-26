//! The editor's half of `script.Context`.
//!
//! The runtime publishes a dozen optional systems to Lua (`src/runtime/main.zig`),
//! so a behavior that works in a game sees physics, lighting, audio, saves and
//! the rest. The editor used to publish only `ctx.time`: every other binding
//! reported failure, and "this script works in the editor" meant nothing. This
//! file builds the SAME surface from the objects `main.zig` already owns.
//!
//! The vtables (`LightingHooks`, `SceneHooks`, `TintHooks`, `ParticleHooks`,
//! `UiHooks`) live in `script.context` because the script module cannot import
//! `render`. They are stored HERE, by value, so their `ctx` pointers name these
//! editor objects and not a runtime's. A module-level hook would be shared by
//! the editor and every test VM — exactly what the vtable shape forbids.
//!
//! What the editor deliberately does not publish as *live state*:
//!
//! - `ui.hovered`/`ui.pressed`: the editor has ImGui widgets, not the runtime's
//!   game-UI canvas with ECS widget entities. Answering `false` is the safe
//!   answer the context documents for "no UI wired", so that is what the hooks
//!   return. `ui.measure`/`ui.font_load` DO work: they use a real font cache.
//! - `audio`: created from `project.config.audio` with the runtime's own create
//!   options (see `createAudio`); a machine with no device leaves it null and
//!   the `audio.*` bindings report failure instead of the editor dying.

const std = @import("std");
const engine = @import("engine");
const project = @import("project");

const log = engine.core.log.scoped("editor");

const lighting_driver = engine.lighting_driver;
const fader_mod = engine.fade;
const tint_mod = engine.tint;
const particles_mod = engine.particles;
const audio_mod = engine.audio;
const ecs = engine.ecs;

const max_fonts = 16;
const max_path = 192;
const font_atlas_side = 1024;
const default_font_path = "libs/fonts/Inter-Regular.ttf";
const default_font_px = 18;

/// Owns every hook table the editor publishes. `publish` is the one place that
/// writes `behaviors.ctx.*` besides `Behaviors.init` (which owns the engine
/// internals: machines, tweens, spatial, globals, actor hooks) and `main`
/// (which owns the clock).
pub const Contexts = struct {
    allocator: std.mem.Allocator,
    lighting_hooks: engine.script.context.LightingHooks = undefined,
    scene_hooks: engine.script.context.SceneHooks = undefined,
    tint_hooks: engine.script.context.TintHooks = undefined,
    particle_hooks: engine.script.context.ParticleHooks = undefined,
    ui_hooks: engine.script.context.UiHooks = undefined,
    /// M14 tint state, owned by the editor beside its fader exactly as the
    /// runtime owns it beside its own. A script sets it; the editor does not
    /// apply it to the viewport today (ImGui owns that surface), but the value
    /// and the bindings are real.
    tint_state: tint_mod.Tint = .{},
    ui_fonts: FontCache,

    pub fn init(allocator: std.mem.Allocator, renderer: engine.render.Renderer) Contexts {
        var self = Contexts{
            .allocator = allocator,
            .ui_fonts = FontCache.init(allocator, renderer),
        };
        self.lighting_hooks = .{
            .ctx = undefined, // set by `publish`, once the driver exists
            .get_quality = lightingGetQuality,
            .set_quality = lightingSetQuality,
            .stats = lightingStats,
        };
        self.scene_hooks = .{
            .ctx = undefined, // the editor's Fader
            .fade_out = sceneFadeOut,
            .fade_in = sceneFadeIn,
            .fade_covered = sceneFadeCovered,
            .fade_clear = sceneFadeClear,
            .amount = sceneAmount,
            .fading = sceneFading,
        };
        // The two self-referential `ctx` pointers are set in `publish`, where
        // `self` is at its FINAL address. Setting them here would point into the
        // local returned by value and dangle the moment init returns.
        self.tint_hooks = .{
            .ctx = undefined,
            .set = tintSet,
            .set_mode = tintSetMode,
            .clear = tintClear,
            .amount = tintAmount,
        };
        self.particle_hooks = .{
            .ctx = undefined, // the editor's particle System
            .burst = particleBurst,
            .stats = particleStats,
        };
        self.ui_hooks = .{
            .ctx = undefined,
            .measure = uiMeasure,
            .font_load = uiFontLoad,
            .hovered = uiNoHover,
            .pressed = uiNoPress,
        };
        self.ui_fonts.loadDefault(default_font_path, default_font_px);
        return self;
    }

    pub fn deinit(self: *Contexts) void {
        self.ui_fonts.deinit();
    }

    /// Every system the editor owns, handed over at once. Keeping this list in
    /// one function is the point: a future context field cannot be forgotten at
    /// one call site while the others are wired.
    pub const Systems = struct {
        renderer: *engine.render.Renderer,
        physics: *engine.physics.System,
        physics_debug: *engine.physics.debug.PhysicsDebugRenderer,
        assets: *engine.assets.AssetManager,
        hot_reload: ?*engine.assets.HotReload = null,
        lighting: *lighting_driver.Driver,
        fader: *fader_mod.Fader,
        particles: *particles_mod.System,
        animations: *ecs.animation.System,
        saves: *engine.script.save.Manager,
        tilemap: *ecs.tilemap.Store,
        nav: *engine.script.nav.Grid,
        audio: ?*audio_mod.Audio = null,
    };

    pub fn publish(self: *Contexts, ctx: *engine.script.Context, s: Systems) void {
        self.lighting_hooks.ctx = s.lighting;
        self.scene_hooks.ctx = s.fader;
        self.particle_hooks.ctx = s.particles;
        self.tint_hooks.ctx = &self.tint_state;
        self.ui_hooks.ctx = &self.ui_fonts;

        ctx.renderer = s.renderer;
        ctx.physics = s.physics;
        ctx.physics_debug = s.physics_debug;
        ctx.assets = s.assets;
        ctx.hot_reload = s.hot_reload;
        ctx.lighting = &self.lighting_hooks;
        ctx.scene = &self.scene_hooks;
        ctx.tint = &self.tint_hooks;
        ctx.particles = &self.particle_hooks;
        ctx.animations = s.animations;
        ctx.saves = s.saves;
        ctx.tilemap = s.tilemap;
        ctx.nav = s.nav;
        ctx.audio = s.audio;
        ctx.ui = &self.ui_hooks;
    }
};

// ── M7: lighting ──────────────────────────────────────────────────────────────

fn lightingGetQuality(ctx: ?*anyopaque) u8 {
    const d: *lighting_driver.Driver = @ptrCast(@alignCast(ctx.?));
    return @intFromEnum(d.quality());
}

fn lightingSetQuality(ctx: ?*anyopaque, tier: u8) bool {
    const d: *lighting_driver.Driver = @ptrCast(@alignCast(ctx.?));
    return d.setQuality(@enumFromInt(tier));
}

/// Index order is the name order in `lua_lighting_stats`; both arrays are
/// fixed-width on purpose, so the two modules cannot disagree about a layout.
fn lightingStats(ctx: ?*anyopaque, out: *[16]f64) u32 {
    const d: *lighting_driver.Driver = @ptrCast(@alignCast(ctx.?));
    const s = &d.lighting.stats;
    const v = [_]f64{
        @floatFromInt(s.lights),
        @floatFromInt(s.shadow_lights),
        @floatFromInt(s.shadow_denied),
        @floatFromInt(s.occluders),
        @floatFromInt(s.occluders_rasterized),
        @floatFromInt(s.coverage_used),
        @floatFromInt(s.coverage_dropped),
        @floatFromInt(s.sweep_steps),
        @floatFromInt(s.sweep_skips),
        @floatFromInt(d.lighting.channel_masks_built),
        @as(f64, @floatCast(s.mask_fill)),
        @floatFromInt(s.collect_ns),
        @floatFromInt(s.sweep_ns),
        @floatFromInt(s.raster_ns),
    };
    const n = @min(v.len, out.len);
    @memcpy(out[0..n], v[0..n]);
    return @intCast(n);
}

// ── M9: scene transitions ─────────────────────────────────────────────────────

fn sceneFadeOut(ctx: ?*anyopaque, duration: f32, r: f32, g: f32, b: f32) void {
    const fd: *fader_mod.Fader = @ptrCast(@alignCast(ctx.?));
    fd.fadeOut(duration, .{ r, g, b });
}
fn sceneFadeIn(ctx: ?*anyopaque, duration: f32) void {
    const fd: *fader_mod.Fader = @ptrCast(@alignCast(ctx.?));
    fd.fadeIn(duration);
}
fn sceneFadeCovered(ctx: ?*anyopaque, r: f32, g: f32, b: f32) void {
    const fd: *fader_mod.Fader = @ptrCast(@alignCast(ctx.?));
    fd.snapCovered(.{ r, g, b });
}
fn sceneFadeClear(ctx: ?*anyopaque) void {
    const fd: *fader_mod.Fader = @ptrCast(@alignCast(ctx.?));
    fd.snapClear();
}
fn sceneAmount(ctx: ?*anyopaque) f32 {
    const fd: *fader_mod.Fader = @ptrCast(@alignCast(ctx.?));
    return fd.amount;
}
fn sceneFading(ctx: ?*anyopaque) bool {
    const fd: *fader_mod.Fader = @ptrCast(@alignCast(ctx.?));
    return !fd.isIdle();
}

// ── M14: CanvasModulate ───────────────────────────────────────────────────────

fn tintSet(ctx: ?*anyopaque, r: f32, g: f32, b: f32, a: f32) void {
    const t: *tint_mod.Tint = @ptrCast(@alignCast(ctx.?));
    t.set(r, g, b, a);
}
fn tintSetMode(ctx: ?*anyopaque, mode: u8) void {
    const t: *tint_mod.Tint = @ptrCast(@alignCast(ctx.?));
    t.setMode(switch (mode) {
        1 => .multiply,
        2 => .add,
        3 => .alpha,
        else => .off,
    });
}
fn tintClear(ctx: ?*anyopaque) void {
    const t: *tint_mod.Tint = @ptrCast(@alignCast(ctx.?));
    t.clear();
}
fn tintAmount(ctx: ?*anyopaque) f32 {
    const t: *tint_mod.Tint = @ptrCast(@alignCast(ctx.?));
    return t.amount();
}

// ── M9: particles ─────────────────────────────────────────────────────────────

fn particleBurst(ctx: ?*anyopaque, entity_bits: u64, count: u32) u32 {
    const ps: *particles_mod.System = @ptrCast(@alignCast(ctx.?));
    const e = ecs.Entity{
        .index = @intCast(entity_bits),
        .generation = @intCast(entity_bits >> 32),
    };
    return ps.burst(e, count);
}

fn particleStats(ctx: ?*anyopaque, out: *[16]f64) u32 {
    const ps: *particles_mod.System = @ptrCast(@alignCast(ctx.?));
    const s = ps.getStats();
    const v = [_]f64{
        @floatFromInt(s.simulated),
        @floatFromInt(s.live),
        @floatFromInt(s.spawned),
        @floatFromInt(s.drawn),
        @floatFromInt(s.culled),
        @floatFromInt(s.dropped_spawn),
        @floatFromInt(s.slab_denied),
        @as(f64, @floatFromInt(s.sim_ns)) / 1_000_000.0,
        @as(f64, @floatFromInt(s.collect_ns)) / 1_000_000.0,
    };
    const n = @min(v.len, out.len);
    @memcpy(out[0..n], v[0..n]);
    return @intCast(n);
}

// ── M14: the game UI font surface ────────────────────────────────────────────

/// Only the FONT half of the runtime's `UiRuntime`: the editor's widgets are
/// ImGui, but a behavior can still measure text and load a face. The hover and
/// press hooks answer false because there is no game-UI canvas to hit-test.
const FontCache = struct {
    allocator: std.mem.Allocator,
    renderer: engine.render.Renderer,
    entries: [max_fonts]?Entry = @as([max_fonts]?Entry, @splat(null)),
    count: usize = 0,

    const Entry = struct {
        handle: *engine.render.font.Font,
        pixel_height: f32,
        path_len: u16 = 0,
        path: [max_path]u8 = @as([max_path]u8, @splat(0)),

        fn sameRequest(self: *const Entry, path: []const u8, px: f32) bool {
            if (self.pixel_height != px) return false;
            const n = @min(path.len, max_path);
            if (self.path_len != n) return false;
            return std.mem.eql(u8, self.path[0..n], path[0..n]);
        }
    };

    fn init(allocator: std.mem.Allocator, renderer: engine.render.Renderer) FontCache {
        return .{ .allocator = allocator, .renderer = renderer };
    }

    fn deinit(self: *FontCache) void {
        for (self.entries[0..self.count]) |e| {
            const entry = e orelse continue;
            entry.handle.deinit();
            self.allocator.destroy(entry.handle);
        }
        self.count = 0;
    }

    fn fontFor(self: *FontCache, id: u32) ?*engine.render.font.Font {
        if (id >= self.count) return null;
        const entry = self.entries[id] orelse return null;
        return entry.handle;
    }

    fn add(self: *FontCache, path: []const u8, bytes: []const u8, px: f32) ?u32 {
        if (self.count >= max_fonts) return null;
        const handle = self.allocator.create(engine.render.font.Font) catch return null;
        handle.* = engine.render.font.Font.init(self.allocator, bytes, px) catch {
            self.allocator.destroy(handle);
            return null;
        };
        handle.attachAtlas(self.renderer, font_atlas_side) catch {};
        const idx = self.count;
        var entry = Entry{ .handle = handle, .pixel_height = px };
        const n = @min(path.len, max_path);
        @memcpy(entry.path[0..n], path[0..n]);
        entry.path_len = @intCast(n);
        self.entries[idx] = entry;
        self.count += 1;
        return @intCast(idx);
    }

    fn load(self: *FontCache, path: []const u8, px: f32) ?u32 {
        if (px <= 0 or path.len == 0) return null;
        for (self.entries[0..self.count], 0..) |e, i| {
            const entry = e orelse continue;
            if (entry.sameRequest(path, px)) return @intCast(i);
        }
        const io = std.Io.Threaded.global_single_threaded.io();
        const bytes = std.Io.Dir.cwd().readFileAlloc(io, path, self.allocator, .limited(8 << 20)) catch return null;
        defer self.allocator.free(bytes);
        return self.add(path, bytes, px);
    }

    fn loadDefault(self: *FontCache, path: []const u8, px: f32) void {
        const io = std.Io.Threaded.global_single_threaded.io();
        const bytes = std.Io.Dir.cwd().readFileAlloc(io, path, self.allocator, .limited(8 << 20)) catch |err| {
            log.info("no default UI font ({s} at '{s}'); ui.font_load can still add one", .{ @errorName(err), path });
            self.count = @max(self.count, 1);
            return;
        };
        defer self.allocator.free(bytes);
        if (self.add(path, bytes, px) == null) {
            log.warn("default UI font '{s}' could not be built", .{path});
            self.count = @max(self.count, 1);
        }
    }
};

fn uiMeasure(ctx: ?*anyopaque, font_id: u32, text: []const u8, out: *[2]f32) bool {
    const cache: *FontCache = @ptrCast(@alignCast(ctx.?));
    const font = cache.fontFor(font_id) orelse return false;
    out[0] = font.measure(text);
    out[1] = font.lineHeight();
    return true;
}
fn uiFontLoad(ctx: ?*anyopaque, path: []const u8, px: f32) u32 {
    const cache: *FontCache = @ptrCast(@alignCast(ctx.?));
    return cache.load(path, px) orelse 0;
}
fn uiNoHover(_: ?*anyopaque, _: u64) bool {
    return false;
}
fn uiNoPress(_: ?*anyopaque, _: u64) bool {
    return false;
}

// ── M8: audio ─────────────────────────────────────────────────────────────────

/// Builds the mixer from the same `project.config.audio` section the runtime
/// uses, with the same defaults when there is no config. A missing device is
/// logged and null returned: the editor keeps running silent, and the `audio.*`
/// bindings report failure rather than the editor dying on a sound card.
pub fn createAudio(allocator: std.mem.Allocator, section: project.config.Audio) ?*audio_mod.Audio {
    if (!section.enabled) return null;
    const backend: audio_mod.Backend = switch (section.backend) {
        .@"null" => .null,
        .miniaudio => .miniaudio,
    };
    const sys = audio_mod.Audio.create(allocator, backend, .{
        .desc = .{
            .sample_rate = @intFromEnum(section.sample_rate),
            .period_frames = @intCast(section.period_frames),
            .channels = 2,
        },
        .voices = @intCast(section.voices),
        .budget_bytes = @intCast(section.budget_bytes),
        .master_gain = @floatCast(section.master_volume),
    }) catch |err| {
        log.warn("audio unavailable: {s} — the editor is running silent", .{@errorName(err)});
        return null;
    };
    sys.defineBuses(section.buses) catch |err| {
        log.warn("audio: bus map refused ({s}); running with master only", .{@errorName(err)});
    };
    // Load-time only: parsing the persisted mixer strings is an allocation the
    // frame guard would forbid, and the bus map must exist before gains apply.
    sys.applyProjectMixer(section);
    return sys;
}

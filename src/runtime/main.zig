//! `ember` runtime M2: window + fixed loop + ECS-driven batched 2D sprites.
//!
//! Pipeline (ROADMAP M2, and the frame spec §7 demands):
//!   ECS sim (60 Hz, interpolated) → render2d system → offscreen target → SMAA 1x → swapchain.
//!
//! The game ALWAYS renders to an offscreen target: the editor composes it into
//! the viewport panel in M5 (one process, one window — spec §7).
//!
//! Usage:
//!   ember [--frames N] [--headless] [--vsync on|off] [--smaa on|off]
//!         [--max-fps N] [--sprites N] [--warmup N] [--sort none|layer|ftb|btf]
//!         [--report-json PATH]   (machine report for the ember-profile CI gate)

const std = @import("std");
const engine = @import("engine");
const physics = engine.physics;
const core = engine.core;
const platform = engine.platform;
const render = engine.render;
const render2d = engine.render2d;
/// M7: the lighting driver. The one owner of the mask, the shadow channels and
/// the GI pyramid — see the note where it is constructed.
const lighting_driver = engine.lighting_driver;
/// M9: the scene-transition fader.
const fader_mod = engine.fade;
/// M14: CanvasModulate — the full-screen tint.
const tint_mod = engine.tint;
/// M9: the CPU particle system.
const particles_mod = engine.particles;
const batcher_mod = engine.batcher;
const backend_null = engine.render.backend_null;
const backend_sokol = engine.render.backend_sokol;
const ecs = engine.ecs;
const script = engine.script;
const project = engine.project;
const session = engine.session;
/// Entity streaming + off-camera dormancy. A `Manager` per scene; the camera
/// feeds it and the renderer/physics see its decisions through hooks.
const streaming = engine.streaming;
/// M-project → M8: the one file that can see `project.config` AND `audio`.
const project_hook = @import("project_hook.zig");
const assets = engine.assets;
const components = ecs.components;
const log = core.log.scoped("runtime");

const fixed_dt: f32 = 1.0 / 60.0;

// M14R: RmlUI. The shim is C ABI; no Rml::* crosses into Zig.
const RmlContext = opaque {};
extern fn ember_rmlui_lua_attach(state: *anyopaque) void;
extern fn ember_rmlui_shutdown() void;
extern fn ember_rmlui_context_create(kind: c_int, width: u32, height: u32) ?*RmlContext;
extern fn ember_rmlui_context_destroy(ctx: ?*RmlContext) void;
extern fn ember_rmlui_context_resize(ctx: ?*RmlContext, width: u32, height: u32) void;
extern fn ember_rmlui_load_document(ctx: ?*RmlContext, path: [*:0]const u8) u64;
extern fn ember_rmlui_prewarm(ctx: ?*RmlContext) void;
extern fn ember_rmlui_texture_count() u32;
extern fn ember_rmlui_texture_pixels(id: u32, width: *i32, height: *i32) ?[*]const u8;
extern fn ember_rmlui_update(ctx: ?*RmlContext, dt: f32) void;
extern fn ember_rmlui_render(ctx: ?*RmlContext) void;
extern fn ember_rmlui_draw_count(ctx: ?*RmlContext) u32;
extern fn ember_rmlui_draw_data(ctx: ?*RmlContext) ?*const anyopaque;
extern fn ember_rmlui_vertex_count(ctx: ?*RmlContext) u32;
extern fn ember_rmlui_vertex_data(ctx: ?*RmlContext) ?*const anyopaque;
extern fn ember_rmlui_input_mouse_move(ctx: ?*RmlContext, x: c_int, y: c_int, mods: c_int) void;
extern fn ember_rmlui_input_mouse_button(ctx: ?*RmlContext, button: c_int, down: c_int, mods: c_int) void;
extern fn ember_rmlui_input_wheel(ctx: ?*RmlContext, dx: f32, dy: f32, mods: c_int) void;
extern fn ember_rmlui_input_key(ctx: ?*RmlContext, key: c_int, down: c_int, mods: c_int) void;
extern fn ember_rmlui_input_text(ctx: ?*RmlContext, utf8: [*:0]const u8) void;
extern fn ember_rmlui_pointer_over_ui(ctx: ?*RmlContext) c_int;
extern fn ember_rmlui_text_by_id(ctx: ?*RmlContext, doc: u64, id: [*:0]const u8, text: [*:0]const u8) c_int;
extern fn ember_rmlui_value_by_id(ctx: ?*RmlContext, doc: u64, id: [*:0]const u8, value: [*:0]const u8) c_int;
extern fn ember_rmlui_style_by_id(ctx: ?*RmlContext, doc: u64, id: [*:0]const u8, prop: [*:0]const u8, value: [*:0]const u8) c_int;
extern fn ember_rmlui_class_by_id(ctx: ?*RmlContext, doc: u64, id: [*:0]const u8, cls: [*:0]const u8, on: c_int) c_int;
extern fn ember_rmlui_poll_click(ctx: ?*RmlContext, doc: u64, id: [*:0]const u8) c_int;

const RMLUI_GAME_CONTEXT: c_int = 1;

fn rmluiCtx(opaque_ctx: ?*anyopaque) *RmlContext {
    return @ptrCast(@alignCast(opaque_ctx.?));
}
fn rmluiCommandCount(opaque_ctx: ?*anyopaque) u32 {
    return ember_rmlui_draw_count(rmluiCtx(opaque_ctx));
}
fn rmluiCommandData(opaque_ctx: ?*anyopaque) ?*const anyopaque {
    return ember_rmlui_draw_data(rmluiCtx(opaque_ctx));
}
fn rmluiVertexCount(opaque_ctx: ?*anyopaque) u32 {
    return ember_rmlui_vertex_count(rmluiCtx(opaque_ctx));
}
fn rmluiVertexData(opaque_ctx: ?*anyopaque) ?*const anyopaque {
    return ember_rmlui_vertex_data(rmluiCtx(opaque_ctx));
}

/// Layout + hit testing for the game UI, before the scene is submitted and
/// endScene consumes the resulting draw list.
/// Runs inside `Behaviors.initWithHook`, after Vm creation but BEFORE the
/// sandbox strips globals RmlLua's registration expects.
var rml_game_doc: u64 = 0;
var rml_active_context: ?*RmlContext = null;

fn rmlLoad(path: [*:0]const u8) c_int {
    rml_game_doc = ember_rmlui_load_document(rml_active_context, path);
    return if (rml_game_doc != 0) 1 else 0;
}
fn rmlText(id: [*:0]const u8, text: [*:0]const u8) void {
    _ = ember_rmlui_text_by_id(rml_active_context, rml_game_doc, id, text);
}
fn rmlValue(id: [*:0]const u8, value: [*:0]const u8) void {
    _ = ember_rmlui_value_by_id(rml_active_context, rml_game_doc, id, value);
}
fn rmlStyle(id: [*:0]const u8, prop: [*:0]const u8, value: [*:0]const u8) void {
    _ = ember_rmlui_style_by_id(rml_active_context, rml_game_doc, id, prop, value);
}
fn rmlClass(id: [*:0]const u8, cls: [*:0]const u8, on: c_int) void {
    _ = ember_rmlui_class_by_id(rml_active_context, rml_game_doc, id, cls, on);
}
fn rmlClick(id: [*:0]const u8) c_int {
    return ember_rmlui_poll_click(rml_active_context, rml_game_doc, id);
}
fn rmlPointer() c_int {
    return ember_rmlui_pointer_over_ui(rml_active_context);
}

fn rmluiVmHook(_: ?*anyopaque, vm: *script.Vm) void {
    ember_rmlui_lua_attach(@ptrCast(vm.state().?));
    script.debug.install(@ptrCast(vm.state().?));
    script.rmlui_hooks.hooks = .{
        .load = rmlLoad,
        .set_text = rmlText,
        .set_value = rmlValue,
        .set_style = rmlStyle,
        .set_class = rmlClass,
        .poll_click = rmlClick,
        .pointer_over = rmlPointer,
    };
}

var rml_prev_keys: [352]u8 = @as([352]u8, @splat(0));
var rml_prev_buttons: [8]bool = @as([8]bool, @splat(false));
var rml_text_buf: [4096:0]u8 = @splat(0);

/// The GameContext gets the SAME polled input snapshot the gameplay actions
/// consume. A click on a HUD button therefore reaches the document, and
/// `pointer_over_ui()` lets the runtime suppress the world action underneath.
fn pumpUiInput(ctx: ?*RmlContext, input: *const platform.Input) bool {
    const c = ctx orelse return false;
    var m: c_int = 0;
    if (input.mouse.ctrl) m |= 1;
    if (input.mouse.shift) m |= 2;
    if (input.mouse.alt) m |= 4;
    if (input.mouse.super) m |= 8;
    ember_rmlui_input_mouse_move(c, @intFromFloat(input.mouse.x), @intFromFloat(input.mouse.y), m);
    for (0..8) |b| {
        if (input.mouse.pressed[b]) ember_rmlui_input_mouse_button(c, @intCast(b), 1, m);
        if (!input.mouse.buttons[b] and rml_prev_buttons[b]) ember_rmlui_input_mouse_button(c, @intCast(b), 0, m);
        rml_prev_buttons[b] = input.mouse.buttons[b];
    }
    if (input.mouse.wheel_x != 0 or input.mouse.wheel_y != 0)
        ember_rmlui_input_wheel(c, input.mouse.wheel_x, -input.mouse.wheel_y, m);
    for (0..352) |k| {
        if (input.pressed(@intCast(k))) ember_rmlui_input_key(c, @intCast(k), 1, m);
        if (input.keys[k] == 0 and rml_prev_keys[k] != 0) ember_rmlui_input_key(c, @intCast(k), 0, m);
        rml_prev_keys[k] = input.keys[k];
    }
    const text = input.text.slice();
    if (text.len != 0) {
        const n = @min(text.len, rml_text_buf.len - 1);
        @memcpy(rml_text_buf[0..n], text[0..n]);
        rml_text_buf[n] = 0;
        ember_rmlui_input_text(c, &rml_text_buf);
    }
    return ember_rmlui_pointer_over_ui(c) != 0;
}

/// Prewarm glyphs and upload their atlases AFTER behaviors have had a chance
/// to load a document through `ember.ui`. Doing this only at boot (before
/// `startAll`) would miss every glyph the game's own HUD introduces, leaving
/// untextured blocks where text should be.
fn prewarmGameUi(ui_context: ?*RmlContext, renderer: anytype) void {
    const c = ui_context orelse return;
    ember_rmlui_prewarm(c);
    const textures = ember_rmlui_texture_count();
    core.log.info("ui: {d} atlas texture(s) after game-context prewarm", .{textures});
    var id: u32 = 1;
    while (id <= textures) : (id += 1) {
        var w: i32 = 0;
        var h: i32 = 0;
        const pixels = ember_rmlui_texture_pixels(id, &w, &h) orelse continue;
        if (w <= 0 or h <= 0) continue;
        const bytes: usize = @as(usize, @intCast(w)) * @as(usize, @intCast(h)) * 4;
        renderer.createUiTexture(id, @intCast(w), @intCast(h), pixels[0..bytes]);
    }
    if (textures != 0) core.log.info("ui: {d} font atlas texture(s) prewarmed after scripts", .{textures});
}

fn pumpUi(ui_context: ?*RmlContext, dt: f32) void {
    if (ui_context) |c| {
        ember_rmlui_update(c, dt);
        ember_rmlui_render(c);
    }
}
const rotation_speed: f32 = 1.5; // rad/s

/// The engine half of `project_hook.ApplyContext`. The runtime creates most
/// systems AFTER `apply_ctx` is built, so the pointers start null and are
/// filled as each object comes into being; boot and config-reload applies then
/// reach the SAME objects.
///
/// Values whose consumers are constructed later (frame loop, renderer, r2d) are
/// stored here rather than written directly, so a config edit is remembered
/// until its consumer exists and re-applied on every reload.
const ConfigApplyCtx = struct {
    system: ?*physics.System = null,
    window: ?*platform.Window = null,
    max_catchup: u32 = physics.max_catch_up_steps,
    max_fps: u32 = 0,
    vsync: bool = true,
    smaa: bool = true,
    sort: batcher_mod.SortMode = .none,
    max_sprites: u32 = 50_000,
};

/// Where a project's sound files live, relative to the project root.///
/// The runtime is launched FROM the project root — that is where
/// `project.config` is read from (`project.config.default_path`) — so the path
/// a script plays (`audio.play_file("assets/audio/boom.wav")`) is spelled
/// exactly the way the watcher reports it. That is what makes a reload find the
/// bank slot: `Bank.find` is a string match, and a directory watched under a
/// different spelling would report names no slot ever held.
const audio_asset_dir = "assets/audio";

/// Where a project's `.anim` clips live, relative to the project root. The same
/// convention `audio_asset_dir` follows, for the same reason: the runtime is
/// launched FROM the project root, so a path a script spells
/// (`anim.load("assets/animations/run.anim")`) is exactly the path the boot
/// preload walked — which is what makes the GUID handle agree.
const animation_asset_dir = "assets/animations";

/// Where a project's sprite images live, relative to the project root. The same
/// convention again, and for a sharper reason than the others: `HotReload` keys
/// its watch list on the exact path string, and the atlas keys its rects on the
/// exact path string. A script that spells the path one way and a watcher that
/// derives it another would pack a second copy AND reload nothing.
const image_asset_dir = "assets/sprites";

/// Where a project's `.lua` files live, relative to the project root. The same
/// convention the other asset dirs follow: `project.config` spells script paths
/// from the root ("scripts/globals/game.lua"), so a name the watcher reports is
/// a suffix of a path a script was LOADED under — which is what lets a reload
/// find the exact name `Behaviors.reload` keyed the prototype on.
const script_asset_dir = "scripts";

/// How many changed entries one poll may report. A `git checkout` of the sound
/// directory touches every file in it; the watcher truncates past this and the
/// poll reports the rest on the next frame, which is harmless because a reload
/// is idempotent.
const audio_watch_capacity = 16;

/// The image watcher's capacity. Separate constant, same contract: a checked-out
/// sprite folder is a burst, and a reload is idempotent so truncation is fine.
const image_watch_capacity = 16;

/// The script watcher's capacity. A `git checkout` of `scripts/` rewrites every
/// `.lua` at once; recompiling one twice is harmless, so truncation is fine.
const script_watch_capacity = 16;

/// One watcher per distinct script DIRECTORY. `DirectoryWatcher` is a single
/// inotify watch, not a recursive tree, and projects put globals in
/// `scripts/globals/` and behaviors in `scripts/` — so one watch on the parent
/// would miss every global. Eight is far more than a project has script folders.
const max_script_watchers = 8;

/// Side of the sprite atlas, in texels. 2048² RGBA8 is 16 MB — the M6 per-page
/// budget — and it is the SAME 2048 the Lua binding uses, on purpose: the binding
/// and the reload sink must hand images to one atlas, not two.
const atlas_side: u32 = 2048;

/// Reads a whole file, with the 8 MiB limit the font tests use: a `.ttf` bigger
/// than that is not a font anyone wants rasterized at runtime.
fn readFileAlloc(allocator: std.mem.Allocator, path: []const u8) ![]u8 {
    return readAssetAlloc(allocator, path, 8 << 20);
}

/// Materials loader reader: the pak-aware asset path, failures as null.
fn readMaterialFile(_: ?*anyopaque, allocator: std.mem.Allocator, path: []const u8) ?[]u8 {
    return readAssetAlloc(allocator, path, 8 << 20) catch null;
}

const Args = struct {
    frames: u64 = 0, // 0 = infinite
    /// Debug: write one rendered frame as a PPM. Used by UI smoke tests.
    capture: []const u8 = "",
    /// Write the machine-readable perf report (report.json) at exit; the
    /// ember-profile CI gate reads it. Empty = no file. Without this flag
    /// the profiler counters are only printed, never serialized.
    report_json: []const u8 = "",
    /// Debug: synthesize one press/release on the HUD button at frame 2.
    ui_click: bool = false,
    /// Debug: arm a source-line breakpoint in the sample HUD and print the hit.
    dbg_probe: bool = false,
    headless: bool = false,
    vsync: bool = true,
    warmup: u64 = 30,
    max_fps: u32 = 0,
    smaa: bool = true,
    /// Boot the real backend, compile every shader, render a few frames, and
    /// EXIT NON-ZERO if the GPU reported anything.
    gpu_smoke: bool = false,
    sprites: u32 = 50_000,
    sort: batcher_mod.SortMode = .none,
    /// Whether the matching flag was actually given. A default value must not
    /// silently outrank a project.config edit — only an EXPLICIT flag does.
    vsync_explicit: bool = false,
    max_fps_explicit: bool = false,
    smaa_explicit: bool = false,
    sprites_explicit: bool = false,
    sort_explicit: bool = false,
    /// The scene to load: a `.zson` file, relative to the project root. Empty
    /// = the built-in canonical scene.
    scene: []const u8 = "",
    /// The `.pak` to mount as the asset filesystem. Empty = `game.pak` when it
    /// exists, else the working directory (development).
    pak: []const u8 = "",
    /// M14R: an optional .rml document to load into the GameContext.
    ui: []const u8 = "",
    /// OPT-IN: run scripts marked `-- @ember-parallel` on real worker threads
    /// instead of the shared Lua VM. Off by default: the fixed-step contract
    /// must stay byte-identical for every existing project.
    parallel_lua: bool = false,
    parallel_workers: usize = 4,
    parallel_workers_explicit: bool = false,
};

fn parseArgs(init: std.process.Init) Args {
    var args = Args{};
    var it = std.process.Args.Iterator.initAllocator(init.minimal.args, init.gpa) catch return .{};
    defer it.deinit();
    _ = it.next();
    while (it.next()) |arg| {
        if (std.mem.eql(u8, arg, "--dbg-probe")) {
            args.dbg_probe = true;
        } else if (std.mem.eql(u8, arg, "--ui-click")) {
            args.ui_click = true;
        } else if (std.mem.eql(u8, arg, "--capture")) {
            if (it.next()) |v| args.capture = v;
        } else if (std.mem.eql(u8, arg, "--report-json")) {
            if (it.next()) |v| args.report_json = v;
        } else if (std.mem.eql(u8, arg, "--frames")) {
            if (it.next()) |n| args.frames = std.fmt.parseInt(u64, n, 10) catch 0;
        } else if (std.mem.eql(u8, arg, "--headless")) {
            args.headless = true;
        } else if (std.mem.eql(u8, arg, "--gpu-smoke")) {
            args.gpu_smoke = true;
        } else if (std.mem.eql(u8, arg, "--vsync")) {
            args.vsync_explicit = true;
            if (it.next()) |v| args.vsync = onOff(v, true);
        } else if (std.mem.eql(u8, arg, "--warmup")) {
            if (it.next()) |n| args.warmup = std.fmt.parseInt(u64, n, 10) catch 30;
        } else if (std.mem.eql(u8, arg, "--max-fps")) {
            args.max_fps_explicit = true;
            if (it.next()) |n| args.max_fps = std.fmt.parseInt(u32, n, 10) catch 0;
        } else if (std.mem.eql(u8, arg, "--smaa")) {
            args.smaa_explicit = true;
            if (it.next()) |v| args.smaa = onOff(v, true);
        } else if (std.mem.eql(u8, arg, "--sprites")) {
            args.sprites_explicit = true;
            if (it.next()) |n| args.sprites = std.fmt.parseInt(u32, n, 10) catch 50_000;
        } else if (std.mem.eql(u8, arg, "--sort")) {
            args.sort_explicit = true;
            if (it.next()) |v| args.sort = parseSort(v);
        } else if (std.mem.eql(u8, arg, "--scene")) {
            if (it.next()) |v| args.scene = v;
        } else if (std.mem.eql(u8, arg, "--pak")) {
            if (it.next()) |v| args.pak = v;
        } else if (std.mem.eql(u8, arg, "--ui")) {
            if (it.next()) |v| args.ui = v;
        } else if (std.mem.eql(u8, arg, "--parallel-lua")) {
            args.parallel_lua = true;
        } else if (std.mem.eql(u8, arg, "--parallel-workers")) {
            args.parallel_workers_explicit = true;
            if (it.next()) |n| args.parallel_workers = std.fmt.parseInt(usize, n, 10) catch 4;
        }
    }
    // Windows' Args.Iterator owns its buffers: slices stored above would
    // dangle after deinit. Dupe them into the process GPA (process-lifetime
    // strings); on Linux the slices point at argv and this is a cheap copy.
    const dupe = struct {
        fn f(a: std.mem.Allocator, v: []const u8) []const u8 {
            return if (v.len == 0) v else a.dupe(u8, v) catch v;
        }
    }.f;
    args.capture = dupe(init.gpa, args.capture);
    args.report_json = dupe(init.gpa, args.report_json);
    args.scene = dupe(init.gpa, args.scene);
    args.pak = dupe(init.gpa, args.pak);
    args.ui = dupe(init.gpa, args.ui);
    return args;
}

/// Process RSS from /proc/self/status (Linux; 0 elsewhere or on failure).
/// The runtime runs no sampler thread, so the §5 RSS budget row would
/// otherwise read a permanent 0 in the JSON report.
fn readRssBytes() u64 {
    var buf: [4096]u8 = undefined;
    const n = core.json.readWholeFile("/proc/self/status", &buf) orelse return 0;
    const text = buf[0..n];
    const idx = std.mem.indexOf(u8, text, "VmRSS:") orelse return 0;
    var rest = text[idx + "VmRSS:".len ..];
    while (rest.len > 0 and (rest[0] == ' ' or rest[0] == '\t')) rest = rest[1..];
    var kb: u64 = 0;
    var seen = false;
    for (rest) |c| {
        if (c < '0' or c > '9') break;
        seen = true;
        kb = kb * 10 + @as(u64, c - '0');
    }
    return if (seen) kb * 1024 else 0;
}

fn parseSort(v: []const u8) batcher_mod.SortMode {
    if (std.mem.eql(u8, v, "ftb")) return .front_to_back;
    if (std.mem.eql(u8, v, "btf")) return .back_to_front;
    if (std.mem.eql(u8, v, "layer")) return .by_layer;
    return .none;
}

fn onOff(value: []const u8, default: bool) bool {
    if (value.len == 0) return default;
    if (std.mem.startsWith(u8, value, "off") or std.mem.startsWith(u8, value, "OFF")) return false;
    if (std.mem.startsWith(u8, value, "0")) return false;
    if (std.mem.startsWith(u8, value, "no")) return false;
    return true;
}

/// The camera the scene is DRAWN with this frame (M4.5).
///
/// The M4.5 `Camera2D` view when the scene has one — which is the only case in
/// which a follow, a zoom or a shake is visible at all — and otherwise the plain
/// centred orthographic camera M2 used before cameras existed.
///
/// This closes the loop the culler alone does not: `collectFiltered` decides
/// WHAT is worth drawing and this decides WHERE it lands. If those two read
/// different cameras, sprites get culled for a view they are then drawn outside
/// of (invisible but paid for), which is the failure this pairing exists to make
/// impossible.
/// The M7 `lighting.*` bindings, as a vtable over the driver.
///
/// The script module cannot import `render`, so the three things a Lua caller
/// needs -- the tier, a way to change it, and the per-frame stats -- are published
/// as function pointers instead of a pointer to the driver. A vtable and not a
/// module global: the editor and a test can both have a lighting system alive at
/// once and they must not share one.
///
/// `ctx` is filled in once the driver exists, below.
var lighting_hooks = script.context.LightingHooks{
    .ctx = undefined,
    .get_quality = struct {
        fn f(ctx: ?*anyopaque) u8 {
            const d: *lighting_driver.Driver = @ptrCast(@alignCast(ctx.?));
            return @intFromEnum(d.quality());
        }
    }.f,
    .set_quality = struct {
        fn f(ctx: ?*anyopaque, tier: u8) bool {
            const d: *lighting_driver.Driver = @ptrCast(@alignCast(ctx.?));
            return d.setQuality(@enumFromInt(tier));
        }
    }.f,
    // Index order IS the name order in `lua_lighting_stats`. Both lists live in
    // one place per module and a fixed 16-wide array crosses the boundary, so a
    // value cannot be paired with the wrong name.
    .stats = struct {
        fn f(ctx: ?*anyopaque, out: *[16]f64) u32 {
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
    }.f,
};

fn sceneCamera(view: ?ecs.camera.View, width: u32, height: u32) render.Camera {
    const v = view orelse return render.makeCamera(@floatFromInt(width), @floatFromInt(height));
    return render.makeCameraCustom(
        v.viewProjection(),
        0,
        0,
        width,
        height,
    );
}

/// Re-decodes every resident sound whose file just changed.
///
/// Three deliberate refusals, each of which is the honest answer rather than a
/// best effort:
///
/// - **A non-audio entry is ignored.** The watcher reports every write in the
///   directory (it knows nothing about audio), so the extension check is here.
/// - **A file the bank does not hold is ignored.** Reloading would DECODE a
///   sound nobody is playing and charge it to the PCM budget, evicting
///   something that is. A sound that was evicted is decoded again the next time
///   it is played, which is correct — just later.
/// - **A streaming slot is refused by `Audio.reload`**, because its PCM is a
///   window into a ring and re-decoding it would free an interior pointer. That
///   is logged rather than swallowed: the operator needs to know why the edit
///   did not take.
fn reloadChangedAudio(sys: *engine.audio.Audio, watcher: *platform.DirectoryWatcher) void {
    var names: [audio_watch_capacity][]const u8 = undefined;
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const n = watcher.pollNames(&names);
    for (names[0..n]) |name| {
        if (!platform.isAudioAsset(name)) continue;
        const path = std.fmt.bufPrint(&path_buf, "{s}/{s}", .{ audio_asset_dir, name }) catch continue;
        if (sys.bank.find(path) == null) continue;
        sys.reload(path) catch |err| switch (err) {
            error.StreamNotReloadable => log.info("{s} is streamed: stop and play it again to pick up the edit", .{path}),
            else => log.warn("audio reload of {s} failed: {s}", .{ path, @errorName(err) }),
        };
    }
}

/// Polls the sprite directory and hands each changed name to the reload manager,
/// which decodes it and drives the atlas through the `render.asset_reload` sink.
///
/// The filter is a prediction, not a promise: `isImageAsset` names the extensions
/// `import.detect` will accept, so a name that passes is one the reload can
/// actually classify. Names it rejects (a `.swp`, a `.pak`) are dropped here
/// instead of taking a `stat` and a `readFileAlloc` to be discarded one layer
/// down.
///
/// A watched path that is NOT in the manager's list reloads nothing — that is the
/// intended outcome, not a gap: only images a script has packed into the atlas
/// are registered (`sprite.set_image` does it), and an image nothing has drawn has
/// no rect to update. Editing one is a no-op until it is first set.
fn reloadChangedImages(hot: *assets.HotReload, watcher: *platform.DirectoryWatcher) void {
    var names: [image_watch_capacity][]const u8 = undefined;
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const n = watcher.pollNames(&names);
    for (names[0..n]) |name| {
        if (!platform.isImageAsset(name)) continue;
        const path = std.fmt.bufPrint(&path_buf, "{s}/{s}", .{ image_asset_dir, name }) catch continue;
        // `reloadPath` runs the callback SYNCHRONOUSLY, and that callback does the
        // GPU upload — so this returns only once the new pixels are in the
        // texture. There is no second step to forget.
        _ = hot.reloadPath(path) catch |err| {
            log.warn("image reload of {s} failed: {s}", .{ path, @errorName(err) });
        };
    }
}

/// Creates the renderer's atlas and arms the α→silhouette hook on it, BEFORE any
/// script can call `sprite.set_image` and create one behind our back.
///
/// Why the runtime does this at all: the binding that lazily creates the atlas
/// (`sprite.set_image` in `bindings.zig`) is engine code and deliberately knows
/// nothing about lighting; and `onPageUploaded`, the one seam that hands a
/// page's authoritative pixels to `registerAtlasCoverage`, lives on the real
/// `AtlasManager`, which the renderer only exposes as an opaque index handle.
/// The runtime is the one owner that can see the driver AND the renderer's
/// backend, so it forces the atlas into existence here (the driver must exist
/// first), installs the hook, and stores the handle in `ctx.atlas_manager` —
/// the binding then FINDS a non-null handle and reuses it instead of allocating
/// a second, unhooked atlas.
///
/// The cost is one 2048² page of CPU pixels at boot (the GPU texture is still
/// lazy, created on the first upload): a project with no sprites pays 16 MB it
/// would not have paid before. That is the price of the seam staying a function
/// pointer rather than a new renderer API.
/// TODO(bindings/render): add `Renderer.setAtlasCoverageHook(handle, cb, ctx)`
/// and call it from the binding's creation point; then this eager creation can
/// go back to lazy without losing the hook.
fn createAtlasWithCoverage(
    renderer: render.Renderer,
    dawn_handle: ?*anyopaque,
    driver: *lighting_driver.Driver,
) ?*anyopaque {
    const handle = renderer.createAtlasManager(atlas_side, atlas_side) orelse {
        log.info("no sprite atlas (headless or no renderer): automatic occluder silhouettes are off", .{});
        return null;
    };
    const dh = dawn_handle orelse {
        log.warn("atlas created without a Dawn backend: automatic occluder silhouettes are unavailable", .{});
        return handle;
    };
    // The handle is `idx + 1` (0 means "none"); the Dawn backend keeps the real
    // managers in a public list. Decode it here rather than add a renderer API
    // for this single consumer — see the TODO above.
    const backend: *backend_sokol.Backend = @ptrCast(@alignCast(dh));
    const raw = @intFromPtr(handle);
    const idx = raw - 1;
    if (idx >= backend.atlas_managers.items.len) {
        log.warn("atlas coverage hook: handle {d} is outside the backend's manager list", .{raw});
        return handle;
    }
    backend.atlas_managers.items[idx].onPageUploaded(
        driver,
        lighting_driver.Driver.registerCoverageForPage,
    );
    // The driver learns the world on its first `update`, which the frame loop
    // runs BEFORE any atlas upload. Until then the hook correctly no-ops.
    return handle;
}

fn isLuaAsset(name: []const u8) bool {
    const dot = std.mem.lastIndexOfScalar(u8, name, '.') orelse return false;
    return std.ascii.eqlIgnoreCase(name[dot + 1 ..], "lua");
}

/// Watches every DISTINCT parent directory of the project's scripts. One
/// `DirectoryWatcher` is one inotify watch (not recursive), so a project with
/// `scripts/foo.lua` and `scripts/globals/bar.lua` needs two of them.
fn watchScriptDirectories(
    cfg: *const project.config.Config,
    alloc: std.mem.Allocator,
    out: *[max_script_watchers]platform.DirectoryWatcher,
) usize {
    var count: usize = 0;
    const lists = [_][]const []const u8{ cfg.scripts.global, cfg.scripts.behavior };
    for (lists) |list| {
        for (list) |path| {
            const dir = std.fs.path.dirname(path) orelse script_asset_dir;
            var duplicate = false;
            for (out[0..count]) |w| {
                if (std.mem.eql(u8, w.path(), dir)) {
                    duplicate = true;
                    break;
                }
            }
            if (duplicate or count == out.len) continue;
            out[count] = platform.watchDirectory(alloc, dir) catch |err| {
                log.info("no script watch ({s} at '{s}')", .{ @errorName(err), dir });
                continue;
            };
            log.info("watching {s} for script changes", .{dir});
            count += 1;
        }
    }
    return count;
}

/// One changed `.lua` reaches `Behaviors.reload` under the EXACT name it was
/// loaded with. Behaviors are keyed by their full config path, globals by their
/// basename (see `loadBehaviorScripts` / `mountGlobalScripts`); an edit that is
/// neither is ignored, because `Scripts.reload` CREATES an entry for an unknown
/// name, and packing a prototype nobody runs is worse than doing nothing.
fn reloadOneScript(behaviors: *script.Behaviors, path: []const u8, alloc: std.mem.Allocator) void {
    const base = if (std.mem.lastIndexOfScalar(u8, path, '/')) |s| path[s + 1 ..] else path;
    const path_hit = behaviors.scripts.by_name.get(path) != null;
    const base_hit = !std.mem.eql(u8, path, base) and behaviors.scripts.by_name.get(base) != null;
    if (!path_hit and !base_hit) {
        log.info("script '{s}' changed but no loaded behavior or global uses it; ignoring", .{path});
        return;
    }

    // File I/O and validation live here, OUTSIDE the frame guard, like the
    // audio and image reloads. Both keys may refer to the same source, so read
    // and validate once and recompile each consumer from the same bytes.
    const bytes = readFileAlloc(alloc, path) catch |err| {
        log.warn("script reload of '{s}' failed to read: {s}", .{ path, @errorName(err) });
        return;
    };
    defer alloc.free(bytes);
    const v = assets.script_asset.validate(bytes, assets.script_asset.default_max_bytes) catch |err| {
        log.warn("script reload of '{s}' rejected: {s}", .{ path, @errorName(err) });
        return;
    };
    // `reload` swaps the prototype behind the shared metatable and re-resolves
    // every instance's cached methods, preserving each `self` table's state.
    if (path_hit) behaviors.reload(path, v.source) catch |err| {
        log.warn("behavior reload of '{s}' failed: {s}", .{ path, @errorName(err) });
    };
    if (base_hit) behaviors.reload(base, v.source) catch |err| {
        log.warn("global reload of '{s}' failed: {s}", .{ base, @errorName(err) });
    };
}

fn reloadChangedScripts(
    behaviors: *script.Behaviors,
    watchers: []platform.DirectoryWatcher,
    alloc: std.mem.Allocator,
) void {
    var names: [script_watch_capacity][]const u8 = undefined;
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    for (watchers) |*w| {
        const n = w.pollNames(&names);
        for (names[0..n]) |name| {
            if (!isLuaAsset(name)) continue;
            const path = std.fmt.bufPrint(&path_buf, "{s}/{s}", .{ w.path(), name }) catch continue;
            reloadOneScript(behaviors, path, alloc);
        }
    }
}

// ── Project config apply callbacks ──────────────────────────────────────
// These are called by `project.runtime.apply` to push config values into
// engine subsystems. Kept here so the runtime owns the engine objects.

fn configFrom(ctx: *anyopaque) ?*ConfigApplyCtx {
    const apply_ctx: *project_hook.ApplyContext = @ptrCast(@alignCast(ctx));
    const opaque_ptr = apply_ctx.physics orelse return null;
    return @ptrCast(@alignCast(opaque_ptr));
}

fn applyApplication(ctx: *anyopaque, a: *const project.config.Application) void {
    const c = configFrom(ctx) orelse return;
    if (c.window) |opaque_window| {
        const window: *platform.Window = @ptrCast(@alignCast(opaque_window));
        window.setTitle(a.name);
    }
}

fn applyDisplay(ctx: *anyopaque, d: *const project.config.Display) void {
    const c = configFrom(ctx) orelse return;
    c.max_fps = @intCast(@max(0, d.max_fps));
    c.vsync = d.vsync;

    const opaque_window = if (c.window) |w| w else {
        log.warn("project.config [display] not applied to the window (headless)", .{});
        return;
    };
    const window: *platform.Window = @ptrCast(@alignCast(opaque_window));
    window.setSize(@intCast(@max(1, d.width)), @intCast(@max(1, d.height)));
    window.setFullscreen(
        d.fullscreen,
        @intCast(@max(1, d.width)),
        @intCast(@max(1, d.height)),
    );
    window.setVsync(d.vsync);
    log.info(
        "display: {d}x{d}, fullscreen={}, vsync={}, max_fps={d} applied to the window",
        .{ d.width, d.height, d.fullscreen, d.vsync, c.max_fps },
    );
}

fn applyRendering(ctx: *anyopaque, r: *const project.config.Rendering) void {
    const c = configFrom(ctx) orelse return;
    c.smaa = switch (r.antialiasing) {
        .none => false,
        .smaa => true,
        // The only post-pass implemented today is SMAA. An unsupported mode is
        // reported, never silently downgraded: a designer who asked for FXAA
        // has to know why the frame still looks SMAA.
        .fxaa, .msaa => blk: {
            log.warn(
                "project.config [rendering]: antialiasing={s} is not implemented; using SMAA",
                .{@tagName(r.antialiasing)},
            );
            break :blk true;
        },
    };
    c.sort = switch (r.sort_mode) {
        .none => .none,
        .layer => .by_layer,
        .front_to_back => .front_to_back,
        .back_to_front => .back_to_front,
    };
    c.max_sprites = @intCast(@max(0, r.max_sprites));
    log.info(
        "rendering: antialiasing={s}, sort={s}, max_sprites={d} staged for the frame loop",
        .{ @tagName(r.antialiasing), @tagName(r.sort_mode), c.max_sprites },
    );
}

/// An explicit CLI flag is an operator's decision for THIS session and outranks
/// the file; a default value is not a decision and must not block a config edit.
fn applyCliPrecedence(args: *const Args, c: *ConfigApplyCtx) void {
    if (args.vsync_explicit) c.vsync = args.vsync;
    if (args.max_fps_explicit) c.max_fps = args.max_fps;
    if (args.smaa_explicit) c.smaa = args.smaa;
    if (args.sprites_explicit) c.max_sprites = args.sprites;
    if (args.sort_explicit) c.sort = args.sort;
}

/// Present modes are a GPU resource change, so they are applied from the same
/// outside-the-frame guard as the config callbacks, not from the frame loop.
fn applyVsyncToBackend(dawn_handle: ?*anyopaque, enabled: bool) void {
    const opaque_ptr = dawn_handle orelse return;
    const backend: *backend_sokol.Backend = @ptrCast(@alignCast(opaque_ptr));
    backend.setVsync(enabled);
}

/// Everything that has to happen AFTER a config apply but BEFORE the next
/// frame: CLI precedence, the GPU surface, and the input map's name→code table.
/// Called from the same three places that call `project.runtime.apply`, so a
/// reload cannot leave any half of the config stale.
fn finishConfigApply(
    allocator: std.mem.Allocator,
    args: *const Args,
    c: *ConfigApplyCtx,
    dawn_handle: ?*anyopaque,
    cfg: *const project.config.Config,
    bindings: *project.runtime.RuntimeConfig,
) void {
    applyCliPrecedence(args, c);
    applyVsyncToBackend(dawn_handle, c.vsync);
    // Say which values actually won: the config log above prints the FILE's
    // numbers, and an explicit CLI flag can override them. Two lines that
    // disagree are how a designer finds out why the window did not change.
    log.info(
        "effective: vsync={}, max_fps={d}, smaa={}, sort={s}, max_sprites={d}",
        .{ c.vsync, c.max_fps, c.smaa, @tagName(c.sort), c.max_sprites },
    );

    bindings.deinit();
    bindings.* = if (cfg.input_map.len != 0)
        project.runtime.resolve(allocator, cfg) catch .{}
    else
        .{ .bindings = &builtin_bindings };
}

fn applyPhysics(ctx: *anyopaque, p: *const project.config.Physics) void {
    const apply_ctx: *project_hook.ApplyContext = @ptrCast(@alignCast(ctx));
    const opaque_physics = apply_ctx.physics orelse {
        log.warn("project.config [physics] not applied: no physics context", .{});
        return;
    };
    const pa: *ConfigApplyCtx = @ptrCast(@alignCast(opaque_physics));
    const sys = pa.system orelse {
        log.warn("project.config [physics] not applied: the physics system does not exist yet", .{});
        return;
    };

    const world = sys.getWorld();
    // The port clamps the iteration count at the boundary; clamping here too
    // keeps the log honest about what actually reached the solver. Both values
    // are validated by the config loader — this second clamp is the one that
    // protects a hand-edited file loaded through a different path.
    const gravity = std.math.clamp(p.gravity, -1000.0, 1000.0);
    const iterations: u32 = @intCast(std.math.clamp(p.solver_iterations, 1, 16));
    const catch_up: u32 = @intCast(std.math.clamp(p.max_physics_steps_per_frame, 1, 16));

    // The engine-side tuning is the single validation gate for the numbers
    // that are not solver settings. Validating BEFORE writing means a bad file
    // keeps the previous world rather than half-applying a new one.
    const tuning = ecs.PhysicsTuning{
        .sleep_threshold_linear = @floatCast(p.sleep_threshold_linear),
        .sleep_threshold_angular = @floatCast(p.sleep_threshold_angular),
        .time_before_sleep = @floatCast(p.time_before_sleep),
        .solver_iterations = @intCast(iterations),
        .max_physics_steps_per_frame = @intCast(catch_up),
    };
    tuning.validate() catch |err| {
        log.warn("project.config [physics] refused ({s}); keeping the previous settings", .{@errorName(err)});
        return;
    };

    world.setGravity(.{ .x = 0, .y = @floatCast(gravity) });
    world.setSolverIterations(iterations);
    pa.max_catchup = catch_up;

    log.info(
        "physics: gravity={d}, solver_iterations={d}, max_physics_steps_per_frame={d} applied to the live world",
        .{ gravity, iterations, pa.max_catchup },
    );
    // Not a silent no-op: Box2D v3 has no WORLD-level sleep time, and its
    // per-body sleep threshold is a SPEED (default 0.05 m/s), not the engine's
    // 8 units/s with a separate angular threshold. Pretending to map them would
    // make a settled pile sleep eight seconds too early and look like a bug in
    // the physics. They are validated at load and reported here instead.
    if (p.time_before_sleep != 0.5 or p.sleep_threshold_linear != 8.0 or p.sleep_threshold_angular != 8.0) {
        log.warn(
            "project.config [physics]: time_before_sleep={d}, sleep_threshold_linear={d}, sleep_threshold_angular={d} have no solver-level equivalent in Box2D v3 (per-body speed threshold only); values are kept but not applied",
            .{ p.time_before_sleep, p.sleep_threshold_linear, p.sleep_threshold_angular },
        );
    }
}

/// The `lighting` section, applied to the live driver.
///
/// This callback is the ONLY path by which `shadow_resolution`
/// ever reaches the lighting system. Without it the whole section is inert and the
/// driver runs on its constructor's guesses — which is how `shadow_resolution`
/// stayed at 2048 for a release while the config file said 1024.
///
/// It is a config callback rather than a line at boot so that EDITING the file
/// re-applies it: the two dials that cost the most are exactly the two a
/// developer tunes by watching the frame time, and a setting you must relaunch to
/// see is one you tune once and forget.
///
/// `applyLightingConfig` can allocate (a resolution change resizes the field),
/// so the error is logged rather than propagated: a project that asks for a grid
/// too large to allocate gets the driver's previous settings and a warning,
/// rather than no window.
fn applyLighting(ctx: *anyopaque, l: *const project.config.Lighting) void {
    const apply_ctx: *project_hook.ApplyContext = @ptrCast(@alignCast(ctx));
    const opaque_driver = apply_ctx.lighting orelse {
        log.warn("lighting config not applied: no driver in the apply context", .{});
        return;
    };
    const driver: *lighting_driver.Driver = @ptrCast(@alignCast(opaque_driver));
    driver.applyLightingConfig(l.*) catch |err| {
        log.warn("lighting config not applied ({s}); keeping the previous settings", .{
            @errorName(err),
        });
        return;
    };
    // NO resize here, deliberately.
    //
    // At config-apply time the driver has no view yet — `lighting.rect` is still
    // empty — and the shadow resolution is a SCALE derived from a view, so
    // resizing there asks the mask to be 1x1 against a scale meant for 1920 and
    // panics in `allocMask`. It was tried, and it crashed on the first frame.
    //
    // Nothing is lost by waiting: `Driver.resize` re-derives the scale from the
    // view it is given, so the frame loop's own resize — which has a real view —
    // applies the stored resolution. Storing the number at config time and
    // applying it at resize time is also the only order that survives a window
    // resize, which is why `Driver` remembers it rather than deriving it once.
}

fn applyLayers(ctx: *anyopaque, l: *const project.config.Layers) void {
    const apply_ctx: *project_hook.ApplyContext = @ptrCast(@alignCast(ctx));
    const opaque_physics = apply_ctx.physics orelse {
        log.warn("project.config [layers] not applied: no physics context", .{});
        return;
    };
    const pa: *ConfigApplyCtx = @ptrCast(@alignCast(opaque_physics));
    const sys = pa.system orelse {
        log.warn("project.config [layers] not applied: the physics system does not exist yet", .{});
        return;
    };

    // The registry borrows the names from project.config, which outlives both
    // the system and every scene loaded into it. The physics System uses it
    // when a body is created for an entity that has no explicit
    // `CollisionLayers` component, so the layer names in a project finally
    // decide who collides with whom — and raycasts/queries obey the same filter.
    var registry = ecs.Layers.fromNames(l.names);
    registry.default_name = l.default_mask;
    sys.setLayers(registry);

    var count: usize = 0;
    for (l.names) |name| {
        if (name.len == 0) continue;
        count += 1;
    }
    log.info("layers: {d} named layer(s) installed, default '{s}'", .{ count, l.default_mask });
    if (!registry.inert and registry.bit(l.default_mask) == null) {
        log.warn(
            "project.config [layers]: default '{s}' is not one of the declared names; bodies without an explicit CollisionLayers stay permissive",
            .{l.default_mask},
        );
    }
}

/// The audio section's delegate. `AudioHook.apply` is written against the hook
/// itself as ctx (it is also used directly by the hook's own tests); the shared
/// apply ctx now carries the hook, so this unwraps it first.
fn applyAudio(ctx: *anyopaque, section: *const project.config.Audio) void {
    const apply_ctx: *project_hook.ApplyContext = @ptrCast(@alignCast(ctx));
    project_hook.AudioHook.apply(@ptrCast(&apply_ctx.audio), section);
}

fn applyInputMap(ctx: *anyopaque, actions: []const project.config.InputAction) void {
    const apply_ctx: *project_hook.ApplyContext = @ptrCast(@alignCast(ctx));
    const opaque_input = apply_ctx.input orelse {
        log.warn("project.config [input_map] NOT applied: no script input snapshot in the apply context", .{});
        return;
    };
    const input: *script.Input = @ptrCast(@alignCast(opaque_input));
    // `Input.define` interns the action name into the snapshot Lua reads; the
    // device names are resolved to GLFW codes separately (see `runtime_bindings`
    // in `main`) and `Input.drive` writes them every frame, before any script
    // runs. Both halves are now live — a config-only action actually fires.
    for (actions) |action| input.define(action.name);
    if (actions.len != 0) {
        log.info("input: {d} action(s) from project.config interned", .{actions.len});
    }
}

/// The frame loop's bridge from `platform.Input` (raw GLFW codes) to
/// `script.Input.drive` (named actions). Kept as two tiny callbacks so the
/// input helper stays independent of the platform module.
fn keyIsDown(key: i32, ctx: *anyopaque) bool {
    const input: *platform.Input = @ptrCast(@alignCast(ctx));
    return input.down(key);
}

fn keyWasPressed(key: i32, ctx: *anyopaque) bool {
    const input: *platform.Input = @ptrCast(@alignCast(ctx));
    return input.pressed(key);
}

fn joyIsDown(button: u8, ctx: *anyopaque) bool {
    const input: *platform.Input = @ptrCast(@alignCast(ctx));
    return input.joyDown(button);
}

fn joyWasPressed(button: u8, ctx: *anyopaque) bool {
    const input: *platform.Input = @ptrCast(@alignCast(ctx));
    return input.joyPressed(button);
}

/// Actions that exist even before a project is loaded. Their keys are the ones
/// the engine's own samples have always used; a project.config replaces them
/// wholesale rather than merging with a hidden second map.
const builtin_bindings = [_]project.runtime.ResolvedBinding{
    .{ .action = "move_left", .keys = &.{ 'A', 263 } }, // KEY_LEFT
    .{ .action = "move_right", .keys = &.{ 'D', 262 } }, // KEY_RIGHT
    .{ .action = "jump", .keys = &.{32} }, // KEY_SPACE
};

// ── Global scripts ───────────────────────────────────────────────────────
// The `scripts { global "..." }` section of `project.config`: Lua scripts
// mounted with NO actor (the game manager, the score, the spawner). One
// mount per listed path, in file order — file order is start order, so list
// the manager before the scripts that read it.

/// Reads, compiles and mounts every global script in the section. Each path
/// is relative to the project root (the same paths as `audio.play_file`),
/// validated like every other script the engine loads (BOM strip included),
/// and mounted under its file's BASENAME: `scripts/globals/game.lua` is
/// `globals.get("game")` from any script, with no path in the Lua surface.
///
/// A failure is logged and skipped, one script at a time: a typo in one file
/// costs that one manager this session, not the boot. This matches how a
/// behavior's compile error is a logged line, never a dead frame.
fn mountGlobalScripts(
    behaviors: *script.Behaviors,
    cfg: *const project.config.Config,
    alloc: std.mem.Allocator,
) void {
    for (cfg.scripts.global) |path| {
        const bytes = readAssetAlloc(alloc, path, assets.script_asset.default_max_bytes) catch {
            log.warn("global script '{s}': file not found, skipping it", .{path});
            continue;
        };
        defer alloc.free(bytes);
        const v = assets.script_asset.validate(bytes, assets.script_asset.default_max_bytes) catch |err| {
            log.warn("global script '{s}' rejected ({s}), skipping it", .{ path, @errorName(err) });
            continue;
        };
        // The basename resolves the mount name: no '/'. survives into Lua.
        const name = if (std.mem.lastIndexOfScalar(u8, path, '/')) |slash| path[slash + 1 ..] else path;
        const id = behaviors.loadGlobal(name, v.source) catch |err| {
            log.warn("global script '{s}' failed to compile ({s})", .{ path, @errorName(err) });
            continue;
        };
        behaviors.attachGlobal(id) catch |err| {
            log.warn("global script '{s}' failed to mount ({s})", .{ path, @errorName(err) });
        };
    }
    // `startAll` is idempotent — the actors already started; this runs `start`
    // for exactly the globals that mounted above. Called here instead of
    // inside the loop so a global's first call is never half..scheduled.
    behaviors.startAll();
}

/// Loads a scene file and the behaviors its actors run.
///
/// THE ID CONTRACT: the `scripts { behavior "..." }` list's ORDER is the id.
/// A scene file says `Script {script: 1}`, and "1" is the FIRST entry of that
/// list; `0` means "no script", the same convention the component documents.
/// The scene file stays free of paths — the PROJECT decides what "script 1"
/// means, the scene decides that an actor runs it.
///
/// A failure is logged and skipped, one piece at a time: a scene that does not
/// load costs the game its scene, not its boot.
/// Fills the tile store with the maps the scene points at ✓.
///
/// The scene's layers say WHICH map they are ✓ (a path ✓); the map's data is
/// an asset ✓ (a `.tilemap` file ✓ — a line-oriented text file ✓, so a level
/// is a thing a person can read ✓, diff ✓ and fix ✓).
fn loadTileMaps(
    world: *ecs.World,
    tile_store: *ecs.tilemap.Store,
    assets_manager: *assets.AssetManager,
) void {
    var q = world.query(.{components.Transform, components.TileMapLayer});
    while (q.nextBatch()) |batch| {
        const layers = batch.slice(components.TileMapLayer);
        const n = batch.len();
        var i: usize = 0;
        while (i < n) : (i += 1) {
            const layer = &layers[i];
            const path = layer.data_path.slice();
            if (path.len == 0) continue;
            const entity = batch.entityAt(i);

            const handle = assets_manager.getOrLoad(path) catch |err| {
                log.warn("tilemap '{s}': {s}", .{ path, @errorName(err) });
                continue;
            };
            // The slot index is the handle's id ✓, and the generation is 0 ✓
            // (the same convention the image path uses ✓ — the manager's
            // slots are only recycled under the manager's own bookkeeping ✓).
            const payload = assets_manager.get(assets.AssetHandle{ .id = handle, .generation = 0 }) orelse continue;
            const map: *const assets.asset_types.TileMapData = @ptrCast(@alignCast(payload));

            const size = if (layer.tile_size_override > 0) layer.tile_size_override else layer.tile_size;
            const store_layer = tile_store.layerFor(entity, size) catch continue;
            for (map.tiles.items) |tile| {
                tile_store.setTile(store_layer, tile.x, tile.y, .{
                    .atlas_index = tile.atlas_index,
                    .flags = tile.flags,
                }) catch {};
            }
            log.info("tilemap '{s}': {d} tiles", .{ path, map.tiles.items.len });
        }
    }
}

/// True when `path` names an existing file (the export's `game.pak` probe).
fn fileExists(path: []const u8) bool {
    const io = std.Io.Threaded.global_single_threaded.io();
    const file = std.Io.Dir.cwd().openFile(io, path, .{}) catch return false;
    file.close(io);
    return true;
}

/// `project.config [streaming]` → the manager's `Config`.
///
/// The integer budgets are clamped here: the loader validates ranges but a hand
/// built config can still carry zero, and a zero budget would starve a queue
/// forever rather than skip one frame.
fn streamingConfigFrom(cfg: *const project.config.Config) streaming.Config {
    const s = cfg.streaming;
    return .{
        .enabled = s.enabled,
        .mode = switch (s.mode) {
            .off => .off,
            .cells => .cells,
            .whole_map => .whole_map,
        },
        .cell_size = s.cell_size,
        .load_radius = s.load_radius,
        .unload_radius = s.unload_radius,
        .dormant_radius = s.dormant_radius,
        .dormant_hz = s.dormant_hz,
        .max_loads_per_frame = @intCast(std.math.clamp(s.max_loads_per_frame, 1, 1_000_000)),
        .max_unloads_per_frame = @intCast(std.math.clamp(s.max_unloads_per_frame, 1, 1_000_000)),
        .dormant_budget = @intCast(std.math.clamp(s.dormant_budget, 1, 1_000_000)),
    };
}

/// The `stream.*` Lua surface over this run's manager.
///
/// It exists because the script module cannot import the engine's streaming
/// module: the manager and the world cross as opaque pointers and the behavior
/// behind them is the vtable `script.context.StreamHooks`.
const StreamCtx = struct {
    mgr: *streaming.Manager,
    world: *ecs.World,
};

fn streamSetEnabled(ctx_ptr: ?*anyopaque, enabled: bool) void {
    const s: *StreamCtx = @ptrCast(@alignCast(ctx_ptr.?));
    s.mgr.config.enabled = enabled;
    if (enabled) s.mgr.invalidateView();
}

fn streamSetMode(ctx_ptr: ?*anyopaque, mode: u8) bool {
    const s: *StreamCtx = @ptrCast(@alignCast(ctx_ptr.?));
    const m: streaming.Mode = switch (mode) {
        0 => .off,
        1 => .cells,
        2 => .whole_map,
        else => return false,
    };
    s.mgr.config.mode = m;
    s.mgr.invalidateView();
    return true;
}

fn streamSetRadius(ctx_ptr: ?*anyopaque, load: f32, unload: f32) bool {
    const s: *StreamCtx = @ptrCast(@alignCast(ctx_ptr.?));
    if (!(load > 0) or !(unload > load)) return false;
    s.mgr.config.load_radius = load;
    s.mgr.config.unload_radius = unload;
    s.mgr.invalidateView();
    return true;
}

fn streamPin(ctx_ptr: ?*anyopaque, entity_bits: u64, pinned: bool) void {
    const s: *StreamCtx = @ptrCast(@alignCast(ctx_ptr.?));
    s.mgr.setPinned(s.world, ecs.Entity.fromBits(entity_bits), pinned);
}

fn streamIsResident(ctx_ptr: ?*anyopaque, entity_bits: u64) bool {
    const s: *StreamCtx = @ptrCast(@alignCast(ctx_ptr.?));
    const r = s.mgr.residencyOf(ecs.Entity.fromBits(entity_bits)) orelse return false;
    return r != .streamed_out;
}

fn streamStats(ctx_ptr: ?*anyopaque, out: *script.context.StreamStatsView) void {
    const s: *StreamCtx = @ptrCast(@alignCast(ctx_ptr.?));
    const st = s.mgr.statsView();
    out.* = .{
        .resident = st.resident,
        .dormant = st.dormant,
        .streamed_out = st.streamed_out,
        .cells = st.cells,
        .loads = st.loads,
        .unloads = st.unloads,
        .dormant_ticks = st.dormant_ticks,
    };
}

fn loadScene(
    behaviors: *script.Behaviors,
    world: *ecs.World,
    physics_sys: *physics.System,
    stream: ?*streaming.Manager,
    vfs: ?*assets.VFS,
    scene_path: []const u8,
    alloc: std.mem.Allocator,
) void {
    // 1. The scene itself, through the VFS: the same read works from the
    //    working directory in development and from the export's `.pak`.
    const text = if (vfs) |v|
        v.readFileAlloc(alloc, scene_path) catch |err| {
            log.warn("scene '{s}': {s}", .{ scene_path, @errorName(err) });
            return;
        }
    else blk: {
        const io = std.Io.Threaded.global_single_threaded.io();
        break :blk std.Io.Dir.cwd().readFileAlloc(io, scene_path, alloc, .limited(64 * 1024 * 1024)) catch |err| {
            log.warn("scene '{s}': {s}", .{ scene_path, @errorName(err) });
            return;
        };
    };
    defer alloc.free(text);
    // `replace`, not `apply`: `apply` is the PREFAB applier (it patches an
    // existing world by name), and `replace` rebuilds the world from the
    // document IN PLACE — the address does not move, so every subsystem that
    // holds a `*World` keeps a valid pointer.
    ecs.zson.replace(world, text) catch |err| {
        log.warn("scene '{s}': {s}", .{ scene_path, @errorName(err) });
        return;
    };
    log.info("scene '{s}': {d} entities", .{ scene_path, world.entityCount() });

    // The bodies the scene declares become SOLVER bodies. Without this the
    // colliders are data and nothing simulates: the physics is a separate
    // system and it has to be told what exists.
    physics_sys.syncLoad(world);


    // 3. The behaviors: every entity that carries a `Script` component.
    var q = world.query(.{components.Script});
    while (q.nextBatch()) |batch| {
        const scripts = batch.slice(components.Script);
        const entities = batch.entitySlice();
        for (scripts, entities) |*sc, e| {
            const index = sc.script;
            const id = behaviors.behaviorIdAt(index) orelse {
                log.warn("entity {d} wants script {d}, which the project does not declare", .{ e.index, index });
                continue;
            };
            behaviors.attach(e, id) catch |err| {
                log.warn("entity {d}: script {d} failed to attach ({s})", .{ e.index, index, @errorName(err) });
            };
        }
    }
    // The behaviors' `start` runs here, after every actor is attached, so a
    // script can already see the whole scene.
    behaviors.startAll();

    // 4. Streaming: every entity that opted in with a `Streamable` component.
    //
    // Two rules are enforced HERE, not left to the scene author:
    // - a scripted entity is persistent: a Lua instance's table does not
    //   survive a despawn/re-instantiate round trip;
    // - a body-carrying entity is persistent: re-instantiation would create a
    //   solver body the sector grid has never filed.
    // Everything else may stream: it is stateless by construction.
    if (stream) |mgr| {
        var sq = world.query(.{components.Streamable});
        while (sq.nextBatch()) |batch| {
            const marks = batch.slice(components.Streamable);
            const ents = batch.entitySlice();
            for (marks, ents) |mark, e| {
                var opts = streaming.Options{
                    .class = switch (mark.class) {
                        .streamed => .streamed,
                        .persistent => .persistent,
                    },
                    .pinned = mark.pinned,
                    .dormant_hz = mark.dormant_hz,
                };
                if (world.get(e, components.Script) != null or world.get(e, components.RigidBody2D) != null)
                    opts.class = .persistent;
                mgr.register(world, e, opts) catch |err| {
                    log.warn("streaming: entity {d} not registered ({s})", .{ e.index, @errorName(err) });
                };
            }
        }
        log.info("streaming: {d} entities tracked", .{mgr.entryCount()});
    }
}

/// The `scripts { behavior "..." }` section: the behaviors an actor can run.
///
/// Loaded at BOOT, not with the scene: a project may have behaviors and no
/// scene (the built-in canonical one), and `actor.spawn` needs the table even
/// when nothing was loaded from disk.
///
/// The list's ORDER is the id: the first entry is script 1, and that is what a
/// scene file's `Script {script: 1}` and a script's `actor.spawn(x, y,
/// { script = 1 })` both mean. The ids live in the behaviors, so the scene
/// loader and the spawn path cannot disagree about what "script 1" is.
/// A behavior that opted into the real-thread path with `-- @ember-parallel`.
/// The source is owned (boot allocation) because the loader's file buffer is
/// freed as soon as the script is compiled.
const ParallelScript = struct {
    id: u32,
    source: []const u8,
};

const parallel_marker = "-- @ember-parallel";

/// Builds the opt-in parallel host: scene actors whose behavior carries the
/// marker are detached from the shared VM and handed to real worker threads.
/// Retains the fixed-step contract — the host's `step()` is called in the same
/// slot `behaviors.fixedUpdate` used to occupy, before physics.
fn setupParallelHost(
    out: *?*script.parallel_behaviors.Host,
    allocator: std.mem.Allocator,
    behaviors: *script.Behaviors,
    world: *ecs.World,
    parallel_scripts: []const ParallelScript,
    workers: usize,
) void {
    if (parallel_scripts.len == 0) return;
    var entities: std.ArrayListUnmanaged(ecs.Entity) = .empty;
    var script_ids: std.ArrayListUnmanaged(u32) = .empty;
    defer entities.deinit(allocator);
    defer script_ids.deinit(allocator);

    for (0..world.slotCount()) |slot| {
        const entity = world.entityAtSlot(slot) orelse continue;
        const component = world.get(entity, components.Script) orelse continue;
        for (parallel_scripts) |ps| {
            if (ps.id != component.script) continue;
            entities.append(allocator, entity) catch return;
            script_ids.append(allocator, ps.id) catch return;
            break;
        }
    }
    if (entities.items.len == 0) return;

    var groups: std.ArrayListUnmanaged(script.parallel_behaviors.Group) = .empty;
    defer groups.deinit(allocator);
    var i: usize = 0;
    while (i < entities.items.len) {
        const id = script_ids.items[i];
        var j = i + 1;
        while (j < entities.items.len and
            script_ids.items[j] == id and
            entities.items[j].index == entities.items[j - 1].index + 1) : (j += 1) {}
        var source: ?[]const u8 = null;
        for (parallel_scripts) |ps| {
            if (ps.id == id) {
                source = ps.source;
                break;
            }
        }
        const script_source = source orelse return;
        groups.append(allocator, .{ .source = script_source, .entities = entities.items[i..j] }) catch return;
        i = j;
    }

    const host = allocator.create(script.parallel_behaviors.Host) catch return;
    host.init(allocator, world, groups.items, workers) catch |err| {
        log.warn("parallel Lua host not started ({s}); using the shared VM", .{@errorName(err)});
        allocator.destroy(host);
        return;
    };
    // Only after the host owns the actors do they leave the main VM: a failed
    // init must never silently disable a behavior.
    for (entities.items) |entity| behaviors.detach(entity);
    out.* = host;
    log.info("parallel Lua: {d} worker(s), {d} group(s), {d} actor(s)", .{
        host.stats.workers, host.stats.jobs, entities.items.len,
    });
}

const LoadedScript = struct {
    path: []const u8,
    source: []u8,
    index: usize,
};

fn loadBehaviorScripts(
    behaviors: *script.Behaviors,
    cfg: *const project.config.Config,
    alloc: std.mem.Allocator,
    parallel_scripts: *std.ArrayListUnmanaged(ParallelScript),
) void {
    var loaded: std.ArrayListUnmanaged(LoadedScript) = .empty;
    defer {
        for (loaded.items) |item| alloc.free(item.source);
        loaded.deinit(alloc);
    }

    for (cfg.scripts.behavior, 0..) |path, i| {
        const bytes = readAssetAlloc(alloc, path, assets.script_asset.default_max_bytes) catch {
            log.warn("behavior script '{s}': file not found, skipping it", .{path});
            continue;
        };
        defer alloc.free(bytes);
        const v = assets.script_asset.validate(bytes, assets.script_asset.default_max_bytes) catch |err| {
            log.warn("behavior script '{s}' rejected ({s}), skipping it", .{ path, @errorName(err) });
            continue;
        };
        const owned = alloc.dupe(u8, v.source) catch {
            log.warn("behavior script '{s}': out of memory", .{path});
            continue;
        };
        loaded.append(alloc, .{ .path = path, .source = owned, .index = i }) catch {
            alloc.free(owned);
            continue;
        };
    }

    // Parallel syntax precheck (real threads, isolated VMs). The actual load
    // still happens on the main VM in deterministic order.
    if (loaded.items.len > 1) {
        if (alloc.alloc(script.lua_parallel.Job, loaded.items.len)) |job_list| {
            defer alloc.free(job_list);
            if (alloc.alloc([:0]u8, loaded.items.len)) |name_list| {
                var made: usize = 0;
                var ok = true;
                for (loaded.items, 0..) |item, j| {
                    name_list[j] = std.fmt.allocPrintSentinel(alloc, "{s}", .{item.path}, 0) catch {
                        ok = false;
                        break;
                    };
                    made = j + 1;
                }
                if (ok) {
                    for (loaded.items, 0..) |item, j| {
                        job_list[j] = .{ .name = name_list[j], .source = item.source };
                    }
                    if (script.lua_parallel.validateAll(alloc, job_list, @min(loaded.items.len, 4)) catch null) |results| {
                        defer script.lua_parallel.deinitResults(alloc, results);
                        for (results) |r| {
                            if (r.message) |msg| log.warn("behavior script precheck: {s}", .{msg});
                        }
                    }
                }
                for (name_list[0..made]) |n| alloc.free(n);
                alloc.free(name_list);
            } else |_| {}
        } else |_| {}
    }

    for (loaded.items) |item| {
        const id = behaviors.load(item.path, item.source) catch |err| {
            log.warn("behavior script '{s}' failed to compile ({s})", .{ item.path, @errorName(err) });
            continue;
        };
        behaviors.setBehaviorId(@intCast(item.index + 1), id);
        if (std.mem.indexOf(u8, item.source, parallel_marker) != null) {
            parallel_scripts.append(alloc, .{
                .id = id,
                .source = alloc.dupe(u8, item.source) catch {
                    log.warn("behavior script '{s}': could not cache source for the parallel path", .{item.path});
                    return;
                },
            }) catch |err| {
                log.warn("behavior script '{s}': parallel registration failed ({s})", .{ item.path, @errorName(err) });
            };
        }
    }
    // Blueprints (Weave) compile to ordinary Lua behaviors and append after
    // the config list: component ids continue at behavior.len + 1, in
    // filename order. A project without a blueprints/ directory is normal.
    _ = script.weave.loadBlueprintBehaviors(behaviors, alloc, "blueprints", @intCast(cfg.scripts.behavior.len + 1));
    if (behaviors.behaviorCount() != 0) {
        log.info("behaviors: {d} script(s) declared", .{behaviors.behaviorCount()});
    }
}

/// How many actors a script may SPAWN before the world runs out of slots.
///
/// A reservation, not a limit: the slots are capacity, and a script that
/// spawns past it gets the frame guard's panic — which is the engine's
/// standing answer to "you allocated in the frame". A game that needs more
/// raises this.
const spawn_reserve = 4096;


/// Everything that has to be re-established when the scene changes.
///
/// The scene load REPLACES the world, and everything wired to the old one goes
/// with it: the signal queue's capacity (back to zero, so the first event
/// PANICKED the process), the collision bridge's subscription (so the events
/// had nowhere to arrive), the entity slots, the archetypes a spawn needs, the
/// solver's bodies and the navigation grid.
///
/// This is the ONE place that knows the list. It is registered once, at boot,
/// and the world's reload path runs it every time — so there is no "did you
/// remember to re-wire it?" left to get wrong.
const SceneWiring = struct {
    behaviors: *script.Behaviors,
    physics: *physics.System,
    nav: *engine.script.nav.Grid,
    fn reload(ctx: ?*anyopaque, world: *ecs.World) void {
        const self: *SceneWiring = @ptrCast(@alignCast(ctx orelse return));

        // The capacities. The signal queue's is the one that bites: without it
        // the first event published after a scene load panics the process.
        world.reserveSignals(signal_reserve) catch |err| {
            log.warn("scene: could not reserve the signal queue ({s})", .{@errorName(err)});
        };
        world.reserveEntities(spawn_reserve) catch |err| {
            log.warn("scene: could not reserve the entity slots ({s})", .{@errorName(err)});
        };
        // The archetypes a SPAWN needs: a new archetype is an allocation, and
        // the frame does not allocate.
        world.reserve(.{components.Transform, components.Name}, spawn_reserve) catch |err| {
            log.warn("scene: could not reserve the spawn archetype ({s})", .{@errorName(err)});
        };
        world.reserve(.{components.Transform, components.Name, components.Script}, spawn_reserve) catch |err| {
            log.warn("scene: could not reserve the scripted archetype ({s})", .{@errorName(err)});
        };
        // The archetypes `actor.add_component` can need: adding a component to
        // an actor that does not have it yet means a NEW archetype, and a new
        // archetype is an allocation the frame is not allowed to make.
        engine.script.fields.reserveAddable(world, addable_reserve) catch |err| {
            log.warn("scene: could not reserve the addable archetypes ({s})", .{@errorName(err)});
        };

        // The solver's bodies: the scene's colliders become bodies.
        self.physics.syncLoad(world);

        // The collision bridge: the script layer listens to the world's bus.
        self.behaviors.bridgeCollisions(world) catch |err| {
            log.warn("scene: could not bridge the collision signal to Lua ({s})", .{@errorName(err)});
        };

        // The navigation grid: it is a snapshot of the level.
        self.nav.rebuild(world) catch |err| {
            log.warn("scene: could not rebuild the navigation grid ({s})", .{@errorName(err)});
        };
    }
};

/// How many events the world's signal queue holds. The physics publishes a
/// contact per touching pair per step, so a busy scene needs room: the queue
/// is a BUDGET, and a full one panics rather than dropping the event.
const signal_reserve = 4096;

/// How many debug quads the physics overlay may hold. Reserved once, at boot:
/// the frame does not allocate.
const debug_quad_budget = 4096;

/// How many rows the archetypes `actor.add_component` produces can hold. A
/// hundred and twenty-eight is plenty for the widgets a game builds at
/// runtime, and the columns are the components' own size.
const addable_reserve = 128;

/// M9: the payload a finished scene transition carries on the world bus.
///
/// The signal is what a Lua `on_signal("scene_faded")` handler and a Zig
/// listener both receive; the amount says WHICH transition settled (1 = covered,
/// 0 = clear), which is the difference between "swap the level now" and "the
/// screen is clear again".
const FadeSignal = struct {
    /// The settled coverage, 0..1.
    amount: f32 = 0,
};

/// The asset VFS for this process, set once at boot. Load-time readers that
/// are not methods of a subsystem (fonts, scripts, project.config) go through
/// it, so an export serves them from its `.pak` like any other asset.
var boot_vfs: ?*assets.VFS = null;

/// Reads `path` through the boot VFS: the `.pak` in an export, the working
/// directory in development.
extern fn ember_rmlui_set_file_reader(
    reader: *const fn (ctx: ?*anyopaque, path: [*:0]const u8, out_data: *?[*]u8, out_size: *usize) callconv(.c) c_int,
    ctx: ?*anyopaque,
) void;

/// RmlUI's own file access (documents, font faces), served by the VFS: in an
/// export the `.rml` and the fonts come from the `.pak`, not from stdio. The
/// buffer is malloc-compatible because RmlUI frees it with `free()`.
fn rmlFileRead(ctx: ?*anyopaque, path: [*:0]const u8, out_data: *?[*]u8, out_size: *usize) callconv(.c) c_int {
    const v: *assets.VFS = @ptrCast(@alignCast(ctx orelse return 0));
    const bytes = v.readFileAlloc(std.heap.c_allocator, std.mem.span(path)) catch return 0;
    out_data.* = bytes.ptr;
    out_size.* = bytes.len;
    return 1;
}

/// The bank's byte reader: the boot VFS, so audio is served from the `.pak`
/// in an export like every other asset.
fn vfsReadFile(ctx: ?*anyopaque, allocator: std.mem.Allocator, path: []const u8) anyerror![]u8 {
    const v: *assets.VFS = @ptrCast(@alignCast(ctx orelse return error.FileNotFound));
    return v.readFileAlloc(allocator, path);
}

fn readAssetAlloc(allocator: std.mem.Allocator, path: []const u8, limit: usize) ![]u8 {
    if (boot_vfs) |v| return v.readFileAlloc(allocator, path);
    const io = std.Io.Threaded.global_single_threaded.io();
    return std.Io.Dir.cwd().readFileAlloc(io, path, allocator, .limited(limit));
}

pub fn main(init: std.process.Init) !void {
    const args = parseArgs(init);

    // Allocators (boot-time): tracked over c_allocator. The frame uses ONLY
    // the frame arena (spec §3.1).
    var tracker = core.tracker.TrackedAllocator{ .child = std.heap.c_allocator };
    const boot_alloc = tracker.allocator();

    // ── The asset VFS, and the export's pak ────────────────────────────────
    // One file access point for everything below: the scene document, sprite
    // images, tile maps. In development its root is the working directory; an
    // export mounts its `.pak` and sets pak-only, so a missing asset is an
    // error instead of a silent read from the tree it was built from.
    var asset_vfs: ?assets.VFS = assets.VFS.init(
        boot_alloc,
        std.Io.Threaded.global_single_threaded.io(),
        "",
        4096,
    ) catch |err| blk: {
        log.warn("asset vfs init failed ({s}); asset loading is disabled", .{@errorName(err)});
        break :blk null;
    };
    defer if (asset_vfs) |*v| v.deinit();
    {
        const pak_path = if (args.pak.len != 0)
            args.pak
        else if (fileExists("game.pak"))
            "game.pak"
        else
            "";
        if (pak_path.len != 0) {
            if (asset_vfs) |*v| {
                v.openPak(pak_path) catch |err| {
                    log.err("cannot mount {s}: {s}", .{ pak_path, @errorName(err) });
                    return err;
                };
                v.setPakOnly(true);
                log.info("assets: mounted {s} (pak-only)", .{pak_path});
            }
        }
    }

    boot_vfs = if (asset_vfs) |*v| v else null;
    // RmlUI's file interface, installed before it initialises: its documents
    // and font faces then resolve through the same VFS as every other asset.
    if (asset_vfs) |*v| ember_rmlui_set_file_reader(rmlFileRead, v);

    var frame_arena = try core.arena.FrameArena.init(boot_alloc, 8 * 1024 * 1024);
    defer frame_arena.deinit(boot_alloc);

    var prof = core.profiler.Profiler{};

    // Window (or headless for CI). Non-optional + flag: the user-pointer of
    // the callback points at this stable address in main.
    var window: platform.Window = undefined;
    var has_window = false;
    if (!args.headless) {
        try platform.init();
        errdefer platform.deinit();
        window = try platform.Window.create(.{ .gl_context = !backend_sokol.BACKEND_D3D11 });
        has_window = true;
        platform.setUserPointer(window.handle, &window);
    }
    defer {
        if (has_window) window.destroy();
        if (!args.headless) platform.deinit();
    }

    // Renderer: Sokol (OpenGL) with a window, null in headless mode.
    var null_backend = backend_null.Backend{};
    var renderer: render.Renderer = undefined;
    // Kept so the smoke gate can reach the device the backend made. Null in
    // headless, where the smoke gate refuses to claim a verdict it cannot earn.
    var sokol_backend: ?*backend_sokol.Backend = null;
    var dawn_handle: ?*anyopaque = null;
    if (args.headless) {
        renderer = null_backend.renderer();
    } else {
        const sokol = try backend_sokol.Backend.create(
            boot_alloc,
            &window,
            window.fb_width,
            window.fb_height,
            .{
                .vsync = args.vsync,
                .smaa = args.smaa,
                .max_sprites = args.sprites,
            },
        );
        sokol_backend = sokol;
        dawn_handle = @ptrCast(sokol);
        renderer = sokol.renderer();
    }
    defer renderer.deinit();

    // ── M2: offscreen target (the game NEVER draws straight to the swapchain)
    const view_w: u32 = if (has_window) window.fb_width else 1280;
    const view_h: u32 = if (has_window) window.fb_height else 720;
    var target = renderer.createOffscreenTarget(view_w, view_h);

    // ── ECS World: the source of truth for the scene.
    var world = ecs.World.init(boot_alloc);
    defer world.deinit();
    try world.reserveEntities(args.sprites);
    try world.reserve(.{ components.Transform, components.Sprite }, args.sprites);
    try world.enableHierarchy();

    // ── M3: LuaJIT VM + the Behaviors system (Actor + Components + script).
    // `Behaviors.init` builds its own Vm, installs the sandboxed API over the
    // Context (world + input) and owns the script cache, so there is no
    // separate registration step to forget.
    var input_state = script.Input{};
    input_state.define("move_left");
    input_state.define("move_right");
    input_state.define("jump");

    // Resolved device bindings for the frame pump. Starts with the engine's
    // built-in map and is replaced by `project.runtime.resolve` whenever a
    // `project.config` is loaded or reloaded.
    var runtime_bindings = project.runtime.RuntimeConfig{ .bindings = &builtin_bindings };
    defer runtime_bindings.deinit();

    var behaviors: script.Behaviors = undefined;
    // The scripting layer gets an allocator OUTSIDE the frame guard.
    //
    // The tracker's rule (spec §3.1) is that the frame allocates nothing: every
    // transient byte comes from the frame arena. The Lua heap is not transient
    // engine memory — it has its own budget (spec §3.2: the incremental GC step
    // is ≤ 0.4 ms/frame) and its own accounting (`vm.heapStats()`), and LuaJIT
    // legitimately allocates from a script's very first update onward. Charging
    // it to the frame guard aborts every scripted frame, which is a false alarm
    // about the engine wrapped around a real one about the wiring.
    const script_alloc = std.heap.c_allocator;
    try behaviors.initWithHook(script_alloc, &world, &input_state, null, rmluiVmHook);
    defer behaviors.deinit();
    // Gameplay data (F8): .ember Data resources for `data.get`, filesystem
    // loader in dev (a .pak-backed loader swaps in through the same fn).
    var data_registry = script.data.Registry.init(boot_alloc, script.data.fsLoad, null);
    defer data_registry.deinit();
    script.data.install(&data_registry);
    defer script.data.install(null);
    // RmlLua was attached to this VM before sandboxing; shutdown runs before
    // `behaviors.deinit()` closes the shared lua_State.
    defer ember_rmlui_shutdown();
    try behaviors.reserve(args.sprites);
    behaviors.lock();

    // ── M14R: the GameContext lives inside the offscreen scene target ──────
    // Empty until `--ui path.rml` is given; with no document the UI pass costs
    // nothing (the backend skips it when the draw list is empty).
    var ui_context: ?*RmlContext = null;
    defer ember_rmlui_context_destroy(ui_context);
    if (!args.headless) {
        ui_context = ember_rmlui_context_create(RMLUI_GAME_CONTEXT, view_w, view_h);
        rml_active_context = ui_context;
        if (ui_context) |c| {
            if (args.ui.len != 0) {
                var path_buf: [512:0]u8 = undefined;
                const n = @min(args.ui.len, path_buf.len - 1);
                @memcpy(path_buf[0..n], args.ui[0..n]);
                path_buf[n] = 0;
                if (ember_rmlui_load_document(c, &path_buf) == 0) {
                    log.warn("ui document '{s}' failed to load", .{args.ui});
                } else {
                    log.info("ui document '{s}' loaded into GameContext", .{args.ui});
                    // Prewarm glyphs and upload atlas textures BEFORE the frame
                    // loop: no GPU object creation inside a frame (spec §3.6).
                    ember_rmlui_prewarm(c);
                    const textures = ember_rmlui_texture_count();
                    var id: u32 = 1;
                    while (id <= textures) : (id += 1) {
                        var w: i32 = 0;
                        var h: i32 = 0;
                        const pixels = ember_rmlui_texture_pixels(id, &w, &h) orelse continue;
                        if (w <= 0 or h <= 0) continue;
                        const bytes: usize = @as(usize, @intCast(w)) * @as(usize, @intCast(h)) * 4;
                        renderer.createUiTexture(id, @intCast(w), @intCast(h), pixels[0..bytes]);
                    }
                    if (textures != 0) log.info("ui: {d} font atlas texture(s) prewarmed", .{textures});
                }
            }
            renderer.setUiSource(.{
                .ctx = @ptrCast(c),
                .command_count = rmluiCommandCount,
                .command_data = rmluiCommandData,
                .vertex_count = rmluiVertexCount,
                .vertex_data = rmluiVertexData,
            });
        }
    }

    // ── The game clock: the global time scale, and the `time.*` surface ──────
    //
    // The ONE owner of the scale. The simulation, the scripts and the Lua
    // bindings all read it from here, so they cannot disagree about how fast
    // the game is running. The clock is a local of `main` and outlives every
    // frame, so the pointer the context holds stays valid for the whole run.
    var game_time = core.loop.GameTime.init(fixed_dt);
    behaviors.ctx.time = &game_time;


    // A script that drives the actor's transform: this is the M3 acceptance
    // path (Lua -> binding -> ECS), attached to the first sprite so the grid
    // visibly moves through scripted gameplay.
    const spin_src =
        \\local M = {}
        \\function M:start()
        \\  self.total = 0
        \\end
        \\function M:update(dt)
        \\  self.total = self.total + dt
        \\  local x, y = actor.get_position(self)
        \\  x = x + math.sin(self.total) * 40 * dt
        \\  actor.set_position(self, x, y)
        \\end
        \\return M
    ;
    const spin_id = try behaviors.load("spin.lua", spin_src);

    // Spawn the canonical scene: a grid of sprites, one per cell.
    const capped_sprites: u32 = @min(args.sprites, 65_536);
    // A square-ish grid: rows ~= sqrt(n), cols = ceil(n / rows). The old
    // `rows = n / 2` made `cols` always 2, so `cell = min(w/2, h/(n/2))` was a
    // fraction of a pixel and the whole scene rendered as an empty clear
    // colour. Keep the tile a real size on screen.
    const rows: u32 = @max(1, @as(u32, @intFromFloat(@sqrt(@as(f32, @floatFromInt(capped_sprites))))));
    const cols: u32 = @max(1, (capped_sprites + rows - 1) / rows);
    const cell_w: f32 = @as(f32, @floatFromInt(view_w)) / @as(f32, @floatFromInt(cols));
    const cell_h: f32 = @as(f32, @floatFromInt(view_h)) / @as(f32, @floatFromInt(rows));
    const cell = @min(cell_w, cell_h);

    var i: u32 = 0;
    var row: u32 = 0;
    // The canonical scene is the DEFAULT: a project that ships its own scene
    // (`--scene game.zson`) must not also get 50 000 demo sprites under it.
    while (args.scene.len == 0 and row < rows) : (row += 1) {
        var col: u32 = 0;
        while (col < cols) : (col += 1) {
            if (i >= capped_sprites) break;
            const x = (@as(f32, @floatFromInt(col)) - @as(f32, @floatFromInt(cols)) * 0.5) * cell;
            const y = (@as(f32, @floatFromInt(row)) - @as(f32, @floatFromInt(rows)) * 0.5) * cell;
            const half = cell * 0.35;
            const h = @as(f32, @floatFromInt(i % 16)) / 16.0;
            const tint = [4]f32{ 0.25 + 0.75 * h, 0.5, 1.0 - 0.75 * h, 1.0 };

            const e = try world.spawn(.{
                components.Transform{
                    .position = .{ .x = x, .y = y },
                    .scale = .{ .x = 1.0, .y = 1.0 },
                },
                components.Sprite{
                    .size = .{ .x = half * 2.0, .y = half * 2.0 },
                    .uv = .{ 0, 0, 1, 1 },
                    .tint = tint,
                    .layer = @as(u16, @intCast(row)),
                    .blend = components.Blend.alpha,
                    .visible = true,
                },
            });
            // The first actor also carries the Lua behavior: the grid renders,
            // and one of them is gameplay-driven.
            if (i == 0) try behaviors.attach(e, spin_id);
            i += 1;
        }
    }
    behaviors.startAll();
    if (args.dbg_probe) {
        const ok = script.debug.addBreakpoint("scripts/hud.lua", 15);
        script.debug.setWatchExpr("math.floor(3.7) + 1");
        core.log.info("debugger: source breakpoint armed={} at scripts/hud.lua:15", .{ok});
    }
    prewarmGameUi(ui_context, renderer);

    // ── M2: render2d system (ECS → GPU instances)
    var r2d = render2d.Renderer2D.init(boot_alloc);
    // F2: user materials from `materials/` — pipelines registered before the
    // first frame; the emitter pays the material lookup only when at least
    // one registered.
    var material_registry = render.shader_registry.Registry.init(boot_alloc);
    defer material_registry.deinit();
    var material_instances: [64]render.shader_registry.MaterialInstance = @splat(.{});
    var material_schemas: [64]?*render.shader_registry.Schema = @splat(null);
    const materials_registered = render.materials.loadMaterialsDir(boot_alloc, &renderer, &material_registry, &material_instances, &material_schemas, "materials", readMaterialFile, null);
    var material_host = render.materials.Host{ .instances = &material_instances, .schemas = &material_schemas, .renderer = &renderer };
    if (materials_registered > 0) {
        r2d.materials_enabled = true;
        script.material_hooks.hooks = .{ .set_param = render.materials.setParamHook, .ctx = &material_host };
    }

    // ── M7: lighting. Owns the mask, the shadow channels and the GI pyramid.
    //
    // `scale` is world units per mask texel: 1 means the mask is the size of the
    // view in pixels, which is also what makes the shadow sweep's step length
    // half a texel. Halving it doubles the mask along each axis and quarters the
    // angle a shadow map's bucket covers, which is the quality dial the whole
    // system turns on.
    var lighting = lighting_driver.Driver.init(boot_alloc, .medium) catch |err| {
        log.err("lighting init failed: {s} — the scene renders unlit", .{@errorName(err)});
        return err;
    };
    defer lighting.deinit();
    // Publish the lighting system to Lua's `lighting.*` module. Here, after both
    // exist and before the first script runs, so a script that asks for the
    // quality in its first tick gets a real answer rather than -1.
    lighting_hooks.ctx = &lighting;
    behaviors.ctx.lighting = &lighting_hooks;

    // ── α coverage → silhouette shadows ─────────────────────────────────
    // Both owners exist now: the renderer (line ~870) and the driver (above).
    // No script has packed an image yet, so forcing the atlas into existence
    // here gives the binding a handle to REUSE rather than a second, unhooked
    // atlas to create. See `createAtlasWithCoverage` for the seam and the cost.
    behaviors.ctx.atlas_manager = createAtlasWithCoverage(renderer, dawn_handle, &lighting);

    // ── Project config hot-reload ────────────────────────────────────────
    // Load project.config, apply it to engine subsystems, and watch for changes.
    var project_config = project.config.Config{};
    var config_watcher: ?platform.FileWatcher = null;
    // The apply callbacks all share ONE context pointer. It carries every
    // receiver the sections reach: the mixer (which `create` below turns into a
    // running system), the input snapshot (so `[input_map]` can intern action
    // names), and the lighting driver (so `[lighting]` cannot cast the mixer to
    // a driver the way the old code did).
    var apply_ctx = project_hook.ApplyContext{};
    apply_ctx.input = @ptrCast(&input_state);
    apply_ctx.lighting = @ptrCast(&lighting);
    defer apply_ctx.audio.destroy();

    // ── Physics ─────────────────────────────────────────────────────────────
    // Created BEFORE the config apply below: `[physics]` and `[layers]` write
    // into a live world, and a callback with no system to write into would be
    // a second silent no-op. The editor has had one all along; this is the
    // runtime's equivalent wiring.
    var config_apply = ConfigApplyCtx{};
    if (has_window) config_apply.window = @ptrCast(&window);
    var physics_sys = physics.System.init(boot_alloc, .box2d, .{}) catch |err| {
        log.warn("physics init failed ({s}); the world will not simulate", .{@errorName(err)});
        return err;
    };
    defer physics_sys.deinit();
    config_apply.system = &physics_sys;
    apply_ctx.physics = @ptrCast(&config_apply);
    behaviors.ctx.physics = &physics_sys;

    // The physics debug overlay, behind the `physics.debug_*` bindings. It is
    // OFF until a script turns it on, and it is the only way to SEE what the
    // solver did: the bodies, the sensors and the contacts.
    var physics_debug = physics.debug.PhysicsDebugRenderer.init(boot_alloc);
    defer physics_debug.deinit();
    physics_debug.reserve(debug_quad_budget) catch |err| log.warn("physics debug reserve failed: {s}", .{@errorName(err)});
    behaviors.ctx.physics_debug = &physics_debug;

    if (!args.headless) {
        // Load config (or defaults if file doesn't exist), through the VFS:
        // an export carries it in the `.pak` like every other project file.
        const loaded = blk: {
            if (asset_vfs) |*v| {
                if (v.readFileAlloc(boot_alloc, project.config.default_path)) |text| {
                    defer boot_alloc.free(text);
                    break :blk project.config.loadText(boot_alloc, text, null);
                } else |_| {}
            }
            break :blk project.config.load(boot_alloc, project.config.default_path);
        };
        if (loaded) |cfg| {
            project_config = cfg.*;
            log.info("loaded project.config: {s}", .{project_config.project});
        } else |err| {
            log.info("no project.config found ({s}), using defaults", .{@errorName(err)});
        }

        // Apply config to engine subsystems
        project.runtime.apply(&project_config, .{
            .ctx = &apply_ctx,
            .application = applyApplication,
            .display = applyDisplay,
            .rendering = applyRendering,
            .physics = applyPhysics,
            .layers = applyLayers,
            .lighting = applyLighting,
            .audio = applyAudio,
            .input_map = applyInputMap,
        }) catch |err| {
            log.warn("project.config apply failed: {s}", .{@errorName(err)});
        };
        finishConfigApply(boot_alloc, &args, &config_apply, dawn_handle, &project_config, &runtime_bindings);

        // Start file watcher for hot-reload
        const watcher_result = platform.watchFile(boot_alloc, project.config.default_path);
        if (watcher_result) |w| {
            config_watcher = w;
            log.info("watching project.config for hot-reload", .{});
        } else |err| {
            log.warn("file watcher failed: {s}", .{@errorName(err)});
        }
    }
    defer {
        if (config_watcher) |*w| w.deinit();
        project_config.deinit();
    }

    // ── Streaming ────────────────────────────────────────────────────────
    // One manager per scene. Its config is the project's `[streaming]` section;
    // a hot-reload re-applies the radii below. The manager starts tracking
    // nothing: `loadScene` registers the entities that carry `Streamable`.
    var stream_mgr = streaming.Manager.init(boot_alloc, streamingConfigFrom(&project_config)) catch |err| {
        log.warn("streaming init failed ({s}); entities will not stream this run", .{@errorName(err)});
        return err;
    };
    defer stream_mgr.deinit();
    // The Lua `stream.*` surface. Built here so the editor and a test with no
    // manager get the safe defaults instead of a null dereference.
    var stream_ctx = StreamCtx{ .mgr = &stream_mgr, .world = &world };
    const stream_hooks = script.context.StreamHooks{
        .ctx = &stream_ctx,
        .set_enabled = streamSetEnabled,
        .set_mode = streamSetMode,
        .set_radius = streamSetRadius,
        .pin = streamPin,
        .is_resident = streamIsResident,
        .stats = streamStats,
    };
    behaviors.ctx.stream = &stream_hooks;

    // ── M8: the mixer ────────────────────────────────────────────────────
    // Built AFTER the section is applied, because the section decides the
    // backend, the pool size, the PCM budget and the bus map. In headless mode
    // nothing was applied, so the defaults stand and the NULL backend is forced:
    // CI has no sound card and must not need one to exercise the mixer.
    if (args.headless) apply_ctx.audio.section.backend = .null;
    var audio_system: ?*engine.audio.Audio = apply_ctx.audio.create(boot_alloc) catch |err| blk: {
        // No device, no mixer: the engine keeps running silent (spec: a missing
        // sound card must not stop a game) and the log says which it was.
        log.warn("audio unavailable: {s} — running silent", .{@errorName(err)});
        break :blk null;
    };
    // Sounds are assets too: with a VFS (and a pak in an export) the bank
    // reads through it and decodes from memory, so a packaged game needs no
    // loose audio files.
    if (audio_system) |sys| {
        if (asset_vfs) |*v| sys.bank.setFileReader(v, vfsReadFile);
    }
    if (audio_system) |sys| {
        log.info("audio: {s} backend, {d} Hz, {d} frames ({d:.1} ms), {d} voices, {d} MiB PCM budget", .{
            sys.device.name,
            sys.stats().sample_rate,
            sys.stats().period_frames,
            sys.stats().latencyMs(),
            sys.pool.slotCount(),
            sys.bank.stats().budget_bytes / (1 << 20),
        });
    }
    // Published before the first script runs, so an `audio.*` call in a
    // behavior's `start()` sees the real system rather than null.
    behaviors.ctx.audio = audio_system;

    // ── Global scripts, mounted before the first frame ───────────────────
    // AFTER the audio publish above (a global's `start` deserves the same
    // full binding surface a behavior's gets), and skipped in headless mode
    // for the same reason every other config section is: headless runs the
    // defaults, so `zig build run -- --headless` measures the empty world.
    if (!args.headless) mountGlobalScripts(&behaviors, &project_config, boot_alloc);

    // The project's BEHAVIOR scripts, at boot for the same reason the globals
    // are: the scene may not exist, and `actor.spawn` needs the table either
    // way. Scripts carrying `-- @ember-parallel` are cached for the host below.
    var parallel_scripts: std.ArrayListUnmanaged(ParallelScript) = .empty;
    defer {
        for (parallel_scripts.items) |ps| boot_alloc.free(ps.source);
        parallel_scripts.deinit(boot_alloc);
    }
    if (!args.headless) loadBehaviorScripts(&behaviors, &project_config, boot_alloc, &parallel_scripts);

    // ── Lua script hot-reload (inotify on the scripts' directories) ─────────
    // Installed AFTER the boot load above, for the same reason the audio and
    // image watches come after their systems: `Behaviors.reload` recompiles a
    // prototype and re-resolves every live instance's cached methods, so a name
    // that was never loaded has nothing to re-resolve. The watch itself is one
    // inotify descriptor per distinct parent directory, because projects keep
    // globals in `scripts/globals/` and behaviors in `scripts/`.
    //
    // The poll runs with the config/audio/image polls, OUTSIDE the frame guard
    // and BEFORE `tracker.beginFrame`: reading and compiling a `.lua` does real
    // I/O and allocates on the Lua heap, neither of which belongs in a frame
    // the profiler is measuring.
    var script_watchers: [max_script_watchers]platform.DirectoryWatcher = undefined;
    var script_watcher_count: usize = 0;
    if (!args.headless) {
        script_watcher_count = watchScriptDirectories(&project_config, boot_alloc, &script_watchers);
    }
    defer for (script_watchers[0..script_watcher_count]) |*w| w.deinit(boot_alloc);
    // A later `project.config` reload re-runs the config apply callbacks but
    // does NOT re-mount scripts or rebuild these watches; that stays a
    // restart-required edit, as it was before this watcher existed.
    // TODO(runtime): on config reload, re-run mount/load and rebuild the watch
    //       set when the `scripts` section actually changed.

    // ── The navigation grid, rastered from the level's colliders ───────────
    // The `ai.*` bindings read it: a path is an A* over it. It is built HERE,
    // at load time, because it allocates — and a search, which happens inside
    // a frame, must not.
    // The save manager: the `save.*` bindings. The directory is relative to
    // the project root, like every other path the project owns.
    var save_manager = engine.script.save.Manager.init(boot_alloc, std.Io.Threaded.global_single_threaded.io(), "saves");
    behaviors.ctx.saves = &save_manager;

    var nav_grid = engine.script.nav.Grid.build(boot_alloc, &world, engine.script.nav.default_cell) catch |err| {
        log.warn("navigation grid: {s}", .{@errorName(err)});
        return err;
    };
    defer nav_grid.deinit();
    behaviors.ctx.nav = &nav_grid;

    // M15: the tile store ✓.
    //
    // The tiles live in the STORE (the ECS layer ✓) and not in the component
    // ✓: a grid does not fit in a fixed-size record ✓, and a pointer does
    // not fit in a column ✓ (the registry forbids both ✓). The renderer, the
    // physics and the script layer all read the SAME tiles ✓.
    //
    // It is created BEFORE the scene load ✓, because the scene load FILLS it
    // ✓ (the scene says which map a layer is ✓, and the map's data is an
    // asset ✓).
    var tile_store = ecs.tilemap.Store.init(boot_alloc);
    defer tile_store.deinit();
    tile_store.reserve(64, 256) catch |err| {
        log.warn("tile store reserve failed: {s}", .{@errorName(err)});
    };
    // The script layer paints the same tiles the renderer draws ✓ — one
    // store, one copy ✓.
    behaviors.ctx.tilemap = &tile_store;

    // ── The scene, and the behaviors its actors run ────────────────────────
    // AFTER the globals are mounted (a global's `start` may want to know what
    // the scene contains) and BEFORE the first frame, so the world that the
    // first frame draws is the one the project asked for.
    //
    // The built-in canonical scene is the default: `--scene game.zson` is how
    // a project ships its own.
    // The scene's wiring, as a RELOAD HOOK.
    //
    // The scene load REPLACES the world, and everything wired to the old one
    // goes with it: the signal queue's capacity (back to zero, so the first
    // event PANICKED the process), the collision bridge's subscription (so the
    // events had nowhere to arrive), the entity slots, the archetypes a spawn
    // needs, the solver's bodies and the navigation grid.
    //
    // This is the ONE place that knows the list. It is registered once, here,
    // and the world's reload path runs it every time — so there is no "did you
    // remember to re-wire it?" left to get wrong.

    if (args.scene.len != 0) {
        loadScene(&behaviors, &world, &physics_sys, &stream_mgr, if (asset_vfs) |*v| v else null, args.scene, boot_alloc);
    }

    // OPT-IN real-thread Lua. Off unless asked: the host replaces the shared
    // VM only for scripts that explicitly carry `-- @ember-parallel`.
    var parallel_host: ?*script.parallel_behaviors.Host = null;
    defer if (parallel_host) |h| {
        h.deinit();
        boot_alloc.destroy(h);
    };
    const parallel_enabled = args.parallel_lua or project_config.scripts.parallel;
    const parallel_workers: usize = if (args.parallel_workers_explicit)
        @max(1, args.parallel_workers)
    else blk: {
        const cfg_w = project_config.scripts.parallel_workers;
        break :blk if (cfg_w > 0) @intCast(@min(cfg_w, @as(i32, 64))) else 4;
    };
    if (parallel_enabled) {
        setupParallelHost(&parallel_host, boot_alloc, &behaviors, &world, parallel_scripts.items, parallel_workers);
    } else if (parallel_scripts.items.len != 0) {
        log.info("parallel Lua: {d} script(s) marked @ember-parallel; enable scripts.parallel or pass --parallel-lua", .{parallel_scripts.items.len});
    }

    // The world is REBUILT by the scene load (`zson.replace`), so the
    // reservations above are gone with the old world. And the spawn path
    // needs room it cannot ask for in the frame: a new archetype and a free
    // entity slot are ALLOCATIONS, and the frame's guard turns an allocation
    // into a panic.
    //
    // So the two archetypes a spawned actor can need, and the slots for the
    // actors, are reserved HERE — at load time, where allocating is allowed.

    // ── M9: the scene-transition fader. Owned by the runtime like the camera:
    // it is engine state that outlives a script, and the `scene.*` bindings
    // reach it through the hook struct below. A transition advances on REAL
    // time (see `fade.zig` for why it must not be the fixed step), so it is
    // updated in the render section with the frame's real dt.
    var fader = fader_mod.Fader{};

    // ── M9: the CPU particle system. A pool reserved at boot like the sprite
    // instance buffer, with the same discipline: `reserve` sizes it, `lock`
    // freezes it, and a frame that asks for more than was reserved DROPS and
    // reports instead of allocating (spec §3.1). The pool is not part of the
    // scene: it is a cache the system owns, and `.zson` never sees it.
    var particles = particles_mod.System.init(boot_alloc);
    particles.reserve(.{
        .max_particles = 65_536,
        .max_emitters = 256,
        .max_per_emitter = 4096,
    }) catch |err| {
        log.err("particle pool reserve failed: {s} — emitters will emit nothing", .{@errorName(err)});
    };
    defer particles.deinit();
    particles.setFixedDt(fixed_dt);
    particles.lock();

    // M15: the tilemap renderer ✓. The STORE is created above ✓ (before the
    // scene load ✓, which fills it ✓).
    var tilemap_renderer = engine.render.tilemap.TileMapRenderer.init(boot_alloc);
    defer tilemap_renderer.deinit();
    tilemap_renderer.reserve(64, 16_384) catch |err| {
        log.warn("tilemap renderer reserve failed: {s}", .{@errorName(err)});
    };
    tilemap_renderer.lock();

    // M15: the tilemap's colliders — the tiles a level stands on ✓.
    var tilemap_physics = physics.tilemap.Tilemap.init(boot_alloc);
    defer tilemap_physics.deinit();

    // M9: the GPU particle backend. The emitters that ask for it keep their
    // particles on the GPU: the CPU packs the recipes and never touches a
    // particle again. The renderer is handed over once, at boot, because the
    // system asks the backend to run the simulation and to draw the result.
    var gpu_particles = engine.render.particles_gpu.System.init(boot_alloc);
    defer gpu_particles.deinit();
    gpu_particles.reserve() catch |err| {
        log.warn("gpu particle reserve failed: {s}", .{@errorName(err)});
    };
    // The renderer is handed over once, here: the system asks the backend to
    // run the simulation and to draw the result, and the backend is the only
    // one that can.
    gpu_particles.renderer = renderer;

    var anim_system = ecs.animation.System.init(boot_alloc);
    defer anim_system.deinit();
    // M13: `anim.length` needs the clip registry, and nothing else hands the
    // script context a pointer to it — without this line the binding silently
    // returned nothing for every actor.
    behaviors.ctx.animations = &anim_system;
    // F9: animation trees drive players (tree.* bindings + evaluation).
    var anim_trees = ecs.animation_tree.Registry.init(boot_alloc);
    defer anim_trees.deinit();
    anim_system.trees = &anim_trees;
    behaviors.ctx.anim_trees = &anim_trees;

    // ── M13: clips are ASSETS ───────────────────────────────────────────────
    // Two halves of the same promise, both wired at boot:
    //
    // 1. **Preload.** Every `.anim` in the project's animation directory is
    //    decoded before the first scene runs, so a clip is resident and a script
    //    only names it (`anim.play(self, anim.load(path))` is then a lookup, not
    //    a decode). Each clip's id is the GUID-derived handle of its path
    //    (`clipIdForPath`), so the handle a scene or a script computes from the
    //    path is the one the loader produced.
    //
    // 2. **Method track → Lua.** A clip's `call_lua <t> <script_id> <fn>`
    //    keyframe reaches the named behavior through this hook. Crossed as a
    //    function pointer because `ecs` cannot import `script` (the module graph
    //    runs script -> ecs), exactly like the signal bridge.
    //
    // A missing directory is not an error: a project with no animations yet
    // simply has nothing to preload, and the engine still runs.
    anim_system.method_hook = behaviors.animationMethodHook();
    if (anim_system.preloadDir(animation_asset_dir)) |report| {
        if (report.loaded > 0 or report.failed > 0) {
            log.info("preloaded {d} clip(s) from {s} ({d} failed)", .{
                report.loaded, animation_asset_dir, report.failed,
            });
        }
    } else |err| {
        log.info("no animation asset preload ({s} at '{s}')", .{ @errorName(err), animation_asset_dir });
    }

    // ── M9: the scene-transition fader hooks ────────────────────────────────
    var scene_hooks = script.context.SceneHooks{
        .ctx = &fader,
        .fade_out = struct {
            fn fade_out_fn(ctx: ?*anyopaque, duration: f32, r: f32, g: f32, b: f32) void {
                const fd: *fader_mod.Fader = @ptrCast(@alignCast(ctx.?));
                fd.fadeOut(duration, .{ r, g, b });
            }
        }.fade_out_fn,
        .fade_in = struct {
            fn fade_in_fn(ctx: ?*anyopaque, duration: f32) void {
                const fd: *fader_mod.Fader = @ptrCast(@alignCast(ctx.?));
                fd.fadeIn(duration);
            }
        }.fade_in_fn,
        .fade_covered = struct {
            fn fade_covered_fn(ctx: ?*anyopaque, r: f32, g: f32, b: f32) void {
                const fd: *fader_mod.Fader = @ptrCast(@alignCast(ctx.?));
                fd.snapCovered(.{ r, g, b });
            }
        }.fade_covered_fn,
        .fade_clear = struct {
            fn fade_clear_fn(ctx: ?*anyopaque) void {
                const fd: *fader_mod.Fader = @ptrCast(@alignCast(ctx.?));
                fd.snapClear();
            }
        }.fade_clear_fn,
        .amount = struct {
            fn amount_fn(ctx: ?*anyopaque) f32 {
                const fd: *fader_mod.Fader = @ptrCast(@alignCast(ctx.?));
                return fd.amount;
            }
        }.amount_fn,
        .fading = struct {
            fn fading_fn(ctx: ?*anyopaque) bool {
                const fd: *fader_mod.Fader = @ptrCast(@alignCast(ctx.?));
                return !fd.isIdle();
            }
        }.fading_fn,
    };
    behaviors.ctx.scene = &scene_hooks;

    // ── M14: CanvasModulate (the full-screen tint). Owned by the runtime beside
    // the fader, for the same reason: engine state that outlives a script, fed
    // into `SceneEnvironment` every frame and reached from Lua through the hook
    // struct below. It does not advance on its own — a script sets a colour and
    // a mode, and the post pass applies them.
    var tint_state = tint_mod.Tint{};
    var tint_hooks = script.context.TintHooks{
        .ctx = &tint_state,
        .set = struct {
            fn set_fn(ctx: ?*anyopaque, r: f32, g: f32, b: f32, a: f32) void {
                const t: *tint_mod.Tint = @ptrCast(@alignCast(ctx.?));
                t.set(r, g, b, a);
            }
        }.set_fn,
        .set_mode = struct {
            fn set_mode_fn(ctx: ?*anyopaque, mode: u8) void {
                const t: *tint_mod.Tint = @ptrCast(@alignCast(ctx.?));
                // The wire code is the wire code: anything the runtime does not
                // recognise falls back to `off` rather than being trusted into
                // an invalid enum.
                t.setMode(switch (mode) {
                    1 => .multiply,
                    2 => .add,
                    3 => .alpha,
                    else => .off,
                });
            }
        }.set_mode_fn,
        .clear = struct {
            fn clear_fn(ctx: ?*anyopaque) void {
                const t: *tint_mod.Tint = @ptrCast(@alignCast(ctx.?));
                t.clear();
            }
        }.clear_fn,
        .amount = struct {
            fn amount_fn(ctx: ?*anyopaque) f32 {
                const t: *tint_mod.Tint = @ptrCast(@alignCast(ctx.?));
                return t.amount();
            }
        }.amount_fn,
    };
    behaviors.ctx.tint = &tint_hooks;

    // ── M9: the particle pool hooks ──────────────────────────────────────────
    var particles_hooks = script.context.ParticleHooks{
        .ctx = &particles,
        .burst = struct {
            fn burst_fn(ctx: ?*anyopaque, entity_bits: u64, count: u32) u32 {
                const ps: *particles_mod.System = @ptrCast(@alignCast(ctx.?));
                const e = ecs.Entity{ .index = @intCast(entity_bits), .generation = @intCast(entity_bits >> 32) };
                return ps.burst(e, count);
            }
        }.burst_fn,
        .stats = struct {
            fn stats_fn(ctx: ?*anyopaque, out: *[16]f64) u32 {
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
        }.stats_fn,
    };
    behaviors.ctx.particles = &particles_hooks;

    // ── M8: audio asset hot-reload (inotify on the sound directory) ─────────
    // `project.config` has its own watcher above; this one is per-ASSET, which
    // is the other half of the M8 hot-reload promise: saving `boom.wav` in the
    // project's sound directory re-decodes it INTO ITS BANK SLOT, so a voice
    // already playing that slot picks up the new bytes without a restart.
    //
    // One directory watch rather than one per file: a level's library is dozens
    // of clips, and a watch per clip is N descriptors plus a list to rebuild
    // every time an artist adds a file.
    //
    // A missing directory is not an error: a project with no sounds yet (or a
    // game that plays its audio from a `.pak`) simply has nothing to watch.
    var audio_watcher: ?platform.DirectoryWatcher = null;
    if (audio_system != null and !args.headless) {
        if (platform.watchDirectory(boot_alloc, audio_asset_dir)) |w| {
            audio_watcher = w;
            log.info("watching {s} for sound changes", .{audio_asset_dir});
        } else |err| {
            log.info("no audio asset watch ({s} at '{s}')", .{ @errorName(err), audio_asset_dir });
        }
    }
    defer if (audio_watcher) |*w| w.deinit(boot_alloc);

    // ── M6: image asset hot-reload (the render half of the promise) ─────────
    //
    // `assets.HotReload` notices an on-disk edit and decodes it; it cannot put
    // the pixels anywhere, because `assets` may not import `render`. The adapter
    // that crosses that boundary lives in `render.asset_reload`, and this is the
    // piece of the runtime that owns one of them.
    //
    // Everything here is OUTSIDE the frame loop by construction: the sink is
    // built once, and `reloadChangedImages` below runs next to the audio poll,
    // before `tracker.beginFrame`. An image reload decodes a file and writes a
    // texture — I/O plus a GPU upload — and neither belongs inside a measured
    // frame (spec §3.4).
    var asset_registry = assets.AssetRegistry.init(boot_alloc);
    defer asset_registry.deinit();

    // The manager `sprite.set_image` loads through. 4096 slots and a 256 MB
    // decoded budget are the M6 numbers, and the same ones the asset suite
    // exercises, so a scene that fits the tests fits here.
    var asset_manager: ?assets.AssetManager = if (asset_vfs) |*v|
        assets.AssetManager.init(boot_alloc, 4096, 256 << 20, v) catch |err| blk: {
            log.warn("asset manager init failed ({s}); sprite.set_image is disabled", .{@errorName(err)});
            break :blk null;
        }
    else
        null;
    defer if (asset_manager) |*am| am.deinit();
    if (asset_manager) |*am| behaviors.ctx.assets = am;

    // M15: the tile maps' DATA ✓ — the tiles themselves ✓.
    //
    // They are not in the scene ✗: a grid does not fit in a component ✗. The
    // scene says WHICH map a layer is ✓ (a path ✓) and the map's data is an
    // asset ✓ (a `.tilemap` file ✓ — a line-oriented text file ✓, so a level
    // is a thing a person can read ✓, diff ✓ and fix ✓).
    //
    // It happens HERE ✗ — after the asset manager exists ✗ — and not inside
    // the scene load ✗, because the scene loads BEFORE the manager ✗ (the
    // manager's budget is a boot-time decision ✗).
    if (asset_manager) |*am| loadTileMaps(&world, &tile_store, am);
    // The renderer is a by-value handle (a vtable plus a pointer), so the context
    // holds its address — and `renderer` outlives every frame, including the
    // `defer renderer.deinit()` above, which runs after this whole block.
    behaviors.ctx.renderer = &renderer;

    // The reload manager and its sink. The sink reads `ctx.atlas_manager` at call
    // time (see `ImageSink.forRenderer`): the handle was installed EARLIER, when
    // the driver was created, so a reload always reaches the same hooked atlas
    // the binding packs into. Reading the slot at call time still matters — the
    // handle can be null on the null backend, and a sink built with a snapshot
    // of it would be wrong for every frame after a backend without atlases.
    const image_io = std.Io.Threaded.global_single_threaded.io();
    // The reload reads through the same VFS as the manager: no path reader
    // outside it. Without a VFS (only on OOM) there is nothing to reload
    // through, so the feature is off rather than falling back to direct I/O.
    var asset_hot: ?assets.HotReload = if (asset_vfs) |*v|
        assets.HotReload.init(boot_alloc, image_io, v, &asset_registry)
    else
        null;
    defer if (asset_hot) |*hr| hr.deinit();
    // `sprite.set_image` registers each packed path here, which is the only way
    // the watcher below learns what to re-check.
    behaviors.ctx.hot_reload = if (asset_hot) |*hr| hr else null;

    var image_sink = render.asset_reload.ImageSink.forRenderer(renderer, &behaviors.ctx.atlas_manager);
    var image_reloader = render.asset_reload.Reloader{ .sink = image_sink.sink() };
    if (asset_hot) |*hr| image_reloader.attach(hr);

    // A missing directory is not an error, exactly as for audio: a project with
    // no sprites yet, or one that ships its images inside a `.pak`, has nothing
    // on disk to watch.
    var image_watcher: ?platform.DirectoryWatcher = null;
    if (!args.headless) {
        if (platform.watchDirectory(boot_alloc, image_asset_dir)) |w| {
            image_watcher = w;
            log.info("watching {s} for image changes", .{image_asset_dir});
        } else |err| {
            log.info("no image asset watch ({s} at '{s}')", .{ @errorName(err), image_asset_dir });
        }
    }
    defer if (image_watcher) |*w| w.deinit(boot_alloc);

    // ── M8: sound events → Signals (ROADMAP M8, spec §6) ─────────────────────
    // The device thread learns that a voice started or ended; only the MAIN
    // thread may touch the ECS or the signal bus, so the event ring is where the
    // two meet and this is the drain. Both names are interned at boot: `emit`
    // panics on a name it has never seen (it would allocate), by design.
    if (audio_system != null) {
        for ([_][]const u8{ "sound_started", "sound_finished" }) |name| {
            world.signals.preintern(name) catch |err| {
                log.warn("could not reserve the '{s}' signal: {s}", .{ name, @errorName(err) });
            };
        }
    }

    // M9: the fade's completion signal, interned for the same reason as the
    // audio ones — `emit` panics on a name it has never seen, because
    // interning allocates and the frame loop forbids it.
    world.signals.preintern("scene_faded") catch |err| {
        log.warn("could not reserve the 'scene_faded' signal: {s}", .{@errorName(err)});
    };

    const AudioSignals = struct {
        world: *ecs.World,
        behaviors: *script.Behaviors,

        fn fire(ctx: ?*anyopaque, kind: engine.audio.EventKind, value: engine.audio.SoundSignal) void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            const name = engine.audio.soundSignalName(kind);
            // The typed bus first: an ECS listener sees the event whether or not
            // any script is interested.
            self.world.signals.emit(engine.audio.SoundSignal, name, value);
            // Then Lua, as a table. `path` is deliberately not a field — a
            // signal payload crosses the bus as POD bytes, so a listener that
            // wants the name asks the bank, which is what owns it.
            const fields = [_]script.Behaviors.PayloadField{
                .{ .name = "slot", .value = .{ .integer = value.bank_slot } },
                .{ .name = "voice", .value = .{ .integer = value.voice_index } },
                .{ .name = "generation", .value = .{ .integer = value.voice_generation } },
                .{ .name = "tick", .value = .{ .integer = @intCast(value.tick) } },
            };
            self.behaviors.dispatchSignalPayload(name, &fields);
        }
    };
    var audio_signals = AudioSignals{ .world = &world, .behaviors = &behaviors };

    // A budget rather than a count taken from the world: `collect` appends
    // without capacity checks, and a scene that grows past this CLIPS rather
    // than allocating in the middle of a frame. Reported, not silent.
    const lighting_budget = .{ .lights = 256, .occluders = 512 };
    var lighting_drawn: usize = 0;
    var lighting_env: render.SceneEnvironment = .{};
    var frame_index: i128 = 0;
    defer r2d.deinit();
    try r2d.reserve(config_apply.max_sprites);
    r2d.options.sort = config_apply.sort;
    r2d.lock();

    var loop = core.loop.FixedLoop.init(fixed_dt);
    // `[physics].max_physics_steps_per_frame` is the frame loop's cap, not the
    // physics System's: `System.step` is called inside each iteration of this
    // loop, so capping the driver as well would count the budget twice. The
    // boot apply stored the number for us because the loop does not exist yet
    // at config-apply time.
    loop.max_catchup = config_apply.max_catchup;
    var limiter = core.loop.FrameLimiter.init(config_apply.max_fps, config_apply.vsync);
    var last_ns = core.time.monotonicNs();
    var frame_count: u64 = 0;
    // Entities spawn and despawn at runtime too (Lua `actor.create`, signals,
    // prefabs). The solver only sees `active` bodies, so a new RigidBody2D
    // needs a syncLoad before the next step. Compared BEFORE the frame guard
    // because syncLoad can grow the body arrays.
    var physics_entity_count: usize = 0;
    var draw_calls_max: u32 = 0;

    // ── M4.5: the Timer → Lua signal bridge.
    // `Behaviors.dispatchSignal` broadcasts to every `on_signal`, and the timer
    // system needs to reach it through an erased callback because the ECS must
    // not import the script layer. One shim function carries the pointer; there
    // is exactly one Behaviors in this process.
    const timer_bridge = ecs.timer.SignalBridge{
        .ctx = &behaviors,
        .dispatch = struct {
            fn fire(ctx: ?*anyopaque, name: []const u8) void {
                const b: *script.Behaviors = @ptrCast(@alignCast(ctx.?));
                b.dispatchSignal(name);
            }
        }.fire,
    };

    // ── M4.5: the camera's view, kept between frames.
    // `null` means the scene has no enabled Camera2D, and that is not an error:
    // the culler then draws everything, exactly as it did before M4.5.
    var camera_view: ?ecs.camera.View = null;
    // Optional 3D-ready driver. Allocated at boot, stepped inside the frame,
    // and deallocated with the runtime — no frame-loop allocation.

    while (true) {
        // ── Frame limiter (Godot-style). Runs BEFORE the frame so the pacing
        // wait is not counted as engine work.
        const pacing = limiter.wait(core.time.monotonicNs());
        limiter.sleep(pacing.wait_ns);

        // ── Resize handling, OUTSIDE the forbidden zone. Building the
        // offscreen target creates GPU objects and allocates, and spec §3.6
        // forbids both inside a frame: the loop may only USE a target.
        // The physics debug overlay. It is collected HERE (after the physics
        // stepped) and pushed BEFORE the sprites are submitted, so it lands on
        // top of the world.
        if (physics_debug.enabled) {
            physics_debug.collect(&world, physics_sys.getWorld());
            for (physics_debug.quadSlice()) |q| {
                _ = r2d.pushInstance(.{
                    .pos = q.pos,
                    .half = q.half,
                    .uv = .{ 0, 0, std.math.maxInt(u16), std.math.maxInt(u16) },
                    .color = q.color,
                    .slot = 0, // the white fallback texture
                    .shape = 0,
                    .layer = 63, // the top of the light-mask layer space
                });
            }
        }

        if (has_window) {
            const fb = window.framebufferSize();
            if (window.resized or target.width != fb.w or target.height != fb.h) {
                window.resized = false;
                renderer.resize(fb.w, fb.h);
                target = renderer.createOffscreenTarget(fb.w, fb.h);
            }
        }

        // ── Project config hot-reload: poll file watcher
        if (config_watcher) |*w| {
            if (w.poll()) |changed| {
                if (changed) {
                    log.info("project.config changed, reloading...", .{});
                    project_config.reload(boot_alloc, project.config.default_path) catch |err| {
                        log.err("project.config reload failed: {s}", .{@errorName(err)});
                        return;
                    };
                    // Re-apply config after reload
                    project.runtime.apply(&project_config, .{
                        .ctx = &apply_ctx,
                        .application = applyApplication,
                        .display = applyDisplay,
                        .rendering = applyRendering,
                        .physics = applyPhysics,
                        .layers = applyLayers,
                        // A live edit to shadow_resolution must re-apply too —
                        // the boot-time call alone would leave the dial inert
                        // for the rest of the session.
                        .lighting = applyLighting,
                        .audio = applyAudio,
                        .input_map = applyInputMap,
                    }) catch |err| {
                        log.warn("project.config re-apply failed: {s}", .{@errorName(err)});
                    };
                    finishConfigApply(boot_alloc, &args, &config_apply, dawn_handle, &project_config, &runtime_bindings);
                    // The limiter and the renderer are live objects: a reload
                    // that only changed the stored numbers would leave the
                    // running frame paced by the previous section.
                    limiter.max_fps = config_apply.max_fps;
                    limiter.use_vsync = config_apply.vsync;
                    r2d.options.sort = config_apply.sort;
                    // M8: the audio section is boot-time only (the device, the
                    // pool and the budget cannot be resized in place), so a
                    // change to it REBUILDS the mixer — and a change to any
                    // OTHER section does not, which is what `sync` decides. An
                    // edit to `display.width` restarting the mixer would drop
                    // every voice and glitch the device for no reason.
                    audio_system = apply_ctx.audio.sync(boot_alloc) catch |err| blk: {
                        log.warn("audio reload failed: {s} — running silent", .{@errorName(err)});
                        break :blk null;
                    };
                    behaviors.ctx.audio = audio_system;
                }
            } else |err| {
                log.warn("file watcher error: {s}", .{@errorName(err)});
            }
        }

        // ── M8: audio asset hot-reload: poll the sound directory.
        // NEXT TO the config watch and OUTSIDE the frame guard, because reloading
        // decodes (blocking I/O plus an allocation) and §3.4 forbids both inside
        // a frame. Ordering it before `tracker.beginFrame` below is what keeps
        // the reload honest: the engine never pays for an artist's save inside
        // the loop it is measuring.
        if (audio_watcher) |*w| {
            if (audio_system) |sys| reloadChangedAudio(sys, w);
        }

        // ── M6: image asset hot-reload: poll the sprite directory.
        // The same placement and the same reason as the audio poll above: the
        // reload decodes a file and writes a texture, and blocking I/O plus a GPU
        // upload both belong outside the frame the profiler is measuring.
        if (image_watcher) |*w| {
            if (asset_hot) |*hr| reloadChangedImages(hr, w);
        }

        // ── Lua script hot-reload: poll the script directories.
        // Same placement, same reason: recompiling a chunk does I/O and Lua
        // allocations, so it happens next to the other polls and before the
        // guard is armed — an artist's save never costs a measured frame.
        if (script_watcher_count != 0) {
            reloadChangedScripts(&behaviors, script_watchers[0..script_watcher_count], boot_alloc);
        }

        // ── M7: the lighting mask is sized HERE, before the allocation guard is
        // armed, and not in the render section below where it used to live.
        //
        // `Lighting.resize` and `reserve` allocate — the GI pixel buffer, the
        // mask, the SDF, the EDT scratch, the gather arrays. `tracker.beginFrame`
        // (three lines down) panics on any allocation outside the frame arena,
        // which is the spec §3.1 invariant being *verified* rather than hoped
        // for. Putting the call inside the frame meant the very first frame
        // panicked on an 8 MiB `gi_pixels`, and no camera zoom or window drag
        // would have been able to resize again either: the call could only ever
        // run in the zone where it is forbidden.
        //
        // The mask follows the camera, and `camera_view` is updated further down
        // inside the frame — so this sizes to LAST frame's view. That one frame
        // of latency on a resize is deliberate and costs nothing: the mask is
        // already a power of two wider than the view, and `resize` is a no-op
        // until the view actually changes shape. When it does, the buffer is
        // ready one frame before the first frame that needs the new size.
        const fb_w: u32 = if (has_window) window.framebufferSize().w else view_w;
        const fb_h: u32 = if (has_window) window.framebufferSize().h else view_h;
        lighting.resize(lighting_driver.Driver.viewFor(camera_view, fb_w, fb_h)) catch |err| log.warn("lighting mask resize failed: {s}", .{@errorName(err)});
        if (lighting.needs_resize) {
            // A precondition, not a hint: `collect` appends without capacity
            // checks because allocating mid-frame is forbidden (spec §3.1).
            lighting.lighting.reserve(lighting_budget.lights, lighting_budget.occluders) catch {};
        }

        {
            const count = world.entityCount();
            if (count != physics_entity_count) {
                physics_entity_count = count;
                physics_sys.syncLoad(&world);
            }
        }
        prof.beginFrame(frame_count >= args.warmup);
        if (args.capture.len != 0 and frame_count == 1) prewarmGameUi(ui_context, renderer);
        if (args.dbg_probe and frame_count == 3) {
            if (script.debug.latest()) |hit| {
                core.log.info("debugger: HIT line {d} source {s} frames {d} watches {d} paused={}", .{
                    hit.line, hit.source[0..hit.source_len], hit.frame_count, hit.watch_count,
                    script.debug.paused,
                });
                core.log.info("debugger: WATCH {s} = {s}", .{
                    script.debug.watch_expr[0..script.debug.watch_expr_len],
                    script.debug.watch_result[0..script.debug.watch_result_len],
                });
                var idx: usize = 0;
                while (idx < hit.frame_count) : (idx += 1) {
                    const fr = hit.frames[idx];
                    core.log.info("debugger: frame {d} {s} @ {s}:{d}", .{
                        idx, fr.name[0..fr.name_len], fr.source[0..fr.source_len], fr.line,
                    });
                }
                i = 0;
                while (idx < hit.watch_count) : (idx += 1) {
                    const w = hit.watches[idx];
                    if (w.name_len == 0) continue;
                    core.log.info("debugger: watch {s} = {s}", .{
                        w.name[0..w.name_len], w.value[0..w.value_len],
                    });
                }
            } else {
                core.log.warn("debugger: no source-line breakpoint hit", .{});
            }
            script.debug.resumeRun();
        }
        var z = prof.zone("frame_total");
        tracker.beginFrame(); // from here on: no allocations outside the arena
        frame_arena.beginFrame();
        world.lockAllocs(); // ECS growth/query-cache rebuilds defer to unlockAllocs

        // Input
        var z_input = prof.zone("input");
        if (has_window) {
            window.poll();
            if (window.shouldClose()) break;
        }
        // Clear last frame's EDGES, then drive every named action from its
        // resolved GLFW codes. Both calls happen BEFORE any fixed update or
        // Lua `update`, so a script that reads `input.pressed` this frame sees
        // the key the player just pressed, not the one from last frame.
        input_state.beginFrame();
        if (has_window) {
            input_state.driveAll(
                runtime_bindings.bindings,
                keyIsDown,
                keyWasPressed,
                joyIsDown,
                joyWasPressed,
                @ptrCast(&window.input),
            );
        }
        var rml_pointer_over: bool = false;
        if (has_window and ui_context != null) {
            if (args.ui_click and frame_count == 2) {
                var click_input: platform.Input = .{};
                click_input.mouse.x = 86;
                click_input.mouse.y = 149;
                click_input.mouse.pressed[0] = true;
                click_input.mouse.buttons[0] = true;
                _ = pumpUiInput(ui_context, &click_input);
                click_input.mouse.pressed[0] = false;
                click_input.mouse.buttons[0] = false;
                _ = pumpUiInput(ui_context, &click_input);
                core.log.info("ui click probe: synthesized press/release on HUD button", .{});
            }
            rml_pointer_over = pumpUiInput(ui_context, &window.input);
        }
        z_input.end();

        // ── M8: the mixer's frame boundary. One call, BEFORE the gameplay that
        // may play something: it advances the bank's clock (so a sound's tick is
        // the frame it started in) and folds the listener in from the camera.
        // It allocates nothing — the audio path is command-ring pushes only, and
        // the frame's allocation guard is armed from `tracker.beginFrame` above.
        //
        // Its own zone is what makes the main-thread audio cost visible in the
        // report: `play` pushes a command and returns, and a scene that fires
        // fifty sounds in one frame pays fifty pushes. That number was
        // invisible before M8 closed, and a regression in it is exactly the
        // kind of thing PROFILING.md promises CI will catch.
        var z_audio_main = prof.zone("audio");
        if (audio_system) |sys| {
            sys.beginFrame(@intCast(frame_index));
            // Rotation 0: the runtime ears face +x. A game that wants the ears
            // to turn with an actor calls `audio.set_listener(x, y, rot)`.
            if (camera_view) |v| sys.setListener(v.cx, v.cy, 0);

            // The device thread's own numbers, published once a frame. These
            // are the M8 criteria as counters: the peak proves the emitters
            // overlapped, the xrun count is the one failure mode audio has that
            // is not a crash, and the mix cost is whether the callback fits in
            // its period.
            const a = sys.stats();
            const bs = sys.bankStats();
            const c = &prof.counters;
            c.audio_voices_peak = @max(c.audio_voices_peak, a.voices_peak);
            c.audio_xruns = a.xruns;
            c.audio_commands_dropped = a.commands_dropped;
            c.audio_latency_us = @intFromFloat(@as(f64, @floatFromInt(a.period_frames)) /
                @as(f64, @floatFromInt(@max(a.sample_rate, 1))) * 1_000_000.0);
            c.audio_mix_ns = sys.mixNsPerBuffer();
            c.audio_bank_bytes = bs.bytes_used;
            c.audio_bank_budget = bs.budget_bytes;
        }
        z_audio_main.end();

        // Fixed-timestep simulation
        const now_ns = core.time.monotonicNs();
        const frame_ns = now_ns - last_ns;
        last_ns = now_ns;
        const real_dt: f32 = @as(f32, @floatFromInt(frame_ns)) / std.time.ns_per_s;
        var z_sim = prof.zone("fixed_update");
        // The clock owns the hitch clamp AND the global time scale, and hands
        // back the SCALED delta. The accumulator and the scripts both advance
        // by that same number: a slow-motion game runs the same simulation,
        // less often, and a script can never move at a different speed than
        // the world it is in.
        const dt = game_time.beginFrame(real_dt);
        const steps = loop.addTime(dt);
        var s: u32 = 0;
        while (s < steps) : (s += 1) {
            // ── The interpolation snapshot, FIRST.
            //
            // `prev_*` is what the renderer blends from, and it must be the
            // position the renderer last SAW — so it is captured before
            // anything writes a transform this tick. Without this the
            // renderer interpolates from the spawn position, and every moving
            // actor (and every tween) drags a line back to where it was born.
            world.captureTransforms();
            // ── M4.5: the Timer system, BEFORE the behaviors run.
            // That order is the contract a scripted timer depends on: a
            // behavior's `fixed_update` observes exactly the signals its own
            // timers fired THIS tick, not the ones from the previous one. The
            // bridge forwards the fired names to Lua `on_signal`, which the
            // typed bus cannot reach by itself.
            ecs.timer.tick(&world, fixed_dt, timer_bridge);
            anim_system.update(&world, fixed_dt, timer_bridge);
            // ── The tweens, BEFORE the behaviors run.
            //
            // Same contract as the timers, and the same reason: a script that
            // reads a tweened property in `fixed_update` sees the value the
            // tween just wrote, and a script that writes the property itself
            // has the last word in this tick.
            behaviors.tickTweens(fixed_dt);
            // M3: behaviors run at the fixed 60 Hz tick. `startAll` already ran,
            // so this is the gameplay itself: Lua -> actor.* bindings -> ECS.
            // A parallel host (opt-in) owns the actors that opted into real
            // worker threads: it snapshots, runs workers, and applies command
            // buffers on this thread in index order — deterministic, before
            // physics.
            if (!script.debug.paused) {
                if (parallel_host) |ph| {
                    const rep = ph.step(fixed_dt);
                    prof.counters.lua_parallel_workers = @intCast(@min(rep.workers, std.math.maxInt(u32)));
                    prof.counters.lua_parallel_jobs +%= @intCast(@min(rep.jobs, std.math.maxInt(u32)));
                    prof.counters.lua_parallel_applied +%= rep.applied;
                    prof.counters.lua_parallel_rejected +%= rep.rejected;
                    prof.counters.lua_parallel_errors +%= rep.errors;
                    prof.counters.lua_parallel_ns +%= rep.ns;
                }
                behaviors.fixedUpdate(fixed_dt);
            }
            // An edge belongs to ONE fixed step. A hitch can run several steps
            // in this frame; without clearing, a single key press fires every
            // step and a jump becomes a trampoline. Held state is untouched.
            input_state.clearPressed();
            // M9: particle simulation, AFTER gameplay so a behavior that moves
            // or bursts an emitter this tick is honoured by the same tick's
            // integration rather than the next one. Same fixed dt, same order
            // every frame, which is what makes a particle scene deterministic.
            particles.fixedUpdate(&world, fixed_dt);
            // The GPU emitters, in the same tick and with the same dt: a
            // particle born on the GPU is born on the GPU's clock.
            gpu_particles.fixedUpdate(&world, fixed_dt);
            // The solver runs AFTER the gameplay (so the scripts' writes are
            // pushed to it) and BEFORE the root motion (which must be last).
            // It also publishes the contacts the collision bridge hands to Lua.
            // The tilemap's colliders are brought in line with the tiles
            // BEFORE the solver runs ✓: a tile painted this tick has to be
            // solid this tick ✓, not the next one ✓.
            tilemap_physics.sync(&world, &tile_store, physics_sys.getWorld());
            _ = physics_sys.step(&world, fixed_dt);
            // M13: root motion runs LAST — after the physics step and gameplay —
            // so a solver (or a behavior) that wrote `Transform` this tick does
            // not overwrite the clip's baked displacement.
            anim_system.applyRootMotion(&world, fixed_dt);
        }
        // Parent chains are derived from Transform. Without this, every
        // Actor.worldPosition() in a parented scene reads uninitialised scratch
        // and the renderer ignores the chain entirely.
        if (steps > 0 and world.hierarchy.enabled) world.hierarchy.resolve(&world);
        // ── M4.5: the Camera2D system, once per fixed window (not per step).
        // The camera is what the player LOOKS at, so it belongs to the rendered
        // frame, and stepping it once per sub-step would advance follow and
        // decay trauma at 2x on a 120 Hz display for the same motion.
        camera_view = ecs.camera.update(
            &world,
            fixed_dt * @as(f32, @floatFromInt(steps)),
            @floatFromInt(view_w),
            @floatFromInt(view_h),
        );
        // The physics FOCUS: the camera's centre. The activity tiers decide
        // how much physics a body gets from its distance to the focus, so a
        // focus that never moves tiers the whole world by its distance to the
        // ORIGIN — and a level that does not sit on the origin simulates
        // nothing.
        physics_sys.setFocus(if (camera_view) |v|
            .{ .x = v.cx, .y = v.cy }
        else
            .{ .x = 0, .y = 0 });
        // Physics view culling is OPT-IN and OFF by default (`[physics]
        // view_culling`). When it is on, the camera rectangle is the view and
        // the margin comes from the activity config. With no camera it stays
        // off rather than culling against a zero-sized rect, which would
        // silently delete the world.
        if (project_config.physics.view_culling) {
            if (camera_view) |v| {
                physics_sys.setView(
                    .{ .x = v.cx, .y = v.cy },
                    .{ .x = v.viewport_w / v.zoom * 0.5, .y = v.viewport_h / v.zoom * 0.5 },
                    true,
                );
            } else physics_sys.setView(.{}, .{}, false);
        }
        z_sim.end();

        // ── Streaming: the camera decides what is resident and what is dormant.
        // Frame level, after the camera moved and before the render collection.
        // A despawn here is seen by the solver sweep just below, so a streamed
        // entity never leaves its body behind. `dt` is the simulation time this
        // frame actually ran, not wall-clock: a dormant tick must not run
        // faster on a 144 Hz display than on 60.
        {
            var stream_camera: ?core.math.Vec2 = null;
            if (camera_view) |v| stream_camera = .{ .x = v.cx, .y = v.cy };
            stream_mgr.update(&world, stream_camera, @as(f32, @floatFromInt(steps)) * fixed_dt, .{});
        }

        // The bodies of the actors that are gone. A body that outlives its
        // actor keeps simulating — the solver does not know the ECS despawned
        // it — so it falls forever and costs solver time for an actor nobody
        // can see.
        physics_sys.sweepDead(&world);

        // M3: the scripted per-frame update (decoupled from the fixed step, like
        // the renderer) plus the incremental GC step. spec §3.2 budgets that GC
        // step at ≤ 0.4 ms/frame; `vm.gcStep()` measures nothing, so the frame
        // cost lands in `script_update` where the budget gate can see it.
        // The fixed steps consumed the edge; put it back for the frame update
        // so `input.pressed` means the same thing in both script callbacks.
        if (has_window) {
            input_state.restoreEdges(runtime_bindings.bindings, keyWasPressed, joyWasPressed, @ptrCast(&window.input));
        }
        var z_script = prof.zone("script_update");
        if (!script.debug.paused) behaviors.update(dt);
        behaviors.sweepDestroyed();
        behaviors.vm.gcStep();

        // ── The frame's signal drain (spec §6).
        // Audio events first: they were produced on the device thread during the
        // last buffer and have been waiting for the main thread since. Then the
        // typed bus fires everything queued THIS frame, in emission order, so a
        // `sound_finished` a script emitted into Lua is also visible to any ECS
        // listener, in the same frame, without a second drain point.
        if (audio_system) |sys| sys.drainEvents(.{ .ctx = &audio_signals, .fire = AudioSignals.fire });
        world.signals.drain();
        z_script.end();

        // ── M2: ECS → GPU instances via render2d.
        var z_batch = prof.zone("batch");
        // M9: the particles go into the SAME instance list as the sprites, so
        // they batch with them: one atlas, one draw call, and the ≤ 32 draw-call
        // budget (spec §4) counts them the same way it counts every other quad.
        // M15: the tilemap. The tiles are collected from the store and pushed
        // into the SAME batcher as the sprites ✓ — the sprite pass clears the
        // target ✓, so a second draw call would erase the scene ✓.
        // Reset the sprite/particle/tile instance list BEFORE any collector
        // pushes into it. The batcher's count and layer flags are per-frame
        // state; without this the game redraws stale geometry from frame 1.
        r2d.beginFrame();
        tilemap_renderer.beginFrame();
        tilemap_renderer.collect(
            &world,
            &tile_store,
            if (camera_view) |v| render2d.ViewRect.around(
                v.cx,
                v.cy,
                v.viewport_w / v.zoom * 0.5,
                v.viewport_h / v.zoom * 0.5,
                64,
            ) else null,
            null,
        );
        for (tilemap_renderer.instanceSlice()) |inst| {
            _ = r2d.pushInstance(inst);
        }

        particles.beginFrame();
        particles.collect(
            &r2d,
            &world,
            loop.alpha(),
            if (camera_view) |v| render2d.ViewRect.around(
                v.cx,
                v.cy,
                v.viewport_w / v.zoom * 0.5,
                v.viewport_h / v.zoom * 0.5,
                64,
            ) else null,
        );
        // The camera's view, translated from `camera.View` into the renderer's
        // `ViewRect`. The margin is the sprite-extent insurance the culler asks
        // for: a sprite walking right must not pop out one frame before it is
        // actually on screen. Without a camera the view is null and the culler
        // draws everything — the pre-M4.5 behaviour, unchanged.
        r2d.collectFiltered(
            &world,
            loop.alpha(),
            if (camera_view) |v| render2d.ViewRect.around(
                v.cx,
                v.cy,
                v.viewport_w / v.zoom * 0.5,
                v.viewport_h / v.zoom * 0.5,
                64,
            ) else null,
            null,
        );

        // ── M14: the game UI. Resolve the canvas, lay out and hit-test every
        // widget, advance the button state machine and fire `ui_pressed`, then
        // emit the UI instances into the SAME buffer the world just filled — so
        // they draw on top without a second pass. Runs after `collectFiltered`
        // and before `submit` on purpose: emission order IS the UI's z-order.
        //
        // The framebuffer the canvas maps onto is the OFFSCREEN TARGET
        // (`view_w`/`view_h`), not the window: the UI lives inside the game's
        // own render, and the editor composites that later (plan §9.6).
        // Publish the capture flag BEFORE the next `behaviors.update` so a
        // world script asking `input.pointer_over_ui()` this frame sees the
        // RmlUI pointer state just laid out.
        input_state.setPointerOverUi(rml_pointer_over);
        z_batch.end();

        // ── M9: advance the scene transition, then fold it into the
        // environment the post pass reads. A finished transition fires
        // `scene_faded` exactly once — the Lua bridge first, so a behavior's
        // `on_signal` can swap the level, then the typed bus for any Zig
        // listener. Gates on `hasListeners` like physics contacts: a signal
        // nobody subscribed to must not enqueue.
        fader.update(real_dt);
        if (fader.just_finished) {
            const amount = fader.amount;
            timer_bridge.fire("scene_faded");
            if (world.signals.hasListeners("scene_faded")) {
                world.signals.emit(FadeSignal, "scene_faded", .{ .amount = amount });
            }
        }

        // ── M2: render into the offscreen target, SMAA, compose to swapchain.
        var z_render = prof.zone("render");
        // Counter reset + publish the GPU timestamps resolved 2 frames ago,
        // then acquire the swapchain texture. With a Fifo present mode the
        // acquire is where the frame blocks for the display, so it stays its
        // own call and the profiler can time it apart from the encoding.
        renderer.beginFrame();
        if (has_window) renderer.acquireSurface();

        // The Environment is read every frame because a script can change it
        // mid-run, and reading it is two field loads. The sky follows it, since
        // the GI cascades measure against whatever the sky is right now.
        lighting_env = lighting_driver.Driver.environmentOf(&world, .{});
        // M9: the curtain. Merged here rather than passed through the light
        // driver because it belongs to the TRANSITION and not to the scene's
        // Environment component: a `environment.new` actor still gets its fog
        // and bloom, and a fade does not need a component to exist.
        lighting_env.fade_color = fader.rgba();
        // M14: the CanvasModulate tint. Merged here for the same reason as the
        // fade: it is a full-screen effect the runtime owns, not a value on the
        // scene's Environment component, so a scene with no `environment.new`
        // can still be tinted.
        lighting_env.tint_color = tint_state.rgba();
        lighting_env.tint_mode = @intFromEnum(tint_state.mode);

        // The mask is already sized by `sync_lighting_buffers` above, OUTSIDE
        // the tracker guard, because `resize` allocates and `Lighting.resize`
        // says so in its own docs. Everything from here to the end of the frame
        // reads buffers that already exist.

        if (has_window) {
            const fb = window.framebufferSize();
            const draw_camera = sceneCamera(camera_view, fb.w, fb.h);
            renderer.beginScene(target, draw_camera);
            r2d.submit(renderer);
            // The GPU particles are their own pass, between the sprites and
            // the light: the light has to reach them, or they would glow.
            gpu_particles.draw();
            lighting_drawn = lighting.render(&world, &r2d, renderer, lighting_env, frame_index);
            pumpUi(ui_context, real_dt);
            renderer.endScene(config_apply.smaa, .Medium);
        } else {
            // Headless: still exercise the whole M2 path against the null
            // backend so CI measures draw calls and batching for real.
            const draw_camera = sceneCamera(camera_view, view_w, view_h);
            renderer.beginScene(target, draw_camera);
            r2d.submit(renderer);
            gpu_particles.draw();
            lighting_drawn = lighting.render(&world, &r2d, renderer, lighting_env, frame_index);
            pumpUi(ui_context, real_dt);
            renderer.endScene(config_apply.smaa, .Medium);
        }
        if (args.capture.len != 0 and frame_count == 3) {
            var path_buf: [512:0]u8 = undefined;
            const n = @min(args.capture.len, path_buf.len - 1);
            @memcpy(path_buf[0..n], args.capture[0..n]);
            path_buf[n] = 0;
            renderer.captureFrame(&path_buf);
            core.log.info("frame captured to {s}", .{args.capture});
        }
        renderer.present();
        z_render.end();

        const st = renderer.stats();
        if (st.draw_calls > draw_calls_max) draw_calls_max = @intCast(st.draw_calls);

        // FrameStats' own contract (render.zig) is that the runtime copies
        // these into the profiler counters — it never did, so the §4 draw
        // call / upload / GPU-object budget rows read permanent zeros and
        // passed vacuously. Wire them (and the arena/tracker memory
        // counters the report prints) every frame, before the arena resets.
        prof.counters.draw_calls = st.draw_calls;
        prof.counters.render_passes = st.render_passes;
        prof.counters.pipeline_changes = st.pipeline_changes;
        prof.counters.bind_group_changes = st.bind_group_changes;
        prof.counters.vertex_count = st.vertex_count;
        prof.counters.upload_bytes = st.upload_bytes;
        prof.counters.gpu_ns = st.gpu_ns;
        prof.counters.gpu_pass_count = st.gpu_passes;
        prof.counters.gpu_resources_created = st.resources_created_frame;
        prof.counters.arena_used_bytes = @intCast(frame_arena.usedNow());
        prof.counters.arena_high_water_bytes = @intCast(frame_arena.high_water);
        prof.counters.live_bytes = tracker.live_bytes;
        prof.counters.peak_live_bytes = @intCast(tracker.peak_live_bytes);
        prof.counters.alloc_allocs = tracker.count_allocs;
        prof.counters.alloc_frees = tracker.count_frees;

        frame_arena.endFrame();
        tracker.endFrame(); // end of the forbidden zone
        world.unlockAllocs(); // deferred query-cache work lands here, outside the guard
        // Feed the §3.1 tally into the budget counters before the
        // report reads them (release builds count instead of panicking).
        prof.noteFrameAllocs(tracker.frame_allocs, tracker.frame_alloc_bytes);
        z.end(); // close the zone that wraps the frame
        prof.endFrame(); // records duration and drains zones
        if (has_window) window.input.endFrame();

        frame_index += 1;
        frame_count += 1;
        if (args.frames != 0 and frame_count >= args.frames) break;
    }

    // ── Acceptance report (M2)
    const st = renderer.stats();
    core.log.info("frames rendered: {d}", .{frame_count});
    // The sprite count was a literal `0` with a TODO beside it, printed in a line
    // that reads as a measurement. So the canonical scene reported "0 sprites ->
    // N draw calls" and nobody could tell from the output whether the world had
    // loaded, the collector had dropped everything, or the number was simply never
    // wired up -- which is exactly what it was.
    //
    // `Stats.instances` has existed the whole time. Three of the four counters in
    // this line were already real; this one was a constant wearing a label.
    core.log.info("batcher: {d} sprites -> {d} draw calls this frame (max {d} in the run), budget 32", .{
        r2d.stats.instances,
        draw_calls_max,
        draw_calls_max,
    });
    core.log.info("renderer: {d} draw calls, {d} passes, {d} gpu objects created in frame (budget 0)", .{
        st.draw_calls,
        st.render_passes,
        st.resources_created_frame,
    });
    // M7: the numbers that say whether lighting is doing anything at all. A
    // scene reporting zero lights and zero post passes is a scene with no lights
    // in it OR a scene whose lights were never gathered, and those two look
    // identical from the outside — so both are printed.
    core.log.info("lighting: {d} lights in the last frame, {d} post passes", .{
        lighting_drawn,
        st.post_passes,
    });
    core.log.info("  occluders {d}, shadow channels {d}/{d} granted, shadow rays/frame {d}", .{
        lighting.lighting.stats.occluders,
        lighting.lighting.stats.shadow_lights,
        lighting.lighting.cfg.shadowLights(),
        lighting.lighting.stats.sweep_steps,
    });
    // M9: the particle numbers, beside the renderer's. A pool reporting
    // `dropped_spawn` or `slab_denied` is the M9 equivalent of a clipped batch:
    // the scene asked for more than was reserved, and the counters say which of
    // the two limits was hit (a slab at capacity, or the pool out of room).
    const pstats = particles.getStats();
    core.log.info("particles: {d} emitters simulated, {d} live, {d} spawned, {d} drawn (culled {d})", .{
        pstats.simulated,
        pstats.live,
        pstats.spawned,
        pstats.drawn,
        pstats.culled,
    });
    if (pstats.dropped_spawn > 0 or pstats.slab_denied > 0) {
        core.log.warn("particles: {d} spawns dropped at emitter capacity, {d} emitters denied a slab (reserve too small)", .{
            pstats.dropped_spawn,
            pstats.slab_denied,
        });
    }
    core.log.info("particles: sim {d:.3} ms/tick, collect {d:.3} ms/frame (last frame)", .{
        @as(f64, @floatFromInt(pstats.sim_ns)) / 1_000_000.0,
        @as(f64, @floatFromInt(pstats.collect_ns)) / 1_000_000.0,
    });
    // M9: the transition state at exit, which is how a CI run says "the demo
    // ended mid-fade" instead of a screenshot nobody looks at.
    core.log.info("scene fade: {s}, amount {d:.2}", .{ @tagName(fader.state), fader.amount });
    // M8: the audio numbers, next to the renderer's. A mixer reporting xruns or
    // dropped commands is the one failure mode audio has — it does not crash, it
    // crackles — so the counters are printed where a run's report already is.
    if (audio_system) |sys| {
        const a = sys.stats();
        core.log.info("audio: {d} voices active (peak {d}), {d} xruns, {d} commands dropped, {d:.1} ms latency", .{
            a.voices_active,
            a.voices_peak,
            a.xruns,
            a.commands_dropped,
            a.latencyMs(),
        });
        const bs = sys.bankStats();
        core.log.info("audio bank: {d} sounds resident, {d} B used of {d} B budget", .{
            bs.slots_used, bs.bytes_used, bs.budget_bytes,
        });
    }
    core.log.info("gpu upload: {d} B/frame (budget 2097152, spec §4)", .{st.upload_bytes});
    if (st.upload_bytes > 2 * 1024 * 1024) {
        core.log.warn("staging upload {d} B/frame exceeds the spec §4 ceiling (2 MB)", .{st.upload_bytes});
    }
    // ── THE GPU GATE ────────────────────────────────────────────────────────────
    //
    // Everything else in this report is a measurement the CPU made about itself.
    // This is the one question only the device can answer: did the GPU accept
    // what we asked it to draw?
    //
    // It is a separate exit path on purpose. `--frames N` exits zero whether or
    // not anything rendered, because a benchmark that fails for being slow gets
    // muted -- but a VALIDATION ERROR is not slowness. It is the driver saying
    // "I did not build that pipeline", and the frame that follows is drawn with
    if (args.gpu_smoke) {
        if (sokol_backend) |sb| {
            const shader_failures = sb.shaderFailures();
            const gpu_errors = backend_sokol.Backend.gpuErrorCount();
            core.log.info("== GPU SMOKE ==", .{});
            core.log.info("  pipelines refused by the device (of 11 boot pipelines): {d}", .{shader_failures});
            core.log.info("  uncaptured GPU errors this run: {d}", .{gpu_errors});
            core.log.info("  frames rendered: {d}", .{frame_count});
            if (shader_failures != 0 or gpu_errors != 0) {
                core.log.err("GPU SMOKE FAILED: the device did not accept everything we sent it", .{});
                std.process.exit(1);
            }
            core.log.info("  OK: the device compiled every shader and raised nothing.", .{});
        }
    }
    prof.report("== PERF (frames) ==");
    // Exit-only layer accounting (spec §5): the Lua heap by design lives
    // outside the tracker, and RSS is the backstop for the C/C++ heaps.
    prof.counters.lua_heap_live_bytes = @intCast(behaviors.vm.heapLiveBytes());
    prof.counters.lua_heap_peak_bytes = @intCast(behaviors.vm.heapPeakBytes());
    const phys_stats = physics.box2d.allocStats();
    prof.counters.physics_live_bytes = @intCast(phys_stats.live_bytes);
    prof.counters.physics_peak_bytes = @intCast(phys_stats.peak_bytes);
    prof.counters.rss_bytes = readRssBytes();
    if (args.report_json.len > 0) {
        var path_buf: [512]u8 = undefined;
        if (args.report_json.len >= path_buf.len) {
            log.err("report: --report-json path too long ({d} bytes)", .{args.report_json.len});
            std.process.exit(1);
        }
        @memcpy(path_buf[0..args.report_json.len], args.report_json);
        path_buf[args.report_json.len] = 0;
        var w = core.json.Writer.create(path_buf[0 .. args.report_json.len : 0]) catch {
            log.err("report: cannot create {s}", .{args.report_json});
            std.process.exit(1);
        };
        defer w.deinit();
        core.report.writeJson(&w, &prof, &prof.counters, .{
            .warmup_frames = args.warmup,
            .backend = if (args.headless) "null" else "dawn",
            .vsync = args.vsync,
        });
        log.info("report: wrote {s}", .{args.report_json});
    }
    core.log.info("mem: frame arena high-water: {d} bytes", .{frame_arena.high_water});
    core.log.info("allocs boot: {d} frees: {d} peak: {d} bytes", .{
        tracker.count_allocs, tracker.count_frees, tracker.peak_live_bytes,
    });
}

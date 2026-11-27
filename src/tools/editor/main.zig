//! The ember editor.
//!
//! One process, three halves that share a frame:
//!
//!   * the world — ECS, physics, animation, particles — stepped on a fixed
//!     timestep exactly like `src/runtime/main.zig`, because an editor that
//!     simulates differently from the game it edits is a lie;
//!   * the viewport — a 2D scene plus the lighting pass, drawn by the same
//!     renderer the runtime uses;
//!   * the editor overlay — Dear ImGui, with a real Lua code pane beside it.
//!
//! ## Why the editor is not a second runtime
//!
//! Everything below `world` is borrowed, never owned. The one exception is the
//! world itself, which the session model owns from the moment it is created
//! (see `main`), and that asymmetry is deliberate: it is the only arrangement
//! in which no two subsystems believe they are responsible for freeing the same
//! archetypes.

const std = @import("std");

const engine = @import("engine");
const core = engine.core;
const platform = engine.platform;
const render = engine.render;
const render2d = engine.render2d;
const lighting_driver = engine.lighting_driver;
const particles_sys = engine.particles;
const fade = engine.fade;
const ecs = engine.ecs;
const script = engine.script;
const project = engine.project;
const assets = engine.assets;
const ui = @import("ui");
const physics = @import("physics");
const session = @import("session");
const code_pane = @import("code_pane.zig");
const tilemap_panel = @import("tilemap_panel.zig");
const sprite_editor = @import("sprite_editor.zig");
const editor_shell = @import("shell.zig");
const editor_state = @import("editor_state.zig");
const script_contexts = @import("script_contexts.zig");
const inspector = @import("inspector.zig");

const Model = session.model.Model;
const log = core.log.scoped("editor");

/// The fixed timestep. Same value the runtime steps on, so a scene edited here
/// behaves identically when it is run.
const fixed_dt: f32 = 1.0 / 60.0;

/// Atlas slot the collision overlay renders from.
///
/// Deliberately 255: the sprite emitter looks a slot up in the atlas array and
/// falls back to a 1x1 white bind group when the index is out of range, so this
/// "slot" names no page and samples pure white. The debug quad's colour is
/// therefore exactly its tint, with no atlas content to leak through — and a
/// project that later creates 256 atlas pages cannot steal the overlay's slot,
/// because doing so would mean re-pointing this one constant on purpose.
const debug_slot: u8 = 255;

/// Render layer the overlay draws on. Last, so it is never hidden by a sprite.
const debug_layer: u8 = 255;

/// Instance budget for the 2D batcher. Sized once at boot so the frame loop
/// drops instances rather than growing a buffer. The headroom over a gameplay
/// scene's needs is the collision overlay's share.
const sprite_budget: usize = 16384;

/// Instances the physics debug renderer may hold. Also reserved once, at boot:
/// its buffer grows with the body count, which is not something a frame may do.
const debug_quad_budget: usize = 4096;

/// Assets the editor pre-registers slots and a byte budget for.
const asset_slots: usize = 1024;
const asset_budget_bytes: usize = 64 * 1024 * 1024;

var frame_count: u64 = 0;

/// The last frame's ImGui geometry: [draw lists, vertices, indices]. Written
/// inside the overlay callback (the only moment ImGui's draw data is valid) and
/// read by the `--frames` summary.
var ui_stats: [3]i32 = .{ 0, 0, 0 };

// ─── Arguments ───────────────────────────────────────────────────────────────

const Args = struct {
    project_path: []const u8 = ".",
    /// A scene document to open at boot. Empty means "keep the built-in demo
    /// scene", which is what an editor with no arguments opens onto.
    scene_path: []const u8 = "",
    headless: bool = false,
    vsync: bool = true,
    gpu_smoke: bool = false,
    /// Collision overlay. ON by default: an editor that hides colliders by
    /// default is an editor whose first bug report is "physics is broken".
    physics_debug: bool = true,
    /// Stop after N frames. 0 = run forever. Exists so the editor can be
    /// smoke-tested in CI without a human closing the window.
    frames: u64 = 0,
    /// Skip the built-in scene. Useful for measuring an empty editor's own
    /// cost, which is the number the frame budget is written against.
    empty_scene: bool = false,
    /// SMAA in the viewport. OFF by default in the editor: the scene being
    /// edited is flat 2D art, and SMAA is three full-screen passes — the most
    /// expensive thing in the frame on a weak GPU, spent on edges the editor
    /// does not draw. The GAME keeps it.
    smaa: bool = false,
};

// The engine's log sends every line here, so the editor's Console panel shows
// what the engine actually said instead of a separate hand-written stream.
// stderr still gets the line (see core/log.zig): a console must not be the only
// copy of an error.
var log_console: ?*editor_state.Console = null;

/// The game-resolution guide is a FACT about the loaded project, never a
/// hardcoded 1280x720. A guide that prints the wrong number is worse than no
/// guide: the designer trusts it and ships at the wrong aspect ratio.
fn applyDisplayConfig(ed: *editor_state.Editor, cfg: ?*project.config.Config) void {
    const d = if (cfg) |c| c.display else project.config.Display{};
    ed.viewport.game_resolution = .{
        .x = @floatFromInt(@max(d.width, 1)),
        .y = @floatFromInt(@max(d.height, 1)),
    };
}

/// The editor has no ECS signal bus yet, but sound events should not vanish:
/// they go to the console, which is where a designer looks when a cue does not
/// fire. Draining still keeps the ring empty and lets voices finish.
const FadeSignal = struct { amount: f32 = 0 };

fn audioEventToConsole(ctx: ?*anyopaque, kind: engine.audio.events.Kind, _: engine.audio.events.SoundSignal) void {
    const ed: *editor_state.Editor = @ptrCast(@alignCast(ctx orelse return));
    ed.log(.info, "audio: {s}", .{engine.audio.events.signalName(kind)});
}

fn onEngineLog(level: core.log.Level, line: []const u8) void {
    const c = log_console orelse return;
    const mapped: editor_state.ConsoleLevel = switch (level) {
        .err => .err,
        .warn => .warn,
        .info => .info,
        .debug => .info,
    };
    c.push(mapped, "{s}", .{line});
}

fn parseArgs(init: std.process.Init.Minimal) Args {
    var args = Args{};
    var it = std.process.Args.Iterator.init(init.args);
    _ = it.next();
    while (it.next()) |arg| {
        if (std.mem.eql(u8, arg, "--project")) {
            if (it.next()) |p| args.project_path = p;
        } else if (std.mem.eql(u8, arg, "--scene")) {
            if (it.next()) |p| args.scene_path = p;
        } else if (std.mem.eql(u8, arg, "--headless")) {
            args.headless = true;
        } else if (std.mem.eql(u8, arg, "--gpu-smoke")) {
            args.gpu_smoke = true;
        } else if (std.mem.eql(u8, arg, "--vsync")) {
            if (it.next()) |v| args.vsync = onOff(v, true);
        } else if (std.mem.eql(u8, arg, "--physics-debug")) {
            if (it.next()) |v| args.physics_debug = onOff(v, true);
        } else if (std.mem.eql(u8, arg, "--frames")) {
            if (it.next()) |v| args.frames = std.fmt.parseInt(u64, v, 10) catch 0;
        } else if (std.mem.eql(u8, arg, "--empty-scene")) {
            args.empty_scene = true;
        } else if (std.mem.eql(u8, arg, "--smaa")) {
            if (it.next()) |v| args.smaa = onOff(v, true) else args.smaa = true;
        }
    }
    return args;
}

fn onOff(value: []const u8, default: bool) bool {
    if (value.len == 0) return default;
    if (std.mem.startsWith(u8, value, "off") or std.mem.startsWith(u8, value, "OFF")) return false;
    if (std.mem.startsWith(u8, value, "0")) return false;
    if (std.mem.startsWith(u8, value, "no")) return false;
    return true;
}

/// The camera the scene is rendered through: the project's view when there is
/// one, and a pixel-for-pixel ortho when there is not (an empty scene still has
/// to render, or "nothing is wrong" and "nothing is set up" look identical).
fn sceneCamera(view: ?ecs.camera.View, width: u32, height: u32) render.Camera {
    const v = view orelse return render.makeCamera(@floatFromInt(width), @floatFromInt(height));
    return render.makeCameraCustom(v.viewProjection(), 0, 0, width, height);
}

/// The editor's camera lives in `Editor.viewport` (pan, zoom, persistence);
/// main only asks for the view each frame — the same `ecs.camera.View` the
/// runtime would read from a project, so switching to a real camera component
/// later is a query, not a rewrite.

/// The world's environment, or a neutral one. A scene with no `Environment`
/// component still has to light, or an unconfigured project renders black and
/// looks broken.
fn defaultEnvironment() ecs.components.Environment {
    return .{};
}

// ─── Headless smoke test ─────────────────────────────────────────────────────

/// The whole editor, minus a window. Runs the CPU half of a frame against the
/// null backend so a build can be checked without a display — which is the
/// situation CI is always in.
fn runHeadless(allocator: std.mem.Allocator, args: Args) !void {
    var tracker = core.tracker.TrackedAllocator{ .child = allocator };
    const boot_alloc = tracker.allocator();

    var world = ecs.World.init(boot_alloc);
    defer world.deinit();
    try world.reserveEntities(1000);
    try world.enableHierarchy();

    var physics_sys = physics.System.init(boot_alloc, .box2d, .{}) catch |err| {
        log.err("physics init: {s}", .{@errorName(err)});
        return err;
    };
    defer physics_sys.deinit();
    log.info("headless: physics ready", .{});

    if (!args.empty_scene) try spawnDemoScene(&world);

    physics_sys.syncLoad(&world);

    var dbg = physics.debug.PhysicsDebugRenderer.init(boot_alloc);
    defer dbg.deinit();
    try dbg.reserve(debug_quad_budget);

    dbg.collect(&world, physics_sys.getWorld());

    log.info("headless: {d} entities, {d} collider quads ({d} sensors)", .{
        world.entityCount(),
        dbg.quadSlice().len,
        dbg.stats.sensors_drawn,
    });
}

// ─── The built-in scene ──────────────────────────────────────────────────────

/// A 6×4 checker of tiles, so the panel and the 2D batcher have something to
/// show the moment the editor opens. Painted through the same `Store` the
/// brushes use, which is what makes it a smoke test rather than a fixture.
///
/// The pattern sits ABOVE the origin (the world's y grows up), where the demo
/// scene's floor is not, so the two never overlap and both read at a glance.
fn seedTilePattern(store: *tilemap_panel.Store) void {
    var y: i32 = 0;
    while (y < 4) : (y += 1) {
        var x: i32 = 0;
        while (x < 6) : (x += 1) {
            const tile: ecs.components.Tile = .{ .atlas_index = @intCast(1 + @mod(x + y * 6, 8)) };
            _ = store.setTile(x - 3, y, tile) catch {};
        }
    }
}

/// A scene small enough to read at a glance and large enough to prove every
/// body class the overlay knows how to colour: a floor, a dynamic box that
/// falls onto it, a kinematic platform, and a sensor.
///
/// It exists so the editor opens with something in it. An editor that boots to
/// an empty viewport reads as broken, and "is the tool broken or is my scene
/// empty" is a question nobody should have to answer to get started.
///
/// The layout is around the ORIGIN and compact, because the viewport opens
/// framed on the content: a scene spread over 800 units reads as a speck on
/// a big canvas, and a speck is not a first impression.
fn spawnDemoScene(world: *ecs.World) !void {
    const Transform = ecs.components.Transform;
    const Sprite = ecs.components.Sprite;
    const RigidBody2D = ecs.components.RigidBody2D;
    const Collider2D = ecs.components.Collider2D;

    // The floor. `body_type = 0` is fixed: it is the immovable green one.
    // It is BELOW the origin, because the world's y grows up.
    _ = try world.spawn(.{
        Transform{ .position = .{ .x = 0, .y = -120 }, .rotation = 0 },
        Sprite{ .size = .{ .x = 400, .y = 24 }, .tint = .{ 0.35, 0.37, 0.42, 1 } },
        RigidBody2D{ .body_type = 0 },
        Collider2D{ .size = .{ .x = 200, .y = 12 } },
    });

    // A box that falls. Orange while it moves, which is what makes the solver's
    // work visible: the overlay shows the body where the solver actually put it.
    _ = try world.spawn(.{
        Transform{ .position = .{ .x = -130, .y = 20 }, .rotation = 0 },
        Sprite{ .size = .{ .x = 32, .y = 32 }, .tint = .{ 0.9, 0.5, 0.2, 1 } },
        RigidBody2D{ .body_type = 2 },
        Collider2D{ .size = .{ .x = 16, .y = 16 } },
    });

    // A kinematic platform: moved by code, pushes the dynamic box, never falls.
    _ = try world.spawn(.{
        Transform{ .position = .{ .x = 100, .y = -40 }, .rotation = 0 },
        Sprite{ .size = .{ .x = 120, .y = 16 }, .tint = .{ 0.2, 0.7, 0.7, 1 } },
        RigidBody2D{ .body_type = 1 },
        Collider2D{ .size = .{ .x = 60, .y = 8 } },
    });

    // A sensor. Blue whatever it sits on: it detects, it never pushes, and that
    // is the one thing the overlay has to be able to show at a glance. It has
    // a sprite so it can be picked and dragged like anything else.
    _ = try world.spawn(.{
        Transform{ .position = .{ .x = -130, .y = -95 }, .rotation = 0 },
        Sprite{ .size = .{ .x = 48, .y = 8 }, .tint = .{ 0.25, 0.45, 0.9, 0.85 } },
        RigidBody2D{ .body_type = 2 },
        Collider2D{ .size = .{ .x = 24, .y = 4 }, .is_sensor = true },
    });
}

// ─── Main ────────────────────────────────────────────────────────────────────

pub fn main(init: std.process.Init) !void {
    const args = parseArgs(init.minimal);

    if (args.headless) return runHeadless(std.heap.c_allocator, args);

    // Every long-lived allocation is tracked, and while `in_frame` is armed a
    // frame may not allocate outside the arena. That is the spec §3.1 invariant
    // being VERIFIED rather than hoped for, and it is the reason the frame loop
    // below keeps every growing buffer outside its own body.
    var tracker = core.tracker.TrackedAllocator{ .child = std.heap.c_allocator };
    const boot_alloc = tracker.allocator();

    var frame_arena = try core.arena.FrameArena.init(boot_alloc, 32 * 1024 * 1024);
    defer frame_arena.deinit(boot_alloc);

    // ── Window ──────────────────────────────────────────────────────────────
    var window: platform.Window = undefined;
    var has_window = false;
    try platform.init();
    errdefer platform.deinit();
    window = try platform.Window.create(.{
        .title = "ember editor",
        .width = 1600,
        .height = 900,
        .resizable = true,
        .maximized = true,
    });
    has_window = true;
    platform.setUserPointer(window.handle, &window);
    defer {
        window.destroy();
        platform.deinit();
    }

    // ── Renderer ────────────────────────────────────────────────────────────
    const dawn = try engine.render.backend_dawn.Backend.create(
        boot_alloc,
        window.nativeHandle(),
        window.fb_width,
        window.fb_height,
        .{ .max_sprites = 50_000, .vsync = args.vsync, .smaa = args.smaa },
    );
    var renderer = dawn.renderer();
    defer renderer.deinit();
    // Godot-style black viewport: the scene target clears to pure black here,
    // while an exported game keeps its own project clear colour. This is a
    // boot-time knob, never a per-frame uniform.
    renderer.setClearColor(.{ 0, 0, 0, 1 });

    var target = renderer.createOffscreenTarget(window.fb_width, window.fb_height);

    // ── The script surface ───────────────────────────────────────────────────
    // The vtables that cross from `render`/`audio` into `script` live here, by
    // value, with `ctx` pointers to THIS editor's objects. Created before the
    // subsystems they name, published to Lua once all of them exist.
    var contexts = script_contexts.Contexts.init(boot_alloc, renderer);
    defer contexts.deinit();

    // ── The editor's own UI (ImGui) ──────────────────────────────────────────
    //
    // The C allocator, NOT the tracked boot allocator, and that is deliberate:
    // the frame loop arms a no-allocation guard with `tracker.beginFrame()`,
    // and ImGui — plus the code pane's token and completion buffers — allocates
    // legitimately inside a frame. The editor overlay has its own budget and
    // disappears entirely in an export, which is exactly why it does not
    // belong inside the game frame's arena.
    const ui_alloc = std.heap.c_allocator;
    var ui_ctx = ui.Context.init(ui_alloc, &window, dawn.gpuDevice(), dawn.swapchainFormat()) catch |err| {
        log.err("editor UI init failed: {s}", .{@errorName(err)});
        return err;
    };
    defer ui_ctx.deinit();
    if (!ui_ctx.stats.font_loaded) {
        log.warn("no Inter in libs/fonts — ImGui's bitmap font is in use", .{});
        log.warn("run `bash libs/bootstrap.sh` to fetch the typefaces", .{});
    }

    // ── Icons ──────────────────────────────────────────────────────────────
    //
    // The PNGs in `assets/icons/`, packed into one texture and handed to the
    // UI layer. A missing folder is not an error: the icons are then drawn as
    // geometry, exactly as they were before anyone put a PNG in it.
    var icon_atlas = assets.icon_atlas.load(boot_alloc, "assets/icons") catch |err| blk: {
        log.warn("icons: {s} — the editor draws its icons as geometry", .{@errorName(err)});
        break :blk assets.icon_atlas.Atlas{
            .allocator = boot_alloc,
            .pixels = &.{},
            .width = 0,
            .height = 0,
            .entries = &.{},
        };
    };
    defer icon_atlas.deinit();
    if (icon_atlas.entries.len > 0) {
        // The cells, in the UI layer's own type. The asset pipeline knows
        // about PNGs and the UI layer knows about textures; neither has to know
        // about the other, and the conversion is four fields.
        const cells = try boot_alloc.alloc(ui.icons.Entry, icon_atlas.entries.len);
        defer boot_alloc.free(cells);
        for (icon_atlas.entries, 0..) |e, i| {
            cells[i] = .{ .name = e.name, .u0 = e.u0, .v0 = e.v0, .u1 = e.u1, .v1 = e.v1 };
        }
        ui.icons.setAtlas(boot_alloc, icon_atlas.pixels, icon_atlas.width, icon_atlas.height, cells);
        log.info("icons: {d} loaded into a {d}x{d} atlas", .{
            icon_atlas.entries.len,
            icon_atlas.width,
            icon_atlas.height,
        });
    }
    if (icon_atlas.failed > 0) {
        log.warn("icons: {d} file(s) could not be read and were skipped", .{icon_atlas.failed});
    }

    // ── Code pane ───────────────────────────────────────────────────────────
    //
    // A real document on the real Lua lexer: type into it, Ctrl+S formats and
    // writes it, Ctrl+Space completes. It is what proves the editor's text
    // stack end to end rather than in a unit test.
    // A POOL of panes, not one: the Script workspace has VSCode-style document
    // tabs, and Quick Open must be able to open a second file without
    // allocating in the frame. All eight are allocated once at boot; the
    // editor initialises a slot the first time a document lands in it.
    var pane_pool = boot_alloc.alloc(code_pane.Pane, editor_state.max_panes) catch |err| {
        log.err("code pane pool allocation failed: {s}", .{@errorName(err)});
        return err;
    };
    defer boot_alloc.free(pane_pool);
    // The first pane opens on a project file when one was named, and on the built-in
    // sample otherwise — so `--project script.lua` edits a real file and a bare
    // run still shows a real document. A path of "." is the default and means
    // "none": the working directory is not a Lua file.
    const pane_owned: ?[]u8 = blk: {
        if (std.mem.eql(u8, args.project_path, ".")) break :blk null;
        break :blk std.Io.Dir.cwd().readFileAlloc(init.io, args.project_path, boot_alloc, .limited(4 << 20)) catch null;
    };
    defer if (pane_owned) |b| boot_alloc.free(b);
    const pane_source: []const u8 = pane_owned orelse code_pane.default_sample;
    const pane_path: []const u8 = if (pane_owned != null) args.project_path else "";
    pane_pool[0].init(boot_alloc, pane_path, pane_source) catch |err| {
        log.err("code pane init failed: {s}", .{@errorName(err)});
        return err;
    };

    // ── TileMap panel ───────────────────────────────────────────────────────
    //
    // The store owns the chunks, the panel owns the brush. Both live OUTSIDE
    // the frame guard because painting allocates (a new chunk is an append);
    // the panel's `draw` and `pushTiles` only read.
    var tile_store = tilemap_panel.Store.init(boot_alloc) catch |err| {
        log.err("tilemap store init failed: {s}", .{@errorName(err)});
        return err;
    };
    defer tile_store.deinit();
    // Play-in-editor must use the SAME tile colliders as the exported game.
    var tilemap_physics = physics.tilemap.Tilemap.init(boot_alloc);
    defer tilemap_physics.deinit();
    var tilemap = tilemap_panel.Panel{ .store = &tile_store };
    tilemap_panel.Panel.host_ctx = &ui_ctx;

    // ── Sprite editor ───────────────────────────────────────────────────────
    // A real pixel workspace: document, tools and PNG export. Owned here,
    // lent to the shell's dock body the same way `ed_mod.active` is lent.
    var sprite_panel = sprite_editor.Panel.init(boot_alloc, 32, 32) catch |err| {
        log.err("sprite editor init failed: {s}", .{@errorName(err)});
        return err;
    };
    defer sprite_panel.deinit();
    editor_shell.active_sprite = &sprite_panel;

    // ── ECS World ───────────────────────────────────────────────────────────
    //
    // Ownership goes to the session model IMMEDIATELY, and everything below
    // borrows it through `world` (a `*ecs.World` with a stable address).
    //
    // Handing the model a BY-VALUE world and also deferring `world.deinit()`
    // is what crashed the editor on exit: `Model.init` copies the struct into a
    // heap cell, so the local and the cell end up pointing at the same
    // archetypes, and whichever was torn down second walks freed memory. One
    // owner, borrowed by everyone else, is the only arrangement that cannot
    // double-free.
    var session_model = Model.init(boot_alloc, ecs.World.init(boot_alloc)) catch |err| {
        log.err("session model init failed: {s}", .{@errorName(err)});
        return err;
    };
    defer session_model.deinit();
    const world = session_model.world();

    try world.reserveEntities(10_000);
    try world.reserve(.{ ecs.components.Transform, ecs.components.Sprite }, 10_000);
    try world.enableHierarchy();

    // ── Editor ───────────────────────────────────────────────────────────────
    // The editor owns the shell's state, not the tools: `main` keeps the tile
    // panel and the code pane because their frame work (painting, lexing)
    // happens outside the no-allocation guard, next to the world they edit.
    var editor = editor_state.Editor.init(boot_alloc, &session_model);
    // From here on, engine log lines land in the Console panel as well.
    log_console = &editor.console;
    core.log.sink = onEngineLog;
    defer core.log.sink = null;
    defer editor.deinit();
    editor.tilemap = &tilemap;
    defer {
        // Tabs are a permutation of the pool after a close: deinit the ACTIVE
        // pointers, not the physical slots, or we free a closed pane twice
        // and leak the one that was shifted past `pane_count`.
        for (editor.pane_slots[0..editor.pane_count]) |maybe| {
            if (maybe) |pane| pane.deinit();
        }
    }
    editor.loadLayout();
    // Replay the theme saved in editor.layout onto the live UI context. This
    // has to sit after loadLayout and is the same two calls the View ▸ Theme
    // menu makes, so boot and an interactive switch take one path.
    ui_ctx.theme.usePreset(editor.theme_preset);
    ui_ctx.applyTheme();
    // Store.get CREATES an entry at its default. Without seeding, opening the
    // View menu with --physics-debug off wrote `true` into the store and
    // switched the overlay on without a click.
    ui_ctx.store.set(editor_state.store_keys.physics_debug, bool, args.physics_debug) catch {};
    editor.setPanePool(pane_pool);
    editor.pane_count = 1;
    editor.active_pane = 0;
    editor.pane = &pane_pool[0];

    // Bind the panel to a REAL tile layer actor in this world before anything
    // paints. The actor carries the data path into the zson scene; the store
    // underneath is the same `ecs.tilemap.Store` the runtime and Lua read.
    tilemap.syncLayer(world, editor.scenePath()) catch |err| {
        log.err("tilemap layer init failed: {s}", .{@errorName(err)});
    };
    // Seed a small checker of tiles. An editor that opens onto an empty canvas
    // reads as broken even when it is not, and this also proves the
    // palette-to-batcher path end to end on the first frame.
    seedTilePattern(&tile_store);
    // The asset browser's Owner pointer. It cannot be set inside `init`
    // because an init returns a copy; the browser double-clicks back into this
    // editor's queued Open act, and that act belongs to this address.
    editor.assets.editor = &editor;
    // Launched on a file: show the file. The Scene tab is the default for a
    // project, and the Script tab is the only useful view for `--project x.lua`.
    if (pane_owned != null) editor.workspace = .script;
    // Launched on a scene: open it through the same deferred path the File menu
    // uses, so boot and a menu click cannot diverge (and so the load happens
    // outside the frame guard, where replacing a world is allowed).
    if (args.scene_path.len > 0) {
        editor.setSceneFile(args.scene_path);
        editor.requestOpen();
    }
    // A paint stroke is an edit: the document is now different on screen from
    // the one on disk, and the tab strip has to say so. The callback exists
    // because the panel is a value in `main` and the dirty flag lives in the
    // editor — and a global would be a second source of truth.
    tilemap.on_edit = markTileEdit;
    tilemap.edit_ctx = &editor;

    // A recovery file newer than the scene is work a crash left behind. The
    // editor says so at boot rather than silently taking it: the user may
    // prefer the file on disk, and the difference is theirs to judge.
    if (editor.autosave_recoverable) {
        editor.log(.warn, "unsaved work was recovered from {s} — File → Recover to restore it", .{
            editor.autosavePath(),
        });
    }

    // ── Input ───────────────────────────────────────────────────────────────
    var input_state = script.Input{};
    input_state.define("move_left");
    input_state.define("move_right");
    input_state.define("jump");

    // ── Scripting ───────────────────────────────────────────────────────────
    //
    // The behaviours run on the C allocator and hold a pointer to the world,
    // not a copy: `World` owns its storage and a second owner would free it.
    const script_alloc = std.heap.c_allocator;
    var behaviors: script.Behaviors = undefined;
    try behaviors.init(script_alloc, world, &input_state);
    defer behaviors.deinit();
    try behaviors.reserve(10_000);
    behaviors.lock();
    // The Play bridge: beginPlay calls `startAll` so actor `start`s run the
    // moment Play begins. Set here rather than in `Editor.init` because the
    // behaviors did not exist yet — same reason as `editor.assets.editor`.
    editor.behaviors = &behaviors;

    // ── Physics ─────────────────────────────────────────────────────────────
    var physics_sys = physics.System.init(boot_alloc, .box2d, .{}) catch |err| {
        log.err("physics init failed: {s}", .{@errorName(err)});
        return err;
    };
    defer physics_sys.deinit();

    // The collision signal reaches LUA. The physics publishes contacts on the
    // world's typed bus, which only the Zig listeners see — so without this
    // bridge a script could not react to being touched, which in a 2D game is
    // the same as saying a script cannot play the game.
    behaviors.bridgeCollisions(world) catch |err| {
        log.warn("could not bridge the collision signal to Lua: {s}", .{@errorName(err)});
    };

    // Collision overlay. Collected OUTSIDE the frame's allocation guard because
    // its buffer grows with the body count; the reservation below is the only
    // place it is allowed to allocate. See the push loop in the render section
    // for how the quads reach the screen.
    var physics_debug = physics.debug.PhysicsDebugRenderer.init(boot_alloc);
    defer physics_debug.deinit();
    physics_debug.reserve(debug_quad_budget) catch |err| log.warn("physics debug reserve failed: {s}", .{@errorName(err)});

    physics_sys.syncLoad(world);

    // The scene's wiring, as a RELOAD HOOK.
    //
    // The editor's scene load REPLACES the world, and everything wired to the
    // old one goes with it: the signal queue's capacity (back to zero, so the
    // first contact panics the process), the entity slots, the archetypes a
    // spawn needs. A HOOK is re-established every time, so there is no "did you
    // remember" left to get wrong.
    const EditorWiring = struct {
        world: *ecs.World,
        /// The Lua signal bridge is wired to the WORLD, not to the editor. A
        /// reload replaces the world, so it has to be re-established here or
        /// `on_signal("collision")` dies silently after File > Reload.
        behaviors: *script.Behaviors,

        fn reload(ctx: ?*anyopaque, w: *ecs.World) void {
            // The world the hook is handed is the NEW one: the reload
            // REPLACES it, and everything reserved on the old one went with
            // it. A function cannot capture the outer `world`, and it must
            // not: the outer one is the world being replaced.
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            self.behaviors.bridgeCollisions(w) catch |err| {
                log.warn("collision bridge lost after reload: {s}", .{@errorName(err)});
            };
            w.reserveSignals(4096) catch {};
            w.reserveEntities(4096) catch {};
            // The two component sets a SPAWNED actor can need: a new archetype
            // is an ALLOCATION, and the frame's guard turns an allocation into
            // a panic.
            w.reserve(.{ ecs.components.Transform, ecs.components.Name }, 256) catch {};
            w.reserve(.{ ecs.components.Transform, ecs.components.Name, ecs.components.Script }, 256) catch {};
            // The archetypes `actor.add_component` can need: a component added
            // to an actor that does not have it yet means a NEW archetype.
            engine.script.fields.reserveAddable(w, 128) catch {};
        }
    };
    var editor_wiring = EditorWiring{ .world = world, .behaviors = &behaviors };
    world.onReload(.{ .ctx = @ptrCast(&editor_wiring), .run = EditorWiring.reload }) catch {};
    EditorWiring.reload(&editor_wiring, world);
    if (!args.empty_scene) spawnDemoScene(world) catch |err| {
        log.warn("demo scene spawn failed: {s}", .{@errorName(err)});
    };

    // Bodies for the scene that just arrived. A LOAD-TIME operation: it
    // allocates, and a frame may not.
    physics_sys.syncLoad(world);

    // The `save.*` bindings: a real manager with the same relative directory
    // the runtime uses, so a behavior's save survives an editor restart.
    var save_manager = engine.script.save.Manager.init(boot_alloc, std.Io.Threaded.global_single_threaded.io(), "saves");
    defer save_manager.deinit();

    // The `ai.*` bindings rasterize the level's colliders. Built here, after
    // the demo scene and its bodies exist, and rebuilt below whenever an edit
    // changes the world — a grid built once at boot would send an actor
    // through a wall the user just painted.
    var nav_grid = engine.script.nav.Grid.build(boot_alloc, world, engine.script.nav.default_cell) catch |err| {
        log.err("navigation grid: {s}", .{@errorName(err)});
        return err;
    };
    defer nav_grid.deinit();

    // Set when the set of ENTITIES changed since the last sync. Rebuilding the
    // solver's bodies allocates, so it happens here — outside the frame's
    // allocation guard — rather than at the edit site, which is inside one.
    //
    // Driven by the entity count rather than by every edit call site: a spawn, an
    // undo, a redone delete and a Lua `entity.create` all move that number, and
    // there is no single function every one of them must remember to call.
    var last_entity_count = world.entityCount();
    var physics_dirty = false;

    // ── Render systems ──────────────────────────────────────────────────────
    var r2d = render2d.Renderer2D.init(boot_alloc);
    defer r2d.deinit();
    // Sized ONCE at boot and then locked, which is the whole point of `lock`:
    // the frame loop drops instances rather than growing a buffer, so a scene
    // edit cannot make the editor allocate mid-frame.
    r2d.reserve(sprite_budget) catch |err| {
        log.err("2D batcher reserve failed: {s}", .{@errorName(err)});
        return err;
    };
    r2d.lock();

    var lighting = lighting_driver.Driver.init(boot_alloc, .medium) catch |err| {
        log.err("lighting init failed: {s}", .{@errorName(err)});
        return err;
    };
    defer lighting.deinit();

    // Automatic occluders in the viewport use the SAME seam as the game: a
    // page's alpha becomes the silhouette the moment that page uploads. Eager
    // atlas creation here is the TODO in runtime/main.zig in miniature — a
    // binding-created manager would be too late for the first scene preview.
    const atlas_side: u32 = 2048;
    if (renderer.createAtlasManager(atlas_side, atlas_side)) |atlas_handle| {
        behaviors.ctx.atlas_manager = atlas_handle;
        const raw = @intFromPtr(atlas_handle);
        if (raw > 0 and raw - 1 < dawn.atlas_managers.items.len) {
            dawn.atlas_managers.items[raw - 1].onPageUploaded(
                &lighting,
                lighting_driver.Driver.registerCoverageForPage,
            );
        } else {
            log.warn("atlas coverage hook: handle outside the backend's manager list", .{});
        }
    } else {
        log.info("no sprite atlas (headless or no renderer): viewport shadows fall back to rectangles", .{});
    }

    var fader = fade.Fader{};

    var particles = particles_sys.System.init(boot_alloc);
    defer particles.deinit();
    particles.reserve(.{
        .max_particles = 65_536,
        .max_emitters = 256,
        .max_per_emitter = 4096,
    }) catch |err| log.warn("particle pool reserve failed: {s}", .{@errorName(err)});
    // Same discipline as the runtime: `fixed_dt` is the interpolation step the
    // renderer blends with, and `lock` makes an overfull pool DROP instead of
    // allocating inside the frame guard.
    particles.setFixedDt(fixed_dt);
    particles.lock();

    var anim_system = ecs.animation.System.init(boot_alloc);
    defer anim_system.deinit();

    // ── Assets ──────────────────────────────────────────────────────────────
    var assets_registry = assets.AssetManager.init(boot_alloc, asset_slots, asset_budget_bytes) catch |err| {
        log.err("asset manager init failed: {s}", .{@errorName(err)});
        return err;
    };
    defer assets_registry.deinit();

    // The `hot_reload` half of `sprite.set_image`. The manager registers each
    // packed path here; the render sink is what writes new pixels into the
    // atlas. Polling happens outside the frame guard, next to the other
    // watchers, because a reload decodes a file and uploads a texture.
    var image_registry = assets.AssetRegistry.init(boot_alloc);
    defer image_registry.deinit();
    var asset_hot = assets.HotReload.init(boot_alloc, std.Io.Threaded.global_single_threaded.io(), &image_registry);
    defer asset_hot.deinit();
    var image_sink = render.asset_reload.ImageSink.forRenderer(renderer, &behaviors.ctx.atlas_manager);
    var image_reloader = render.asset_reload.Reloader{ .sink = image_sink.sink() };
    image_reloader.attach(&asset_hot);
    var image_watcher: ?platform.DirectoryWatcher = null;
    if (platform.watchDirectory(boot_alloc, "assets/sprites")) |w| {
        image_watcher = w;
    } else |err| {
        log.info("no image asset watch: {s}", .{@errorName(err)});
    }
    defer if (image_watcher) |*w| w.deinit(boot_alloc);

    // The editor's render bridge: what turns a browser click into pixels.
    // Created AFTER both of its owners exist; the addresses here (`renderer`,
    // `assets_registry`) hold for the whole run, which is what a pointer the
    // editor dereferences every spawn needs to be true.
    var asset_bridge = editor_state.RenderBridge{
        .renderer = &renderer,
        .assets = &assets_registry,
        .atlas = &behaviors.ctx.atlas_manager,
    };
    editor.bridge = &asset_bridge;

    // ── File watchers ───────────────────────────────────────────────────────
    // Polled OUTSIDE the frame guard: reloading decodes, and decoding blocks
    // and allocates. An editor that pays for an artist's save inside the loop it
    // is measuring reports a frame time that no game will ever see.
    var config_watcher: ?platform.FileWatcher = platform.watchFile(boot_alloc, project.config.default_path) catch null;
    defer if (config_watcher) |*w| w.deinit();
    var config_probe_ticks: u32 = 0;

    // The scene file's watcher, for the hot reload. It is re-armed when the
    // open scene changes, so the path it watches is kept here next to it.
    var scene_watcher: ?platform.FileWatcher = null;
    defer if (scene_watcher) |*w| w.deinit();
    var watched_scene_path: [256]u8 = undefined;
    var watched_scene_path_len: usize = 0;
    // inotify is not available everywhere (containers, some network mounts).
    // When watchFile fails, poll the file's mtime every half second instead:
    // hot reload degrades in latency, never in capability.
    var scene_poll_mtime_ns: i128 = 0;
    var scene_poll_ticks: u32 = 0;

    // The parsed config the watcher keeps fresh. Null when there is no
    // `project.config` beside the editor yet, which is a normal way to start a
    // project — not an error.
    var project_config: ?*project.config.Config = project.config.load(boot_alloc, project.config.default_path) catch null;
    defer if (project_config) |c| c.destroy(boot_alloc);
    applyDisplayConfig(&editor, project_config);
    // The script flow edits the project's behaviour table, so the editor holds
    // the same config the runtime reads (and not a copy). A config created by
    // the first script lands on this pointer in `preFrame`.
    editor.project_config = project_config;

    // The game clock: the global time scale. Owned here and published BEFORE
    // any script starts, exactly like the runtime — a global's `start()` that
    // calls `time.delta()` must not get the "no clock" zero answer.
    var game_time = core.loop.GameTime.init(fixed_dt);
    behaviors.ctx.time = &game_time;

    // M8: the mixer, built from the same section the runtime reads. A missing
    // device is a warning and a null context, not a dead editor.
    const audio_section: project.config.Audio = if (project_config) |c| c.audio else .{};
    const audio_system: ?*engine.audio.Audio = script_contexts.createAudio(boot_alloc, audio_section);
    defer if (audio_system) |sys| sys.destroy();
    // The mixer panel borrows this exact system. Like the asset browser's owner
    // pointer, it is set here rather than in `init`, which returns a copy.
    editor.audio.audio = audio_system;
    editor.audio.config = project_config;

    // Publish EVERY system the editor owns to Lua in one call, BEFORE any
    // global script's `start()` runs — the runtime publishes audio/physics/
    // lighting first for exactly this reason. `Behaviors.init` owns the other
    // five fields (machines, tweens, spatial, globals, actor hooks); the clock
    // is published a few lines below, before the first frame.
    contexts.publish(&behaviors.ctx, .{
        .renderer = &renderer,
        .physics = &physics_sys,
        .physics_debug = &physics_debug,
        .assets = &assets_registry,
        .hot_reload = &asset_hot,
        .lighting = &lighting,
        .fader = &fader,
        .particles = &particles,
        .animations = &anim_system,
        .saves = &save_manager,
        .tilemap = &tile_store.backend,
        .nav = &nav_grid,
        .audio = audio_system,
    });

    // ── Behaviour scripts from the config ────────────────────────────────
    // The `scripts { behavior "..." }` list, in the same order the runtime
    // loads it. The ORDER IS THE ID: `setBehaviorId(i + 1, ...)` is what makes
    // an entity's `Script {script: N}` meaningful, and without this block the
    // editor attached components the Play loop could never resolve.
    if (project_config) |c| {
        for (c.scripts.behavior, 0..) |path, i| {
            const io = std.Io.Threaded.global_single_threaded.io();
            const bytes = std.Io.Dir.cwd().readFileAlloc(io, path, boot_alloc, .limited(assets.script_asset.default_max_bytes)) catch {
                log.warn("behavior script '{s}': file not found, skipping it", .{path});
                continue;
            };
            defer boot_alloc.free(bytes);
            const v = assets.script_asset.validate(bytes, assets.script_asset.default_max_bytes) catch |err| {
                log.warn("behavior script '{s}' rejected ({s}), skipping it", .{ path, @errorName(err) });
                continue;
            };
            const id = behaviors.load(path, v.source) catch |err| {
                log.warn("behavior script '{s}' failed to compile ({s})", .{ path, @errorName(err) });
                continue;
            };
            behaviors.setBehaviorId(@intCast(i + 1), id);
        }
        if (behaviors.behaviorCount() != 0) {
            log.info("behaviors: {d} script(s) declared", .{behaviors.behaviorCount()});
        }
    }

    // ── Global scripts from the config ───────────────────────────────────
    // The `scripts { global "..." }` section, mounted before the first frame
    // exactly like the runtime mounts them. Same one-file-one-try policy: a
    // bad path is a logged skip, not a dead editor.
    if (project_config) |c| {
        for (c.scripts.global) |path| {
            const io = std.Io.Threaded.global_single_threaded.io();
            const bytes = std.Io.Dir.cwd().readFileAlloc(io, path, boot_alloc, .limited(assets.script_asset.default_max_bytes)) catch {
                log.warn("global script '{s}': file not found, skipping it", .{path});
                continue;
            };
            defer boot_alloc.free(bytes);
            const v = assets.script_asset.validate(bytes, assets.script_asset.default_max_bytes) catch |err| {
                log.warn("global script '{s}' rejected ({s}), skipping it", .{ path, @errorName(err) });
                continue;
            };
            const name = if (std.mem.lastIndexOfScalar(u8, path, '/')) |slash| path[slash + 1 ..] else path;
            const id = behaviors.loadGlobal(name, v.source) catch |err| {
                log.warn("global script '{s}' failed to compile ({s})", .{ path, @errorName(err) });
                continue;
            };
            behaviors.attachGlobal(id) catch |err| {
                log.warn("global script '{s}' failed to mount ({s})", .{ path, @errorName(err) });
            };
        }
        // Idempotent: any already-started actors are skipped; the globals just
        // mounted are the only ones whose `start` runs here.
        behaviors.startAll();
    }

    // ── Frame loop ──────────────────────────────────────────────────────────
    var loop = core.loop.FixedLoop.init(fixed_dt);
    // The editor's Play/Stop/Step is a SEPARATE switch from the game clock:
    // it decides whether the world runs at all, while the clock's scale decides
    // how fast it runs when it does.
    var limiter = core.loop.FrameLimiter.init(60, false);
    var view_w: f32 = @floatFromInt(window.fb_width);
    var view_h: f32 = @floatFromInt(window.fb_height);

    // Timer bridge for script timers.
    const timer_bridge = ecs.timer.SignalBridge{
        .ctx = &behaviors,
        .dispatch = struct {
            fn fire(ctx: ?*anyopaque, name: []const u8) void {
                const b: *script.Behaviors = @ptrCast(@alignCast(ctx.?));
                b.dispatchSignal(name);
            }
        }.fire,
    };

    var last_ns = core.time.monotonicNs();
    // Tiles the TileMap panel pushed on the last frame.
    var tiles_pushed: usize = 0;
    while (true) {
        // Frame limiter
        const pacing = limiter.wait(core.time.monotonicNs());
        limiter.sleep(pacing.wait_ns);
        if (has_window) {
            window.poll();
            if (window.shouldClose()) break;
            // Last line of defence for "the cursor disappeared": a compositor
            // can drop the OS pointer without a focus/enter callback, and this
            // editor has no ImGui platform backend to draw a replacement.
            // GLFW treats a repeated assignment as a no-op, so this is safe
            // and cheap. showCursor() also falls back to the platform default
            // arrow if glfwCreateStandardCursor returns null.
            window.showCursor();
        }

        // Resize handling
        if (has_window) {
            const fb = window.framebufferSize();
            if (window.resized or target.width != fb.w or target.height != fb.h) {
                window.resized = false;
                renderer.resize(fb.w, fb.h);
                target = renderer.createOffscreenTarget(fb.w, fb.h);
                view_w = @floatFromInt(fb.w);
                view_h = @floatFromInt(fb.h);
            }
        }

        // Project config hot-reload
        if (config_watcher) |*w| {
            if (w.poll()) |changed| {
                if (changed) {
                    log.info("project.config changed, reloading...", .{});
                    if (project_config) |c| {
                        c.reload(boot_alloc, project.config.default_path) catch |err| {
                            log.warn("project.config reload failed: {s}", .{@errorName(err)});
                        };
                    }
                    applyDisplayConfig(&editor, project_config);
                }
            } else |err| {
                log.warn("file watcher error: {s}", .{@errorName(err)});
            }
        }

        // A project.config created AFTER the editor started used to stay
        // invisible: load and watch were both one-shot at boot. Probe every
        // half second until it appears, then arm the watcher normally.
        if (project_config == null) {
            config_probe_ticks +%= 1;
            if (config_probe_ticks % 30 == 0) {
                if (project.config.load(boot_alloc, project.config.default_path)) |cfg| {
                    project_config = cfg;
                    applyDisplayConfig(&editor, cfg);
                    if (config_watcher) |*w| w.deinit();
                    config_watcher = platform.watchFile(boot_alloc, project.config.default_path) catch null;
                    log.info("project.config appeared after boot — loaded", .{});
                } else |_| {}
            }
        }

        // M6: image asset reload. Same placement as the config poll: decoding
        // a PNG and uploading a texture belong OUTSIDE the frame guard.
        if (image_watcher) |*w| reloadChangedImages(&asset_hot, w);

        // ── Scene hot-reload ────────────────────────────────────────────────
        //
        // The scene file is watched so a change made OUTSIDE the editor (a
        // merge, a generator, a second instance) is noticed instead of being
        // silently overwritten by the next save.
        //
        // The editor does not reload on the spot: a reload replaces the world,
        // and the user may have unsaved work. The change is recorded, the
        // console says so, and File → Reload takes it.
        //
        // The watcher is polled OUTSIDE the frame guard (a poll is a syscall,
        // and the frame may not do work that blocks) and the reload itself is
        // a queued act, because replacing a world allocates.
        if (editor.hot_reload_enabled) {
            // The watched path follows the open scene: opening another file
            // means watching another file.
            const watched = editor.scenePath();
            if (!std.mem.eql(u8, watched, watched_scene_path[0..watched_scene_path_len])) {
                if (scene_watcher) |*old| old.deinit();
                scene_watcher = platform.watchFile(boot_alloc, watched) catch |err| blk: {
                    log.info("no kernel watch for {s} ({s}) — polling every 30 frames", .{ watched, @errorName(err) });
                    break :blk null;
                };
                @memcpy(watched_scene_path[0..watched.len], watched);
                watched_scene_path_len = watched.len;
                scene_poll_mtime_ns = 0; // establish a fresh baseline for the new file
            }
            if (scene_watcher == null) {
                // No kernel watch: stat every 30 frames. This runs in preFrame,
                // outside the no-I/O guard, and one stat per half second is
                // cheaper than losing hot reload entirely.
                scene_poll_ticks +%= 1;
                if (scene_poll_ticks % 30 == 0) {
                    const io = std.Io.Threaded.global_single_threaded.io();
                    if (std.Io.Dir.cwd().statFile(io, watched, .{})) |st| {
                        if (scene_poll_mtime_ns == 0) scene_poll_mtime_ns = st.mtime.nanoseconds;
                        if (st.mtime.nanoseconds != scene_poll_mtime_ns) {
                            scene_poll_mtime_ns = st.mtime.nanoseconds;
                            if (st.mtime.nanoseconds != editor.scene_mtime_ns) editor.notifySceneChanged();
                        }
                    } else |_| {}
                }
            }
            if (scene_watcher) |*w| {
                if (w.poll()) |changed| {
                    if (changed) {
                        // The editor's own save also trips the watcher. The
                        // mtime check is what tells the two apart: the editor
                        // records the mtime when it saves, and a change to a
                        // DIFFERENT mtime is somebody else.
                        const io = std.Io.Threaded.global_single_threaded.io();
                        const st = std.Io.Dir.cwd().statFile(io, watched, .{}) catch {
                            continue;
                        };
                        if (st.mtime.nanoseconds != editor.scene_mtime_ns) {
                            editor.notifySceneChanged();
                        }
                    }
                } else |err| {
                    log.warn("scene watcher error: {s}", .{@errorName(err)});
                }
            }
        }

        // The layout, and with it the region the scene is drawn in.
        //
        // The layout is computed HERE, before the frame, and not inside the
        // shell's draw: the camera shows the viewport's rectangle and the
        // pointer is measured from that rectangle's origin, so both need the
        // numbers before the pointer is read. The shell draws the same
        // numbers (it is handed them), which is what keeps the docks and the
        // viewport from disagreeing about where the scene is.
        const geom = editor_shell.layout(&editor, view_w, view_h);
        editor.viewport.region = geom.centerRect();

        // The camera, and the lighting mask sized for it.
        //
        // BOTH of these allocate — the mask, the SDF, the EDT scratch — and both
        // must run before `tracker.beginFrame` below, which panics on any
        // allocation outside the frame arena. Putting them inside the frame is
        // how the editor used to die on its second frame with a 4 MiB
        // allocation complaint that pointed at lighting rather than at the
        // ordering mistake that caused it.
        const camera_view: ?ecs.camera.View = editor.viewport.cameraView(view_w, view_h);
        const fb_w: u32 = if (has_window) window.framebufferSize().w else @intFromFloat(view_w);
        const fb_h: u32 = if (has_window) window.framebufferSize().h else @intFromFloat(view_h);
        lighting.resize(lighting_driver.Driver.viewFor(camera_view, fb_w, fb_h)) catch |err| log.warn("lighting mask resize failed: {s}", .{@errorName(err)});

        // The toolbar writes the reactive store while ImGui is drew, so this
        // read sees the LAST frame's value — one frame of latency, which is what
        // a checkbox in a rendered toolbar has and what makes the value stable
        // for the whole frame that follows.
        const overlay = overlayOn(&ui_ctx, args.physics_debug);

        // M15 collision overlay: collect the collider quads HERE, next to the
        // lighting resize and for the same reason. `collect` reads the physics
        // world's live transforms (so a fast body does not ghost by one step)
        // and its buffer can grow, which is exactly what `tracker.beginFrame`
        // below forbids inside the frame. The quads are pushed into the 2D
        // batcher further down, where pushing costs no allocation at all.
        if (overlay) {
            physics_debug.collect(world, physics_sys.getWorld());
        }

        // The code pane's frame work is the one part of the overlay that
        // ALLOCATES: an edit re-lexes the document, and applying the pane's
        // pending requests grows its undo stack. It runs here, ahead of the
        // guard, and the `draw` inside the frame only reads the cache this
        // warmed. Re-lexing inside the guard is how the editor died on its
        // first keystroke with "allocation of 132 bytes outside the frame".
        // The Lua buffer is NOT the whole window's keyboard. Typing in the
        // command palette, a rename box, Save As or the console used to edit
        // the open document too, because the pane got raw input regardless of
        // workspace or ImGui's capture flags.
        if (editor.workspace == .script and ui_ctx.shortcutAllowed() and !ui_ctx.wantsKeyboard()) {
            // Route typing to the half under the pointer. The divider was
            // published by last frame's draw, so this is immediate, not a
            // one-frame-late reaction to a click.
            if (editor.split) {
                editor.split_side = if (window.input.mouse.x >= editor.split_divider_x) .right else .left;
            }
            if (editor.inputPane()) |active_pane| {
                if (has_window) {
                    active_pane.handleInput(&window.input);
                    active_pane.handleText(&window.input);
                }
                active_pane.applyRequests();
                _ = active_pane.tokens() catch {};
            }
            // The unfocused half still needs its diagnostics and outline kept
            // in sync — its draw reads the same cache the focused half writes.
            if (editor.split) {
                const other_i = if (editor.split_side == .right) editor.split_left else editor.split_right;
                if (editor.pane_slots[@min(other_i, editor.pane_count - 1)]) |p| {
                    p.applyRequests();
                    _ = p.tokens() catch {};
                }
            }
        }

        // ── TileMap brush, OUTSIDE the frame ───────────────────────────────
        //
        // Painting can create a chunk, and a chunk is an append — an
        // allocation, which the guard below forbids. So the brush runs here
        // and only the resulting quads are pushed inside the frame. It owns
        // left-click only while the Tiles tool is up: the cursor tool's
        // picking and gizmos share the same button and must not paint.
        if (has_window and camera_view != null and !ui_ctx.wantsMouse() and
            editor.workspace == .scene and editor.viewport.tool == .tile)
        {
            const m = window.input.mouse;
            // The brush belongs to the VIEWPORT, so the pointer has to be
            // over the viewport: a click on the console is not a tile.
            const inside = editor.viewport.region.contains(.{ .x = m.x, .y = m.y });
            const world_pos = camera_view.?.targetToWorld(.{ .x = m.x, .y = m.y });
            const tx: i32 = @intFromFloat(@floor(world_pos.x / tilemap.tile_size));
            const ty: i32 = @intFromFloat(@floor(world_pos.y / tilemap.tile_size));
            tilemap.hover = .{ tx, ty };

            if (m.buttons[0] and inside) {
                if (tilemap.drag_anchor == null) {
                    tilemap.drag_anchor = .{ tx, ty };
                    switch (tilemap.brush) {
                        .pencil, .eraser, .flood_fill, .picker => tilemap.paintAt(tx, ty, true) catch {},
                        else => {},
                    }
                } else switch (tilemap.brush) {
                    .pencil, .eraser => tilemap.paintAt(tx, ty, true) catch {},
                    else => {},
                }
            } else if (tilemap.drag_anchor != null) {
                // Released: a rectangle commits once, on the release edge.
                switch (tilemap.brush) {
                    .rect_fill, .rect_outline => tilemap.paintAt(tx, ty, true) catch {},
                    else => {},
                }
                tilemap.drag_anchor = null;
            }
        }

        // ── Viewport interaction ───────────────────────────────────────────
        //
        // The cursor tool's picking and gizmo drags. Pointer reads here, and
        // writes through the queued set — which preFrame below turns into
        // world state the render this very frame will show. A drag that
        // started in the scene follows the pointer even over the docks, so
        // everything above stays the authority it claims to be.
        // The Game tab is a VIEW, not an editing surface: no picking, no
        // marquee, no gizmo drag. The scene still renders through the same
        // camera, but the editor's hands are off it.
        if (has_window and editor.workspace != .game and editor.workspace != .curve and editor.workspace != .audio) {
            editor.viewport.update(&editor, window.input.mouse, &ui_ctx, fb_w, fb_h);
        }

        // A completed gizmo drag moved collider hosts while the simulation was
        // not stepping them: the physics overlay and the bodies must follow
        // the transform, not trail it. Playing worlds step on their own.
        // Same tool hygiene: the tile hover marker is a Tiles-tool thing.
        if (editor.viewport.takeEdited() and editor.play == .stopped) physics_dirty = true;
        if (editor.viewport.tool != .tile) tilemap.hover = null;

        // ── Editor pre-frame (queued edits, asset refresh, scene replace) ─────
        editor.preFrame();
        if (editor.should_quit) break;
        // New Project lands here, on the safe side of preFrame: the files are
        // already written and the Result is by value. No chdir — every other
        // path in the editor (assets, layout, watchers) is cwd-relative, so
        // only the pointers and the open scene move to the new project root.
        if (editor.takeNewProject()) |created| {
            if (project_config) |old| old.destroy(boot_alloc);
            project_config = project.config.load(boot_alloc, created.configSlice()) catch null;
            editor.project_config = project_config;
            applyDisplayConfig(&editor, project_config);
            if (config_watcher) |*w| w.deinit();
            config_watcher = if (project_config != null)
                platform.watchFile(boot_alloc, project.config.default_path) catch null
            else
                null;
            editor.setSceneFile(created.sceneSlice());
            editor.requestOpen(); // the same queued path the File menu uses
            log.info("switched to project {s}", .{created.dirSlice()});
        }

        // A document opened THIS frame (Project double-click, Quick Open, the
        // Open menu) is loaded inside preFrame — AFTER the warm above. Its
        // token cache is still empty, and drawContents only reads cached
        // tokens. Re-lexing inside the guard below is the exact SIGABRT that
        // used to kill the editor when a script was opened. Warm every live
        // slot here, still outside the guard: an unchanged document costs one
        // integer compare, so this is not a per-frame lex.
        // Only the first `pane_count` slots are INITIALISED. `setPanePool`
        // points all eight slots into the pool, so iterating the whole array
        // would call tokens() on raw, never-inited Panes — another SIGABRT,
        // this time from a garbage token buffer.
        if (editor.workspace == .script) {
            var slot_i: usize = 0;
            while (slot_i < @min(editor.pane_count, editor.pane_slots.len)) : (slot_i += 1) {
                if (editor.pane_slots[slot_i]) |p| _ = p.tokens() catch {};
            }
        }
        // A structural edit (spawn, undo, a tile painted into a new entity) OR
        // an inspector edit to Transform/RigidBody/Collider/Layers means new
        // bodies. Both flags are consumed AFTER preFrame, where queued edits
        // land; rebuilding earlier left the solver a frame behind the panel.
        const entity_count = world.entityCount();
        if (entity_count != last_entity_count) {
            last_entity_count = entity_count;
            physics_dirty = true;
        }
        if (editor.world_geometry_dirty) {
            editor.world_geometry_dirty = false;
            physics_dirty = true;
        }
        if (physics_dirty) {
            physics_dirty = false;
            physics_sys.syncLoad(world);
            // The navigation grid is a SNAPSHOT of the colliders a script's
            // `ai.*` queries. A gizmo drag or a painted wall changes it, and a
            // rebuild allocates — hence here, not inside the guard.
            nav_grid.rebuild(world) catch |err| log.warn("navigation rebuild failed: {s}", .{@errorName(err)});
        }

        if (editor.takeSceneReplaced()) {
            physics_dirty = true;
            // `zson.replace` rebuilt the world in place: the layer actor the
            // panel painted is a NEW entity. Rebind WITHOUT reloading — unsaved
            // tiles must survive the Play snapshot/restore as well as Open.
            tilemap.rebind(world, editor.scenePath());
            // A new scene is a new set of contents: the viewport frames them
            // again, unless the user has already taken the camera somewhere
            // of their own.
            if (!editor.viewport.camera_touched) editor.viewport.needs_frame = true;
        }

        // ── Autosave ───────────────────────────────────────────────────────
        //
        // The TIMER runs here (it is a float, no allocation) and the WRITE is
        // queued: encoding a world allocates megabytes, and the frame's
        // allocation guard forbids that inside the frame. The queued act runs
        // in the next `preFrame`, on the safe side.
        _ = editor.tickAutosave(editor.frame_dt);

        // The editor's mixer is a preview surface: it needs the same clock and
        // event drain as the runtime, or streaming sounds stall and the event
        // ring fills with drops. Both run BEFORE the no-allocation guard.
        if (audio_system) |sys| {
            sys.beginFrame(frame_count);
            sys.drainEvents(.{ .ctx = &editor, .fire = audioEventToConsole });
            // The runtime tracks the camera; the editor's viewport is its
            // "ears". Without this, pan/attenuation use a listener stuck at 0.
            if (camera_view) |v| sys.setListener(v.cx, v.cy, 0);
        }

        // The lighting driver's world walk grows its scratch arrays; that is
        // load-time-class work and must happen BEFORE the no-allocation guard.
        // The render call below only uploads what this prepared.
        lighting.update(world, @intCast(core.time.monotonicNs()));

        // ── The allocation-guarded frame ───────────────────────────────────
        tracker.beginFrame(); // from here on: no allocations outside the arena
        frame_arena.beginFrame();

        // Real elapsed wall time, measured on the engine's own clock so the
        // simulation shares its notion of "now" with the profiler. The limiter's
        // wait is deliberately included: a fixed-step accumulator consumes wall
        // time, not "time we were not sleeping".
        const now_ns = core.time.monotonicNs();
        const frame_ns = now_ns - last_ns;
        last_ns = now_ns;
        const real_dt: f32 = @as(f32, @floatFromInt(frame_ns)) / std.time.ns_per_s;
        // The status bar reads the same number the simulation does, so "60 fps"
        // in the corner and the fixed-step accumulator cannot disagree.
        editor.frame_dt = real_dt;
        // The curve preview runs on wall-clock time, outside the allocation
        // guard and before the shell draws the curve field.
        editor.curve_panel.update(real_dt);
        const steps = loop.addTime(game_time.beginFrame(real_dt));

        // ── Editor overlay ─────────────────────────────────────────────────
        // ONE call: the shell owns every panel, including the code pane and the
        // tilemap tool. Drawing them here as well is what used to put two
        // copies of each window on screen.
        ui_ctx.newFrame(real_dt);
        editor_shell.draw(&editor, &ui_ctx, fb_w, geom);

        // The viewport's gizmo: the selection, the handles and the hover
        // ghost. Drawn on ImGui's BACKGROUND list, so it is over the scene
        // (the overlay pass runs after the scene is resolved) and under the
        // panels.
        if (editor.workspace == .scene) {
            editor.viewport.drawOverlay(&editor, &ui_ctx);
            // The marquee is drawn on the same list: it is the selection that
            // does not exist yet.
            editor.viewport.drawMarquee(&ui_ctx);
            // The readouts live in the region's corner, not in the toolbar:
            // a toolbar is for controls.
            editor.viewport.drawReadout(&ui_ctx);
            editor.viewport.drawAxisGizmo(&ui_ctx);
        }

        // The viewport used to carry a floating HUD with a SECOND toolbar. It
        // was an ImGui window sitting over the scene, so it swallowed the
        // pointer and made the scene feel "captured" even when the user was
        // nowhere near a button. All tools live in the main toolbar now; the
        // viewport is left alone so picking and gizmos get every click.

        // ── Fixed-step simulation ──────────────────────────────────────────
        // The Play menu is not decoration: stopped means the world does not
        // move, paused means exactly the steps the user asked for with Step.
        // The accumulator's leftover time is kept either way, so resuming does
        // not replay the pause as a burst.
        var steps_to_run = steps;
        switch (editor.play) {
            .stopped => steps_to_run = 0,
            .paused => steps_to_run = if (editor.takeStep()) 1 else 0,
            .playing => {},
        }
        var s: u32 = 0;
        while (s < steps_to_run) : (s += 1) {
            // The interpolation snapshot, first: `prev_*` is what the renderer
            // blends from, so it must be captured before anything writes a
            // transform this tick.
            world.captureTransforms();
            // The SAME order as the runtime. A different order in the editor
            // made timers fire a tick late and let the solver overwrite root
            // motion — Play-in-editor was playing a different game.
            ecs.timer.tick(world, fixed_dt, timer_bridge);
            anim_system.update(world, fixed_dt, timer_bridge);
            behaviors.tickTweens(fixed_dt);
            behaviors.fixedUpdate(fixed_dt);
            particles.fixedUpdate(world, fixed_dt);
            tilemap_physics.sync(world, &tile_store.backend, physics_sys.getWorld());
            _ = physics_sys.step(world, fixed_dt);
            // Root motion is LAST: a solver or behavior that wrote Transform
            // this tick must not overwrite the clip's baked displacement.
            anim_system.applyRootMotion(world, fixed_dt);
        }
        // The parent chains are DERIVED data: nothing refreshed them, so
        // Actor.worldPosition() read uninitialised scratch and "Set Parent"
        // changed nothing on screen. Resolve after the last transform write.
        if (steps_to_run > 0) world.hierarchy.resolve(world);
        // The activity tiers are distance-based: the editor's focus used to
        // stay at the origin, so a scene away from it tiered everything as far.
        physics_sys.setFocus(if (camera_view) |v|
            .{ .x = v.cx, .y = v.cy }
        else
            .{ .x = 0, .y = 0 });
        // A spawn+despawn inside one frame left a body for an actor that no
        // longer exists; the solver kept falling it forever.
        physics_sys.sweepDead(world);

        // ── Variable-step ──────────────────────────────────────────────────
        // The SCALED delta, the same one the accumulator got: a script must
        // not move faster than the world it is in.
        if (editor.simulationEnabled()) behaviors.update(game_time.delta);
        behaviors.sweepDestroyed();
        behaviors.vm.gcStep();
        particles.beginFrame();
        // The 2D batcher is per-frame state: without this reset `count`,
        // `layers` and the monotonic flags survive into the next frame, so the
        // scene slowly turns into the union of every frame ever drawn.
        r2d.beginFrame();
        world.signals.drain();

        // ── Render ─────────────────────────────────────────────────────────
        renderer.beginFrame();
        if (has_window) renderer.acquireSurface();

        // The scene must be OPEN before anything is drawn into it. The Dawn
        // backend's sprite emitter returns early when no scene is active, so an
        // editor that skipped this compiled, ran, and showed a black window
        // with zero draw calls — no error anywhere to point at the omission.
        renderer.beginScene(target, sceneCamera(camera_view, fb_w, fb_h));

        // The editor grid: layer 0, pushed FIRST — the batcher's stable sort
        // keeps insertion order inside a layer, so the grid sits under every
        // sprite drawn after it, on the same single-pass instance stream.
        editor.viewport.pushUnderlay(&r2d);

        // M9: the CPU particles have been simulated all frame but were NEVER
        // collected, so a `particles.burst` from a behavior was invisible.
        // Collect them into the SAME batcher the sprites use, culled against
        // the viewport camera — exactly the runtime's draw path.
        particles.collect(
            &r2d,
            world,
            loop.alpha(),
            render2d.ViewRect.around(
                camera_view.?.cx,
                camera_view.?.cy,
                camera_view.?.viewport_w / camera_view.?.zoom * 0.5,
                camera_view.?.viewport_h / camera_view.?.zoom * 0.5,
                64,
            ),
        );

        r2d.collectFiltered(
            world,
            loop.alpha(),
            render2d.ViewRect.around(
                camera_view.?.cx,
                camera_view.?.cy,
                camera_view.?.viewport_w / camera_view.?.zoom * 0.5,
                camera_view.?.viewport_h / camera_view.?.zoom * 0.5,
                64,
            ),
            null,
        );

        // `render.stats()` must report THIS editor's frame, not zeros: the loop
        // already knows the world's entity count and the batcher's counters.
        behaviors.ctx.render_stats = .{
            .entities = @intCast(world.entityCount()),
            .instances = r2d.stats.instances,
            .culled = r2d.stats.culled,
            .hidden = r2d.stats.hidden,
        };

        // Collision overlay: push the collected quads into the same batcher the
        // sprites use, so they cost one more instanced draw rather than a
        // second pipeline. They are pushed AFTER `collectFiltered` so the
        // overlay is never frustum-culled against a scene that moved under it.
        if (overlay) {
            for (physics_debug.quadSlice()) |q| {
                _ = r2d.pushInstance(.{
                    .pos = q.pos,
                    .half = q.half,
                    .uv = .{ 0, 0, std.math.maxInt(u16), std.math.maxInt(u16) },
                    .color = q.color,
                    .slot = debug_slot,
                    .shape = 0,
                    .layer = debug_layer,
                });
            }
        }

        const tiles = tilemap.pushTiles(&r2d);
        tiles_pushed = tiles;

        // Sprites, the physics overlay and the tilemap are collected from three
        // different sources, so the batch is not layer-monotonic. Sort by layer
        // once here; the backend then groups atlas slots WITHIN each layer.
        r2d.sortByLayerNow();
        r2d.submit(renderer);


        // ── Lighting ───────────────────────────────────────────────────────
        var lighting_env = lighting_driver.Driver.environmentOf(world, defaultEnvironment());
        // The Lighting tab edits these live. Ambient, fog, bloom and the grade
        // still come from the scene's Environment component; only the look dials
        // are editor state, because bouncing and bleeding are renderer settings
        // and should not have to live on a scene actor to be editable.
        const look = inspector.lighting_look;
        lighting.bounce_intensity = look.bounce;
        lighting.bleed = look.bleed;
        lighting.ao_strength = look.ao;
        lighting.normal_strength = look.normals;
        lighting_env.bleed = look.bleed;
        lighting_env.ao_strength = look.ao;
        lighting_env.normal_strength = look.normals;
        lighting_env.bounce_intensity = look.bounce;
        _ = r2d.submitLights(renderer, lighting.frame(lighting_env));

        // Fader
        fader.update(real_dt);
        if (fader.just_finished) {
            // Same contract as the runtime: a finished fade is one event, so a
            // behavior can swap the level at the exact moment the screen is
            // clear instead of one frame later.
            timer_bridge.fire("scene_faded");
            if (world.signals.hasListeners("scene_faded")) {
                world.signals.emit(FadeSignal, "scene_faded", .{ .amount = fader.amount });
            }
        }

        // Compose. `endScene` is what resolves the scene (SMAA included) into
        // the swapchain, so everything that has to appear ON TOP of it must be
        // drawn after this line. The overlay used to be submitted before it,
        // and the UI was therefore painted over by the scene every frame: the
        // draw data was real (thousands of vertices per frame) and nothing was
        // on screen.
        renderer.endScene(args.smaa, .Medium);

        // ── Editor overlay on top ──────────────────────────────────────────
        //
        // The pass handle is valid ONLY for the duration of this call: the
        // backend ends and submits the overlay pass as soon as it returns.
        // Holding one across a frame is exactly the "works until the next
        // resize" WebGPU bug, so the context is never stored.
        renderer.drawOverlay(&ui_ctx, struct {
            fn draw(ctx: ?*anyopaque, pass: ?*anyopaque) void {
                const c: *ui.Context = @ptrCast(@alignCast(ctx.?));
                c.render(pass);
                // Measured HERE, because ImGui's draw data is only valid
                // between Render() and the next NewFrame(). The summary reads
                // what this frame actually submitted, not what was queued.
                ui.cimgui.ember_ui_draw_stats(&ui_stats);
            }
        }.draw);

        renderer.present();
        // The frame's GPU cost, for the status bar. The editor's own CPU cost
        // is the frame time; the GPU's is the GPU's, and the two together are
        // what the frame is made of. Reporting one without the other is how
        // a display-bound editor looks like a CPU problem.
        editor.frame_gpu_ns = renderer.stats().gpu_ns;

        // Close the frame: the arena drains and the tracker's allocation guard
        // is disarmed. Without `endFrame` the guard stays armed from the first
        // frame on, and the NEXT frame's `lighting.resize` — which allocates
        // the mask before `beginFrame` — would panic on a 4 MiB allocation
        // inside the zone §3.1 forbids.
        frame_arena.endFrame();
        tracker.endFrame();

        if (has_window) window.input.endFrame();

        frame_count += 1;
        if (args.frames != 0 and frame_count >= args.frames) break;
    }

    // A `--frames N` run that finished is a successful smoke test, so it says
    // what it drew rather than exiting silently: a CI log that prints nothing
    // cannot distinguish "worked" from "never started".
    if (args.frames != 0) {
        const st = renderer.stats();
        log.info("{d} frames, {d} entities, {d} draw calls, physics overlay: {d} bodies ({d} sensors), tiles: {d}, instances: {d}, ui: {d} verts", .{
            frame_count,
            world.entityCount(),
            st.draw_calls,
            physics_debug.stats.bodies_drawn,
            physics_debug.stats.sensors_drawn,
            tiles_pushed,
            r2d.stats.instances,
            ui_stats[1],
        });
        log.info("tilemap panel drew {d} frames", .{tilemap_panel.Panel.draws});
    }
}

/// Polls the sprite directory and reloads the packed images a script actually
/// used. Mirrors the runtime's own helper, including the extension filter and
/// the synchronous GPU upload — the call is made outside the frame guard.
fn reloadChangedImages(hot: *assets.HotReload, watcher: *platform.DirectoryWatcher) void {
    var names: [16][]const u8 = undefined;
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const n = watcher.pollNames(&names);
    for (names[0..n]) |name| {
        if (!platform.isImageAsset(name)) continue;
        const path = std.fmt.bufPrint(&path_buf, "assets/sprites/{s}", .{name}) catch continue;
        _ = hot.reloadPath(path) catch |err| {
            log.warn("image reload of {s} failed: {s}", .{ path, @errorName(err) });
        };
    }
}

/// The tilemap panel's edit callback: mark the editor's document dirty.
fn markTileEdit(ctx: ?*anyopaque) void {
    const ed: *editor_state.Editor = @ptrCast(@alignCast(ctx.?));
    ed.dirty = true;
}

// Pull the panels' `test` blocks into the tools' test binary. A test build's
// root file must reference a file for its tests to be collected; these are
// imported anyway by the real program, but the reference alone is not the
// trigger — one comptime touch per file is.
test {
    _ = @import("editor_state.zig");
    _ = @import("tilemap_panel.zig");
    _ = @import("asset_browser.zig");
    _ = @import("hierarchy.zig");
    _ = @import("console.zig");
    _ = @import("inspector.zig");
    _ = @import("viewport.zig");
    _ = @import("sprite_editor.zig");
    _ = @import("prefab.zig");
    _ = @import("script_contexts.zig");
}

/// The reactive-store keys the editor's own UI keeps its state under.
///
/// Constants rather than literals at each use, so a rename is one line and a
/// typo is a compile error instead of a second, silently independent checkbox.
const ui_stores = editor_state.store_keys;

/// Whether the overlay is on THIS frame. The View menu writes the store; this
/// is the single read that decides it, which is what keeps the command line and
/// the mouse from ever disagreeing.
fn overlayOn(ctx: *ui.Context, initial: bool) bool {
    return ui.reactive.getBool(&ctx.store, ui_stores.physics_debug, initial);
}

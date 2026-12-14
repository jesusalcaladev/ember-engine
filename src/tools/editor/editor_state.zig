//! The editor's own state — the thing the shell, the menüs and every panel
//! read and write.
//!
//! ## One owner, and it is the session model
//!
//! The world has exactly one owner: `session.Model`, which already existed for
//! this purpose and already carries the two things a real editor is defined by
//! — a **selection** and an **undo/redo journal of acts** (`session/model.zig`).
//! The editor does not keep a second copy of the world, and it does not keep a
//! second undo stack: it edits through the model, and both the menu's "Undo set"
//! label and the undo itself come from the same stack the runtime's tests
//! exercise.
//!
//! That is also why every mutation here is *queued* rather than applied at the
//! click site: `Model.spawn`/`set`/`add`/`remove` journal and therefore
//! allocate, and the editor's frame loop runs under a no-allocation guard (spec
//! §3.1). A click inside the frame records an intent; `preFrame` — which runs
//! outside the guard — turns it into an act.
//!
//! ## Why the panels hold pointers, not closures
//!
//! Zig has no closures, and `ui.layout`/`ui.list` take `*const fn(*Context) void`
//! bodies. So the panels published here are reached through `active`, set once
//! per frame by the shell. It is the same trick `tilemap_panel` uses, and it is
//! the honest shape of an immediate-mode UI in a language without closures.

const std = @import("std");
const engine = @import("engine");
const editor = @import("editor");

const ecs = engine.ecs;
const session = @import("session");
const script = engine.script;

const console_mod = @import("console.zig");
const asset_browser = @import("asset_browser.zig");
const tilemap_panel = @import("tilemap_data.zig");
const code_pane = @import("code_pane_data.zig");
const viewport_mod = @import("viewport_data.zig");
const prefab_mod = @import("prefab.zig");
const curve_panel = @import("curve_panel.zig");
const audio_panel = @import("audio_panel.zig");
const new_project = @import("new_project.zig");
// The engine's `editor` module publishes this leaf. A relative import crosses
// the module boundary and does not compile. The bridge CLI imports the SAME
// module, so "Open in External Editor" and `ember-bridge open` cannot drift.
const external = editor.external;

pub const Entity = ecs.Entity;
pub const Model = session.model.Model;
pub const Console = console_mod.Console;
pub const ConsoleLevel = console_mod.Level;
pub const Level = console_mod.Level;
pub const AssetBrowser = asset_browser.AssetBrowser;
pub const Vec2 = ecs.components.Vec2;
pub const CollisionLayers = ecs.components.CollisionLayers;

/// Cached atlas page side, matching the budget the runtime uses. A lazy
/// creation constant, not a policy: it is what the atlas manager is created
/// with when the first browser image arrives.
pub const atlas_side: u32 = 2048;

/// The payload kinds the editor's drag-and-drop uses. String names, because
/// the payload kind crosses the C shim as text and because a second copy of a
/// kind on one panel would silently drop into nothing.
pub const drag_kinds = struct {
    /// 8 bytes: entity index + generation, little-endian.
    pub const entity: [:0]const u8 = "ember/entity";
    /// NUL-terminated relative path of a file the browser is dragging.
    pub const file: [:0]const u8 = "ember/file";
};

/// Serializes one entity handle for a drag payload.
pub fn encodeEntity(e: Entity, buf: *[8]u8) void {
    std.mem.writeInt(u32, buf[0..4], e.index, .little);
    std.mem.writeInt(u32, buf[4..8], e.generation, .little);
}

/// The template a new behaviour script is created from. It is the smallest
/// chunk that is a valid Ember behaviour: the engine calls `start`, `update`
/// and `on_signal` if the prototype defines them, and returns the table. An
/// empty function body is the honest starting point — filling it in is the
/// user's job, and a generated game loop they did not ask for is noise.
pub const script_template =
    \\local M = {}
    \\
    \\function M:start()
    \\end
    \\
    \\function M:update(dt)
    \\end
    \\
    \\function M:on_signal(name, payload)
    \\end
    \\
    \\return M
    \\
;

/// Turns a typed script name into a file name: spaces and dashes become
/// underscores, every other non-alnum character is dropped. Returns an empty
/// slice when nothing legal remains, and the caller refuses that instead of
/// writing a file called `.lua`.
fn sanitizeScriptName(dst: []u8, src: []const u8) []const u8 {
    var n: usize = 0;
    for (src) |ch| {
        const c = if (ch == ' ' or ch == '-') '_' else ch;
        if (!std.ascii.isAlphanumeric(c) and c != '_') continue;
        if (n == dst.len) break;
        dst[n] = c;
        n += 1;
    }
    return dst[0..n];
}

/// The inverse of `encodeEntity`. Rejects short payloads rather than guessing.
pub fn decodeEntity(payload: []const u8) ?Entity {
    if (payload.len != 8) return null;
    return Entity{
        .index = std.mem.readInt(u32, payload[0..4], .little),
        .generation = std.mem.readInt(u32, payload[4..8], .little),
    };
}

/// The Spawn Sprite bridge — the render side the editor needs to turn a file
/// on disk into a sprite that draws.
///
/// It is a POINTER set by `main` because the renderer and the asset manager
/// are values there, alive for the whole run, and the editor only borrows
/// them. The atlas handle is opaque (`?*anyopaque`): the backend's draw path
/// is the only thing that resolves it, and the editor's job is to thread it
/// back through the same calls the Lua API does, not to know what it is.
pub const RenderBridge = struct {
    renderer: *engine.render.Renderer,
    assets: *engine.assets.AssetManager,
    /// The atlas manager (as an opaque backend handle), created on the first
    /// image so a session that never touches the browser never pays for a
    /// 16 MB page.
    /// POINTER to the one atlas cell the hot-reload sink and the Lua bindings
    /// read. A second owned copy made the sink see null and count failed
    /// reloads while the editor showed a perfectly good sprite.
    atlas: *?*anyopaque,
};

/// The centre of the editor. One tab bar, and switching a tab swaps ONLY the
/// centre — the docks stay put, and the selection, the open scene and the undo
/// history belong to the editor and survive the switch (ROADMAP M5.7).
pub const Workspace = enum { scene, game, script, weave, shader, sprite, curve, audio };

/// The live mixer is owned by `main`; the panel only borrows it. A pointer
/// rather than a copy keeps the device thread's state single-owned.
pub const AudioBridge = struct {
    audio: ?*engine.audio.Audio = null,
    /// The loaded project config, so a mixer save can rewrite its audio section.
    config: ?*engine.project.config.Config = null,
};

/// The bottom dock is ONE strip with two tabs, the way Unity's is: the project
/// files and the log share a region instead of fighting for screen space. This
/// is UI state only — hiding either panel leaves the other usable through the
/// tab bar.
pub const BottomTab = enum { project, console };

pub const PlayState = enum { stopped, playing, paused };

/// The parts of the dock layout the user can drag.
///
/// Pixels for the three docks, a FRACTION for the hierarchy/assets split so the
/// split survives a window resize instead of turning into "assets is 300px no
/// matter how tall the window is". The shell clamps these at use rather than
/// writing clamped values back: shrinking the window must not silently forget
/// the widths the user chose for a bigger one.
pub const Layout = struct {
    left: f32 = 264,
    right: f32 = 320,
    /// Height of the bottom dock (Project / Console together).
    /// The bottom dock holds the Project browser — a file list in a 212px strip
    /// is a wishlist, not a browser. Unity gives the Project panel real estate;
    /// so do we, and the seam can still be dragged down from here.
    console: f32 = 320,
    /// Height of the History dock under the inspector.
    history: f32 = 150,
    /// The share of the left column the hierarchy takes.
    split: f32 = 0.56,
};

/// The panels a View menu can hide. Kept as a struct of booleans rather than a
/// bitset because the layout reads them by name and a `|` mask cannot be grepped.
pub const PanelVisibility = struct {
    hierarchy: bool = true,
    inspector: bool = true,
    assets: bool = true,
    console: bool = true,
    tilemap: bool = true,
    /// The Outline of the open Lua document, docked under the Inspector.
    outline: bool = true,
};

/// One queued component write. The bytes are the NEW value; the OLD one is read
/// from the live component when the act is recorded, which is what makes the
/// undo step return to the value before the drag rather than to the value after
/// it.
const PendingSet = struct {
    entity: Entity = Entity.invalid,
    component: u16 = 0,
    bytes: [ecs.components.max_stride]u8 = undefined,
    len: u16 = 0,
};

/// Intents that are one act of history, or one file operation. Queued by name
/// so the order the user clicked them is the order they happen in.
const Action = enum { create, duplicate, delete, save, open, new_scene, undo, redo, spawn_sprite, begin_play, end_play, create_prefab, instantiate_prefab, revert_prefab, autosave, discard_autosave, reload_scene };

/// A document-destructive command waiting on unsaved-work confirmation. Three
/// of them (New, Open, Quit) can replace or discard the whole scene, so none is
/// allowed to run before the user chooses. Stored as a tag, not a closure: the
/// frame loop must not allocate.
const ConfirmAction = enum { none, new_scene, open, quit };

/// Number of named collision layers. 16 bits, so 16 names — the masks are
/// `u16` and the bit the user sees is the row they named here.
pub const layer_bits = 16;
/// Length of one layer-name cell, including room for the terminator.
pub const layer_name_len = 24;

/// The hierarchy component chips, named so the panel and the state agree.
fn parseBoolToken(tok: ?[]const u8) bool {
    const t = tok orelse return false;
    return std.mem.eql(u8, t, "1");
}

pub const HierarchyFilter = enum { all, camera, physics, script, particles };

/// Unity's Local/Global switch. It is a REAL choice here: Local moves along
/// the actor's rotated axes, Global along the world axes.
pub const TransformSpace = enum { local, global };

/// The Script workspace's document tabs. Eight is a cap, not a guess: each
/// pane owns a highlight cache and token buffers, and an unbounded tab bar is
/// an unbounded editor. The panes are allocated once in `main` (spec §3.1).
pub const max_panes = 8;

/// Reactive-store keys used by BOTH the editor's UI and its render path. They
/// used to be duplicated in `main.zig` and `shell.zig`, which meant a rename in
/// one file silently left the other writing a key nobody read.
pub const store_keys = struct {
    pub const physics_debug = "editor.physics_debug";
};

/// Theme token kept in layout files. The RmlUI shell owns the actual styling;
/// this enum is only the persistent identity of the chosen palette.
pub const Preset = enum {
    unity, mono, ember, ice,
    pub fn token(self: Preset) []const u8 { return @tagName(self); }
    pub fn fromString(name: []const u8) ?Preset {
        inline for ([_]Preset{ .unity, .mono, .ember, .ice }) |p| {
            if (std.mem.eql(u8, name, p.token())) return p;
        }
        return null;
    }
};

/// Ready-made light values the Component menu can add. They are the three
/// lights most 2D scenes start from, so a new torch does not need five
/// inspector edits before it looks like a torch.
pub const LightPreset = enum { none, torch, campfire, moon };

pub const Editor = struct {
    allocator: std.mem.Allocator,
    model: *Model,

    console: Console = .{},
    assets: AssetBrowser,
    /// The tool panels the shell draws inside its own dock windows. They are
    /// pointers, not values, because `main.zig` owns them: the brush loop and
    /// the pane's input handling run outside the frame, next to the world they
    /// edit, and a second copy inside the editor would be a second source of
    /// truth.
    tilemap: ?*tilemap_panel.Panel = null,
    pane: ?*code_pane.Pane = null,
    /// The scene viewport: persistent camera, cursor/tile tool, grid and
    /// gizmo state. Lives here because both consumers reach it every frame —
    /// the tool pill in the shell and main's pointer loop — and because one
    /// copy of camera state is the only copy that can be trusted.
    viewport: viewport_mod.Viewport = .{},
    /// Set by `main` after the renderer and the asset registry exist. Null in
    /// the headless run, where "spawn a sprite" can only be a logged refusal.
    bridge: ?*RenderBridge = null,
    /// The asset file the queued `.spawn_sprite` act pulls in. A fixed buffer,
    /// like every path the editor owns.
    sprite_asset: [512]u8 = undefined,
    sprite_asset_len: usize = 0,
    /// One act behind the sprite act: re-parent the freshly spawned sprite
    /// under the entity a drop landed on. Null resets requestSpawnSprite.
    pending_sprite_under: ?Entity = null,
    selection: ?Entity = null,
    play: PlayState = .stopped,
    /// A single fixed tick requested while paused.
    step_pending: bool = false,
    /// `Step` from a stopped world queues `begin_play`; the transaction lands in
    /// paused so the single pending tick happens on a snapshotted world.
    play_after_begin: PlayState = .playing,
    /// An inspector edit to a physics/transform component changed collider
    /// geometry. `main` consumes this and rebuilds bodies + nav before drawing.
    world_geometry_dirty: bool = false,

    // ── Play-in-editor: the M5 snapshot contract ────────────────────────────
    //
    // Entering Play takes a zson document of the world and hashes it; Stop
    // restores that document IN PLACE (the same `zson.replace` the Open path
    // uses, so no cached `*World` has to move) and the hash proves the restore.
    // Nothing the game does during Play survives: edits made while playing are
    // microframes the Stop throws away. This is the editor side of
    // `session/play.zig`, which is headless; the editor adds only WHEN the two
    // halves run (queued acts in `preFrame`, because encode/decode allocate and
    // this runs outside the frame's allocation guard).
    /// The world document captured when Play began. The only truth Stop
    /// restores from.
    play_snapshot: ?[]u8 = null,
    /// The zson hash the world had on entry — the number a Stop must
    /// reproduce. Verified on stop and REPORTED, never asserted: a mismatch is
    /// information the user wants in their console, not a crash the editor
    /// should die on.
    play_hash: u64 = 0,
    /// What "unsaved" meant when Play began. The restore brings back the world,
    /// so it must bring back its dirty state too — otherwise a Stop invents
    /// edits that were never made.
    dirty_before_play: bool = false,
    /// The selection when Play began. The played world's entities died with the
    /// world (the replace rebuilds slot-for-slot, so the handles come back as
    /// they went in) and the user's selection is editor state, not gameplay
    /// state — Stop has no business clearing it.
    selection_before_play: ?Entity = null,
    /// The scripting system, set by `main` after it exists (null headless).
    /// `beginPlay` warms it up so actor `start`s run; Stop's world swap kills
    /// every instance the played world held, and the sweep each frame already
    /// performs dispatches their `on_destroy` and frees their refs.
    behaviors: ?*script.Behaviors = null,
    workspace: Workspace = .scene,
    /// The Bézier curve workspace. Pure editor state: it never edits a scene.
    curve_panel: curve_panel.Panel = .{},
    /// Borrowed mixer, set once by `main` after the audio system is created.
    audio: AudioBridge = .{},
    audio_panel: audio_panel.Panel = .{},
    /// Which side of the bottom dock is showing. Saved with the layout because
    /// a designer who lives in the console should not be sent back to Project
    /// every time the editor opens.
    bottom_tab: BottomTab = .project,
    panels: PanelVisibility = .{},
    layout: Layout = .{},
    /// The chrome scheme chosen in View ▸ Theme. Stored on the editor (not the
    /// UI context) so it can travel in `editor.layout` and be replayed onto the
    /// context at boot, after `loadLayout`.
    theme_preset: Preset = .unity,

    /// Last frame's wall time. The status bar reports it, and it is measured by
    /// the frame loop (the one place that already owns the clock), not by the
    /// UI: a second clock is a second definition of "frame".
    frame_dt: f32 = 0,
    /// Last frame's GPU time, in nanoseconds. Reported next to the frame's
    /// own cost, because a frame that is 40 ms long with 5 ms of CPU in it is
    /// a frame that is WAITING — and the two look identical on a status bar
    /// that only shows one of them.
    frame_gpu_ns: u64 = 0,
    /// The scene the Save menu writes and the Open menu reads. A buffer and not
    /// a slice: the toolbar edits it in place, and an editor owns its own path.
    scene_path: [256]u8 = undefined,
    scene_path_len: usize = 0,
    open_path: [256]u8 = undefined,
    open_path_len: usize = 0,

    /// Set by any queued act; cleared by save/open. It is the editor's own flag
    /// and not `Model.dirty` because "the file on disk matches" and "the journal
    /// has entries" are different questions — an undo back to the saved state
    /// leaves the journal non-empty and the file correct.
    dirty: bool = false,
    /// Set by the menu's Quit item — or by the confirmed Quit below.
    should_quit: bool = false,
    /// Unsaved-work confirmation. The destructive command is held as a tag and
    /// dispatched only after the user saves, discards, or cancels. No closure,
    /// no allocation: the modal is drawn inside the frame.
    confirm_open: bool = false,
    confirm_action: ConfirmAction = .none,
    /// "Save & Continue" was chosen: wait for the queued save to land, and only
    /// then replace the scene. A failed save keeps the document instead of
    /// throwing away edits the user asked to keep.
    confirm_after_save: bool = false,
    /// True for one frame after a scene replace, so the frame loop rebuilds the
    /// physics bodies for the world that just arrived.
    scene_replaced: bool = false,

    // ── Prefabs (flat, file-backed) ─────────────────────────────────────────
    //
    // The prefab machinery lives in `prefab.zig`; the editor holds the state
    // it needs: where the prefabs live, which one is being worked on, and the
    // sidecar that records the overrides.
    /// The prefab sidecar: the instances of this scene and the overrides on
    /// them. It carries its own allocator (the editor's), so it is set in
    /// `init` rather than defaulted here.
    prefabs: prefab_mod.Sidecar,
    /// The prefab file the next instantiate act will load ("prefabs/enemy.zson").
    prefab_asset: [256]u8 = undefined,
    prefab_asset_len: usize = 0,
    /// The prefab picker modal: open, and the list of prefab files it shows.
    ///
    /// The list is REFRESHED when the modal opens, not every frame: scanning
    /// a directory allocates (the names are owned), and the modal is drawn
    /// inside the frame.
    prefab_picker_open: bool = false,
    prefab_picker_entries: std.ArrayListUnmanaged([128]u8) = .empty,
    prefab_picker_len: usize = 0,
    prefab_picker_selected: usize = 0,

    /// VSCode-style command palette (Ctrl+Shift+P). The query is a fixed
    /// stack buffer: opening a palette must not allocate inside a frame.
    palette_open: bool = false,
    palette_query: [128]u8 = @splat(0),
    palette_selected: usize = 0,
    /// Ctrl+P is the same palette with a FILE list instead of a command list.
    palette_files: bool = false,

    /// Unity-style Inspector chrome: a component filter and the two tabs the
    /// original has (object components, scene lighting). Both are editor UI
    /// state — no scene data is changed by switching them.
    inspector_mode: enum { components, lighting } = .components,
    inspector_query: [96]u8 = @splat(0),
    /// Unity's inspector lock: keep editing one entity while the selection
    /// moves on. The locked handle is generation-checked like every other.
    inspector_locked: bool = false,
    inspector_locked_entity: ?Entity = null,
    /// The component whose `⋮` menu was clicked this frame. The popup itself is
    /// drawn by the inspector inside the component header, so this is only the
    /// "which one" answer for Remove / Reset.
    insp_menu_component: ?u16 = null,
    /// Queue "reset this component to its defaults" (drained in `preFrame`).
    pending_reset_component: ?u16 = null,

    // ── Scripts ─────────────────────────────────────────────────────────────
    //
    // A `Script` component stores the 1-based index of a behaviour in the
    // project's `scripts { behavior "..." }` list. The editor owns the flow that
    // puts that index there: drag a `.lua` onto an entity, pick one in Add
    // Component, or create a new one from the same dialog. The config is
    // borrowed from `main` (or created on the first script if the project has
    // none yet) because the LIST ITSELF is what the index means.
    project_config: ?*engine.project.config.Config = null,
    /// The Add Component dialog's search. Fixed buffer: it is edited inside
    /// the frame.
    component_picker_query: [64]u8 = @as([64]u8, @splat(0)),
    /// New-behaviour dialog: open, the name being typed, and the directory the
    /// file will be written to ("scripts" by default; the Project browser can
    /// create one in the folder it is showing).
    new_script_open: bool = false,
    new_script_name: [64]u8 = @as([64]u8, @splat(0)),
    new_script_dir: [160]u8 = undefined,
    new_script_dir_len: usize = 0,
    pending_new_script: bool = false,
    /// The entity the new script is created for, captured when the dialog
    /// opens so a selection change behind the modal cannot misplace it.
    new_script_entity: ?Entity = null,
    /// A script path waiting to be attached (picker / drag-and-drop). The copy
    /// is made at click time; the file I/O and the component write happen in
    /// `preFrame`.
    pending_script_path: [160]u8 = undefined,
    pending_script_path_len: usize = 0,
    pending_script_entity: ?Entity = null,
    /// Set by a selection made OUTSIDE the hierarchy (viewport, creation,
    /// Quick Open) so the tree scrolls the new object into view exactly once.
    reveal_selection: bool = false,
    /// Unity puts a scene toolbar over the viewport. It is chrome, not scene
    /// data, so hiding it changes no file and no simulation state.
    show_scene_toolbar: bool = true,
    /// Unity's History panel: the undo stack, with "revert to here".
    show_history: bool = false,
    transform_space: TransformSpace = .local,
    /// Hierarchy component chips — a real filter on the entity rows, not a
    /// decorative row of labels.
    hierarchy_filter: HierarchyFilter = .all,
    quick_files: std.ArrayListUnmanaged([160]u8) = .empty,
    quick_len: usize = 0,

    /// Document tabs: pointers into the boot-owned pane pool. Slots beyond
    /// `pane_count` are never dereferenced — they point at uninitialised panes.
    pane_slots: [max_panes]?*code_pane.Pane = @splat(null),
    pane_count: usize = 0,
    active_pane: usize = 0,
    /// Last disk stamp seen for each SLOT (not each path — closing a tab
    /// shifts the slots). Null means "unprimed": preFrame takes the first
    /// stamp without treating it as a change, so opening a document never
    /// reloads itself on the next frame.
    stamps: [max_panes]?i128 = @splat(null),

    // ── Split editor ──────────────────────────────────────────────────────
    /// Two documents side by side, the way every code editor works. The two
    /// slots are INDICES into `pane_slots`, never pointers: closing a tab shifts
    /// the pointers and an index can be repaired, a stale pointer cannot.
    split: bool = false,
    split_left: usize = 0,
    split_right: usize = 0,
    /// Which half owns the keyboard when the pointer is not over either half.
    split_side: enum { left, right } = .left,
    /// Screen x of the divider, published by the shell each frame so the input
    /// loop (which runs BEFORE the draw) can route the mouse without a lag.
    split_divider_x: f32 = 0,

    /// Tab being dragged, and the pointer x where the drag started. The rects
    /// come from the tab buttons themselves, so the hit area is exact.
    drag_tab: ?usize = null,
    drag_start_x: f32 = 0,

    /// The name the next "create prefab" act will use. Empty means "ask".
    prefab_name: [64]u8 = undefined,
    prefab_name_len: usize = 0,
    /// The sidecar's path for the open scene, rebuilt when the scene changes.
    prefab_sidecar_path: [320]u8 = undefined,
    prefab_sidecar_path_len: usize = 0,
    /// True when the sidecar on disk is newer than the scene it belongs to —
    /// the signal that a crash left work behind.
    prefab_sidecar_stale: bool = false,

    // ── Autosave ────────────────────────────────────────────────────────────
    //
    // How often the editor writes a recovery copy of the scene, in seconds.
    // Zero turns it off. The value is a field rather than a constant so the
    // preference can live in `project.config` later without touching the
    // frame loop.
    autosave_interval_s: f32 = 60.0,
    /// Seconds since the last autosave. Accumulated by the frame loop, which
    /// owns the clock.
    autosave_timer: f32 = 0,
    /// The recovery file for the open scene ("<scene>.autosave").
    autosave_path: [320]u8 = undefined,
    autosave_path_len: usize = 0,
    /// True when a recovery file exists that is newer than the saved scene.
    /// The editor offers to restore it at boot rather than silently.
    autosave_recoverable: bool = false,

    // ── Hot reload ──────────────────────────────────────────────────────────
    //
    // The scene file is watched while it is open, so a change made outside the
    // editor (a merge, a generator, a second instance) shows up instead of
    // being overwritten by the next save.
    hot_reload_enabled: bool = true,
    /// The mtime the editor last saw for the scene file. A change is "the file
    /// on disk is newer than what we have" — and mtime is compared, not
    /// content, because the content check costs a full read.
    scene_mtime_ns: i128 = 0,
    /// True when the file changed on disk and the editor has NOT reloaded it
    /// yet (because the user has unsaved work, or the reload is queued).
    scene_changed_on_disk: bool = false,

    /// Per-component-type expansion in the inspector. Keyed by component type
    /// and not by (entity, type): opening "Sprite" once should stay open for the
    /// next thing the user clicks, which is what every inspector does.
    insp_open: [ecs.components.entries.len]bool = @as([ecs.components.entries.len]bool, @splat(true)),

    // ── Queued work ─────────────────────────────────────────────────────────
    pending: [32]PendingSet = @as([32]PendingSet, @splat(.{})),
    pending_len: usize = 0,
    pending_select: ?Entity = null,
    /// An entity to ADD to the selection (the Ctrl+click). Separate from
    /// `pending_select` because the two are different statements: one says
    /// "this is the selection now", the other says "and this is in it too".
    pending_select_add: ?Entity = null,
    /// Clear the whole selection (a click on empty space).
    pending_clear_select: bool = false,
    /// The entities a drag-select marquee caught, waiting for the frame's end
    /// to be applied. The model's selection is an act like any other, and an
    /// act that allocates runs outside the frame.
    marquee: [256]Entity = undefined,
    marquee_len: usize = 0,
    marquee_pending: bool = false,
    pending_add_component: ?u16 = null,
    /// Values for the component in `pending_add_component` when it is a light.
    pending_light_preset: LightPreset = .none,
    /// Open the component picker modal.
    pending_add_component_list: bool = false,
    pending_remove_component: ?u16 = null,
    /// Layout persistence is I/O, so it is queued like every other editor
    /// action and written in `preFrame`, outside the no-allocation guard.
    pending_save_layout: bool = false,
    /// Queued by the Audio panel: writing project.config allocates and must
    /// happen outside the frame guard.
    pending_save_mixer: bool = false,
    // UI actions that allocate or do I/O must be queued here and performed in
    // `preFrame`, outside the no-allocation guard. Calling them from a menu or
    // the command palette inside `draw` panics in the tracked allocator.
    pending_open_path: [256]u8 = undefined,
    pending_open_len: usize = 0,
    pending_quick_open: bool = false,
    pending_prefab_picker: bool = false,
    pending_load_layout: bool = false,
    pending_close_pane: ?usize = null,
    /// An owned path waiting for an external editor launch. The click only
    /// copies the path; argv building and process spawn happen in preFrame,
    /// on the safe side of the frame's allocation guard.
    pending_external_open: ?[]const u8 = null,
    pending_history_target: ?usize = null,
    /// Save-As modal: a fixed path buffer, no filesystem dialog library.
    save_as_open: bool = false,
    save_as_path: [256]u8 = @splat(0),
    /// Unity-style New Project dialog: fixed buffers plus a queued Request.
    /// The Result is consumed by `main` after preFrame.
    new_project: new_project.NewProject = .{},
    new_project_created: ?new_project.Result = null,
    /// Open Project dialog (F8): candidate roots scanned in preFrame, the
    /// choice resolves through the same Result slot as New Project.
    open_project_open: bool = false,
    open_project_pending_scan: bool = false,
    open_project_error: [128]u8 = @splat(0),
    open_projects: [16][512:0]u8 = @splat(@splat(0)),
    open_projects_len: usize = 0,
    open_project_selected: ?usize = null,
    pending_rename: bool = false,
    actions: [16]Action = undefined,
    actions_len: usize = 0,

    /// The inline rename buffer, owned by the editor because the text field does
    /// not own a buffer (see `ui.input.textField`).
    rename_buf: [64]u8 = @as([64]u8, @splat(0)),
    /// The entity whose name is being edited inline, or null.
    renaming: ?Entity = null,

    /// Hierarchy search text. Live: filtering is a read of this buffer.
    filter_buf: [64]u8 = @as([64]u8, @splat(0)),

    /// The component picker modal state.
    component_picker_open: bool = false,
    component_picker_entity: ?Entity = null,

    // ── Collision layers (the editor's layer table) ─────────────────────────
    // Godot's "Layer Names" project setting, for the same reason: a 16-bit
    // mask nobody has names is a mask nobody can set correctly. The names are
    // the editor's own table (a project-wide setting is M-project work), NUL
    // terminated so a text field can edit the buffer in place.
    layer_names: [layer_bits][layer_name_len]u8 = undefined,
    layer_names_open: bool = false,

    // ── Re-parenting ────────────────────────────────────────────────────────
    /// The "Set Parent" flow: the user clicks the button (entering this mode),
    /// then clicks an entity in the hierarchy, and the child is re-parented on
    /// that click instead of being selected. Cancels on Escape or a second
    /// click of the button.
    pick_parent: bool = false,
    /// Queued re-parent, drained outside the frame like every act.
    pending_reparent_child: ?Entity = null,
    pending_reparent_parent: ?Entity = null,
    pending_detach: bool = false,

    // ── Hierarchy tree state ────────────────────────────────────────────────
    /// Expanded/collapsed per entity INDEX (not slot): an undo that moves an
    /// entity to a different slot keeps its open state. Beyond the array the
    /// tree is always open, which is the honest fallback for a scene larger
    /// than the array — it degrades to the flat list, not to hidden rows.
    tree_open: [1024]bool = @as([1024]bool, @splat(true)),

    // ── Methods ──────────────────────────────────────────────────────────────

    // ── Methods ──────────────────────────────────────────────────────────────

    /// Toggles the split, seeding the right half with the next open document.
    pub fn toggleSplit(self: *Editor) void {
        if (self.pane_count == 0) return;
        self.split = !self.split;
        if (self.split) {
            self.split_left = @min(self.active_pane, self.pane_count - 1);
            self.split_right = if (self.pane_count > 1) (self.split_left + 1) % self.pane_count else self.split_left;
            self.split_side = .left;
        }
    }

    /// The pane that receives document input this frame.
    pub fn inputPane(self: *Editor) ?*code_pane.Pane {
        if (self.pane_count == 0) return null;
        if (self.split and self.split_side == .right) {
            const i = @min(self.split_right, self.pane_count - 1);
            return self.pane_slots[i];
        }
        return self.activePane();
    }

    /// Moves the active tab one position left or right, keeping every slot and
    /// both split halves pointing at the SAME document after the swap.
    pub fn moveTab(self: *Editor, from: usize, to: usize) void {
        if (from == to or from >= self.pane_count or to >= self.pane_count) return;
        const moving = self.pane_slots[from].?;
        // Stamps follow the DOCUMENT, not the slot: a reorder must carry its
        // mtime baseline with the tab it belongs to.
        const moving_stamp = self.stamps[from];
        if (from < to) {
            var i = from;
            while (i < to) : (i += 1) {
                self.pane_slots[i] = self.pane_slots[i + 1];
                self.stamps[i] = self.stamps[i + 1];
            }
        } else {
            var i = from;
            while (i > to) : (i -= 1) {
                self.pane_slots[i] = self.pane_slots[i - 1];
                self.stamps[i] = self.stamps[i - 1];
            }
        }
        self.pane_slots[to] = moving;
        self.stamps[to] = moving_stamp;
        // Remap every index that named a document, not a slot.
        if (self.active_pane == from) self.active_pane = to else if (from < self.active_pane and self.active_pane <= to) self.active_pane -= 1 else if (to <= self.active_pane and self.active_pane < from) self.active_pane += 1;
        if (self.split_left == from) self.split_left = to else if (from < self.split_left and self.split_left <= to) self.split_left -= 1 else if (to <= self.split_left and self.split_left < from) self.split_left += 1;
        if (self.split_right == from) self.split_right = to else if (from < self.split_right and self.split_right <= to) self.split_right -= 1 else if (to <= self.split_right and self.split_right < from) self.split_right += 1;
        self.pane = self.activePane();
    }

    /// Non-allocating version used by the Inspector's per-frame drawing.
    pub fn overridesInto(self: *Editor, e: Entity, buf: []prefab_mod.Override) []prefab_mod.Override {
        const sid = self.world().sceneIdOf(e);
        if (sid == 0) return &.{};
        return buf[0..self.prefabs.overridesInto(sid, buf)];
    }

    pub fn init(allocator: std.mem.Allocator, model: *Model) Editor {
        var ed = Editor{
            .allocator = allocator,
            .model = model,
            .assets = AssetBrowser.init(allocator),
            .prefabs = .{ .allocator = allocator },
        };
        ed.setPath(&ed.scene_path, &ed.scene_path_len, "samples/editor_scene.zson");
        ed.setPath(&ed.open_path, &ed.open_path_len, "samples/scene.zson");
        ed.setScriptDir("scripts");
        ed.resetLayerNames();
        ed.rebuildRecoveryPaths();
        ed.log(.info, "editor ready — {d} entities", .{model.entityCount()});
        return ed;
    }

    /// Recomputes the paths that follow the open scene: the sidecar beside
    /// it, the recovery file beside it, and what the sidecar says.
    ///
    /// Called when the scene changes and at boot. The sidecar is READ here
    /// (not written) so the editor knows which instances have overrides
    /// before anything touches the world.
    pub fn rebuildRecoveryPaths(self: *Editor) void {
        const scene = self.scenePath();

        // The sidecar: "<scene>.overrides".
        const side = std.fmt.bufPrint(&self.prefab_sidecar_path, "{s}.overrides", .{scene}) catch {
            self.prefab_sidecar_path_len = 0;
            return;
        };
        self.prefab_sidecar_path_len = side.len;

        // The recovery file: "<scene>.autosave".
        const rec = std.fmt.bufPrint(&self.autosave_path, "{s}.autosave", .{scene}) catch {
            self.autosave_path_len = 0;
            return;
        };
        self.autosave_path_len = rec.len;

        // Read the sidecar. A missing file is an empty sidecar, not an error.
        self.prefabs.deinit();
        self.prefabs = prefab_mod.Sidecar.load(self.allocator, self.prefab_sidecar_path[0..self.prefab_sidecar_path_len]) catch |err| blk: {
            self.log(.warn, "prefab sidecar unreadable: {s}", .{@errorName(err)});
            break :blk prefab_mod.Sidecar{ .allocator = self.allocator };
        };

        // A recovery file newer than the scene is work a crash left behind.
        self.autosave_recoverable = self.recoveryIsNewer();
    }

    /// True when the recovery file exists and is newer than the scene file.
    fn recoveryIsNewer(self: *const Editor) bool {
        const io = std.Io.Threaded.global_single_threaded.io();
        const rec = std.Io.Dir.cwd().statFile(io, self.autosave_path[0..self.autosave_path_len], .{}) catch return false;
        const scene = std.Io.Dir.cwd().statFile(io, self.scenePath(), .{}) catch return true;
        return rec.mtime.nanoseconds > scene.mtime.nanoseconds;
    }

    /// Layer names back to the default table. Used at boot and by the
    /// "Reset names" item in the names dialog.
    pub fn resetLayerNames(self: *Editor) void {
        var i: usize = 0;
        while (i < layer_bits) : (i += 1) {
            const s = std.fmt.bufPrint(&self.layer_names[i], "Layer {d}", .{i + 1}) catch "Layer";
            self.layer_names[i][s.len] = 0;
        }
    }

    pub fn layerName(self: *const Editor, i: usize) []const u8 {
        if (i >= layer_bits) return "?";
        const cell = &self.layer_names[i];
        return std.mem.sliceTo(cell, 0);
    }

    /// The default name when the user has not renamed a layer yet. Godot shows
    /// "Layer N" until touched; so does this, by construction of `resetLayer`.
    pub fn setLayerName(self: *Editor, i: usize, name: []const u8) void {
        if (i >= layer_bits) return;
        @memset(&self.layer_names[i], 0);
        const n = @min(name.len, layer_name_len - 1);
        @memcpy(self.layer_names[i][0..n], name[0..n]);
    }

    /// One summary of what a mask selects, in the names the user gave: a grid
    /// of checkboxes with no readable summary is a grid nobody can audit.
    pub fn describeMask(self: *const Editor, mask: u16, buf: []u8) []const u8 {
        if (mask == 0) return "—";
        if (mask == CollisionLayers.everything) return "everything";
        var w: std.Io.Writer = .fixed(buf);
        var i: usize = 0;
        var first = true;
        while (i < layer_bits) : (i += 1) {
            if ((mask >> @intCast(i)) & 1 == 0) continue;
            if (!first) {
                w.writeAll(", ") catch return buf[0..w.end];
            }
            w.writeAll(self.layerName(i)) catch break;
            first = false;
        }
        return buf[0..w.end];
    }

    pub fn deinit(self: *Editor) void {
        if (self.play_snapshot) |s| self.allocator.free(s);
        self.play_snapshot = null;
        if (self.pending_external_open) |p| self.allocator.free(p);
        self.pending_external_open = null;
        self.prefabs.deinit();
        self.assets.deinit();
        self.quick_files.deinit(self.allocator);
        self.* = undefined;
    }

    fn setPath(_: *Editor, buf: *[256]u8, len: *usize, p: []const u8) void {
        const n = @min(p.len, buf.len);
        @memcpy(buf[0..n], p[0..n]);
        len.* = n;
    }

    pub fn scenePath(self: *const Editor) []const u8 {
        return self.scene_path[0..self.scene_path_len];
    }
    pub fn openPath(self: *const Editor) []const u8 {
        return self.open_path[0..self.open_path_len];
    }

    /// Points both the Save and the Open path at one file. Used when the editor
    /// is launched ON a scene: the next Ctrl+S must write the document it just
    /// loaded, not the default path.
    pub fn setSceneFile(self: *Editor, p: []const u8) void {
        self.setPath(&self.scene_path, &self.scene_path_len, p);
        self.setPath(&self.open_path, &self.open_path_len, p);
    }

    /// The Asset Browser's "open this .zson" path: points the Open buffer at
    /// the picked file and queues the load. The queue is what makes the click
    /// frame-rule clean — replacing a world allocates, and the click happens
    /// inside the frame guard.
    pub fn openFile(self: *Editor, p: []const u8) void {
        self.setPath(&self.open_path, &self.open_path_len, p);
        self.pushAction(.open);
    }

    /// The content browser's "open this scene" click. Same target as
    /// `openFile`, but it goes through the unsaved-work confirmation the File
    /// menu uses: a tile click must not replace a dirty world silently.
    pub fn requestOpenSceneFile(self: *Editor, p: []const u8) void {
        self.setPath(&self.open_path, &self.open_path_len, p);
        self.requestDestructive(.open, .open);
    }

    pub fn world(self: *Editor) *ecs.World {
        return self.model.world();
    }

    pub fn log(self: *Editor, level: Level, comptime fmt: []const u8, args: anytype) void {
        self.console.push(level, fmt, args);
    }

    // ── Queued edits, called from inside the frame ──────────────────────────

    pub fn requestCreate(self: *Editor) void {
        self.pushAction(.create);
    }
    pub fn requestNewScene(self: *Editor) void {
        self.requestDestructive(.new_scene, .new_scene);
    }
    pub fn requestDuplicate(self: *Editor) void {
        self.pushAction(.duplicate);
    }
    pub fn requestDelete(self: *Editor) void {
        self.pushAction(.delete);
    }
    pub fn requestSave(self: *Editor) void {
        self.pushAction(.save);
    }
    pub fn requestOpen(self: *Editor) void {
        self.requestDestructive(.open, .open);
    }

    /// File → Quit. Reaching the loop's `should_quit` is what ends the process,
    /// but with unsaved work the user gets the same choice as New/Open first.
    pub fn requestQuit(self: *Editor) void {
        if (!self.dirty) {
            self.should_quit = true;
            return;
        }
        self.confirm_action = .quit;
        self.confirm_open = true;
    }

    fn requestDestructive(self: *Editor, kind: ConfirmAction, action: Action) void {
        if (self.dirty) {
            self.confirm_action = kind;
            self.confirm_open = true;
            return;
        }
        self.pushAction(action);
    }

    // ── Unsaved-work confirmation ──────────────────────────────────────────

    /// Save first, then run the held command on a later frame once the write
    /// is confirmed. Queueing the save keeps the file I/O on the safe side of
    /// the frame's allocation guard.
    pub fn confirmSaveAndContinue(self: *Editor) void {
        if (self.confirm_action == .none) return;
        self.requestSave();
        self.confirm_after_save = true;
        self.confirm_open = false;
    }

    /// The user accepted losing the edits. Dispatch the held command now.
    pub fn confirmDiscard(self: *Editor) void {
        if (self.confirm_action == .none) return;
        self.dispatchConfirmed();
    }

    /// Escape / Cancel: nothing is dispatched, the document stays as it was.
    pub fn confirmCancel(self: *Editor) void {
        self.confirm_action = .none;
        self.confirm_open = false;
        self.confirm_after_save = false;
    }

    fn dispatchConfirmed(self: *Editor) void {
        switch (self.confirm_action) {
            .new_scene => self.pushAction(.new_scene),
            .open => self.pushAction(.open),
            .quit => self.should_quit = true,
            .none => {},
        }
        self.confirmCancel();
    }

    /// Queue "make a sprite entity from this asset file". The load and the
    /// atlas upload allocate (a decode is megabytes), so the work happens in
    /// `preFrame`, on the safe side of the frame's allocation guard — the
    /// queue is what makes the click frame-rule clean.
    pub fn requestSpawnSprite(self: *Editor, asset_path: []const u8) void {
        const n = @min(asset_path.len, self.sprite_asset.len - 1);
        @memcpy(self.sprite_asset[0..n], asset_path[0..n]);
        self.sprite_asset[n] = 0;
        self.sprite_asset_len = n;
        self.pending_sprite_under = null;
        self.pushAction(.spawn_sprite);
    }

    /// The drop-on-entity flow: the sprite spawns AND becomes a child of the
    /// entity it was dropped on, in one queued act pair (spawn first, then the
    /// re-parent, which is the order undo replays in).
    pub fn requestSpawnSpriteUnder(self: *Editor, asset_path: []const u8, parent: Entity) void {
        self.requestSpawnSprite(asset_path);
        self.pending_sprite_under = parent;
    }
    pub fn requestUndo(self: *Editor) void {
        self.pushAction(.undo);
    }
    pub fn requestRedo(self: *Editor) void {
        self.pushAction(.redo);
    }

    // ── Prefabs ─────────────────────────────────────────────────────────────

    /// "Create prefab from selection": the selected entity (and its children)
    /// is written to `prefabs/<name>.zson`.
    ///
    /// The name comes from the entity's own `Name` component, because that is
    /// the name the user already sees in the hierarchy; the name can be
    /// overridden before the act runs.
    pub fn requestCreatePrefab(self: *Editor) void {
        if (self.selection) |e| {
            if (self.world().get(e, ecs.components.Name)) |n| {
                const s = n.slice();
                const len = @min(s.len, self.prefab_name.len - 1);
                @memcpy(self.prefab_name[0..len], s[0..len]);
                self.prefab_name[len] = 0;
                self.prefab_name_len = len;
            }
        }
        self.pushAction(.create_prefab);
    }

    /// Sets the name the next "create prefab" act will use.
    pub fn setPrefabName(self: *Editor, name: []const u8) void {
        const n = @min(name.len, self.prefab_name.len - 1);
        @memcpy(self.prefab_name[0..n], name[0..n]);
        self.prefab_name[n] = 0;
        self.prefab_name_len = n;
    }

    pub fn prefabName(self: *const Editor) []const u8 {
        return self.prefab_name[0..self.prefab_name_len];
    }

    /// "Instantiate prefab": the named file is spawned into the world at a
    /// fresh identity, and the sidecar records where it came from.
    pub fn requestInstantiatePrefab(self: *Editor, path: []const u8) void {
        const n = @min(path.len, self.prefab_asset.len - 1);
        @memcpy(self.prefab_asset[0..n], path[0..n]);
        self.prefab_asset[n] = 0;
        self.prefab_asset_len = n;
        self.pushAction(.instantiate_prefab);
    }

    /// Opens the command palette with an empty query. Clearing the buffer
    /// matters: a palette that remembers the last search teaches nobody what
    /// the commands are, and the field starts focused.
    pub fn openCommandPalette(self: *Editor) void {
        self.palette_files = false;
        self.palette_open = true;
        @memset(&self.palette_query, 0);
        self.palette_selected = 0;
    }

    /// Queue a document open. The path is copied into a fixed buffer now; the
    /// actual file read and Pane init happen in `preFrame`.
    pub fn requestOpenDocument(self: *Editor, path: []const u8) void {
        const n = @min(path.len, self.pending_open_path.len);
        @memcpy(self.pending_open_path[0..n], path[0..n]);
        self.pending_open_len = n;
    }

    pub fn requestQuickOpen(self: *Editor) void {
        self.pending_quick_open = true;
    }

    pub fn requestPrefabPicker(self: *Editor) void {
        self.pending_prefab_picker = true;
    }

    pub fn requestLoadLayout(self: *Editor) void {
        self.pending_load_layout = true;
    }
    pub fn requestClosePane(self: *Editor, index: usize) void {
        if (index >= self.pane_count) return;
        if (self.pane_slots[index]) |pane| {
            if (pane.buffer.isDirty()) {
                // Closing a dirty document used to destroy edits with no word.
                self.log(.warn, "document has unsaved changes — save it first (Ctrl+S)", .{});
                return;
            }
        }
        self.pending_close_pane = index;
    }

    /// Closes a document tab without touching the boot-owned pool's memory:
    /// the clicked pane is deinitialised, the SURVIVING pointers are shifted
    /// left to keep tab order, and the freed pane's pointer is placed at the
    /// tail so the next open can reuse it. Storing the LAST pointer there
    /// instead would alias an open document into two tabs and double-free the
    /// closed one at shutdown.
    fn closePane(self: *Editor, index: usize) void {
        if (index >= self.pane_count) return;
        const freed = self.pane_slots[index].?;
        freed.deinit();
        var i = index;
        while (i + 1 < self.pane_count) : (i += 1) {
            self.pane_slots[i] = self.pane_slots[i + 1];
            // Stamps are indexed by SLOT: leaving them behind would compare
            // the surviving document against a different file's mtime.
            self.stamps[i] = self.stamps[i + 1];
        }
        self.pane_slots[self.pane_count - 1] = freed;
        self.stamps[self.pane_count - 1] = null;
        self.pane_count -= 1;
        // The surviving pointers shift LEFT. With [A,B,C] and B active, closing
        // A used to leave active_pane = 1, which was now C. The active document
        // must follow its own tab, not its old index.
        if (index < self.active_pane) {
            self.active_pane -= 1;
        } else if (self.active_pane >= self.pane_count) {
            self.active_pane = if (self.pane_count > 0) self.pane_count - 1 else 0;
        }
        // The split halves are indices too: a closed tab shifts them exactly
        // the way it shifts active_pane. Leaving them stale made the right
        // editor show a different document after every close.
        if (index < self.split_left) {
            self.split_left -= 1;
        } else if (self.split_left >= self.pane_count) {
            self.split_left = if (self.pane_count > 0) self.pane_count - 1 else 0;
        }
        if (index < self.split_right) {
            self.split_right -= 1;
        } else if (self.split_right >= self.pane_count) {
            self.split_right = if (self.pane_count > 0) self.pane_count - 1 else 0;
        }
        if (self.split_left == self.split_right and self.pane_count > 1) {
            // Keep the split useful after closing one of its two documents.
            self.split_right = (self.split_left + 1) % self.pane_count;
        }
        if (self.pane_count <= 1) self.split = false;
        self.pane = self.activePane();
    }

    pub const layout_path = "editor.layout";

    pub fn toggleInspectorLock(self: *Editor) void {
        if (self.inspector_locked) {
            self.inspector_locked = false;
            self.inspector_locked_entity = null;
        } else if (self.selection) |e| {
            if (self.world().isAlive(e)) {
                self.inspector_locked = true;
                self.inspector_locked_entity = e;
            } else {
                self.log(.warn, "cannot lock the inspector on a dead entity", .{});
            }
        } else {
            self.log(.warn, "select an entity before locking the inspector", .{});
        }
    }

    /// Opens Save As with the current path prefilled. Copying the path is
    /// allocation-free, so this is safe to call from a menu or a shortcut.
    pub fn requestSaveAs(self: *Editor) void {
        const path = self.scenePath();
        const n = @min(path.len, self.save_as_path.len - 1);
        @memcpy(self.save_as_path[0..n], path[0..n]);
        self.save_as_path[n] = 0;
        self.save_as_open = true;
    }

    /// File ▸ New Project… The dialog only copies strings; the writes happen
    /// in preFrame, outside the frame's allocation guard.
    pub fn requestNewProject(self: *Editor) void {
        self.new_project.openDialog();
    }

    /// File \u{25B8} Open Project\u{2026} The scan is a disk walk, so it is queued
    /// here and runs in preFrame beside the other file work.
    pub fn requestOpenProject(self: *Editor) void {
        self.open_project_open = true;
        self.open_project_pending_scan = true;
        self.open_project_selected = null;
    }

    pub fn applyOpenProjectScan(self: *Editor) void {
        if (!self.open_project_pending_scan) return;
        self.open_project_pending_scan = false;
        const io = std.Io.Threaded.global_single_threaded.io();
        self.open_projects_len = engine.project.create.findProjects(io, self.allocator, ".", &self.open_projects) catch 0;
        if (self.open_projects_len > 0) self.open_project_selected = 0;
    }

    pub fn applyOpenProjectChoice(self: *Editor, index: usize) void {
        if (index >= self.open_projects_len) return;
        const io = std.Io.Threaded.global_single_threaded.io();
        const row = &self.open_projects[index];
        const root = row[0..std.mem.indexOfScalar(u8, row, 0) orelse row.len];
        const result = new_project.resolveOpen(io, root) catch |err| {
            const text = @errorName(err);
            const n = @min(text.len, self.open_project_error.len - 1);
            @memcpy(self.open_project_error[0..n], text[0..n]);
            self.open_project_error[n] = 0;
            self.log(.err, "open project: {s}", .{text});
            return;
        };
        self.open_project_error = @splat(0);
        self.open_project_open = false;
        self.log(.success, "opening project at {s}", .{result.dirSlice()});
        self.new_project_created = result;
    }

    pub fn applyNewProject(self: *Editor) void {
        const req = self.new_project.takeRequest() orelse return;
        const io = std.Io.Threaded.global_single_threaded.io();
        const result = new_project.create(io, &req) catch |err| {
            self.new_project.fail(err);
            self.new_project.open = true; // reopen: the dialog shows the error
            self.log(.err, "new project: {s}", .{@errorName(err)});
            return;
        };
        self.log(.success, "created project at {s}", .{result.dirSlice()});
        self.new_project_created = result;
    }

    /// Consumed by `main` right after preFrame — one read, one owner.
    pub fn takeNewProject(self: *Editor) ?new_project.Result {
        const result = self.new_project_created;
        self.new_project_created = null;
        return result;
    }

    pub fn applySaveAs(self: *Editor) void {
        const path = std.mem.sliceTo(&self.save_as_path, 0);
        if (path.len == 0) {
            self.log(.warn, "Save As: empty path", .{});
            return;
        }
        self.setSceneFile(path);
        self.save_as_open = false;
        self.requestSave();
    }

    /// Toggles scripts.parallel in project.config and persists it.
    pub fn toggleParallelLua(self: *Editor) void {
        const cfg = self.project_config orelse {
            self.log(.warn, "parallel Lua: no project.config loaded", .{});
            return;
        };
        cfg.scripts.parallel = !cfg.scripts.parallel;
        cfg.dirty = true;
        engine.project.config.save(cfg, engine.project.config.default_path) catch |err| {
            self.log(.warn, "parallel Lua: save failed ({s})", .{@errorName(err)});
            return;
        };
        self.log(.success, "parallel Lua: {s} (restart runtime to apply)", .{if (cfg.scripts.parallel) "enabled" else "disabled"});
    }

    pub fn setParallelWorkers(self: *Editor, workers: i32) void {
        const cfg = self.project_config orelse return;
        const clamped: i32 = std.math.clamp(workers, 1, 64);
        if (cfg.scripts.parallel_workers == clamped) return;
        cfg.scripts.parallel_workers = clamped;
        cfg.dirty = true;
        engine.project.config.save(cfg, engine.project.config.default_path) catch |err| {
            self.log(.warn, "parallel Lua: save failed ({s})", .{@errorName(err)});
            return;
        };
        self.log(.success, "parallel Lua workers: {d} (restart runtime to apply)", .{clamped});
    }

    /// Snapshots the LIVE mixer into `project.config.audio` and writes the file.
    /// Runs from `preFrame`, never from `draw`: encoding the config allocates,
    /// which the frame guard forbids. The string lists are the config's existing
    /// representation for parallel per-bus data, so no new syntax is needed.
    fn saveMixer(self: *Editor) void {
        const cfg = self.audio.config orelse return;
        const sys = self.audio.audio orelse return;
        const alloc = cfg.allocator();
        const n = engine.audio.bus.bus_count;
        const gains = alloc.alloc([]const u8, n) catch return;
        const mutes = alloc.alloc([]const u8, n) catch return;
        const bands = alloc.alloc([]const u8, n * engine.audio.eq.bands_per_bus) catch return;

        var i: usize = 0;
        while (i < n) : (i += 1) {
            const id: u8 = @intCast(i);
            gains[i] = std.fmt.allocPrint(alloc, "{d:.4}", .{sys.busGainRaw(id)}) catch return;
            mutes[i] = if (sys.busMuted(id)) "true" else "false";
            for (0..engine.audio.eq.bands_per_bus) |b| {
                const band = sys.busEq(id, b);
                bands[i * engine.audio.eq.bands_per_bus + b] = std.fmt.allocPrint(
                    alloc,
                    "{d}:{d}:{s}:{d:.1}:{d:.2}:{d:.1}",
                    .{ i, b + 1, if (band.enabled) @as([]const u8, "true") else "false", band.freq_hz, band.q, band.gain_db },
                ) catch return;
            }
        }
        // Master is a DIFFERENT scalar from bus 0 and lives in its own config
        // field. Leaving it out made "Save Mixer" lose the master fader.
        cfg.audio.master_volume = @floatCast(sys.master_gain);
        cfg.audio.bus_gain = gains;
        cfg.audio.bus_muted = mutes;
        cfg.audio.eq_bands = bands;
        engine.project.config.save(cfg, engine.project.config.default_path) catch |err| {
            self.log(.warn, "could not save mixer: {s}", .{@errorName(err)});
            return;
        };
        self.log(.success, "mixer saved to {s}", .{engine.project.config.default_path});
    }

    /// Number of intents waiting for preFrame. The UI probe uses this to prove
    /// that a menu action reached the editor even when its visible effect is
    /// a modal or a queued file operation.
    pub fn pendingActionCount(self: *const Editor) usize {
        return self.actions_len;
    }

    /// Queues a layout write. The View menu calls this; `preFrame` performs the
    /// I/O so a disk write never lands inside a measured frame.
    pub fn requestSaveLayout(self: *Editor) void {
        self.pending_save_layout = true;
        self.log(.info, "layout will be saved to {s}", .{layout_path});
    }

    /// Reads `editor.layout` at boot. A missing or malformed file is not an
    /// error: the defaults are already a usable layout, and a failed parse
    /// must never stop the editor from opening.
    pub fn loadLayout(self: *Editor) void {
        const io = std.Io.Threaded.global_single_threaded.io();
        const text = std.Io.Dir.cwd().readFileAlloc(io, layout_path, self.allocator, .limited(4096)) catch return;
        defer self.allocator.free(text);
        var lines = std.mem.splitScalar(u8, text, '\n');
        while (lines.next()) |line| {
            var tok = std.mem.tokenizeAny(u8, line, " \t\r");
            const kind = tok.next() orelse continue;
            if (std.mem.eql(u8, kind, "layout")) {
                self.layout.left = std.fmt.parseFloat(f32, tok.next() orelse continue) catch continue;
                self.layout.right = std.fmt.parseFloat(f32, tok.next() orelse continue) catch continue;
                self.layout.console = std.fmt.parseFloat(f32, tok.next() orelse continue) catch continue;
                self.layout.split = std.fmt.parseFloat(f32, tok.next() orelse continue) catch continue;
                self.layout.history = std.fmt.parseFloat(f32, tok.next() orelse continue) catch self.layout.history;
            } else if (std.mem.eql(u8, kind, "panels")) {
                self.panels.hierarchy = parseBoolToken(tok.next());
                self.panels.inspector = parseBoolToken(tok.next());
                self.panels.assets = parseBoolToken(tok.next());
                self.panels.console = parseBoolToken(tok.next());
                self.panels.tilemap = parseBoolToken(tok.next());
            } else if (std.mem.eql(u8, kind, "flags")) {
                self.show_scene_toolbar = parseBoolToken(tok.next());
                self.show_history = parseBoolToken(tok.next());
            } else if (std.mem.eql(u8, kind, "theme")) {
                // An unknown or future preset is ignored: the defaults are
                // usable, and a layout file must never stop the editor opening.
                if (Preset.fromString(tok.next() orelse continue)) |p| self.theme_preset = p;
            } else if (std.mem.eql(u8, kind, "bottom")) {
                // Optional token: older layout files simply keep the default
                // (Project), the same way an unknown theme token keeps Unity.
                const tab = tok.next() orelse continue;
                if (std.mem.eql(u8, tab, "project")) self.bottom_tab = .project;
                if (std.mem.eql(u8, tab, "console")) self.bottom_tab = .console;
            }
        }
    }

    fn writeLayout(self: *Editor) void {
        var buf: [512]u8 = undefined;
        const text = std.fmt.bufPrint(
            &buf,
            "layout {d} {d} {d} {d} {d}\npanels {d} {d} {d} {d} {d}\nflags {d} {d}\ntheme {s}\nbottom {s}\n",
            .{
                self.layout.left,                      self.layout.right,                   self.layout.console,              self.layout.split,                 self.layout.history,
                @intFromBool(self.panels.hierarchy),   @intFromBool(self.panels.inspector), @intFromBool(self.panels.assets), @intFromBool(self.panels.console), @intFromBool(self.panels.tilemap),
                @intFromBool(self.show_scene_toolbar), @intFromBool(self.show_history),     self.theme_preset.token(),        @tagName(self.bottom_tab),
            },
        ) catch return;
        const io = std.Io.Threaded.global_single_threaded.io();
        std.Io.Dir.cwd().writeFile(io, .{ .sub_path = layout_path, .data = text }) catch |err| {
            self.log(.warn, "could not save layout: {s}", .{@errorName(err)});
        };
    }

    /// Hand the editor the boot-owned pane pool. Called once, before any
    /// document is opened; the first slot is already initialised by main.
    pub fn setPanePool(self: *Editor, panes: []code_pane.Pane) void {
        for (panes, 0..) |*pane, i| {
            if (i >= self.pane_slots.len) break;
            self.pane_slots[i] = pane;
        }
    }

    pub fn activePane(self: *Editor) ?*code_pane.Pane {
        if (self.active_pane >= self.pane_count) return null;
        return self.pane_slots[self.active_pane];
    }

    /// Open a document in a tab: an already-open path is REUSED (so two tabs
    /// can never hold two copies of the same file and fight over Save), and a
    /// new one takes the next slot in the pool. Quick Open and the asset
    /// browser both come through here.
    pub fn openDocument(self: *Editor, path: []const u8) void {
        for (0..self.pane_count) |i| {
            const pane = self.pane_slots[i] orelse continue;
            if (std.mem.eql(u8, pane.path, path)) {
                self.active_pane = i;
                self.pane = pane;
                self.workspace = .script;
                return;
            }
        }
        if (self.pane_count >= self.pane_slots.len) {
            self.log(.warn, "too many open documents ({d}); close one first", .{self.pane_count});
            return;
        }
        const slot = self.pane_slots[self.pane_count] orelse return;
        slot.init(self.allocator, path, "") catch |err| {
            self.log(.err, "open {s}: {s}", .{ path, @errorName(err) });
            return;
        };
        const io = std.Io.Threaded.global_single_threaded.io();
        slot.loadFile(io, self.allocator, path) catch |err| {
            self.log(.err, "open {s}: {s}", .{ path, @errorName(err) });
            // The slot was initialised above; leaving it allocated but
            // uncounted would leak and a retry would init over live buffers.
            slot.deinit();
            return;
        };
        self.pane_count += 1;
        // A fresh document must prime its stamp in preFrame, not inherit the
        // stamp of whatever used this slot before it was closed.
        self.stamps[self.pane_count - 1] = null;
        self.active_pane = self.pane_count - 1;
        self.pane = slot;
        self.workspace = .script;
    }

    /// Queues a document to be opened in the developer's own editor. The copy
    /// is owned by the editor: the pane's path can be reallocated by a reload
    /// before preFrame sees it, and a menu click must not keep a borrowed
    /// pointer into a buffer it does not own.
    pub fn queueExternalOpen(self: *Editor, path: []const u8) void {
        if (path.len == 0) return;
        if (self.pending_external_open) |old| self.allocator.free(old);
        self.pending_external_open = self.allocator.dupe(u8, path) catch {
            self.log(.err, "could not queue external editor launch: out of memory", .{});
            return;
        };
    }

    /// Ctrl+P: the same palette, but the rows are project scripts.
    pub fn openQuickOpen(self: *Editor) void {
        self.refreshScriptFiles();
        self.palette_files = true;
        self.palette_open = true;
        @memset(&self.palette_query, 0);
        self.palette_selected = 0;
    }

    /// Collect Lua files once, when the palette opens. Directory I/O inside
    /// the frame is forbidden (spec §3.4), and the list is tiny.
    pub fn refreshScriptFiles(self: *Editor) void {
        self.quick_files.deinit(self.allocator);
        self.quick_files = .empty;
        self.quick_len = 0;
        const io = std.Io.Threaded.global_single_threaded.io();
        for ([_][]const u8{ "scripts", "scripts/globals" }) |dir_path| {
            var dir = std.Io.Dir.cwd().openDir(io, dir_path, .{ .iterate = true }) catch continue;
            defer dir.close(io);
            var it = dir.iterate();
            while (it.next(io) catch null) |entry| {
                if (entry.kind == .directory) continue;
                if (!std.mem.endsWith(u8, entry.name, ".lua")) continue;
                var buf: [160]u8 = undefined;
                const written = std.fmt.bufPrint(buf[0 .. buf.len - 1], "{s}/{s}", .{ dir_path, entry.name }) catch continue;
                // Consumers use sliceTo(): the stored entry MUST be terminated.
                buf[written.len] = 0;
                self.quick_files.append(self.allocator, buf) catch break;
                self.quick_len += 1;
            }
        }
    }

    /// Opens a script row of the Quick Open palette in the code pane.
    pub fn openScriptFromPalette(self: *Editor, path: []const u8) void {
        self.openDocument(path);
        self.palette_open = false;
    }

    /// Opens the prefab picker, refreshing the list of prefab files.
    ///
    /// The refresh is a directory scan, which allocates — so it happens HERE,
    /// on the click, which is outside the frame's allocation guard (the menu
    /// item is drawn inside the frame, but the click's work is queued).
    pub fn openPrefabPicker(self: *Editor) void {
        self.refreshPrefabList();
        self.prefab_picker_open = true;
    }

    /// The prefab files in `prefabs/`, as paths relative to the project root.
    pub fn refreshPrefabList(self: *Editor) void {
        self.prefab_picker_entries.deinit(self.allocator);
        self.prefab_picker_entries = .empty;
        self.prefab_picker_len = 0;
        self.prefab_picker_selected = 0;

        const io = std.Io.Threaded.global_single_threaded.io();
        var dir = std.Io.Dir.cwd().openDir(io, "prefabs", .{ .iterate = true }) catch {
            // No prefabs folder yet: the picker says so, and creating a
            // prefab makes the folder.
            return;
        };
        defer dir.close(io);

        var it = dir.iterate();
        while (it.next(io) catch null) |entry| {
            if (entry.kind == .directory) continue;
            if (!std.mem.endsWith(u8, entry.name, ".zson")) continue;
            var buf: [128]u8 = undefined;
            const written = std.fmt.bufPrint(buf[0 .. buf.len - 1], "prefabs/{s}", .{entry.name}) catch continue;
            buf[written.len] = 0; // consumers use sliceTo()
            self.prefab_picker_entries.append(self.allocator, buf) catch break;
            self.prefab_picker_len += 1;
        }
    }

    /// The prefab paths the picker shows.
    pub fn prefabList(self: *const Editor) []const [128]u8 {
        return self.prefab_picker_entries.items;
    }

    pub fn prefabListLen(self: *const Editor) usize {
        return self.prefab_picker_len;
    }

    pub fn prefabListSelected(self: *const Editor) usize {
        return self.prefab_picker_selected;
    }

    pub fn setPrefabListSelected(self: *Editor, i: usize) void {
        self.prefab_picker_selected = i;
    }

    /// "Revert to prefab": the instance's overridden fields are written back
    /// to the prefab's values, and the override records are dropped.
    pub fn requestRevertPrefab(self: *Editor) void {
        self.pushAction(.revert_prefab);
    }

    /// The prefab an entity was instantiated from, or null.
    pub fn prefabOf(self: *Editor, e: Entity) ?prefab_mod.Instance {
        const sid = self.world().sceneIdOf(e);
        if (sid == 0) return null;
        return self.prefabs.instanceOf(sid);
    }

    /// The overrides recorded for an entity.
    ///
    /// The returned slice is ALWAYS the caller's to free — including the empty
    /// one. A `&.{}` fallback would be a static slice the caller must not
    /// free, and "sometimes you own it" is a worse contract than "you always
    /// do".
    pub fn overridesOf(self: *Editor, e: Entity) []prefab_mod.Override {
        const sid = self.world().sceneIdOf(e);
        if (sid == 0) return self.allocator.alloc(prefab_mod.Override, 0) catch &.{};
        return self.prefabs.overridesOf(sid, self.allocator) catch self.allocator.alloc(prefab_mod.Override, 0) catch &.{};
    }

    // ── Autosave ────────────────────────────────────────────────────────────

    /// Called by the frame loop with the frame's elapsed time. Returns true
    /// when an autosave is due, and the act is queued.
    ///
    /// The timer runs on the frame loop's clock and the WRITE happens in
    /// `preFrame` — outside the allocation guard, because encoding a world
    /// allocates and a frame may not.
    pub fn tickAutosave(self: *Editor, dt: f32) bool {
        if (self.autosave_interval_s <= 0) return false;
        // A recovery file must describe the world the user can come back to,
        // never a played one: Stop will throw that world away anyway.
        if (self.play != .stopped) return false;
        if (!self.dirty) {
            // Not dirty: reset the timer, so the first edit after a long idle
            // does not autosave immediately.
            self.autosave_timer = 0;
            return false;
        }
        self.autosave_timer += dt;
        if (self.autosave_timer < self.autosave_interval_s) return false;
        self.autosave_timer = 0;
        self.pushAction(.autosave);
        return true;
    }

    /// The recovery file's path, for the UI to show.
    pub fn autosavePath(self: *const Editor) []const u8 {
        return self.autosave_path[0..self.autosave_path_len];
    }

    /// Writes the recovery copy NOW, rather than waiting for the interval.
    /// The menu item behind it is the user's own "save my work" gesture.
    pub fn requestAutosaveNow(self: *Editor) void {
        self.pushAction(.autosave);
    }

    /// True when the selected entity is an instance of a prefab — the
    /// condition for "Revert To Prefab" being worth a click.
    pub fn selectionIsPrefabInstance(self: *Editor) bool {
        const e = self.selection orelse return false;
        if (!self.world().isAlive(e)) return false;
        return self.prefabOf(e) != null;
    }

    /// Restores the recovery file over the current scene, if there is one.
    pub fn requestRecoverAutosave(self: *Editor) void {
        self.pushAction(.reload_scene);
    }

    /// Throws the recovery file away: the user decided the scene on disk is
    /// the truth. Queued like every act (it deletes a file).
    pub fn requestDiscardAutosave(self: *Editor) void {
        self.pushAction(.discard_autosave);
    }

    fn discardAutosave(self: *Editor) void {
        if (!self.autosave_recoverable) return;
        self.clearAutosave();
        self.log(.info, "discarded the autosave recovery file", .{});
    }

    // ── Hot reload ──────────────────────────────────────────────────────────

    /// The frame loop tells the editor the scene file changed on disk.
    ///
    /// The editor does NOT reload it on the spot: a reload replaces the world,
    /// and the user may have unsaved work. The change is recorded, the status
    /// bar says so, and the user decides (File → Reload From Disk).
    pub fn notifySceneChanged(self: *Editor) void {
        if (self.scene_changed_on_disk) return;
        self.scene_changed_on_disk = true;
        self.log(.warn, "the scene file changed on disk — File → Reload to take it", .{});
    }

    /// True when the file on disk is newer than what the editor has.
    pub fn sceneChangedOnDisk(self: *Editor) bool {
        return self.scene_changed_on_disk;
    }

    /// The mtime the editor has for the scene file, recorded at load and save.
    pub fn noteSceneMtime(self: *Editor) void {
        const io = std.Io.Threaded.global_single_threaded.io();
        const st = std.Io.Dir.cwd().statFile(io, self.scenePath(), .{}) catch return;
        self.scene_mtime_ns = st.mtime.nanoseconds;
        self.scene_changed_on_disk = false;
    }

    fn pushAction(self: *Editor, action: Action) void {
        if (self.actions_len >= self.actions.len) return;
        self.actions[self.actions_len] = action;
        self.actions_len += 1;
    }

    /// Replaces the selection with one object: it becomes the CURRENT object
    /// (the one the inspector binds to) and the only member of the set.
    pub fn select(self: *Editor, e: Entity) void {
        self.selection = e;
        self.pending_select = e;
    }

    /// Adds an object to the selection and makes it current — the Ctrl+click.
    ///
    /// The SET lives in the session model (`model.selected()`), which has had
    /// a multi-selection since M1: the editor simply was not using it, and
    /// kept a single entity of its own. Two selections is worse than none, so
    /// the editor's `selection` is now only the CURRENT object and the model
    /// holds the set.
    pub fn selectAdd(self: *Editor, e: Entity) void {
        self.selection = e;
        self.pending_select_add = e;
    }

    /// Is this entity in the selection?
    pub fn isSelected(self: *const Editor, e: Entity) bool {
        for (self.model.selected()) |s| {
            if (s.index == e.index and s.generation == e.generation) return true;
        }
        return false;
    }

    /// Empties the selection: the current object and the whole set.
    ///
    /// Both, because they are two different things: the current object is
    /// what the inspector binds to, and the set is what the hierarchy
    /// highlights. Clearing one and not the other leaves an editor that says
    /// "nothing is selected" and "four things are selected" at the same time.
    pub fn clearSelection(self: *Editor) void {
        self.cancelPickParent();
        self.selection = null;
        self.pending_select = null;
        self.pending_select_add = null;
        self.pending_clear_select = true;
    }

    /// How many objects are selected. The HUD says it, because a selection of
    /// five that looks like a selection of one is a lie the user cannot see
    /// through.
    pub fn selectedCount(self: *const Editor) usize {
        return self.model.selected().len;
    }

    /// The inspector's write path: the widget wrote into a local copy of the
    /// component, and this is the copy handed to the journal.
    ///
    /// When the entity is a prefab INSTANCE, the change is also recorded as an
    /// OVERRIDE — the sidecar's list of what the user changed on this
    /// instance, which is what "Revert to Prefab" later undoes.
    ///
    /// The recording is at COMPONENT granularity, not field granularity, and
    /// that is a deliberate limit: the inspector's widgets know which field
    /// they changed, but `queueSet` receives the whole struct. A component
    /// level override means a revert restores the whole component, which is
    /// the common case anyway (a drag on a colour, a drag on a size) and is
    /// never wrong — it restores the prefab's value for that component.
    pub fn queueSet(self: *Editor, e: Entity, comptime T: type, value: T) void {
        // A long-lived drag produces one of these per frame. Coalescing on the
        // same (entity, component) pair is what makes the whole drag ONE undo
        // act, and it happens in `Model.set`, so dropping the duplicate frames
        // here would only lose the last value.
        if (self.pending_len >= self.pending.len) {
            // Over full: replace the last slot rather than lose the newest
            // value. The alternative — dropping it — makes a drag silently stop
            // responding.
            self.pending_len -= 1;
        }
        const slot = &self.pending[self.pending_len];
        slot.entity = e;
        slot.component = ecs.components.componentId(T);
        const bytes = std.mem.asBytes(&value);
        slot.len = @intCast(bytes.len);
        @memcpy(slot.bytes[0..bytes.len], bytes);
        self.pending_len += 1;
        self.dirty = true;
    }

    pub fn beginRename(self: *Editor, e: Entity) void {
        const name = self.world().get(e, ecs.components.Name) orelse return;
        const s = name.slice();
        const n = @min(s.len, self.rename_buf.len - 1);
        @memcpy(self.rename_buf[0..n], s[0..n]);
        self.rename_buf[n] = 0;
        self.renaming = e;
        self.selection = e;
        self.pending_select = e;
    }

    pub fn commitRename(self: *Editor) void {
        // `renaming` stays set: `preFrame` is what turns it into an act, and it
        // needs to know which entity to write.
        if (self.renaming) |e| {
            self.pending_rename = true;
            self.pending_select = e;
            self.dirty = true;
        }
    }

    pub fn cancelRename(self: *Editor) void {
        self.renaming = null;
    }

    /// Every intent that allocates, drained OUTSIDE the frame guard. The order
    /// is fixed and deliberate: component writes first (they are the common
    /// case and the ones a structural change could invalidate), then the acts,
    /// then the selection — because `create` picks the new entity and the
    /// selection has to be applied after it exists.
    pub fn preFrame(self: *Editor) void {
        // New Project writes directories and encodes project.config; both
        // allocate, so the dialog only queues and the work happens here.
        self.new_project.tick();
        self.applyNewProject();
        self.applyOpenProjectScan();
        if (self.pending_save_layout) {
            self.pending_save_layout = false;
            self.writeLayout();
        }
        if (self.pending_save_mixer) {
            self.pending_save_mixer = false;
            self.saveMixer();
        }
        if (self.pending_load_layout) {
            self.pending_load_layout = false;
            self.loadLayout();
        }
        if (self.pending_open_len != 0) {
            const len = self.pending_open_len;
            self.pending_open_len = 0;
            self.openDocument(self.pending_open_path[0..len]);
        }

        if (self.pending_external_open) |path| {
            self.pending_external_open = null;
            defer self.allocator.free(path);
            // Config, argv and the process spawn all happen HERE, outside the
            // frame's no-allocation guard. A failed command is console output,
            // not a reason to lose the frame.
            const cfg = external.Config.fromEnv(self.allocator);
            if (external.openFile(self.allocator, cfg, path)) |_| {
                self.log(.success, "opened {s} in {s}", .{ path, cfg.get() });
            } else |err| {
                self.log(.err, "external editor '{s}' on {s}: {s}", .{ cfg.get(), path, @errorName(err) });
            }
        }

        // Ember stays authoritative: an outside editor may change the bytes,
        // but the editor decides when they enter a buffer. Only CLEAN panes
        // reload — an unsaved buffer wins over the file on disk.
        var pane_i: usize = 0;
        while (pane_i < self.pane_count) : (pane_i += 1) {
            const pane = self.pane_slots[pane_i] orelse continue;
            if (pane.path.len == 0) continue;

            if (self.stamps[pane_i] == null) {
                // First sight of this document in this slot: prime the
                // baseline, do not call it a change.
                self.stamps[pane_i] = external.stamp(pane.path);
                continue;
            }
            if (!external.changed(pane.path, self.stamps[pane_i])) continue;

            // Record what was seen even when the reload is refused, so one
            // disk change produces one decision instead of a per-frame retry.
            self.stamps[pane_i] = external.stamp(pane.path);
            if (pane.buffer.isDirty()) {
                self.log(.warn, "{s} changed on disk; keeping unsaved edits", .{pane.path});
                continue;
            }
            // loadFile reinitialises the pane, which frees its old path. A
            // borrowed `pane.path` would dangle inside that call, so keep an
            // owned copy for the duration of the reload.
            const saved_path = self.allocator.dupe(u8, pane.path) catch {
                self.log(.warn, "reload {s}: out of memory", .{pane.path});
                continue;
            };
            defer self.allocator.free(saved_path);
            const io = std.Io.Threaded.global_single_threaded.io();
            pane.loadFile(io, self.allocator, saved_path) catch |err| {
                self.log(.warn, "reload {s}: {s}", .{ saved_path, @errorName(err) });
                continue;
            };
            self.log(.info, "reloaded {s} (changed on disk)", .{saved_path});
        }

        if (self.pending_quick_open) {
            self.pending_quick_open = false;
            self.openQuickOpen();
        }
        if (self.pending_prefab_picker) {
            self.pending_prefab_picker = false;
            self.openPrefabPicker();
        }
        if (self.pending_close_pane) |index| {
            self.pending_close_pane = null;
            self.closePane(index);
        }
        if (self.pending_history_target) |target| {
            self.pending_history_target = null;
            const at = self.model.undoDepth();
            const n = if (target > at) self.model.redoTo(target) else self.model.revertTo(target);
            // A history jump can retire the entity the inspector was showing.
            self.pruneSelection();
            self.log(.info, "history: moved {d} act(s) to {d}", .{ n, target });
        }
        if (self.assets.want_refresh) self.assets.refresh();

        self.applyPendingSets();

        if (self.pending_add_component) |id| {
            self.pending_add_component = null;
            if (self.selection) |e| self.addComponent(e, id);
            // `addComponent` consumes the preset; this clears it when the add
            // was skipped because nothing is selected.
            self.pending_light_preset = .none;
        }
        if (self.pending_add_component_list) {
            self.pending_add_component_list = false;
            if (self.selection) |e| self.openComponentPicker(e);
        }
        if (self.pending_remove_component) |id| {
            self.pending_remove_component = null;
            if (self.selection) |e| self.removeComponent(e, id);
        }
        if (self.pending_reset_component) |id| {
            self.pending_reset_component = null;
            if (self.selection) |e| self.resetComponent(e, id);
        }
        if (self.pending_new_script) {
            self.pending_new_script = false;
            self.createScriptAndAttach();
        }
        if (self.pending_script_path_len != 0) {
            const len = self.pending_script_path_len;
            self.pending_script_path_len = 0;
            const target = self.pending_script_entity orelse self.selection;
            self.pending_script_entity = null;
            if (target) |e| self.attachScriptByPath(self.pending_script_path[0..len], e);
        }

        if (self.pending_rename) {
            self.pending_rename = false;
            if (self.renaming) |e| self.applyRename(e);
            self.renaming = null;
        }

        if (self.pending_detach) {
            self.pending_detach = false;
            if (self.selection) |e| self.detachParent(e);
        }
        if (self.pending_reparent_child) |child| {
            self.pending_reparent_child = null;
            if (self.pending_reparent_parent) |parent| {
                self.pending_reparent_parent = null;
                self.reparent(child, parent);
            }
        }

        var i: usize = 0;
        while (i < self.actions_len) : (i += 1) {
            switch (self.actions[i]) {
                .create => self.createEntity(),
                .duplicate => self.duplicateSelected(),
                .delete => self.deleteSelected(),
                .save => self.saveScene(),
                .open => self.openScene(),
                .new_scene => self.newScene(),
                .undo => self.undo(),
                .redo => self.redo(),
                .spawn_sprite => self.spawnSpriteFromAsset(),
                .begin_play => self.beginPlay(),
                .end_play => self.endPlay(),
                .create_prefab => self.createPrefab(),
                .instantiate_prefab => self.instantiatePrefab(),
                .revert_prefab => self.revertPrefab(),
                .autosave => self.performAutosave(),
                .discard_autosave => self.discardAutosave(),
                .reload_scene => self.reloadScene(),
            }
        }
        self.actions_len = 0;

        // "Save & Continue" resolves here, after the queued save has run. If
        // the write failed (or the modal was dismissed while saving) the scene
        // is NOT replaced — losing edits after the user asked to keep them is
        // worse than leaving the confirmation open.
        if (self.confirm_after_save) {
            self.confirm_after_save = false;
            if (self.dirty) {
                // The write failed: reopen the choice instead of discarding
                // edits the user explicitly asked to keep.
                self.log(.err, "save failed — the scene was not replaced", .{});
                self.confirm_open = true;
                self.confirm_action = .none;
            } else {
                self.dispatchConfirmed();
            }
        }

        if (self.pending_select) |e| {
            self.pending_select = null;
            if (self.world().isAlive(e)) {
                self.model.select(e) catch {};
            }
        }
        if (self.pending_select_add) |e| {
            self.pending_select_add = null;
            if (self.world().isAlive(e)) {
                self.model.addSelection(e) catch {};
            }
        }
        if (self.pending_clear_select) {
            self.pending_clear_select = false;
            self.model.clearSelection();
        }
        if (self.marquee_pending) {
            self.marquee_pending = false;
            // The marquee REPLACES the selection: a box is a statement about
            // what is selected, not an addition to what was.
            self.model.setSelection(self.marquee[0..self.marquee_len]) catch {};
        }
    }

    fn applyPendingSets(self: *Editor) void {
        var i: usize = 0;
        while (i < self.pending_len) : (i += 1) {
            const slot = &self.pending[i];
            self.setById(slot.entity, slot.component, slot.bytes[0..slot.len]);
            // A change to a prefab INSTANCE is also an override: the sidecar
            // records it, and "Revert to Prefab" is what undoes it.
            self.recordOverride(slot.entity, slot.component);
        }
        self.pending_len = 0;
    }

    /// Records that a component of an instance was changed.
    ///
    /// The record is per-COMPONENT, and the value stored is the component's
    /// WHOLE value as text — the shape `zson` writes it in. A revert then
    /// decodes that text back into the component, which restores the prefab's
    /// value for the whole component.
    ///
    /// The value is read AFTER the change was applied, so it is the value the
    /// user actually set — and the sidecar replaces an earlier record for the
    /// same component, so a drag that produced thirty frames leaves ONE
    /// record with the final value.
    fn recordOverride(self: *Editor, e: Entity, component_id: u16) void {
        const sid = self.world().sceneIdOf(e);
        if (sid == 0) return;
        if (self.prefabs.instanceOf(sid) == null) return; // not an instance

        const id: ecs.components.ComponentId = component_id;
        const name = ecs.components.nameOf(id);

        // The component's value, as text. A component the entity does not have
        // (it was just removed) has no value to record.
        var out: std.Io.Writer.Allocating = .init(self.allocator);
        defer out.deinit();
        inline for (ecs.components.entries, 0..) |_, i| {
            if (i == component_id) {
                const arch = self.world().archetypeAt(self.world().archIndexOf(e) orelse return);
                const row = self.world().rowOf(e);
                const col = arch.findColumn(id) orelse return;
                const bytes = arch.columnBytes(col, row);
                ecs.zson.encodeComponentValue(id, &out.writer, self.world(), bytes) catch return;
            }
        }
        const value = out.toOwnedSlice() catch return;
        defer self.allocator.free(value);

        self.prefabs.setOverride(sid, name, "*", value) catch return;
        self.saveSidecar();
    }

    /// The runtime-type → comptime-type dispatch. The registry is the only
    /// place that knows the mapping, so this walks it rather than keeping a
    /// second table that could drift.
    fn setById(self: *Editor, e: Entity, id: u16, bytes: []const u8) void {
        inline for (ecs.components.entries, 0..) |entry, i| {
            if (i == id) {
                const T = entry.type;
                if (bytes.len < @sizeOf(T)) return;
                if (self.world().get(e, T) == null) return;
                var value: T = undefined;
                @memcpy(std.mem.asBytes(&value), bytes[0..@sizeOf(T)]);
                self.model.set(T, e, value) catch |err| {
                    self.log(.err, "set {s}: {s}", .{ entry.name, @errorName(err) });
                };
                // The journal stores bytes; the solver needs a body rebuild.
                if (comptime T == ecs.components.Transform or
                    T == ecs.components.RigidBody2D or
                    T == ecs.components.Collider2D or
                    T == ecs.components.CollisionLayers)
                {
                    self.world_geometry_dirty = true;
                }
            }
        }
    }

    fn addComponent(self: *Editor, e: Entity, id: u16) void {
        inline for (ecs.components.entries, 0..) |entry, i| {
            if (i == id) {
                const T = entry.type;
                var value: T = undefined;
                ecs.components.writeDefault(id, std.mem.asBytes(&value));
                self.applyLightPreset(T, &value);
                self.model.add(e, value) catch |err| {
                    self.log(.err, "add {s}: {s}", .{ entry.name, @errorName(err) });
                    return;
                };
                self.log(.info, "added {s}", .{entry.name});
                self.dirty = true;
            }
        }
    }

    /// Fold the queued preset into the value BEFORE it is added, so the undo
    /// entry is one "add torch" act rather than an add plus a follow-up set.
    fn applyLightPreset(self: *Editor, comptime T: type, value: *T) void {
        const preset = self.pending_light_preset;
        self.pending_light_preset = .none;
        switch (preset) {
            .none => {},
            .torch => if (T == ecs.components.PointLight2D) {
                value.base.color = .{ 1.0, 0.72, 0.35, 1 };
                value.base.energy = 1.6;
                value.radius = 220;
            },
            .campfire => if (T == ecs.components.PointLight2D) {
                value.base.color = .{ 1.0, 0.45, 0.12, 1 };
                value.base.energy = 2.2;
                value.radius = 150;
            },
            .moon => if (T == ecs.components.DirectionalLight2D) {
                value.base.color = .{ 0.55, 0.68, 1.0, 1 };
                value.base.energy = 0.35;
                value.base.cast_shadows = false;
                value.angle = -0.7;
                value.height = 0.75;
            },
        }
    }

    fn removeComponent(self: *Editor, e: Entity, id: u16) void {
        inline for (ecs.components.entries, 0..) |entry, i| {
            if (i == id) {
                const T = entry.type;
                self.model.remove(T, e) catch |err| {
                    self.log(.err, "remove {s}: {s}", .{ entry.name, @errorName(err) });
                    return;
                };
                self.log(.info, "removed {s}", .{entry.name});
                self.dirty = true;
            }
        }
    }

    fn openComponentPicker(self: *Editor, e: Entity) void {
        self.component_picker_entity = e;
        self.component_picker_open = true;
        @memset(&self.component_picker_query, 0);
        // The picker lists behaviours too, so its script list has to be
        // current: the list is scanned HERE, outside the frame, not while the
        // modal is drawing.
        self.refreshScriptFiles();
    }

    // ── Scripts ─────────────────────────────────────────────────────────────

    pub fn setScriptDir(self: *Editor, dir: []const u8) void {
        const n = @min(dir.len, self.new_script_dir.len - 1);
        @memcpy(self.new_script_dir[0..n], dir[0..n]);
        self.new_script_dir[n] = 0;
        self.new_script_dir_len = n;
    }

    pub fn newScriptDir(self: *const Editor) []const u8 {
        if (self.new_script_dir_len == 0) return "scripts";
        return self.new_script_dir[0..self.new_script_dir_len];
    }

    /// How many behaviours the project declares. The scene's `Script {script:
    /// N}` is 1-based, so this is also the largest legal index.
    pub fn behaviorCount(self: *const Editor) usize {
        const cfg = self.project_config orelse return 0;
        return cfg.scripts.behavior.len;
    }

    /// The path a component's behaviour index names, or "" when the index is
    /// 0 / outside the project's table. The INSPECTOR shows this instead of a
    /// meaningless number, which is the whole point of the table.
    pub fn behaviorPath(self: *const Editor, index: u32) []const u8 {
        if (index == 0) return "";
        const cfg = self.project_config orelse return "";
        const i = index - 1;
        if (i >= cfg.scripts.behavior.len) return "";
        return cfg.scripts.behavior[i];
    }

    /// Drag a `.lua` onto an entity, or click a script in the picker. The path
    /// is copied now; the config write, the compile and the component add all
    /// happen in `preFrame`.
    pub fn requestAttachScript(self: *Editor, path: []const u8, e: Entity) void {
        const n = @min(path.len, self.pending_script_path.len - 1);
        @memcpy(self.pending_script_path[0..n], path[0..n]);
        self.pending_script_path[n] = 0;
        self.pending_script_path_len = n;
        self.pending_script_entity = e;
    }

    /// Open the "New Behaviour Script" dialog. `dir` is where the file will be
    /// written (the Project browser passes its current folder; the Inspector
    /// passes `scripts`).
    pub fn requestNewScript(self: *Editor, dir: []const u8, e: ?Entity) void {
        self.setScriptDir(if (dir.len > 0) dir else "scripts");
        @memset(&self.new_script_name, 0);
        self.new_script_entity = e orelse self.selection;
        self.new_script_open = true;
    }

    /// The dialog's Create button. It validates and queues the work; the file
    /// write and the component add are not allowed inside the frame.
    pub fn beginCreateScript(self: *Editor) void {
        const raw = std.mem.trim(u8, std.mem.sliceTo(&self.new_script_name, 0), " \t");
        var clean_buf: [64]u8 = undefined;
        const clean = sanitizeScriptName(&clean_buf, raw);
        if (clean.len == 0) {
            self.log(.warn, "script name: use letters, digits and underscores", .{});
            return;
        }
        @memset(&self.new_script_name, 0);
        @memcpy(self.new_script_name[0..clean.len], clean);
        self.pending_new_script = true;
        self.new_script_open = false;
    }

    /// The project config the behaviour table lives in. If the project has no
    /// `project.config` yet, the first script creates one from defaults: a
    /// project without a config cannot declare a behaviour, and silently
    /// attaching a script nobody can run is worse than writing the file that
    /// makes it runnable.
    fn ensureProjectConfig(self: *Editor) ?*engine.project.config.Config {
        if (self.project_config) |cfg| return cfg;
        const cfg = self.allocator.create(engine.project.config.Config) catch return null;
        cfg.* = .{};
        engine.project.config.save(cfg, engine.project.config.default_path) catch |err| {
            self.log(.err, "project.config: {s}", .{@errorName(err)});
        };
        self.project_config = cfg;
        self.log(.info, "created {s}", .{engine.project.config.default_path});
        return cfg;
    }

    /// Makes `path` a declared behaviour and returns its 1-based index. An
    /// existing entry is reused, so dragging the same script twice does not
    /// grow the table. The config is written immediately: the index is only
    /// meaningful if the runtime reads the same list.
    fn ensureBehaviorPath(self: *Editor, path: []const u8) ?u32 {
        const cfg = self.ensureProjectConfig() orelse {
            self.log(.err, "cannot attach '{s}': no project config", .{path});
            return null;
        };
        for (cfg.scripts.behavior, 0..) |p, i| {
            if (std.mem.eql(u8, p, path)) return @intCast(i + 1);
        }
        if (cfg.scripts.behavior.len >= engine.project.config.max_behavior_scripts) {
            self.log(.err, "too many behaviour scripts (max {d})", .{engine.project.config.max_behavior_scripts});
            return null;
        }
        const alloc = cfg.allocator();
        const next = alloc.alloc([]const u8, cfg.scripts.behavior.len + 1) catch return null;
        @memcpy(next[0..cfg.scripts.behavior.len], cfg.scripts.behavior);
        next[cfg.scripts.behavior.len] = alloc.dupe(u8, path) catch return null;
        cfg.scripts.behavior = next;
        cfg.markDirty();
        engine.project.config.save(cfg, engine.project.config.default_path) catch |err| {
            self.log(.err, "project.config: {s}", .{@errorName(err)});
            return null;
        };
        return @intCast(cfg.scripts.behavior.len);
    }

    /// Compiles `path` into the live behaviour table at `index`. A compile
    /// error is reported and leaves the component attached to an index the
    /// project declares but the running VM does not know — which is exactly
    /// what the runtime does with a broken script, so Play behaves the same.
    fn loadBehavior(self: *Editor, path: []const u8, index: u32) void {
        const b = self.behaviors orelse return;
        const io = std.Io.Threaded.global_single_threaded.io();
        const bytes = std.Io.Dir.cwd().readFileAlloc(io, path, self.allocator, .limited(engine.assets.script_asset.default_max_bytes)) catch |err| {
            self.log(.err, "script '{s}': {s}", .{ path, @errorName(err) });
            return;
        };
        defer self.allocator.free(bytes);
        const v = engine.assets.script_asset.validate(bytes, engine.assets.script_asset.default_max_bytes) catch |err| {
            self.log(.err, "script '{s}' rejected: {s}", .{ path, @errorName(err) });
            return;
        };
        const id = b.load(path, v.source) catch |err| {
            self.log(.err, "script '{s}' failed to compile: {s}", .{ path, @errorName(err) });
            return;
        };
        b.setBehaviorId(index, id);
    }

    /// Writes the behaviour index into the entity's `Script` component, adding
    /// the component if it is not there yet. This is the editor-side half of
    /// what the runtime's scene loader does: the component stores the project
    /// index, and `behaviors.attach` resolves it at Play.
    fn attachBehavior(self: *Editor, e: Entity, index: u32) void {
        if (index == 0) return;
        const w = self.world();
        if (!w.isAlive(e)) return;
        if (w.get(e, ecs.components.Script) != null) {
            self.model.set(ecs.components.Script, e, .{ .script = index }) catch |err| {
                self.log(.err, "set Script: {s}", .{@errorName(err)});
                return;
            };
        } else {
            self.model.add(e, ecs.components.Script{ .script = index }) catch |err| {
                self.log(.err, "add Script: {s}", .{@errorName(err)});
                return;
            };
        }
        self.dirty = true;
        self.insp_open[ecs.components.componentId(ecs.components.Script)] = true;
        self.log(.success, "attached {s}", .{self.behaviorPath(index)});
    }

    fn attachScriptByPath(self: *Editor, path: []const u8, e: Entity) void {
        const index = self.ensureBehaviorPath(path) orelse return;
        self.loadBehavior(path, index);
        self.attachBehavior(e, index);
    }

    /// The New Script dialog's queued half: write the template, declare it in
    /// the project, load it, attach it, and open it in the code pane — the
    /// same four steps Unity's Create ▸ Behaviour Script performs.
    fn createScriptAndAttach(self: *Editor) void {
        const name = std.mem.sliceTo(&self.new_script_name, 0);
        if (name.len == 0) return;
        const dir = self.newScriptDir();
        var path_buf: [240]u8 = undefined;
        const path = std.fmt.bufPrint(&path_buf, "{s}/{s}.lua", .{ dir, name }) catch {
            self.log(.err, "script path too long", .{});
            return;
        };
        const io = std.Io.Threaded.global_single_threaded.io();
        std.Io.Dir.cwd().createDirPath(io, dir) catch {};
        const exists = blk: {
            _ = std.Io.Dir.cwd().statFile(io, path, .{}) catch break :blk false;
            break :blk true;
        };
        if (exists) {
            self.log(.err, "'{s}' already exists", .{path});
            return;
        }
        std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = script_template }) catch |err| {
            self.log(.err, "cannot write '{s}': {s}", .{ path, @errorName(err) });
            return;
        };
        self.log(.success, "created {s}", .{path});

        const index = self.ensureBehaviorPath(path) orelse return;
        self.loadBehavior(path, index);
        if (self.new_script_entity orelse self.selection) |e| self.attachBehavior(e, index);
        self.new_script_entity = null;
        self.openDocument(path);
    }

    fn resetComponent(self: *Editor, e: Entity, id: u16) void {
        inline for (ecs.components.entries, 0..) |entry, i| {
            if (i == id) {
                const T = entry.type;
                var value: T = undefined;
                ecs.components.writeDefault(id, std.mem.asBytes(&value));
                self.model.set(T, e, value) catch |err| {
                    self.log(.err, "reset {s}: {s}", .{ entry.name, @errorName(err) });
                    return;
                };
                self.dirty = true;
                self.log(.info, "reset {s}", .{entry.name});
            }
        }
    }

    // ── Re-parenting ────────────────────────────────────────────────────────

    /// Edit → "Set Parent" mode. Clicking an entity in the hierarchy now
    /// re-parents under it instead of selecting it. A second click of the
    /// button (or Escape) leaves the mode.
    pub fn requestSetParent(self: *Editor) void {
        if (self.selection == null) {
            self.log(.warn, "select an entity first", .{});
            return;
        }
        self.pick_parent = !self.pick_parent;
        if (self.pick_parent) self.log(.info, "pick parent: click an entity in the hierarchy", .{});
    }

    pub fn cancelPickParent(self: *Editor) void {
        self.pick_parent = false;
    }

    /// Handles a hierarchy click while the pick-parent mode is on. Returns the
    /// entity the click landed on when the caller should treat it as a
    /// selection, false-ish otherwise — the hierarchy asks this BEFORE it does
    /// its own select, so the one event has exactly one meaning.
    pub fn pickParentClick(self: *Editor, e: Entity) bool {
        if (!self.pick_parent) return true; // not in pick mode: caller selects
        self.pick_parent = false;
        const child = self.selection orelse return false;
        if (child.index == e.index and child.generation == e.generation) {
            self.log(.warn, "an entity cannot be its own parent", .{});
            return false;
        }
        self.pending_reparent_child = child;
        self.pending_reparent_parent = e;
        return false;
    }

    /// Moves `child` under `parent`. Guarded against cycles: making a parent a
    /// descendant of its own child would trap the transform solver in a loop,
    /// so a chain walk rejects it first.
    fn reparent(self: *Editor, child: Entity, parent: Entity) void {
        const w = self.world();
        if (!w.isAlive(child) or !w.isAlive(parent)) return;

        // The cycle walk is bounded, like `depthOf`: a bad scene must not hang
        // the editor while fixing itself.
        var cur = parent;
        var hops: usize = 0;
        while (hops < 256) : (hops += 1) {
            if (cur.index == child.index and cur.generation == child.generation) {
                self.log(.err, "cannot re-parent under a descendant", .{});
                return;
            }
            const p = w.get(cur, ecs.components.Parent) orelse break;
            if (!w.isAlive(p.parent)) break;
            cur = p.parent;
        }

        const link = ecs.components.Parent{ .parent = parent };
        if (w.get(child, ecs.components.Parent) != null) {
            self.model.set(ecs.components.Parent, child, link) catch |err| {
                self.log(.err, "re-parent: {s}", .{@errorName(err)});
                return;
            };
        } else {
            self.model.add(child, link) catch |err| {
                self.log(.err, "re-parent: {s}", .{@errorName(err)});
                return;
            };
        }
        self.dirty = true;
        if (w.get(parent, ecs.components.Name)) |n| {
            self.log(.info, "made child of {s}", .{n.slice()});
        } else {
            self.log(.info, "made child of entity {d}", .{parent.index});
        }
    }

    /// Removes the Parent link; the entity becomes a root.
    pub fn requestDetach(self: *Editor) void {
        self.pending_detach = true;
    }

    fn detachParent(self: *Editor, e: Entity) void {
        self.model.remove(ecs.components.Parent, e) catch |err| {
            self.log(.err, "detach: {s}", .{@errorName(err)});
            return;
        };
        self.dirty = true;
        self.log(.info, "detached from its parent", .{});
    }

    // ── Spawn Sprite (the browser → scene path) ─────────────────────────────

    /// The act behind "Spawn Sprite" in the asset browser: load the image,
    /// pack it into the atlas, upload, and educate an entity that draws it.
    ///
    /// This is the SAME path the Lua API uses (`sprite.set_image` in
    /// bindings.zig), for one reason: two ways of getting pixels to the GPU
    /// means two ways for them to disagree.
    ///
    /// Runs in `preFrame` — the decode and the upload allocate, and this runs
    /// outside the frame's allocation guard. `Model.spawn` is what journals,
    /// so the spawn itself is undoable like every other edit.
    fn spawnSpriteFromAsset(self: *Editor) void {
        const bridge = self.bridge orelse {
            self.log(.warn, "no render bridge — sprites come from --headless's world only", .{});
            return;
        };
        // The drop target is consumed at entry: a failed spawn must not lose
        // it (the act queued a child under a specific entity), but a LATER
        // plain spawn must not inherit it either.
        const parent_target = self.pending_sprite_under;
        self.pending_sprite_under = null;
        const path = std.mem.sliceTo(self.sprite_asset[0..self.sprite_asset_len], 0);
        if (path.len == 0) return;
        defer self.sprite_asset_len = 0;

        // Load + decode through the same pipeline the game uses.
        const slot = bridge.assets.getOrLoad(path) catch |err| {
            self.log(.err, "load '{s}': {s}", .{ path, @errorName(err) });
            return;
        };
        const payload = bridge.assets.get(.{ .id = slot, .generation = 0 }) orelse {
            self.log(.err, "load '{s}': not loaded", .{path});
            return;
        };
        const image: *const engine.assets.Image = @ptrCast(@alignCast(payload));

        // The atlas director: created lazily on the first image. The handle is
        // opaque on purpose — only the backend resolves it.
        const atlas = bridge.atlas.* orelse blk: {
            const a = bridge.renderer.createAtlasManager(atlas_side, atlas_side) orelse {
                self.log(.err, "could not create the atlas manager", .{});
                return;
            };
            bridge.atlas.* = a;
            break :blk a;
        };

        const update = bridge.renderer.updateImageInAtlas(atlas, path, image.width, image.height, image.pixels) orelse {
            self.log(.err, "pack '{s}': too big for an atlas page or bad handle", .{path});
            return;
        };
        const texture = bridge.renderer.refreshAtlas(atlas) orelse {
            self.log(.err, "upload '{s}': atlas refresh failed", .{path});
            return;
        };

        // The handle is an index + 1 (0 = "none"), the convention bindings.zig
        // documents. Checked, not truncating: a 256th texture drawing the wrong
        // page silently is the worst possible failure mode of a u8 field.
        const texture_index = @intFromPtr(texture) - 1;
        if (texture_index > std.math.maxInt(u8)) {
            self.log(.err, "atlas texture table is full", .{});
            return;
        }

        // The entity: named after the file, sprite sized to the image but
        // capped so a 4K texture does not fill the whole viewport.
        var name_buf: [ecs.components.Name.max_len + 8]u8 = undefined;
        const stem = if (std.mem.lastIndexOfScalar(u8, path, '/')) |slash| path[slash + 1 ..] else path;
        const name = std.fmt.bufPrint(&name_buf, "{s}", .{stem}) catch stem;

        var size = ecs.components.Vec2{
            .x = @floatFromInt(image.width),
            .y = @floatFromInt(image.height),
        };
        const max_px: f32 = 512;
        const longest = @max(size.x, size.y);
        if (longest > max_px) {
            const s = max_px / longest;
            size.x *= s;
            size.y *= s;
        }

        const e = self.model.spawn(.{
            ecs.components.Name.init(name),
            ecs.components.Transform{ .position = .{ .x = 0, .y = 0 } },
            ecs.components.Sprite{
                .atlas = @intCast(texture_index),
                .uv = .{ update.uv[0], update.uv[1], update.uv[2], update.uv[3] },
                .size = size,
                .tint = .{ 1, 1, 1, 1 },
            },
        }) catch |err| {
            self.log(.err, "spawn sprite: {s}", .{@errorName(err)});
            return;
        };
        self.dirty = true;
        self.selection = e;
        self.pending_select = e;
        self.log(.success, "spawned sprite '{s}' ({d}×{d})", .{ name, image.width, image.height });
        // The drop-on-entity flow finishes here: the new sprite becomes a
        // child of what it was dropped on. Called directly (not queued) — this
        // IS preFrame work already, running outside the frame guard.
        if (parent_target) |parent| self.reparent(e, parent);
    }

    // ── Tree open state ─────────────────────────────────────────────────────

    pub fn treeOpen(self: *const Editor, e: Entity) bool {
        if (e.index >= self.tree_open.len) return true;
        return self.tree_open[e.index];
    }

    pub fn toggleTree(self: *Editor, e: Entity) void {
        if (e.index >= self.tree_open.len) return;
        self.tree_open[e.index] = !self.tree_open[e.index];
    }

    pub fn setAllTreeOpen(self: *Editor, open: bool) void {
        @memset(&self.tree_open, open);
    }

    /// Opens every ancestor of `e`, so the hierarchy can reveal an entity that
    /// was selected in the viewport even when its parent was folded. Bounded
    /// like every `Parent` walk in the editor.
    pub fn openTreePath(self: *Editor, e: Entity) void {
        var cur = e;
        var hops: usize = 0;
        while (hops < 32) : (hops += 1) {
            const p = self.world().get(cur, ecs.components.Parent) orelse return;
            if (!self.world().isAlive(p.parent)) return;
            if (p.parent.index < self.tree_open.len) self.tree_open[p.parent.index] = true;
            cur = p.parent;
        }
    }

    fn applyRename(self: *Editor, e: Entity) void {
        const text = std.mem.sliceTo(&self.rename_buf, 0);
        if (text.len == 0) return;
        self.model.set(ecs.components.Name, e, ecs.components.Name.init(text)) catch |err| {
            self.log(.err, "rename: {s}", .{@errorName(err)});
            return;
        };
        self.log(.info, "renamed to \"{s}\"", .{text});
    }

    // ── Acts ────────────────────────────────────────────────────────────────

    fn createEntity(self: *Editor) void {
        const e = self.model.spawn(.{
            ecs.components.Name.init("Entity"),
            ecs.components.Transform{},
        }) catch |err| {
            self.log(.err, "create failed: {s}", .{@errorName(err)});
            return;
        };
        self.log(.info, "created entity {d}", .{e.index});
        self.dirty = true;
        self.selection = e;
        self.pending_select = e;
    }

    /// A copy of the selection that is safe to hand to the physics solver: the
    /// body and shape handles are NOT copied. A duplicated `RigidBody2D` that
    /// still points at the original's body would make two components own one
    /// solver body, and the first `sync` would move the copy to wherever the
    /// original was.
    fn duplicateSelected(self: *Editor) void {
        const src = self.selection orelse return;
        const w = self.world();
        if (!w.isAlive(src)) return;

        const dst = self.model.spawn(.{}) catch |err| {
            self.log(.err, "duplicate failed: {s}", .{@errorName(err)});
            return;
        };

        if (w.get(src, ecs.components.Name)) |n| {
            var copy: [ecs.components.Name.max_len + 8]u8 = undefined;
            const made = std.fmt.bufPrint(&copy, "{s} copy", .{n.slice()}) catch copy[0..0];
            self.model.add(dst, ecs.components.Name.init(made)) catch {};
        }
        if (w.get(src, ecs.components.Transform)) |tr| {
            var t = tr.*;
            t.position.x += 16;
            t.position.y += 16;
            t.capturePrevious();
            self.model.add(dst, t) catch {};
        }
        if (w.get(src, ecs.components.Sprite)) |s| self.model.add(dst, s.*) catch {};
        if (w.get(src, ecs.components.Velocity)) |v| self.model.add(dst, v.*) catch {};
        if (w.get(src, ecs.components.Camera2D)) |c| self.model.add(dst, c.*) catch {};
        if (w.get(src, ecs.components.Timer)) |t| self.model.add(dst, t.*) catch {};
        if (w.get(src, ecs.components.RigidBody2D)) |rb| {
            var copy = rb.*;
            copy.body = ecs.components.RigidBody2D.invalid_body;
            copy.generation = 0;
            self.model.add(dst, copy) catch {};
        }
        if (w.get(src, ecs.components.Collider2D)) |col| {
            var copy = col.*;
            copy.shape = ecs.components.Collider2D.invalid_shape;
            copy.generation = 0;
            self.model.add(dst, copy) catch {};
        }
        if (w.get(src, ecs.components.CollisionLayers)) |cl| self.model.add(dst, cl.*) catch {};

        self.log(.info, "duplicated entity {d}", .{src.index});
        self.dirty = true;
        self.selection = dst;
        self.pending_select = dst;
    }

    fn deleteSelected(self: *Editor) void {
        const e = self.selection orelse return;
        if (!self.world().isAlive(e)) return;
        self.model.despawn(e) catch |err| {
            self.log(.err, "delete failed: {s}", .{@errorName(err)});
            return;
        };
        self.log(.info, "deleted entity {d}", .{e.index});
        self.dirty = true;
        // A pending "pick parent" holds this same handle; leaving it armed
        // made hierarchy.zig dereference a null selection next frame.
        self.cancelPickParent();
        self.selection = null;
        self.pending_select = null;
        // The model's selection is its own list, and a handle that names a
        // destroyed row is a selection nothing can act on.
        self.model.clearSelection();
    }

    fn undo(self: *Editor) void {
        if (self.model.undo()) |label| {
            // Undo changes the document: the file on disk is now older than the
            // world, which is exactly what the unsaved marker means.
            self.dirty = true;
            self.log(.info, "undo {s}", .{label});
            self.pruneSelection();
        } else {
            self.log(.warn, "nothing to undo", .{});
        }
    }

    fn redo(self: *Editor) void {
        if (self.model.redo()) |label| {
            self.dirty = true;
            self.log(.info, "redo {s}", .{label});
            self.pruneSelection();
        } else {
            self.log(.warn, "nothing to redo", .{});
        }
    }

    fn pruneSelection(self: *Editor) void {
        if (self.selection) |e| {
            if (!self.world().isAlive(e)) self.selection = null;
        }
    }

    // ── Files ──────────────────────────────────────────────────────────────

    /// A recovered autosave is consumed, not a permanent second copy of the
    /// scene. Leaving it on disk kept offering "Recover Unsaved Work…" forever,
    /// and a second click silently overwrote later work.
    fn clearAutosave(self: *Editor) void {
        if (!self.autosave_recoverable) return;
        const io = std.Io.Threaded.global_single_threaded.io();
        std.Io.Dir.cwd().deleteFile(io, self.autosavePath()) catch |err| {
            self.log(.warn, "could not delete consumed autosave: {s}", .{@errorName(err)});
        };
        self.autosave_recoverable = false;
    }

    fn saveScene(self: *Editor) void {
        // During Play the world IS the played one: saving it would write
        // gameplay mutations into the scene. Stop first.
        if (self.play != .stopped) {
            self.log(.warn, "save is disabled while playing — Stop first", .{});
            return;
        }
        // The tiles are not in the zson document ✓: save the `.tilemap` asset
        // FIRST, then the scene that names it. The layer actor is re-synced so
        // its `data_path` follows a Save-As to a different scene file.
        if (self.tilemap) |panel| {
            if (self.bridge) |br| {
                panel.syncLayer(self.world(), self.scenePath()) catch |err| {
                    self.log(.err, "tilemap layer: {s}", .{@errorName(err)});
                };
                const tiles = panel.saveData(self.allocator, br.assets) catch |err| blk: {
                    self.log(.err, "tilemap save ({s}): {s}", .{ panel.dataPath(), @errorName(err) });
                    break :blk null;
                };
                if (tiles) |n| self.log(.info, "saved {d} tiles to {s}", .{ n, panel.dataPath() });
            } else self.log(.warn, "tilemap not saved: no asset manager wired", .{});
        }

        const bytes = ecs.zson.encodeToString(self.world(), self.allocator) catch |err| {
            self.log(.err, "encode failed: {s}", .{@errorName(err)});
            return;
        };
        defer self.allocator.free(bytes);

        const io = std.Io.Threaded.global_single_threaded.io();
        std.Io.Dir.cwd().writeFile(io, .{ .sub_path = self.scenePath(), .data = bytes }) catch |err| {
            self.log(.err, "cannot write {s}: {s}", .{ self.scenePath(), @errorName(err) });
            return;
        };
        self.dirty = false;
        self.clearAutosave();
        self.noteSceneMtime();
        self.log(.success, "saved {s} ({d} bytes, {d} entities)", .{ self.scenePath(), bytes.len, self.model.entityCount() });
    }

    fn openScene(self: *Editor) void {
        if (self.play != .stopped) {
            self.log(.warn, "cannot open a scene while playing — Stop first", .{});
            return;
        }
        const io = std.Io.Threaded.global_single_threaded.io();
        const bytes = std.Io.Dir.cwd().readFileAlloc(io, self.openPath(), self.allocator, .limited(8 << 20)) catch |err| {
            self.log(.err, "cannot read {s}: {s}", .{ self.openPath(), @errorName(err) });
            return;
        };
        defer self.allocator.free(bytes);

        const w = self.world();
        const before = w.entityCount();
        ecs.zson.replace(w, bytes) catch |err| {
            // `replace` never leaves a half-loaded world: the engine rebuilds
            // in place and reports failure instead of keeping the pieces.
            self.log(.err, "cannot load {s}: {s}", .{ self.openPath(), @errorName(err) });
            return;
        };

        // The archetypes are fresh, so the guarantees the editor made to the
        // subsystems are re-established here rather than assumed.
        self.reassertWorldInvariants();

        // The world is new; the tile store is not. Bind it to the opened
        // scene's layer actor and load THAT scene's tiles from disk.
        if (self.tilemap) |panel| {
            if (self.bridge) |br| {
                panel.syncLayer(w, self.openPath()) catch |err| {
                    self.log(.err, "tilemap layer: {s}", .{@errorName(err)});
                };
                const tiles = panel.loadData(br.assets) catch |err| blk: {
                    self.log(.warn, "tilemap load ({s}): {s} — keeping the current tiles", .{ panel.dataPath(), @errorName(err) });
                    break :blk null;
                };
                if (tiles) |n| self.log(.info, "loaded {d} tiles from {s}", .{ n, panel.dataPath() });
            } else self.log(.warn, "tilemap not loaded: no asset manager wired", .{});
        }

        // Save from now on writes the document that was opened. An Open that
        // leaves Save pointing at the previous file is how an editor silently
        // forks a project into two scenes nobody can tell apart.
        self.setPath(&self.scene_path, &self.scene_path_len, self.openPath());

        // The sidecar and the recovery file follow the scene: they belong to
        // the document that was just opened, not to the one before it.
        self.rebuildRecoveryPaths();

        self.model.clearHistory();
        self.model.clearSelection();
        self.selection = null;
        self.pending_select = null;
        self.scene_replaced = true;
        self.dirty = false;
        self.noteSceneMtime();
        self.log(.success, "opened {s} ({d} → {d} entities)", .{ self.openPath(), before, w.entityCount() });
    }

    /// File → New Scene. A DOCUMENT operation, not an undoable edit: the history
    /// belongs to the scene that is being replaced, so it is cleared rather than
    /// left holding acts that name entities which no longer exist.
    ///
    /// It replaces the world IN PLACE through the same `zson.replace` the Open
    /// path uses. The alternative — despawning every entity through the model —
    /// journals a whole-world snapshot per entity (a despawn's payload is a
    /// document), which is O(n²) on a scene of any size. The address stays the
    /// same either way, so no subsystem has to re-learn its `*World`.
    fn newScene(self: *Editor) void {
        if (self.play != .stopped) {
            self.log(.warn, "cannot create a scene while playing — Stop first", .{});
            return;
        }
        const w = self.world();
        const before = w.entityCount();
        ecs.zson.replace(w, "zson 1\n") catch |err| {
            self.log(.err, "new scene: {s}", .{@errorName(err)});
            return;
        };
        self.reassertWorldInvariants();
        self.model.clearHistory();
        self.model.clearSelection();
        self.selection = null;
        self.pending_select = null;
        self.pending_len = 0;
        self.scene_replaced = true;
        self.dirty = false;
        self.log(.success, "new scene ({d} entities cleared)", .{before});
    }

    // ── Prefabs ─────────────────────────────────────────────────────────────

    /// Writes the selected entity (and its children) to `prefabs/<name>.zson`.
    ///
    /// The children come along because a prefab of a "turret" that leaves the
    /// barrel behind is not what anyone means by a prefab. The parent link is
    /// dropped by the encoder when it points outside the prefab — which is
    /// exactly right: the prefab's root is a root, and the instance lands
    /// wherever it is dropped.
    fn createPrefab(self: *Editor) void {
        if (self.play != .stopped) {
            self.log(.warn, "cannot create a prefab while playing — Stop first", .{});
            return;
        }
        const root = self.selection orelse {
            self.log(.warn, "select an entity to make a prefab of it", .{});
            return;
        };
        if (!self.world().isAlive(root)) return;

        // The subtree: the entity and every descendant.
        var members: std.ArrayListUnmanaged(Entity) = .empty;
        defer members.deinit(self.allocator);
        self.collectSubtree(root, &members) catch {
            self.log(.err, "prefab: out of memory", .{});
            return;
        };
        if (members.items.len == 0) return;

        const name = if (self.prefabName().len > 0) self.prefabName() else "prefab";
        const path = prefab_mod.prefabPath(self.allocator, name) catch {
            self.log(.err, "prefab: out of memory", .{});
            return;
        };
        defer self.allocator.free(path);

        const text = ecs.zson.encodeToStringEntities(self.world(), members.items, self.allocator) catch |err| {
            self.log(.err, "prefab: encode failed: {s}", .{@errorName(err)});
            return;
        };
        defer self.allocator.free(text);

        // The `prefabs/` directory may not exist yet — a project that has never
        // made a prefab has no such folder, and creating the file would fail
        // with a message about a missing directory rather than about the
        // prefab.
        const io = std.Io.Threaded.global_single_threaded.io();
        std.Io.Dir.cwd().createDirPath(io, "prefabs") catch {};

        std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = text }) catch |err| {
            self.log(.err, "prefab: cannot write {s}: {s}", .{ path, @errorName(err) });
            return;
        };
        self.log(.success, "prefab saved: {s} ({d} entities)", .{ path, members.items.len });
    }

    /// The entity and every descendant, in a stable order (the entity first,
    /// then its children breadth-first). The order is what makes the prefab
    /// file's records come out the same way twice.
    fn collectSubtree(self: *Editor, root: Entity, out: *std.ArrayListUnmanaged(Entity)) !void {
        try out.append(self.allocator, root);
        var i: usize = 0;
        while (i < out.items.len) : (i += 1) {
            const parent = out.items[i];
            var slot: usize = 0;
            while (slot < self.world().slotCount()) : (slot += 1) {
                const other = self.world().entityAtSlot(slot) orelse continue;
                const p = self.world().get(other, ecs.components.Parent) orelse continue;
                if (!p.parent.eql(parent)) continue;
                try out.append(self.allocator, other);
            }
        }
    }

    /// Spawns the prefab file's entities into the world at fresh identities.
    ///
    /// The instance is recorded in the sidecar, which is what makes "revert to
    /// prefab" possible later: without the record, the editor cannot know
    /// which file an entity came from, and an override is a value with no
    /// origin.
    fn instantiatePrefab(self: *Editor) void {
        const path = self.prefab_asset[0..self.prefab_asset_len];
        if (path.len == 0) {
            self.log(.warn, "no prefab selected", .{});
            return;
        }

        const io = std.Io.Threaded.global_single_threaded.io();
        const text = std.Io.Dir.cwd().readFileAlloc(io, path, self.allocator, .limited(4 << 20)) catch |err| {
            self.log(.err, "prefab: cannot read {s}: {s}", .{ path, @errorName(err) });
            return;
        };
        defer self.allocator.free(text);

        // The names the prefab gives its records, in the order the records
        // appear. The i-th created entity is the i-th record, so the two lists
        // are the same list seen from two sides.
        const names = ecs.zson.recordNames(self.allocator, text) catch |err| {
            self.log(.err, "prefab: cannot read {s}: {s}", .{ path, @errorName(err) });
            return;
        };
        defer {
            for (names) |n| self.allocator.free(n);
            self.allocator.free(names);
        }

        // The entities the instantiation creates, in the same order. A fixed
        // buffer: a prefab with more entities than this is refused rather than
        // silently truncated, and the limit is generous for a flat prefab.
        var created_buf: [256]ecs.Entity = undefined;
        const created = ecs.zson.instantiateInto(self.world(), text, &created_buf) catch |err| {
            self.log(.err, "prefab: instantiate failed: {s}", .{@errorName(err)});
            return;
        };
        if (created == 0) {
            self.log(.warn, "prefab: {s} is empty", .{path});
            return;
        }

        // Record the origin. The name stored is the PREFAB's name, not the
        // world's: a second instance of the same prefab is called `enemy_2` in
        // the world, and a revert has to find the record the instance came
        // from, not the name the world gave it.
        for (created_buf[0..created], 0..) |e, i| {
            const sid = self.world().sceneIdOf(e);
            if (sid == 0) continue;
            const source_name = if (i < names.len) names[i] else "";
            self.prefabs.addInstance(sid, path, source_name) catch {
                self.log(.err, "prefab: out of memory", .{});
                return;
            };
        }
        self.saveSidecar();

        // The new root is selected: an instantiated prefab is what the user
        // is now looking at, and selecting it is what shows its properties.
        if (created > 0) {
            self.select(created_buf[0]);
            self.reveal_selection = true;
        }

        self.log(.success, "instantiated {s} ({d} entities)", .{ path, created });
        self.dirty = true;
    }

    /// Writes the prefab's values back over the instance's overridden
    /// components.
    ///
    /// The override records hold the CURRENT (edited) value, not the original
    /// one — the original is in the prefab file. So a revert reads the prefab,
    /// finds the entity it names, and writes that entity's component value
    /// into the instance's component. The record is then dropped, because the
    /// component is no longer an override.
    fn revertPrefab(self: *Editor) void {
        const e = self.selection orelse {
            self.log(.warn, "select an instance to revert it", .{});
            return;
        };
        const sid = self.world().sceneIdOf(e);
        if (sid == 0) return;
        const inst = self.prefabs.instanceOf(sid) orelse {
            self.log(.warn, "that entity is not a prefab instance", .{});
            return;
        };

        // The prefab's document, decoded into a scratch world so the values
        // can be read without touching the live one.
        const io = std.Io.Threaded.global_single_threaded.io();
        const text = std.Io.Dir.cwd().readFileAlloc(io, inst.prefab, self.allocator, .limited(4 << 20)) catch |err| {
            self.log(.err, "prefab: cannot read {s}: {s}", .{ inst.prefab, @errorName(err) });
            return;
        };
        defer self.allocator.free(text);

        var scratch = ecs.zson.decode(self.allocator, text) catch |err| {
            self.log(.err, "prefab: cannot decode {s}: {s}", .{ inst.prefab, @errorName(err) });
            return;
        };
        defer scratch.deinit();

        // The entity inside the prefab. The sidecar stored the name the
        // PREFAB gave it — not the name the world gave the instance, which
        // may carry a suffix (`enemy_2`).
        const src = scratch.findByName(inst.source_name) orelse {
            self.log(.err, "prefab: {s} has no entity named {s}", .{ inst.prefab, inst.source_name });
            return;
        };

        // Every override of this instance, written back.
        var reverted: usize = 0;
        for (self.prefabs.overrides.items) |o| {
            if (o.entity != sid) continue;
            const id = ecs.components.idOfName(o.component) orelse continue;

            // The prefab's value for that component, written as text.
            var out: std.Io.Writer.Allocating = .init(self.allocator);
            defer out.deinit();
            const src_arch = scratch.archetypeAt(scratch.archIndexOf(src).?);
            const src_row = scratch.rowOf(src);
            const col = src_arch.findColumn(id) orelse continue;
            ecs.zson.encodeComponentValue(id, &out.writer, &scratch, src_arch.columnBytes(col, src_row)) catch continue;
            const value = out.toOwnedSlice() catch continue;
            defer self.allocator.free(value);

            // And into the instance's component.
            const arch = self.world().archetypeAt(self.world().archIndexOf(e) orelse continue);
            const row = self.world().rowOf(e);
            const icol = arch.findColumn(id) orelse continue;
            ecs.zson.decodeComponentValue(id, self.world(), arch.columnBytes(icol, row), value) catch {
                self.log(.warn, "prefab: cannot revert {s}", .{o.component});
                continue;
            };
            reverted += 1;
        }
        self.prefabs.clearOverrides(sid);
        self.saveSidecar();

        self.log(.success, "reverted {d} component(s) of {s}", .{ reverted, inst.prefab });
        self.dirty = true;
    }

    /// Writes the sidecar to disk. A failure is logged, not fatal: the scene
    /// is still valid without it — only the ability to revert is lost.
    fn saveSidecar(self: *Editor) void {
        self.prefabs.save(self.prefab_sidecar_path[0..self.prefab_sidecar_path_len]) catch |err| {
            self.log(.warn, "prefab: cannot write the sidecar: {s}", .{@errorName(err)});
        };
    }

    // ── Autosave and hot reload ─────────────────────────────────────────────

    /// Writes the recovery copy. The write goes through a temporary name and
    /// is renamed into place: a crash halfway through leaves the PREVIOUS
    /// recovery file intact rather than a half-written one, which is the whole
    /// point of a recovery file.
    fn performAutosave(self: *Editor) void {
        if (self.autosave_path_len == 0) return;
        const bytes = ecs.zson.encodeToString(self.world(), self.allocator) catch |err| {
            self.log(.err, "autosave: encode failed: {s}", .{@errorName(err)});
            return;
        };
        defer self.allocator.free(bytes);

        const io = std.Io.Threaded.global_single_threaded.io();
        const tmp = std.fmt.allocPrint(self.allocator, "{s}.tmp", .{self.autosavePath()}) catch return;
        defer self.allocator.free(tmp);

        std.Io.Dir.cwd().writeFile(io, .{ .sub_path = tmp, .data = bytes }) catch |err| {
            self.log(.err, "autosave: cannot write: {s}", .{@errorName(err)});
            return;
        };
        std.Io.Dir.cwd().rename(tmp, std.Io.Dir.cwd(), self.autosavePath(), io) catch |err| {
            self.log(.err, "autosave: cannot rename into place: {s}", .{@errorName(err)});
            return;
        };
        self.autosave_recoverable = true;
        self.log(.info, "autosaved {d} bytes to {s}", .{ bytes.len, self.autosavePath() });
    }

    /// Loads the recovery file over the scene, or the scene file itself when
    /// there is no recovery file.
    ///
    /// One path for both, because the user's action is the same — "take what
    /// is on disk" — and the difference is only WHICH file is on disk.
    fn reloadScene(self: *Editor) void {
        // The recovery file first: it is the newer truth when there is one.
        const use_recovery = self.autosave_recoverable;
        const path = if (use_recovery) self.autosavePath() else self.scenePath();

        const io = std.Io.Threaded.global_single_threaded.io();
        const bytes = std.Io.Dir.cwd().readFileAlloc(io, path, self.allocator, .limited(8 << 20)) catch |err| {
            self.log(.err, "cannot read {s}: {s}", .{ path, @errorName(err) });
            return;
        };
        defer self.allocator.free(bytes);

        const w = self.world();
        const before = w.entityCount();
        ecs.zson.replace(w, bytes) catch |err| {
            self.log(.err, "cannot load {s}: {s}", .{ path, @errorName(err) });
            return;
        };
        self.reassertWorldInvariants();
        self.model.clearHistory();
        self.model.clearSelection();
        self.selection = null;
        self.pending_select = null;
        self.scene_replaced = true;
        self.scene_changed_on_disk = false;
        self.dirty = use_recovery; // a restored recovery is unsaved work
        if (use_recovery) self.clearAutosave();
        self.noteSceneMtime();
        self.log(.success, "loaded {s} ({d} → {d} entities)", .{ path, before, w.entityCount() });
    }

    /// The guarantees the editor's subsystems were given at boot, re-established
    /// after a document replaced the archetypes. `openScene` and `newScene` both
    /// call this, because "the world is new" is the same event in both.
    fn reassertWorldInvariants(self: *Editor) void {
        const w = self.world();
        w.reserveEntities(10_000) catch {};
        w.reserve(.{ ecs.components.Transform, ecs.components.Sprite }, 10_000) catch {};
        w.enableHierarchy() catch {};
    }

    /// Consumed by the frame loop: a replace can invalidate every physics body.
    pub fn takeSceneReplaced(self: *Editor) bool {
        const v = self.scene_replaced;
        self.scene_replaced = false;
        return v;
    }

    // ── Play ────────────────────────────────────────────────────────────────

    pub fn simulationEnabled(self: *Editor) bool {
        return self.play == .playing;
    }

    /// One fixed step on demand, consumed exactly once. Stepping is what makes
    /// "paused" a usable state rather than a state you have to leave to see
    /// anything.
    pub fn takeStep(self: *Editor) bool {
        const v = self.step_pending;
        self.step_pending = false;
        return v;
    }

    pub fn togglePlay(self: *Editor) void {
        switch (self.play) {
            .playing => {
                self.play = .paused;
                self.log(.info, "play: paused", .{});
            },
            .paused => {
                self.play = .playing;
                self.log(.info, "play: resuming", .{});
            },
            // Stopped → playing is a TRANSACTION, not a flag: the snapshot is
            // world work (it allocates and can fail), so it is queued and
            // applied in `preFrame` — next frame, outside the allocation
            // guard — exactly like every other act.
            .stopped => self.pushAction(.begin_play),
        }
    }

    /// Step: run exactly one fixed tick on the next frame. From a STOPPED world
    /// that tick still needs a snapshot, or Play/Stop later would restore an old
    /// one — so begin the transaction first and let `beginPlay` land in PAUSED.
    pub fn step(self: *Editor) void {
        if (self.play == .stopped) {
            self.play_after_begin = .paused;
            self.pushAction(.begin_play);
        } else {
            self.play = .paused;
        }
        self.step_pending = true;
    }

    /// Stop: queued like begin, for the same reason — the restore rebuilds the
    /// world, which allocates. The play state flips HERE (the toolbar and the
    /// main loop must not step the played world after the click); the world
    /// itself is restored by `endPlay` in `preFrame`, one frame later. A queued
    /// Stop that left the state at `.playing` would keep simulating the world
    /// Stop is about to discard.
    pub fn stop(self: *Editor) void {
        if (self.play == .stopped) return;
        self.pushAction(.end_play);
        self.play = .stopped;
        self.log(.info, "play: stopped", .{});
    }

    /// The queued half of `togglePlay`: capture the world BEFORE anything moves.
    /// The snapshot is the only truth Stop restores from, and the hash taken
    /// beside it is what that restore has to reproduce — spec §6's "bit-exact
    /// serialization" consumed by the feature that needs it.
    fn beginPlay(self: *Editor) void {
        const snap = ecs.zson.encodeToString(self.world(), self.allocator) catch |err| {
            self.log(.err, "play: snapshot failed: {s}", .{@errorName(err)});
            return;
        };
        if (self.play_snapshot) |old| self.allocator.free(old);
        self.play_snapshot = snap;
        self.play_hash = ecs.zson.hash(self.world());
        self.dirty_before_play = self.dirty;
        self.selection_before_play = self.selection;
        self.play = self.play_after_begin;
        self.play_after_begin = .playing;

        // The project's behaviours are attached HERE, before `startAll`. An
        // entity's `Script` component holds the project index, and until it is
        // resolved through the behaviour table it is just a number: without
        // this step Play ran the globals and silently ignored every entity
        // script. The entities are collected first because attaching adds a
        // component, and a structural change while a query batch is being
        // walked invalidates the batch.
        if (self.behaviors) |b| {
            var ents: std.ArrayListUnmanaged(Entity) = .empty;
            defer ents.deinit(self.allocator);
            var q = self.world().query(.{ecs.components.Script});
            while (q.nextBatch()) |batch| {
                for (batch.entitySlice()) |e| ents.append(self.allocator, e) catch {};
            }
            for (ents.items) |e| {
                const sc = self.world().get(e, ecs.components.Script) orelse continue;
                const id = b.behaviorIdAt(sc.script) orelse continue;
                b.attach(e, id) catch |err| {
                    self.log(.warn, "play: script {d} did not attach: {s}", .{ sc.script, @errorName(err) });
                };
            }
        }
        // Idempotent, on purpose: actors already started are skipped. It runs
        // AFTER the snapshot, so everything a Lua `start` does (spawning,
        // rewriting) is gameplay — part of what Stop throws away, never part of
        // the world the user sat down to play.
        if (self.behaviors) |b| b.startAll();
        self.log(.info, "play: {d} entities, hash {x}", .{ self.model.entityCount(), self.play_hash });
    }

    /// The queued half of `stop`: restore the snapshot over the world that was
    /// just played. The restore runs through the SAME `zson.replace` the Open
    /// path uses — in place, so the world's address never moves and every view
    /// and subsystem keeps its cached pointer — and the guarantees the editor
    /// gave its subsystems at boot are re-asserted afterwards, which is what
    /// `reassertWorldInvariants` is for.
    ///
    /// The undo journal is cleared rather than kept: every act it holds names an
    /// entity of the played world, and undoing one of them after the restore
    /// would edit a world those entities no longer exist in. Play is an editor
    /// transaction, not document history.
    fn endPlay(self: *Editor) void {
        self.play = .stopped;
        const snap = self.play_snapshot orelse return;
        const w = self.world();
        const before = w.entityCount();
        ecs.zson.replace(w, snap) catch |err| {
            // `replace` never leaves a half-restored world. The snapshot is kept
            // so a retry (Stop again after the world is sane) is possible — but
            // the failed restore also means the state on screen is neither the
            // played one nor the edited one, and that has to be said.
            self.log(.err, "stop: restore failed ({s}); the world may be inconsistent", .{@errorName(err)});
            return;
        };

        self.reassertWorldInvariants();
        self.model.clearHistory();
        self.model.clearSelection();
        self.pending_select = null;
        self.pending_len = 0;
        // The selection comes back with the world: it is editor state, not
        // gameplay state, and the restore rebuilds the world slot-for-slot, so
        // the handles taken before Play name the same entities again.
        self.selection = null;
        if (self.selection_before_play) |e| {
            if (self.world().isAlive(e)) {
                self.model.select(e) catch {};
                self.selection = e;
            }
        }
        self.selection_before_play = null;
        self.scene_replaced = true;
        self.dirty = self.dirty_before_play;

        // The criterion, as a number. Equal means the restore is bit-exact;
        // unequal is not fatal (the world on screen IS the pre-play world by
        // construction) but something differed — order, float bits — and the
        // console is where that gets noticed before it gets trusted.
        const after_hash = ecs.zson.hash(w);
        if (after_hash == self.play_hash) {
            self.log(.success, "stop: world restored bit-exactly ({d} entities)", .{w.entityCount()});
        } else {
            self.log(.warn, "stop: world restored ({d} → {d} entities) but hash differs", .{ before, w.entityCount() });
        }
        // A snapshot belongs to ONE play transaction. Keeping it would let a
        // later Stop (from a state that never began) restore stale bytes.
        self.allocator.free(snap);
        self.play_snapshot = null;
        self.step_pending = false;
    }
};

/// The editor frame `shell.draw` publishes for the panel bodies. Set once per
/// frame; read by every function that has to be a `*const fn(*Context) void`.
pub var active: ?*Editor = null;

const testing = std.testing;

test "layer names: defaults and set" {
    var model = try Model.init(testing.allocator, ecs.World.init(testing.allocator));
    defer model.deinit();
    var ed = Editor.init(testing.allocator, &model);
    defer ed.deinit();

    try testing.expectEqualStrings("Layer 1", ed.layerName(0));
    try testing.expectEqualStrings("Layer 16", ed.layerName(15));
    ed.setLayerName(3, "enemy");
    try testing.expectEqualStrings("enemy", ed.layerName(3));
    ed.resetLayerNames();
    try testing.expectEqualStrings("Layer 4", ed.layerName(3));
}

test "the selection is a SET, and the current object is one of them" {
    var model = try Model.init(testing.allocator, ecs.World.init(testing.allocator));
    defer model.deinit();
    var ed = Editor.init(testing.allocator, &model);
    defer ed.deinit();

    const world = ed.world();
    const a = try world.spawn(.{ecs.components.Transform{}});
    const b = try world.spawn(.{ecs.components.Transform{}});

    // A plain click REPLACES the selection.
    ed.select(a);
    ed.preFrame();
    try testing.expectEqual(@as(usize, 1), ed.selectedCount());
    try testing.expect(ed.isSelected(a));
    try testing.expect(!ed.isSelected(b));
    try testing.expectEqual(a.index, ed.selection.?.index);

    // Ctrl+click ADDS to it, and the new one becomes the current object.
    ed.selectAdd(b);
    ed.preFrame();
    try testing.expectEqual(@as(usize, 2), ed.selectedCount());
    try testing.expect(ed.isSelected(a));
    try testing.expect(ed.isSelected(b));
    try testing.expectEqual(b.index, ed.selection.?.index);

    // Adding the same one twice does not add it twice.
    ed.selectAdd(b);
    ed.preFrame();
    try testing.expectEqual(@as(usize, 2), ed.selectedCount());

    // And clearing empties BOTH: the current object and the set. Clearing
    // one and not the other leaves an editor that says "nothing is selected"
    // and "two things are selected" at the same time.
    ed.clearSelection();
    ed.preFrame();
    try testing.expectEqual(@as(usize, 0), ed.selectedCount());
    try testing.expect(ed.selection == null);
    try testing.expect(!ed.isSelected(a));
}

test "light presets seed the added component in one act" {
    var model = try Model.init(testing.allocator, ecs.World.init(testing.allocator));
    defer model.deinit();
    var ed = Editor.init(testing.allocator, &model);
    defer ed.deinit();

    const torch = try ed.world().spawn(.{ecs.components.Transform{}});
    ed.select(torch);
    ed.preFrame();
    ed.pending_add_component = @intCast(ecs.components.componentId(ecs.components.PointLight2D));
    ed.pending_light_preset = .torch;
    ed.preFrame();

    const torch_light = ed.world().get(torch, ecs.components.PointLight2D) orelse
        return error.TestUnexpectedResult;
    try testing.expectApproxEqAbs(@as(f32, 1.6), torch_light.base.energy, 0.001);
    try testing.expectApproxEqAbs(@as(f32, 220), torch_light.radius, 0.001);
    try testing.expect(torch_light.base.color[0] > torch_light.base.color[2]);

    const moon = try ed.world().spawn(.{ecs.components.Transform{}});
    ed.select(moon);
    ed.preFrame();
    ed.pending_add_component = @intCast(ecs.components.componentId(ecs.components.DirectionalLight2D));
    ed.pending_light_preset = .moon;
    ed.preFrame();

    const moon_light = ed.world().get(moon, ecs.components.DirectionalLight2D) orelse
        return error.TestUnexpectedResult;
    try testing.expectApproxEqAbs(@as(f32, 0.35), moon_light.base.energy, 0.001);
    try testing.expectApproxEqAbs(@as(f32, -0.7), moon_light.angle, 0.001);
    try testing.expect(!moon_light.base.cast_shadows);

    // The preset is consumed, so the next plain add is a default light.
    try testing.expectEqual(LightPreset.none, ed.pending_light_preset);
}

test "describeMask: the three cases a mask can be in" {
    var model = try Model.init(testing.allocator, ecs.World.init(testing.allocator));
    defer model.deinit();
    var ed = Editor.init(testing.allocator, &model);
    defer ed.deinit();
    ed.setLayerName(0, "world");
    ed.setLayerName(1, "player");

    var buf: [128]u8 = undefined;
    try testing.expectEqualStrings("—", ed.describeMask(0, &buf));
    try testing.expectEqualStrings("everything", ed.describeMask(CollisionLayers.everything, &buf));
    const one = ed.describeMask(1 << 1, &buf);
    try testing.expectEqualStrings("player", one);
    const two = ed.describeMask((1 << 1) | 1, &buf);
    try testing.expectEqualStrings("world, player", two);
}

test "play/stop restores the world the play began from, through the editor" {
    var model = try Model.init(testing.allocator, ecs.World.init(testing.allocator));
    defer model.deinit();
    try model.world().enableHierarchy();
    var ed = Editor.init(testing.allocator, &model);
    defer ed.deinit();

    const baby = try ed.world().spawn(.{ecs.components.Transform{ .position = .{ .x = 3, .y = -4 } }});
    _ = try ed.world().spawn(.{ecs.components.Name.init("player")});
    ed.select(baby);
    ed.preFrame();

    // Stopped → playing is a queued act: preFrame applies it.
    ed.togglePlay();
    ed.preFrame();
    try testing.expect(ed.play == .playing);

    // The game wrecks the world: spawns, destroys, rewrites. None of it survives.
    const wrecked = try ed.world().spawn(.{ecs.components.Name.init("boss")});
    ed.model.despawn(baby) catch unreachable;
    var q = ed.world().query(.{ecs.components.Transform});
    while (q.next()) |row| row.get(ecs.components.Transform).position.x += 100;

    // Stop the same way the toolbar does, and consume the queued restore.
    ed.stop();
    ed.preFrame();
    try testing.expect(ed.play == .stopped);
    try testing.expectEqual(@as(usize, 2), ed.world().entityCount());

    // The `boss` the game spawned is gone, and the one the user placed is back —
    // at the position and the selection Play began from, not where the game left them.
    try testing.expect(!ed.world().isAlive(wrecked));
    const restored = ed.world().get(baby, ecs.components.Transform).?;
    try testing.expectEqual(@as(f32, 3), restored.position.x);
    try testing.expectEqual(@as(f32, -4), restored.position.y);
    try testing.expectEqual(baby, ed.selection.?);

    // The journal does not survive the restore either: every act in it names an
    // entity of the played world, and Play is not document history.
    try testing.expect(!ed.model.canUndo());
}

test "play over an already-playing world, and stopping without one, are both safe" {
    var model = try Model.init(testing.allocator, ecs.World.init(testing.allocator));
    defer model.deinit();
    var ed = Editor.init(testing.allocator, &model);
    defer ed.deinit();

    // Stop while nothing was ever playing: the queued act has no snapshot and
    // logs rather than dereferencing a null.
    ed.stop();
    ed.preFrame();
    try testing.expect(ed.play == .stopped);

    // Pause → resume keeps the SAME snapshot: a paused world restored on a mere
    // pause/press cycle would be a Stop the user never asked for.
    _ = try ed.world().spawn(.{ecs.components.Transform{}});
    ed.togglePlay();
    ed.preFrame();
    try testing.expect(ed.play == .playing);
    const hash_while_playing = ed.play_hash;
    ed.togglePlay();
    try testing.expect(ed.play == .paused);
    ed.togglePlay();
    try testing.expect(ed.play == .playing);
    try testing.expectEqual(hash_while_playing, ed.play_hash);
}

// ── Autosave ─────────────────────────────────────────────────────────────────

test "autosave fires on the interval, and only when there is work to save" {
    var model = try Model.init(testing.allocator, ecs.World.init(testing.allocator));
    defer model.deinit();
    var ed = Editor.init(testing.allocator, &model);
    defer ed.deinit();
    ed.autosave_interval_s = 10;

    // Clean document: the timer keeps resetting and nothing is queued. An
    // autosave of an unchanged scene is a file nobody asked for.
    try testing.expect(!ed.tickAutosave(5));
    try testing.expect(!ed.tickAutosave(5));
    try testing.expect(!ed.tickAutosave(5));

    // Dirty: the interval elapses and the act is queued. The interval is 10
    // seconds, so three four-second ticks reach it.
    ed.dirty = true;
    try testing.expect(!ed.tickAutosave(4));
    try testing.expect(!ed.tickAutosave(4));
    try testing.expect(ed.tickAutosave(4));

    // The timer resets, so the next one is a whole interval away.
    try testing.expect(!ed.tickAutosave(1));
}

test "an autosave of zero interval is off" {
    var model = try Model.init(testing.allocator, ecs.World.init(testing.allocator));
    defer model.deinit();
    var ed = Editor.init(testing.allocator, &model);
    defer ed.deinit();
    ed.autosave_interval_s = 0;
    ed.dirty = true;
    try testing.expect(!ed.tickAutosave(1000));
}

test "the recovery file is written atomically and reads back as the scene" {
    var model = try Model.init(testing.allocator, ecs.World.init(testing.allocator));
    defer model.deinit();
    var ed = Editor.init(testing.allocator, &model);
    defer ed.deinit();

    // A scene file to recover INTO. The editor's own scene path is used, and
    // the recovery file sits beside it.
    const scene = "samples/autosave_test_scene.zson";
    const recovery = "samples/autosave_test_scene.zson.autosave";
    const io = std.Io.Threaded.global_single_threaded.io();
    defer std.Io.Dir.cwd().deleteFile(io, scene) catch {};
    defer std.Io.Dir.cwd().deleteFile(io, recovery) catch {};

    ed.setSceneFile(scene);
    ed.rebuildRecoveryPaths();
    try testing.expectEqualStrings(recovery, ed.autosavePath());

    _ = try ed.world().spawn(.{ecs.components.Name.init("kept")});
    ed.dirty = true;
    ed.requestAutosaveNow();
    ed.preFrame();

    // The recovery file exists and holds the scene.
    const text = std.Io.Dir.cwd().readFileAlloc(io, recovery, testing.allocator, .limited(1 << 20)) catch {
        return error.TestUnexpectedResult;
    };
    defer testing.allocator.free(text);
    try testing.expect(std.mem.indexOf(u8, text, "kept") != null);

    // And the temporary file the write went through is gone: the rename
    // consumed it. A leftover `.tmp` would be a crash's debris.
    const tmp = "samples/autosave_test_scene.zson.autosave.tmp";
    if (std.Io.Dir.cwd().statFile(io, tmp, .{})) |_| {
        return error.TestUnexpectedResult;
    } else |_| {}
}

test "Play owns the world: save, autosave and prefabs wait for Stop" {
    var model = try Model.init(testing.allocator, ecs.World.init(testing.allocator));
    defer model.deinit();
    var ed = Editor.init(testing.allocator, &model);
    defer ed.deinit();
    const io = std.Io.Threaded.global_single_threaded.io();
    const scene = "samples/play_guard_test.zson";
    defer std.Io.Dir.cwd().deleteFile(io, scene) catch {};
    ed.setSceneFile(scene);
    ed.rebuildRecoveryPaths();
    _ = try ed.world().spawn(.{ecs.components.Name.init("guarded")});

    ed.togglePlay();
    ed.preFrame();
    try testing.expectEqual(PlayState.playing, ed.play);

    // A save would write the PLAYED world into the scene: refused.
    ed.dirty = true;
    ed.requestSave();
    ed.preFrame();
    try testing.expect(ed.dirty);
    try testing.expectError(error.FileNotFound, std.Io.Dir.cwd().statFile(io, scene, .{}));
    // A recovery file must never describe a played world either.
    ed.autosave_interval_s = 1;
    try testing.expect(!ed.tickAutosave(100));

    // Stop restores, and the same save now goes through.
    ed.stop();
    ed.preFrame();
    ed.requestSave();
    ed.preFrame();
    try testing.expect(!ed.dirty);
    _ = std.Io.Dir.cwd().statFile(io, scene, .{}) catch return error.TestUnexpectedResult;
}

test "a crash's autosave is detected, recovered and discardable" {
    var model = try Model.init(testing.allocator, ecs.World.init(testing.allocator));
    defer model.deinit();
    var ed = Editor.init(testing.allocator, &model);
    defer ed.deinit();

    const io = std.Io.Threaded.global_single_threaded.io();
    const scene = "samples/recovery_test_scene.zson";
    const recovery = "samples/recovery_test_scene.zson.autosave";
    defer std.Io.Dir.cwd().deleteFile(io, scene) catch {};
    defer std.Io.Dir.cwd().deleteFile(io, recovery) catch {};

    ed.setSceneFile(scene);
    ed.rebuildRecoveryPaths();
    try testing.expect(!ed.autosave_recoverable);

    // A newer recovery file is exactly what a crash leaves behind.
    try std.Io.Dir.cwd().writeFile(io, .{
        .sub_path = recovery,
        .data =
        \\zson 1
        \\entity 1 {
        \\  Name "recovered"
        \\}
        ,
    });
    ed.rebuildRecoveryPaths();
    try testing.expect(ed.autosave_recoverable);

    // Recovering loads it as UNSAVED work.
    ed.requestRecoverAutosave();
    ed.preFrame();
    try testing.expect(ed.world().findByName("recovered") != null);
    try testing.expect(ed.dirty);
    // The consumed file is gone, so the next boot does not prompt again.
    try testing.expectError(error.FileNotFound, std.Io.Dir.cwd().statFile(io, recovery, .{}));
    try testing.expect(!ed.autosave_recoverable);

    // And a fresh one can be discarded instead.
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = recovery, .data = "zson 1\n" });
    ed.rebuildRecoveryPaths();
    try testing.expect(ed.autosave_recoverable);
    ed.requestDiscardAutosave();
    ed.preFrame();
    try testing.expect(!ed.autosave_recoverable);
    try testing.expectError(error.FileNotFound, std.Io.Dir.cwd().statFile(io, recovery, .{}));
}

// ── Hot reload ───────────────────────────────────────────────────────────────

test "a scene that changed on disk is reported once, and reload is the user's call" {
    var model = try Model.init(testing.allocator, ecs.World.init(testing.allocator));
    defer model.deinit();
    var ed = Editor.init(testing.allocator, &model);
    defer ed.deinit();

    try testing.expect(!ed.sceneChangedOnDisk());
    ed.notifySceneChanged();
    try testing.expect(ed.sceneChangedOnDisk());
    // The second notification does not log again: the user was told once.
    ed.notifySceneChanged();
    try testing.expect(ed.sceneChangedOnDisk());
}

// ── Prefabs ─────────────────────────────────────────────────────────────────

test "a prefab is created from the selection, with its children" {
    var model = try Model.init(testing.allocator, ecs.World.init(testing.allocator));
    defer model.deinit();
    try model.world().enableHierarchy();
    var ed = Editor.init(testing.allocator, &model);
    defer ed.deinit();

    const io = std.Io.Threaded.global_single_threaded.io();
    defer std.Io.Dir.cwd().deleteFile(io, "prefabs/turret.zson") catch {};

    const parent = try ed.world().spawn(.{ecs.components.Name.init("turret")});
    _ = try ed.world().spawn(.{
        ecs.components.Name.init("barrel"),
        ecs.components.Parent{ .parent = parent },
    });

    ed.select(parent);
    ed.preFrame();
    ed.setPrefabName("turret");
    ed.requestCreatePrefab();
    ed.preFrame();

    // The file exists and holds both entities.
    const text = std.Io.Dir.cwd().readFileAlloc(io, "prefabs/turret.zson", testing.allocator, .limited(1 << 20)) catch {
        return error.TestUnexpectedResult;
    };
    defer testing.allocator.free(text);
    try testing.expect(std.mem.indexOf(u8, text, "turret") != null);
    try testing.expect(std.mem.indexOf(u8, text, "barrel") != null);
}

test "a prefab instance is spawned at a fresh identity and recorded" {
    var model = try Model.init(testing.allocator, ecs.World.init(testing.allocator));
    defer model.deinit();
    try model.world().enableHierarchy();
    var ed = Editor.init(testing.allocator, &model);
    defer ed.deinit();

    const io = std.Io.Threaded.global_single_threaded.io();
    defer std.Io.Dir.cwd().deleteFile(io, "prefabs/box.zson") catch {};
    // The sidecar belongs to the SCENE, so a test that uses its own scene
    // gets its own sidecar — and the tests do not tread on each other.
    const sidecar = "samples/test_prefab_box.zson.overrides";
    defer std.Io.Dir.cwd().deleteFile(io, sidecar) catch {};
    ed.setSceneFile("samples/test_prefab_box.zson");
    ed.rebuildRecoveryPaths();

    // The prefab file, written by hand — the same format the editor writes.
    const doc =
        \\zson 1
        \\entity 1 {
        \\  Name "box"
        \\  Transform { position: { x: 4, y: 5 }, rotation: 0, scale: { x: 1, y: 1 } }
        \\}
    ;
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = "prefabs/box.zson", .data = doc });

    const before = ed.world().entityCount();
    ed.requestInstantiatePrefab("prefabs/box.zson");
    ed.preFrame();

    try testing.expectEqual(before + 1, ed.world().entityCount());
    const inst = ed.world().findByName("box").?;
    try testing.expect(ed.prefabOf(inst) != null);
    // The instantiation SELECTS the new instance: it is what the user is now
    // looking at, and its properties are what the inspector shows.
    ed.preFrame();
    try testing.expect(ed.selectionIsPrefabInstance());
    try testing.expectEqual(inst, ed.selection.?);
}

test "an override is recorded when an instance's component changes" {
    var model = try Model.init(testing.allocator, ecs.World.init(testing.allocator));
    defer model.deinit();
    try model.world().enableHierarchy();
    var ed = Editor.init(testing.allocator, &model);
    defer ed.deinit();

    const io = std.Io.Threaded.global_single_threaded.io();
    defer std.Io.Dir.cwd().deleteFile(io, "prefabs/crate.zson") catch {};
    const sidecar = "samples/test_prefab_crate.zson.overrides";
    defer std.Io.Dir.cwd().deleteFile(io, sidecar) catch {};
    ed.setSceneFile("samples/test_prefab_crate.zson");
    ed.rebuildRecoveryPaths();
    const doc =
        \\zson 1
        \\entity 1 {
        \\  Name "crate"
        \\  Transform { position: { x: 1, y: 2 }, rotation: 0, scale: { x: 1, y: 1 } }
        \\}
    ;
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = "prefabs/crate.zson", .data = doc });

    ed.requestInstantiatePrefab("prefabs/crate.zson");
    ed.preFrame();
    const inst = ed.world().findByName("crate").?;
    ed.select(inst);
    ed.preFrame();

    // The sidecar knows where the instance came from, and by WHICH name the
    // prefab gave it — the name the world may have changed.
    const origin = ed.prefabOf(inst).?;
    try testing.expectEqualStrings("prefabs/crate.zson", origin.prefab);
    try testing.expectEqualStrings("crate", origin.source_name);

    // No overrides yet: the instance is exactly what the prefab says.
    const none = ed.overridesOf(inst);
    defer ed.allocator.free(none);
    try testing.expectEqual(@as(usize, 0), none.len);

    // The user moves it.
    ed.queueSet(inst, ecs.components.Transform, ecs.components.Transform{
        .position = .{ .x = 99, .y = 98 },
    });
    ed.preFrame();

    const overrides = ed.overridesOf(inst);
    defer ed.allocator.free(overrides);
    try testing.expectEqual(@as(usize, 1), overrides.len);
    try testing.expectEqualStrings("Transform", overrides[0].component);

    // And a revert puts the prefab's value back.
    ed.requestRevertPrefab();
    ed.preFrame();
    try testing.expectApproxEqAbs(
        @as(f32, 1),
        ed.world().get(inst, ecs.components.Transform).?.position.x,
        0.0001,
    );
    const after = ed.overridesOf(inst);
    defer ed.allocator.free(after);
    try testing.expectEqual(@as(usize, 0), after.len);
}
test "closing a document tab keeps the survivors and recycles the freed pane" {
    // Regression: the old closePane stored the LAST open pane in the freed
    // slot, so [A,B,C] closing B became [A,C,C]. The next open re-initialised
    // the live C, and shutdown freed B twice.
    var model = Model.init(testing.allocator, ecs.World.init(testing.allocator)) catch return error.OutOfMemory;
    defer model.deinit();
    var ed = Editor.init(testing.allocator, &model);
    defer ed.deinit();

    var pool = testing.allocator.alloc(code_pane.Pane, max_panes) catch return error.OutOfMemory;
    defer testing.allocator.free(pool);
    ed.setPanePool(pool);
    for (pool[0..3], 0..) |*pane, i| {
        pane.init(testing.allocator, "", if (i == 0) "a" else if (i == 1) "b" else "c") catch return error.OutOfMemory;
        pane.buffer.markSaved(); // the dirty guard must not block this close
    }
    ed.pane_count = 3;
    ed.active_pane = 1;
    ed.pane = &pool[1];

    ed.requestClosePane(1);
    ed.preFrame();

    try testing.expectEqual(@as(usize, 2), ed.pane_count);
    try testing.expectEqual(&pool[0], ed.pane_slots[0].?);
    try testing.expectEqual(&pool[2], ed.pane_slots[1].?);
    // The freed pane is parked at the tail for the NEXT open, not aliased.
    try testing.expectEqual(&pool[1], ed.pane_slots[2].?);
    try testing.expectEqual(&pool[2], ed.pane.?);

    for (ed.pane_slots[0..ed.pane_count]) |maybe| maybe.?.deinit();
}

test "moving a tab keeps every document index pointing at the same document" {
    var model = Model.init(testing.allocator, ecs.World.init(testing.allocator)) catch return error.OutOfMemory;
    defer model.deinit();
    var ed = Editor.init(testing.allocator, &model);
    defer ed.deinit();

    var pool = testing.allocator.alloc(code_pane.Pane, max_panes) catch return error.OutOfMemory;
    defer testing.allocator.free(pool);
    ed.setPanePool(pool);
    for (pool[0..3], 0..) |*pane, i| {
        pane.init(testing.allocator, "", if (i == 0) "a" else if (i == 1) "b" else "c") catch return error.OutOfMemory;
        pane.buffer.markSaved();
    }
    ed.pane_count = 3;
    ed.active_pane = 1;
    ed.pane = &pool[1];
    ed.split = true;
    ed.split_left = 1;
    ed.split_right = 2;

    // Drag C (index 2) to the front: [A,B,C] -> [C,A,B].
    ed.moveTab(2, 0);
    try testing.expectEqual(&pool[2], ed.pane_slots[0].?);
    try testing.expectEqual(&pool[0], ed.pane_slots[1].?);
    try testing.expectEqual(&pool[1], ed.pane_slots[2].?);
    // Active B moved from 1 to 2; the right half kept its DOCUMENT (C), now 0.
    try testing.expectEqual(@as(usize, 2), ed.active_pane);
    try testing.expectEqual(&pool[1], ed.pane.?);
    try testing.expectEqual(@as(usize, 0), ed.split_right);
    try testing.expectEqual(&pool[2], ed.pane_slots[ed.split_right].?);

    for (ed.pane_slots[0..ed.pane_count]) |maybe| maybe.?.deinit();
}

test "Save As prefills the current path without touching the filesystem" {
    var model = Model.init(testing.allocator, ecs.World.init(testing.allocator)) catch return error.OutOfMemory;
    defer model.deinit();
    var ed = Editor.init(testing.allocator, &model);
    defer ed.deinit();
    ed.setSceneFile("samples/level_02.zson");
    ed.requestSaveAs();
    try testing.expect(ed.save_as_open);
    try testing.expectEqualStrings("samples/level_02.zson", std.mem.sliceTo(&ed.save_as_path, 0));
    ed.save_as_open = false;
}

test "inspector lock holds a generation-checked entity" {
    var model = Model.init(testing.allocator, ecs.World.init(testing.allocator)) catch return error.OutOfMemory;
    defer model.deinit();
    var ed = Editor.init(testing.allocator, &model);
    defer ed.deinit();

    // No selection: locking is refused instead of freezing "nothing".
    ed.toggleInspectorLock();
    try testing.expect(!ed.inspector_locked);

    const e = try ed.world().spawn(.{ecs.components.Name.init("locked")});
    ed.selection = e;
    ed.toggleInspectorLock();
    try testing.expect(ed.inspector_locked);
    try testing.expectEqual(e, ed.inspector_locked_entity.?);

    // Changing the selection does not change what the inspector will show.
    const other = try ed.world().spawn(.{ecs.components.Name.init("other")});
    ed.selection = other;
    try testing.expectEqual(e, ed.inspector_locked_entity.?);

    ed.toggleInspectorLock();
    try testing.expect(!ed.inspector_locked);
    try testing.expect(ed.inspector_locked_entity == null);
}

test "New Scene waits for unsaved-work confirmation and Quit respects it" {
    var model = try Model.init(testing.allocator, ecs.World.init(testing.allocator));
    defer model.deinit();
    var ed = Editor.init(testing.allocator, &model);
    defer ed.deinit();

    const keep = try ed.world().spawn(.{ecs.components.Name.init("keep me")});
    ed.dirty = true;

    // The command is HELD, never queued from the click: no frame may replace
    // the document before the user chooses. This was silent data loss.
    ed.requestNewScene();
    try testing.expect(ed.confirm_open);
    try testing.expectEqual(ConfirmAction.new_scene, ed.confirm_action);
    try testing.expectEqual(@as(usize, 0), ed.actions_len);
    ed.preFrame();
    try testing.expect(ed.world().isAlive(keep));
    try testing.expect(ed.dirty);

    // Cancel leaves the scene AND its dirty marker exactly as they were.
    ed.confirmCancel();
    try testing.expect(!ed.confirm_open);
    try testing.expectEqual(ConfirmAction.none, ed.confirm_action);
    ed.preFrame();
    try testing.expect(ed.world().isAlive(keep));
    try testing.expect(ed.dirty);

    // "Don't Save" dispatches on a later frame, never inside the click.
    ed.requestNewScene();
    ed.confirmDiscard();
    try testing.expect(!ed.confirm_open);
    ed.preFrame();
    try testing.expect(!ed.world().isAlive(keep));
    try testing.expect(!ed.dirty);

    // A clean document still quits immediately — no pointless dialog.
    ed.requestQuit();
    try testing.expect(ed.should_quit);
}

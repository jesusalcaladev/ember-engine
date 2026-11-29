, editor-only, run-editor, ui-demo, bridge, stubs.

5) BUILD/TEST TOPOLOGY (relevant when changing anything)
- `zig build test` aggregates: WGSL tint validation of 8 shaders (new WGSL must be added to the list in build.zig or it is silently absent) + editor core, session, core, ecs, project, script, physics, audio, assets, platform, project_hook, Lua API acceptance + m3 acceptance, render/test_root (comptime guard: root MUST end with `render/test_root.zig` or build @panics — do not move it), ui/test_root, editor-tools tests.
- `zig build` default installs ember runtime, ember-profile, editor, ui-demo, etc. Editing any installed artifact can break the build check even when tests pass.

6) IMPLICATION FOR THE LEAD
- The mission is already definition-of-done satisfied (both graded checks green). Any change must keep both green with the warm cache; highest-risk edits are: inserting into the ECS component registry, touching metadata/stubs without regeneration, moving render/test_root, adding an unregistered WGSL, or breaking a windowed artifact used by `zig build`.
- Low-risk, goal-aligned improvement candidates from the open lists: file dialogs/paths for the editor, group-transform gizmo for multi-select, shape/polygon edit handles, measured editor overlay cost, doc/audit consistency passes, and optimization work guarded by the existing benches. Keep every change small and re-run both checks.

<!-- mission:recon -->
## WHAT THE PROJECT ACTUALLY LOOKS LIKE
### RECON · architecture
RECON — ARCHITECTURE / UI-DUX focus (read-only, no files changed)

FILES: path:line-range — what it does
- README.md:1-159 — engine identity, stack (Zig 0.17 / Dawn / Box2D v3 / LuaJIT / miniaudio / Dear ImGui+ImGuizmo), build/run commands, cache rules, layout map.
- AGENT.md:1-100 — the working contract: docs ownership, Zig 0.17 bans (@cImport, `a ** b`, bufPrintZ), append-only component registry, typed Lua bindings must be mirrored in metadata.zig + stubs, no-allocation frame loop, measure-don't-assume.
- spec.md:58,125,128,150 — editor overlay ≤ 2.0 ms; one process/one window; offscreen render; per-subsystem tagged allocators; "charging the editor's cost to the exported game's budget" forbidden.
- .mission/criteria.json:1-45 — the ONLY graded checks: `unit` = `zig build test` (exit0, 120 s) and `build` = `zig build` (exit0, 120 s). Nothing UI-specific is graded.
- UI_QUALITY_AUDIT.md:1-67 — review artifact listing shipped UI strengths and ordered open gaps (overlay measurement, docs/metadata gate, group transforms, shape handles, native folder browser).
- docs/EDITOR-SURFACE.md:1-238 — the binding contract the editor must use (typed setters, NO `set_field(name,value)`, physics/light/render/environment Lua API, what exists vs what is done/open).
- docs/architecture/overview.md:1-295 — layer diagram, Actor+Signals public facade over internal ECS, frame step order, module map, spec §7 invariants.
- build.zig:1-960,961-1254 — module graph and every build step. Entry points at :455-459 (`ember`), :946-950 (`ember-editor`), :1211-1219 (`ember-ui-demo`). Tests at :732-769 (core/ecs/editor/session/script/physics/audio/assets/platform/hook/API), :974-980 (editor tools), :1040-1053 (render), :1236-1253 (ui tests, `test-ui`, wired into `test`). UI module at :1067-1139 (ui_mod + ImGui/ImGuizmo/dawn WGSL C++ shim), editor_ui_mod at :905-965.
- src/engine/root.zig:1-69 — the single public boundary; re-exports core/ecs/platform/render/batcher/atlas/render2d/particles/fade/tint/light/lighting_driver/physics/script/project/assets/audio. `:51-69` explicitly references render.backend_null so hidden tests actually run.
- src/tools/editor/main.zig:1-180 — editor entry: one process, 3 halves (world / viewport / ImGui overlay). Args at :87-109 (`--frames`, `--headless`, `--project`, `--scene`, `--empty-scene`, `--physics-debug`, `--smaa`, `--gpu-smoke`). `main` at :393; geometry computed at :1172-1175; shell draw at :1423-1428; `renderer.drawOverlay` at :1636-1642; summary at :1679.
- src/tools/editor/editor_state.zig:145-245 — public state contracts: Workspace enum {scene,game,script,sprite,curve,audio}, PanelVisibility, Layout {left/right/console/history/split}, BottomTab, PlayState, max_panes=8, store_keys.physics_debug. `:245-340` — `Editor` struct: model, console, assets, borrowed tilemap/pane pointers, viewport, selection, play state + snapshot, workspace, curve_panel, audio_panel, theme_preset, frame timing; `:3041` global `ed_mod.active`.
- src/tools/editor/shell.zig:1-200 — documented Unity-style dock composition and Geometry struct/layout (:137-200). `:241` `dock()` helper; `:396-832` panel bodies (hierarchy, inspector, history, bottom dock, console prompt, tilemap, sprite, outline, help, curve, audio); `:832-1046` drawPane (VSCode-style document tabs, raw draw-list primitives); `:1046-1100` main `draw()`; `:1485` workspace tabs; `:1672-1770` transport/status; `:1770` status bar; `:1839-2555` modals/palette/menubar/component-picker/new-script.
- src/engine/ui/root.zig:1-160 — `engine.ui`: pure-function components, state in reactive.Store, one palette in theme.zig, re-export shortcuts (Button/Checkbox/TextField/CodeView/Select/Tabs/Modal/Status etc.) at :98-136.
- src/engine/ui/theme.zig:1-120 — the only file with literal colours; Palette (:41-93), contrast helpers (:95-114), presets. Meters/tokens are the only legal way to restyle.
- src/engine/ui/test_root.zig:1-55 — headless UI test root; only decision tests (keys drift vs pinned imgui.h, palette packing, store/memo), no pixel submission.
- src/engine/ui/cimgui.zig:806 + src/engine/ui/cimgui/ember_imgui_shim.cpp — the C ABI and the one-ImGui-call-per-symbol shim; build.zig:1103-1139 compiles ImGui C++ + imgui_impl_wgpu with IMGUI_ENABLE_DOCKING.
- src/engine/session/root.zig:48, model.zig:799, play.zig:271, undo.zig:447, graph.zig:749 — headless editing session (selection SET, Play/Stop bit-exact snapshot, undo journal).
- src/engine/editor/root.zig:
<!-- /mission:recon -->
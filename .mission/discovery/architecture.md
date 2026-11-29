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
- src/engine/editor/root.zig:89, external.zig:394, lang/lua/*, doc/* — headless non-UI half of the code editor (buffer, cursor, lexer, parser, completion, diagnostics, find/fold) shared with ember-bridge.
- src/tools/ui_demo/main.zig:36-134,134-780 — `Gallery`: the component gallery/regression suite where every widget is on screen at once.
- scripts/warm-cache.sh, docs/BUILD_AUDIT.md — cold-build fix (~63 s cold, ~1 s warm); `.zig-cache` must not be deleted.

CURRENT BEHAVIOR
- The engine is large and mature (M0-M14): ECS+Actor+Signals, .zson, Dawn renderer with offscreen target + SMAA, Box2D, LuaJIT behaviors, audio, assets, lighting, particles, tilemap, project.config.
- The editor exists and is substantial: ImGui docking-style fixed docks (menu/top toolbar/Hierarchy/centre tabs/Inspector+History/bottom Project+Console/status), VSCode-like Lua code pane with tabs/folding/completion/Ctrl+Click help, viewport with gizmo/picking/Play-in-editor, inspector driven by typed Lua setters, asset browser, prefab flow, tilemap/sprite/curve/audio panels, native Save-As and New Project modals with fixed buffers.
- Commands that already run: `zig build`, `zig build test`, `zig build run`, `zig build bench`, `zig build test-api`, `zig build test-ui`, `zig build test-script`, `zig build test-project`, `zig build test-light`, `zig build stubs`, `zig build editor`, `zig build run-editor`, `zig build ui-demo`, `bash scripts/warm-cache.sh`.
- Graded status: both `zig build test` and `zig build` exit 0 (criteria.json, journal 2026-11-27); cold builds are the timeout risk, warm cache is green in ~1 s.
- Known open UX gaps (UI_QUALITY_AUDIT.md:35-50): overlay ≤2 ms never published; docs/metadata consistency not automated; group transform of multi-selection not implemented (gizmo edits current object only); shape handles for `physics.reshape` / `occluder.set_polygon` missing; native folder browser missing.

CONSTRAINTS (must not break)
- Zig 0.17: no `@cImport`, no `a ** b`, no `std.fmt.bufPrintZ`; use translate-c package and core/{type_info,fmt}_compat.zig.
- Zero allocations inside the frame; frame arena + pre-reserved budgets; tracker panics on in-frame growth. Editor allocates Play snapshot/encode only in `preFrame`, outside the guard.
- Component registry is APPEND-ONLY — dense ids are the .zson encoding; never insert into component_list. Components are plain POD: no pointers/slices/unions; no callbacks, only names/handles.
- The public gameplay API is Actor + Components + Signals; ECS is internal; Lua only through bindings. Any new binding = binding + registered_names + metadata.bindings + regenerated `meta/ember.lua` (compile error gate). Never hand-edit meta/ember.lua.
- "A component is a pure function of props" (ui/root.zig:3-16); state belongs in reactive.Store by path; OWN palette in theme.zig — a widget writing a literal colour is a contract violation.
- One process/one window; game always offscreen; editor composes; Play-in-editor must restore a bit-exact world via `.zson` hash; spec frame p50 ≤7 ms, overlay ≤2 ms, editor ≤512 MB empty / 1.2 GB full.
- Docs rule (AGENT.md §1): every API named in docs must exist in src/engine/script/metadata.zig; every reference page names its source file; docs/ documents the engine, not projects/agents.
- Module ownership is fragile: a Zig file belongs to exactly ONE module. `api_meta`/`script`, `render`/`ui`/`editor` are deliberately split to avoid "file exists in modules X and Y"; build.zig comments at :302-313, :377-382, :988-1006 explain the exact traps. Adding

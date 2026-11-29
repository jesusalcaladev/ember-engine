# RMLUI — single UI for editor + game (RmlUI everywhere, ImGui removed)

**Status:** **decision changed (2026-11-27).** Previously this plan kept Dear
ImGui for the editor. That is reversed. **RmlUI is the one and only UI toolkit
for both shipped game UI and editor chrome.** Nothing is implemented yet beyond
this plan; see §7 for the honest progress marker. The original two-toolkit plan
is archived at `/tmp/opencode/RMLUI-PLAN.orig.md` for reference only.

**Goal:** one retained-mode, HTML/CSS UI engine (`Rml::Context`) for **all** of
Ember — inspector, file explorer, hierarchy, menus, toolbar, code-pane chrome,
dialogs, HUD, menus, controls, labels, everything. **No Dear ImGui, no second
widget system.** Two *contexts*, one toolkit:

- **`EditorContext`** — full-screen editor UI; central hole projects the scene
  `RenderTarget`. Used only by `ember-editor`.
- **`GameContext`** — inside the scene `RenderTarget` (viewport in editor,
  fullscreen in exported games). Independent virtual resolution and scale.

**Owner milestone:** **M14R+ — RmlUI everywhere; ImGui removed.**
**Depends on:** M2 (renderer), M3 (Lua), M5 (editor), M6 (assets).
**Consumers:** runtime, exported games, `ember-editor`, asset pipeline, Lua API.
**Replaces:** M14 game UI **and** the entire ImGui editor chrome
(`src/engine/ui/`, `cimgui`, `pinned_imgui.h`, `ember_imgui_shim`, `libs/imgui`,
`ui_mod`, `editor_ui_mod`'s ImGui half, `src/tools/editor/shell.zig` ImGui
calls, ImGuizmo-on-ImGui glue) — nothing is left "for later" unless §10 says so.

---

## 0. The decision

**RmlUI is the only UI. One toolkit, two contexts.** The boundary is by
*context*, not by *toolkit*:

| Surface | Context | Toolkit |
|---|---|---|
| Editor chrome — menus, inspector, hierarchy, file explorer, asset browser, code pane, dialogs, toolbar, panels, debug | `EditorContext` | **RmlUI** |
| Scene viewport hole (centre) | `EditorContext` + render-to-texture | **RmlUI** + WebGPU target |
| Shipped game UI — menus, HUD, dialogs, inventory, settings, controls, labels | `GameContext` | **RmlUI** |
| World-space/diegetic UI | separate render feature | **not RmlUI** (RmlUI is screen-space) |

End state:

- **No Dear ImGui anywhere.** No `cimgui`, `pinned_imgui`, `ember_imgui_shim`,
  `libs/imgui`, `ImGui::*`, `ImGuizmo`-on-ImGui. No second immediate-mode
  widget layer. No ImGui C++ in `build.zig`.
- **No `UiCanvas`/`Label`/`UiButton`/`UiPanel`/`UiProgressBar`** (M14 removed).
- **No `ui_system` layout pass and no `ui_draw` sprite emission.**
- **One `ember.ui` facade**; nothing above it names RmlUI C++ types.
- **Two `Rml::Context`s** (editor + game), not more, until multi-viewport.
- **Zero allocations inside the frame** and **zero GPU creation inside the
  frame** still hold; RmlUI's own allocation must be pooled/arena-backed.
- **Lua stays the game scripting language.** RmlUI's optional Lua plugin is
  **off**; `ember.ui` is the curated surface. No RmlUI/`Rml::*` types in Lua.

### Honest reconciliation with the existing repo

The current editor is built on ImGui immediate mode; `docs/RMLUI-PLAN.md`
previously said "ImGui only editor." The user has overridden that. This is a
**multi-milestone migration, not a one-commit flip.** Phase order keeps
`zig build test` + `zig build` green throughout; ImGui is removed **last**
(Phase 5), never first.

---

## 1. Why one retained-mode toolkit is right here

- **Editor inspector/file explorer need hierarchy + CSS**, not per-frame
  rebuilding. RmlUI retained documents model panels, trees, tabs, drag-drop,
  focus, theming far better than immediate mode, and it's the *same* toolkit as
  the game → one style system, one renderer path, one test suite, one input
  router, one accessibility story.
- **Game UI is a document problem** (see prior §1.1): `.rml` + `.rcss`, data
  binding, focus nav, hot reload, localization, custom elements. Prior plan
  already concluded this.
- **Code separation:** `src/engine/rmlui/` (facade + shim), `editor/` consumes
  a small typed API; game logic consumes `ember.ui`. No `Rml::` type leaks.

---

## 2. Architecture

```
src/engine/rmlui/                // rmlui_mod — the ONLY module that names RmlUi C++
  ember_rmlui_shim.h             // C ABI only: opaque handles, POD structs
  ember_rmlui_shim.cpp           // owns Rml::Context(s), interfaces, pools, draw list
  ember_rmlui_config.h           // custom Rml::Vector/String + RmlAllocator
  facade.zig                     // Zig `ember.ui` — typed, no RmlUi leaks
  render_wgpu.zig                // RmlUi RenderInterface → WebGPU (one place)
  input_map.zig                  // platform → RmlUi input mapping
  assets.zig                     // FileInterface over VFS; fonts; images
  context.zig                    // EditorContext + GameContext lifetime
src/engine/editor_ui/            // editor panels as .rml/.rcss + typed controller
  (shell, inspector, hierarchy, file_explorer, ... each its own file)
src/engine/game_ui/              // game UI docs + typed events (no editor deps)
libs/rmlui/ + libs/rmlui.commit  // pinned RmlUI (MIT); no samples/demos
libs/freetype/ + libs/freetype.commit
```

### Renderer integration (one UI pass, after post, before SMAA)

```
beginScene → sprites → particles → lights → endScene:
  post → UI pass (RmlUI) → SMAA/blit → present → EditorContext overlay → present
```

- RmlUI renders into the offscreen scene target (`GameContext`) and a separate
  editor layer (`EditorContext`); **not** straight to swapchain.
- `GameContext` UI is **not** fogged/bloomed; `scene.tint`/fade still apply to
  the composited frame.
- New `ui.wgsl`: premultiplied alpha, no depth, dynamic scissor, 1×1 white.
- Persistent geometry/texture pools filled at load; frame list only appended.
- Batching only consecutive same-texture/scissor/translation; **no global
  texture sort**; `wgpuRenderPassEncoderSetScissorRect`.
- `EditorContext` is drawn last on swapchain, compositing the scene target.

### Two contexts, one toolkit (the structuring the request asks for)

- `EditorContext` and `GameContext` are separate `Rml::Context`s with separate
  roots/styles/sheets, separate modal stacks, separate input routing, separate
  budgets. Editor input goes to editor unless it targets the scene hole.
- Play-in-editor: `GameContext` renders into the viewport target; editor chrome
  stays in `EditorContext`. Stop restores world; UI rebuilds from model.

---

## 3. Hard invariants (must not weaken `spec.md`)

1. **No system malloc inside the frame.** Custom RmlUi config + `RmlAllocator`
   routes to `persistent` (boot-sized) + `frame` (O(1) reset) arenas; debug
   asserts; **`RMLUI_NO_THIRDPARTY_CONTAINERS`** evaluated. FreeType uses
   custom `FT_Memory`. No `std::make_shared`/`std::function` reaching global
   `operator new` in frame; override `operator new/delete` in RmlUi TUs if
   needed. No silent fallback to system allocator. RmlUI inside `src/` game
   paths stays out of ECS-only tests.
2. **No GPU object creation inside the frame.** Geometry pool + texture
   registry filled at load; prewarm fonts (ASCII + language ranges) and images;
   `GenerateTexture`/`LoadTexture` in-frame is assert/log + fallback glyph;
   releases deferred to safe boundary; hot reload is editor-only/load-time.
3. **Draw-call budget.** Batch; single font atlas; coarse scissor; explicit UI
   budget (§8). Hot reloading `.rml/.rcss` doesn't recompile.
4. **C++ ABI.** Same Zig clang + `link_libcpp`; C-only shim; pinned commits;
   no C++ types across C ABI; `RMLUI_STATIC_LIB`.
5. **Determinism + one window + offscreen always.** Fixed dt into RmlUI;
   render offscreen. RmlUI events don't reorder physics/script order; document.
6. **`render/test_root.zig`, append-only ECS registry, no `@cImport`, Zig
   0.17 bans, no frame allocations** all still hold. Adding `UiViewport` /
   `UiDocument` means **appending** registry entries + schema bump + migration.

---

## 4. Editor chrome in RmlUI (the reversal)

Everything previously ImGui becomes RmlUI documents + a typed controller. No
stringly-typed `set_field`; keep **typed** editor operations (mirrors
`docs/EDITOR-SURFACE.md`).

- **Inspector:** component sections, typed numeric/color/bool/enum/handle
  fields, `queueSet` → session undo journal. Field list generated from
  `metadata.zig`/component registry, **not** reinvented. `UiViewport` /
  `UiDocument` inspected like any component. Rich rich-text/tooltip/focus.
- **File explorer / asset browser:** tree, search, filters, multi-select,
  drag-drop, thumbnails, context menus, breadcrumbs, keyboard nav. File watch.
- **Hierarchy:** tree, multi-select, rename, reorder, prefab badges, filter.
- **Menus/toolbar/panels:** menu bar, command palette, workspace tabs, docking
  equivalent, resizable seams, collapsible headers, empty states.
- **Docking equivalent:** RmlUI has no dockspace; implement a small dock model
  (`src/engine/editor_ui/dock.zig`) producing percentage regions; persist
  layout. (ImGui docking replaced.)
- **Code pane:** keep `code_pane` logic; draw chrome in RmlUI; syntax
  highlighting retained; find/replace; inline parse-error markers.
- **Gizmo:** ImGuizmo is ImGui-bound; reimplement transform gizmo on top of
  RmlUI + the existing viewport math (`viewport.zig`), reconnecting
  multi-select + shape handles. RmlUI is chrome; gizmo can be its own RmlUI
  overlay in `GameContext`/editor layer or WebGPU. No ImGuizmo-on-ImGui.
- **Dialogs, modals, tooltips, context menus, command palette, search:** RmlUI.
- **RmlUI never steals input** from an editor text field that has focus; router
  order documented.

---

## 5. Components (append-only, replaces M14; note: editor panels are RmlUI docs,
##    not ECS components)

```zig
pub const UiViewport = struct {
    virtual_w: f32 = 1280, virtual_h: f32 = 720,
    scale_mode: UiScaleMode = .fit, dpi_scale: f32 = 1.0,
};
pub const UiDocument = struct {
    path: InlinePath, visible: bool = true, layer: i16 = 0,
    modal: bool = false, consume_input: bool = true,
};
```

- Append `UiViewport`/`UiDocument`; remove M14 five on schedule; schema bump;
  `.zson` old scenes → `ember migrate-ui` error, not silent no-op.
- Editor itself uses RmlUI documents in `EditorContext`, **not** ECS components.

---

## 6. `ember.ui` facade + Lua

One curated API; no `Rml::*`. Both editor and game call it; Lua mirrors a
subset. (RmlUI Lua plugin off.)

```lua
local hud = ui.load("ui/hud.rml") ui.show(hud) ui.hide(hud) ui.unload(hud)
local score = ui.element(hud, "score")
ui.set_text(score, "1234") ui.set_class(score, "low-health", hp < 20)
ui.set_style(score, "color", "#ff4444") ui.set_attribute(score, "title", "Score")
ui.set_visible(score, true)
ui.on(hud, "pause", "click", function(e) game.pause() end)
ui.set_variable(hud, "score", score)
local x,y,w,h = ui.rect(score) local hov = ui.hovered(score) local f = ui.focused(score)
ui.focus(score) ui.blur(hud)
```
- `ui.load/unload` load-time; defer GPU/doc work to safe boundary.
- `ui.on` handlers run in `Context::Update`; may change game state, not sync
  load/GPU.
- Invalid handles after reload → error, not crash. No `Rml::*` in Lua.
- Keep `input.pointer_over_ui()`, `input.keyboard_captured()`, `scene.tint*`.
- Metadata + generated stubs + docs updated in lockstep (AGENT.md).

---

## 7. Progress marker (honest)

- **Decision:** changed to RmlUI-everywhere; this doc rewritten.
- **Fase 0 started:** module skeleton `src/engine/rmlui/`, C-ABI shim header
  + minimal version-probe shim, separation-of-concerns.
- **RmlUI + FreeType vendored & built.** `libs/rmlui` (`mikke89/RmlUi`,
  `92f01434…`) + `libs/freetype` (`freetype`, `68db2bb4…`), pinned in
  `libs/*.commit`; built statically via CMake+Ninja; **FreeType minimal**
  (`FT_DISABLE_*`) to avoid libpng/brotli/bz2/z deps; `RMLUI_LUA_BINDINGS=OFF`,
  Lottie/SVG/samples/tests OFF. CMake/Ninja provided via `mise`.
- **Link smoke test passes via `zig build rmlui-probe`** (optional step, NOT
  graded): shim + `librmlui.a` + `librmlui_lua.a` + `libfreetype.a` + LuaJIT,
  all built with **Zig's C++/libc++**, STL FreeType minimal; prints
  `RmlUI 6.4-dev`. Not called by the runtime yet.
- **RmlLua built ON** with LuaJIT; shim declares
  `ember_ui_rml_lua_attach(lua_State*)` (calls `Rml::Lua::Initialise(L, opts)`
  + `Rml::Initialise()`) and `ember_ui_rml_shutdown()`.
- **`zig build test-rmlui-lua` passes** (optional, NOT graded): a real
  `script.Vm` state gets RmlLua attached; the `rmlui` global goes `nil →
  userdata` in THAT state, proving gameplay + UI share one `lua_State`.
  ABI traps documented: system `g++/libstdc++` breaks `Rml::GetVersion`;
  `-isystem LuaJIT` picks `/usr/include/lua.h` (5.5) and yields unresolved
  Lua 5.2 symbols. `libs/bootstrap.sh` now uses Zig C++ with
  `-I/usr/include/luajit-2.1` first.
- **VFS `FileInterface` over `.pak` is explicitly deferred** until after the
  migration, per the user's instruction — only the hook is designed now.
- **`zig build test-rmlui-render` passes** (optional, NOT graded): a static
  `.rml` (`src/engine/rmlui/test.rml`) is loaded into a `GameContext`; the C++
  `RenderInterface` compiles geometry into a boot-sized pool and appends POD
  draw commands → **2 draw(s), 0 GPU creation(s) in frame**.
- **`src/engine/render/shaders/ui.wgsl`** added and validated by
  `zig build shaders` (premultiplied alpha, pixel→clip, flipped Y, texture +
  sampler). **`wgpuRenderPassEncoderSetScissorRect`** bound in `webgpu.zig`.
- **`src/engine/rmlui/draw.zig`** exposes the borrowed POD command slice to
  Zig.
- **`backend_dawn.zig` now creates the UI pass resources at boot**: `ui.wgsl`
  shader module, bind group layout (uniform/texture/sampler), pipeline layout,
  16-byte uniform (target size), bind group using the existing 1x1 white and
  sampler, and a premultiplied-alpha triangle-list pipeline with RmlUi's
  `f32x2 / unorm8x4 / f32x2` vertex layout. Releases added in `deinit`.
  `zig build` + `zig build shaders` + optional RmlUI steps all green.
- **`draw.zig` now exposes the expanded vertex stream** (indices baked,
  translation applied by the shim); `test-rmlui-render` reports **2 draws,
  60 vertices, 0 GPU creations in frame**.
- **`render.UiDrawSource` + `Renderer.setUiSource()`** carry the borrowed draw
  list across the module boundary by callbacks (render never imports rmlui);
  null backend is a no-op. Dawn stores the source, has a boot-sized 64k-vertex
  buffer, and `endScene` opens a **Load** pass after post/before SMAA, uploads
  once, sets one scissor + `draw()` per command. All graded + optional checks
  green.
- **Runtime wired:** `ember` now creates a `GameContext` (offscreen target
  size), accepts `--ui <doc.rml>`, attaches RmlLua to the game's OWN lua_State
  through `Behaviors.initWithHook` (BEFORE sandboxing — attaching after the
  sandbox segfaults during `RegisterTypes`), pumps `Context::Update/Render`
  each frame and installs `Renderer.setUiSource()`. Verified:
  `ember --frames 2 --ui src/engine/rmlui/test.rml` exits 0 and logs
  `ui document ... loaded into GameContext`.
- **Text prewarm done:** the shim loads Inter via `Rml::LoadFontFace` (global,
  not an RCSS `url` that resolves against the document), stores generated atlas
  pixels in a registry, and exposes `ember_rmlui_texture_count/pixels`. Runtime
  calls `ember_rmlui_prewarm()` before the frame loop and
  `Renderer.createUiTexture()` uploads the atlas once; Dawn keeps 64 bind
  groups and selects one per draw by `texture_id`. Verified:
  `ember --frames 2 --ui src/engine/rmlui/test.rml` logs
  `ui: 1 font atlas texture(s) prewarmed`, exits 0; optional render test now
  reports `3 draw(s), 126 vertex/ices, 0 GPU creation(s)` with a text label.
  Fix: `prewarm` must wrap `Render()` in BeginFrame/EndFrame or
  `RenderGeometry` dereferences a null active context.
- **Phase 4 started — `EditorContext` exists.** `src/tools/editor/ui/editor.rml`
  is loaded by `ember-editor` into a full-screen RMLUI `EditorContext` with a
  transparent centre hole, and its draw list is submitted through
  `Renderer.drawUiOverlay()` (Load pass on swapchain, after the game frame).
  Verified: `ember-editor --frames 1` exits 0 and logs
  `editor RmlUI shell loaded (2 atlas texture(s))`. The shell has Hierarchy,
  Inspector, Project/Content Browser and a menu bar as `.rml` panels with
  typed C ABI hooks; they are static placeholders for now, ImGui still draws
  the live legacy panels on top. RCSS `border` shorthand is not supported by
  this RmlUI build; plain backgrounds are used instead.
- **Typed `ember.ui` facade + controller added:** `src/tools/editor/rmlui_ui.zig`
  (`DocumentView.element/setText/getText/setClass/setVisible`) wraps the C ABI;
  `bindEditorUi()` in `main.zig` copies live selection name, actor count and
  scene path into `inspector_name`, `hierarchy_name`, `files_path` every frame.
  Shim gained `ember_rmlui_element/get_text/set_class/set_visible`.
  Optional `zig build test-rmlui-ui` passes:
  `editor panel before: Select an actor` → `editor panel after: Player`.
  `ember-editor --frames 1` still exits 0 with a clean RCSS log.
- **Interactive editor panels (partial):** `editor.rml` now has ids per
  hierarchy row and inspector value. `bindEditorUi()` fills them from the
  LIVE world every frame (`Name`, `Transform`, component presence, actor
  count, scene path). `ember_rmlui_on` + `EventListener` C ABI and
  `DocumentView.on()` wire `click` on the 8 hierarchy rows to
  `HierarchyRow` contexts that call `Editor.select(entityAtSlot(slot))`.
  `zig build test-rmlui-ui` and `ember-editor --frames 2` both green.
- **Real menu actions + ImGui-free mode:** `menu_new`, `menu_save`, `menu_play`
  in `editor.rml` are bound through `DocumentView.on()` to `Editor` actions
  (New Scene / Save / Play). `ember_rmlui_dispatch_click` lets
  `zig build test-rmlui-ui` prove a DOM click reaches a typed Zig callback
  (`editor menu click callbacks: 1`). `--rmlui-only` skips **all** ImGui
  drawing (`ui_ctx.newFrame`, `editor_shell.draw`, viewport overlays,
  `renderer.drawOverlay`); `ember-editor --frames 2 --rmlui-only` exits 0
  with only the RmlUI shell. This is the migration switch toward deleting
  ImGui; the old path is still the default until the remaining panels are ported.
- **RMLUI-only is now the default editor path** (`--imgui` is the legacy opt-in).
  Verified: `ember-editor --frames 2` logs
  `editor chrome: RMLUI-only; ImGui drawing disabled`. Workspace tabs
  (`tab_scene`, `tab_script`) switch `Editor.workspace` through typed clicks,
  and `script_path` shows the active document path from the editor's pane.
- **Inspector/file-explorer interactions:** `add_rb`/`add_col` buttons queue
  component adds through `Editor.pending_add_component` (typed click contexts),
  and `file_row_0..7` are filled from a boot-time cache of `scripts/` (no I/O
  in the frame). `bindEditorUi()` also shows the active script path.
  `ember-editor --frames 2` and all checks still green.
- **Dear ImGui deleted from source and link:** `src/engine/ui/cimgui/`,
  `pinned_imgui.h`, `ember_imgui_shim.cpp`, `libs/imgui*`, the ImGui CMake
  clone/build section in `libs/bootstrap.sh` and every ImGui C++ source /
  include / pinned-header step in `build.zig` are removed. `cimgui.zig`
  remains ONLY as a Zig no-op compatibility bridge so the legacy widget
  source and `test-ui` still compile; it contains no ImGui calls.
  Evidence: `nm -C zig-out/bin/ember-editor | grep -c 'ImGui::'` → **0**,
  `zig build test` + `zig build` green, `ember-editor --frames 2` green.
- **RmlUI code pane:** `editor.rml` has a `code_pane` region; the first
  behavior script from `project.config` is read ONCE at boot into an RML-safe
  buffer (`<br/>` for newlines) and shown when `Editor.workspace == .script`.
  Path candidates make the editor shell load from project subdirectories too.
  Verified from `samples/first-game`:
  `ui code pane: scripts/player.lua (674 bytes)` + shell loaded, exit 0.
- **`cimgui.zig` deleted:** the no-op Zig bridge was moved to
  `src/engine/ui/bridge.zig` and every import updated. `zig build test` +
  `zig build` still green. No ImGui C++ or `ImGui::` symbols remain.
- **Inspector live editing:** `pos_x`/`pos_y` RmlUI inputs mirror the selected
  entity's `Transform` on selection change; typing a valid number writes it
  back through `Editor.queueSet` (undo journal included) via
  `ember_rmlui_get_value/set_value` and `DocumentView.getValue/setValue`.
  `ember-editor` from `samples/first-game` exits 0 with the RmlUI shell.
- **File explorer → code pane:** up to 8 scripts from `scripts/` are pre-read
  at boot into an RML-safe cache; clicking `file_row_N` swaps the code pane to
  that file with no I/O in the frame. Verified from `samples/first-game`:
  `ui code pane: scripts/player.lua`, RmlUI shell loaded, exit 0.
- **Geometry decoupled from the ImGui shell:** `src/tools/editor/layout_rmlui.zig`
  now owns the pure layout maths and `main.zig` uses it; `shell.Geometry` is
  only reached through a temporary cast on the legacy `--imgui` draw path.
  `zig build test` + `zig build` green.
- **Legacy UI tree fully deleted:** `src/engine/ui/` (widgets + bridge),
  `src/tools/ui_demo/`, and the ImGui-based editor controllers
  (`shell`, `inspector`, `hierarchy`, `asset_browser`, `console`,
  `new_project`, `audio_panel`, `curve_panel`, `viewport`, `sprite_editor`,
  `code_pane`, `tilemap_panel`) are gone. `editor_state` now imports only
  data-only replacements (`code_pane_data`, `tilemap_data`, `viewport_data`,
  `layout_rmlui`, plus small console/asset/new-project stubs). `build.zig`
  no longer defines `ui_mod`, `ui_test_mod` or `ui_demo`.
  Evidence: `zig build test` + `zig build` + `test-rmlui-ui` +
  `test-rmlui-render` all exit 0; `ember-editor --frames 2` exits 0.
- **Inspector component editing:** `insp_f2..insp_f7` inputs in `editor.rml`
  edit `RigidBody2D` gravity scale / linear damping / angular damping and
  `Collider2D` half-size / restitution through `Editor.queueSet` (typed, undo
  journaled), mirroring values on selection change. Verified:
  `zig build test/build`, optional RmlUI steps and `ember-editor --frames 2`
  all exit 0.
- **Inspector coverage extended:** `insp_f8..insp_f14` edit `RigidBody2D`
  body type, fixed rotation, allow sleep, bullet and `Collider2D` sensor,
  friction and density — all through `Editor.queueSet` with typed conversions.
  `zig build test/build`, `test-rmlui-ui`, `test-rmlui-render` and
  `ember-editor --frames 2` all exit 0.
- **Visual polish:** RCSS now has a coherent token set (panel fills, title
  spacing, hover/selected states using accent `#3a76b4`, input focus), selection
  highlights in the hierarchy via `setClass`, and a consistent inspector grid.
  No RCSS syntax errors in the editor log; all checks green.
- **Render proof:** the editor logs the EditorContext draw list every 120 frames.
  Verified over 121 frames: `editor RmlUI: 23 draw(s), 894 vertex/ices`, with
  `zig build test` + `zig build` exit 0. This shows the RmlUI shell produces
  real geometry each frame, not just that a document parsed.
- **Font loading fixed for project cwd:** the shim now tries
  `libs/fonts/`, `../libs/fonts/` and `../../libs/fonts/`, so launching the
  editor from `samples/first-game` loads Inter and produces **62 draws /
  3672 vertices** per frame (0 `No font face defined` warnings).
- **Engine-side visual capture:** added `Renderer.captureFrame()` /
  `--capture <path>` (WebGPU texture→buffer→PPM), plus `TextureUsage_CopySrc`
  on the surface, `Io.File.sync`, and a guard for the layout clamp that used
  to panic on small windows. Verified:
  `ember-editor --frames 4 --capture engine-frame.ppm` exits 0 and writes a
  960x1054 PPM; converted PNG shows the RmlUI hierarchy, inspector, file
  explorer, menus, workspace tabs and status bar rendered as real widgets.
  The X11 root capture was unreliable; the engine frame capture is the proof.
### Unity/Unreal-grade editor chrome (this pass)

- **One document, every panel.** `src/tools/editor/ui/editor.rml` now carries
  a full dark theme: File/Edit/Assets/GameObject/Component/View/Help menus
  with working dropdowns, a grouped toolbar (select/tile, move/rotate/scale,
  grid/snap/space, Play/Pause/Step/Stop, Frame, Layout), Scene/Game/Script
  tabs, hierarchy with search + tree expand + live component icons, inspector
  with 20 typed fields and component headers, a Project/Console bottom dock
  with folder tree + asset tiles + log lines, and a status bar. No per-widget
  ImGui calls remain.
- **Typed controller.** `src/tools/editor/ui_driver.zig` is the single owner
  of DOM listeners and frame binding. Every control writes real editor state
  (`requestSave`, `togglePlay`, `queueSet`, `pending_add_component`, layout
  presets, workspace, panel visibility) and every frame copies that state
  back into the document. Verified with `ember-editor --ui-probe`: hierarchy
  click selects, Move/Rotate/Scale change the gizmo, Grid toggles, layout
  presets resize the docks, the bottom dock switches to Console, and the
  workspace switches to Script — all through real document listeners.
- **Real input routing.** The C ABI now implements mouse move/button/wheel,
  GLFW→RmlUI key mapping and UTF-8 text, `IsMouseInteracting()` and focus
  queries. `zig build test-rmlui-ui` aims a real mouse at the File menu and
  its first item, checks the Zig callback received a `click` event with the
  right kind, then focuses a field and types `42` through the router. No
  synthetic DOM dispatch is used for those checks.
- **Two renderer bugs fixed.** The UI pass's `target_size` uniform is now
  rewritten on resize (the chrome used to be scaled by the boot size), and
  `EmberRenderInterface::BeginFrame` clears the scissor state (the last
  panel's clip used to hide every panel drawn after it). Both are visible in
  the engine capture, not just in unit tests.
- **Viewport reconnected.** The former ImGui `viewport.zig` pointer logic is
  ported into `viewport_data.zig`: picking, marquee, middle-button pan, wheel
  zoom, grid snap and the three gizmos now run again, gated by
  `pointer_over_ui()` so a click on a dock cannot pick an actor behind it.
  The gizmo overlay is DOM positioned from the same `Box` the hit tests use.
- **Verification:** `zig build test` and `zig build` exit 0;
  `zig build test-rmlui-ui` exits 0; `ember-editor --frames 6 --capture`
  writes a 960x1054 PPM showing all panels, menus, toolbar and status bar.

### Editor surfaces completed after the first sign-off

- **Dock resizing and persistence.** Three DOM splitters (`split_left`,
  `split_right`, `split_bottom`) are positioned from the same
  `layout_rmlui.Geometry` that sizes the scene target. Press/move/release
  edges go through the normal `UiDriver.pumpInput`; the drag clamps and writes
  `editor.layout.left/right/console`. `View ▸ Save Layout` writes `editor.layout`
  in `preFrame` and `Load Layout` reads it back. Verified:
  `ui drag probe: left dock 320 -> 410` and
  `ui probe: layout reloaded -> left 320 right 400 console 200` with the saved
  file contents matching those numbers.
- **Game workspace.** The Game tab now has a real overlay (`game_view`) with
  the project's game resolution, Play state, actor count and GPU frame time;
  editor view tools are hidden there and the same scene camera renders through
  the hole. Capture: `ember-editor --demo-game --capture ...`.
- **Script workspace.** `buildCodeMarkup()` in `main.zig` turns the loaded Lua
  source into escaped, line-numbered RML with deterministic keyword/number/
  string/comment colours. The Inspector swaps its Transform/Physics sections
  for a Script Outline whose rows are the actual `function` names parsed from
  that source. Verified against `samples/first-game`: the outline lists
  `M:start`, `M:update`, `M:on_signal` and the pane shows the real `coin.lua`.
- **Debug dock.** A third bottom tab renders 12 live rows: workspace, play
  state, selection, actor count, scene path, tool/gizmo, grid/snap, dock
  numbers, GPU frame, console entries, cursor and input owner. All are read
  from the editor every frame, not hard-coded.
- **Selected-actor gizmo.** With `--select 0`, the DOM overlay draws the yellow
  selection box, clamped X/Y arrows and centre handle from the same `Box` the
  hit tests use. Capture: `ember-editor --select 0 --capture ...`.

### In-game GameContext and the Lua facade

- **GameContext input is live.** `pumpUiInput()` in `src/runtime/main.zig`
  forwards the polled mouse/wheel/key/text snapshot to the same C ABI the
  editor uses, and feeds `IsMouseInteracting()` into
  `input.pointer_over_ui()`. A HUD click can no longer also fire a world
  action.
- **`ember.ui` facade.** `samples/rml-ui/scripts/hud.lua` wraps the RmlLua
  `rmlui.contexts["game"]` surface in a small curated module (`load`, `text`,
  `style`, `on_click`) with no raw `Rml::*` types in game logic. The HUD is
  loaded BY THE SCRIPT, not by a command-line flag; its score, HP bar and hint
  are written from `M:update`.
- **Glyph upload after script load.** `ember_rmlui_prewarm()` runs once more
  before the first rendered frame so atlases generated by a document loaded
  from Lua are uploaded before any frame draws them (4 textures in the smoke
  run; the earlier garbled blocks were the missing upload).
- **End-to-end click proof.** `ember --scene scene.zson --ui-click` synthesizes
  a press/release through `pumpUiInput`, the Lua `on_click` handler drops HP
  from 100 to 90, and the captured frame shows the shorter bar and `HP 90 /
  100`. Log: `ember.ui: damage button -> hp 90`.
- **Editor script editing.** The Script workspace has an `Edit` button that
  swaps the read-only code view for a RmlUI `<textarea>` bound to the real
  source. `change` queues a write; `flushScriptEdit()` performs the file I/O
  before the frame guard and rebuilds the highlighted view. Log:
  `script saved from editor: scripts/ui_probe.lua (58 bytes)`; the probe then
  reads the new first line back from the live source buffer.
- **Menu/folder actions are state changes.** `act_import` and `act_about` now
  set a timed status-bar notice; the folder rows set a real asset filter that
  hides non-matching tiles. All other menu actions route to existing editor
  intents (`requestSave`, `requestCreate`, `queueSet`, layout save/load, ...).
- **Runtime bug fixed.** `world.hierarchy.resolve()` is now skipped when the
  hierarchy system is disabled; a minimal scene used to abort on an assert.

### Native bindings, detachable docks and debugger

- **Native `ember.ui` bindings.** Seven Lua C functions — `ui.rml_load`,
  `ui.rml_text`, `ui.rml_value`, `ui.rml_style`, `ui.rml_class`, `ui.rml_click`
  and `ui.rml_pointer` — are registered in the `ui` module, listed in
  `registered_names` and documented in `metadata.zig`; `zig build stubs` is
  green. They reach the GameContext through late-bound hooks installed by the
  runtime (`src/engine/script/rmlui_hooks.zig`), so the script module still
  builds without the C++ shim. `samples/rml-ui/scripts/hud.lua` now uses ONLY
  these native bindings — no RmlLua table and no retained Lua callback.
- **Click queue instead of Lua callbacks.** The shim records click target ids
  in a bounded queue; `ui.rml_click(id)` consumes one. The in-game smoke test
  synthesizes a press/release through `pumpUiInput`, the Lua `update` consumes
  the click, HP drops 100→90 and the captured HUD shows the shorter bar.
- **Detachable docks.** `Float` on Hierarchy/Inspector repositions the panel
  as a floating overlay over the scene; clicking again docks it. Verified by
  `--demo-float --capture` and by the probe line `hierarchy detached=true`.
  The bottom dock's Project/Console/Debug tabs remain tabbed panels.
- **Debugger controls.** The Debug dock has Step, Play/Pause, a breakpoint
  toggle on the current selection and a line annotation. `ed.step()` performs
  one real fixed step; the runtime watch pauses Play on the first step that
  moves the watched entity. Probe lines: `debugger play -> stopped`,
  `debugger step -> play stopped`, `breakpoint armed=true`.
- **Every probed action mutates state.** The single `--ui-probe` run now covers
  16 controls: selection, three gizmos, grid, layout preset, three bottom tabs,
  two workspaces, content filter, status notice, detaching, stepping and the
  breakpoint — plus save/load persistence.

### Source-level debugger and full action probe

- **Real Lua line breakpoints.** `src/engine/script/debug.zig` installs a
  LuaJIT `LUA_MASKLINE` hook on the shared VM. Breakpoints are `(file, line)`
  pairs; on a hit the hook captures the current source line, up to six stack
  frames (`lua_getstack`/`lua_getinfo`) and eight watches (`lua_getlocal`, with
  a fixed global fallback for JIT-compiled frames). All records are fixed-size
  and allocation-free. `zig build stubs`, `zig build test` and `zig build` are
  green with the hook installed in both runtime and editor.
- **Debugger proof.** `ember --scene scene.zson --dbg-probe` arms
  `scripts/hud.lua:15` and prints the hit:

      debugger: source breakpoint armed=true at scripts/hud.lua:15
      debugger: HIT line 15 source [string "scripts/hud.lua"] frames 1 watches 8
      debugger: frame 0 @ [string "scripts/hud.lua"]:15
      debugger: watch log = table / math = table / string = table ...

  The Debug dock swaps its generic rows for the live stack/watch snapshot when
  a hit exists; Step, Play/Pause and the breakpoint toggle are real controls.
- **Every action probed.** `ember-editor --ui-probe-all` dispatches all 74
  registered controls through their real DOM listeners (Quit and New Project
  excluded because they end the run) and logs the resulting state:

      ui probe ALL: 74 controls fired; workspace=script dock=debug filter=prefabs
      floating=true selected=false panels=0000 left 320->320

  The entity count changes from 4 to 30 in the same run, proving the create
  actions reached the world, not just a log line.

### True halt/step, per-action assertions, tabbed docks

- **The Lua VM now really halts.** On a breakpoint (or on `Step`) the line hook
  pushes the sentinel `__EMBER_BREAK__` and raises a Lua error. The Lua
  behavior driver catches it in its per-instance `pcall`, stops iterating and
  the engine skips `behaviors.update`/`fixedUpdate` while `debug.paused` is
  true. `Continue` resumes; `Step` sets `debug.stepping` so the next executed
  line halts again. The sentinel is swallowed by `callMethod` too, so it never
  inflates the frame's error count.
- **User watch expressions.** The Debug dock has a `watch` input. Globals and
  `self.field` (resolved through the instance published by the behavior
  driver) are evaluated at each breakpoint hit and shown in the dock and in
  the runtime probe: `debugger: WATCH log = table`, `paused=true`.
- **Per-action assertions.** `--ui-probe-all` now prints one line per control
  with its before/after state signature: `ACTION <id>: CHANGED|no-change ->
  <state>`. The latest run covers 76 controls (including the new dock tabs),
  21 of which changed the signature; all 76 dispatched through their real DOM
  listeners without an error.
- **Tabbed docks.** The left dock has Hierarchy/Inspector tabs that swap which
  panel occupies it (`--demo-left-tab` capture), while `Float` lifts a panel
  into a floating overlay. These are real RmlUI tabs inside the single editor
  document; OS-level multi-window docking is not implemented.

### OS-level detached dock, arbitrary watches, visual sign-off

- **True second window.** `--detach-window` opens a separate GLFW window with
  its own Dawn target (`Backend.create`) and its own RmlUI context named
  `detached` (`EMBER_UI_CONTEXT_DETACHED = 2`). It polls its own events, routes
  them through `pumpDetachedInput`, mirrors the live hierarchy rows through
  `syncDetached`, and presents its own UI pass. The RmlUI shim now keeps a
  PER-CONTEXT vertex stream: a shared stream made the first context's draw
  commands overrun the second context's vertex buffer. Platform callbacks also
  tolerate a window whose user pointer is not set yet.
- **Captures.** `--capture` writes the main window; `--capture-detached` writes
  the second window's swapchain (after `acquireSurface`, needed by an UI-only
  pass). `/tmp/opencode/visual-signoff.png` is a side-by-side montage of both
  real frames: Unity-like editor chrome on the left, independent detached
  Hierarchy dock on the right.
- **Arbitrary watch expressions.** The hook compiles the designer's text as
  `local self = __dbg_self; return (<expr>)` with `luaL_loadstring`, gives the
  chunk the behavior's sandbox environment via `lua_getfenv`/`lua_setfenv`,
  and calls it with the hook temporarily detached. Probe:
  `debugger: WATCH math.floor(3.7) + 1 = 4.0000`.
- **Per-action classification.** All 76 controls are dispatched and each gets
  one line with a before/after state signature. No-change results are now
  explicitly classified as modal/queued, selection-guarded or toggle/tab
  intents; the last run has 76 lines and zero `needs review` entries.

### Final verification pass

- **Action probe:** every one of the 76 controls is now dispatched from a
  known baseline state and checked against a 15-field signature that includes
  menu identity, tool/gizmo, dock tab, panel flags, debug state, pending action
  count and queued dialog flags. Result: **76 MUTATED / 0 no-change**. The last
  unbound control was View ▸ Reset Layout: the RML id is `act_layout_default`
  while the binding list used `act_reset_layout`; fixing the id made the final
  action reach its listener. A control whose preconditions are not met writes
  a status-bar guard notice, so no click is silent.
- **Workspace captures regenerated:** `final-scene.png` (gizmo), `final-game.png`,
  `final-script.png` (real Lua source + outline), `final-debug.png`,
  `final-float.png`, `final-tab.png`, `final-ingame.png`, and the two-window
  `final-signoff.png`.

- **BLOCKED for exact reference comparison:** the seven reference images were
  supplied inline in the conversation and are not available as files on this
  machine, so a literal side-by-side against those exact pixels cannot be
  produced. The sign-off sheet compares the two REAL window captures this
  editor produces. If the reference PNGs are placed on disk, a second montage
  can be generated against them. The pipeline is ready and verified with
  placeholder references: `bash scripts/ui-signoff.sh <reference-dir>
  /tmp/opencode` produces a seven-row side-by-side sheet
  (`reference-signoff.png`), pairing each of the seven objective images with
  scene / floating dock / menu / hierarchy / script / game / debug captures.

### Real PNG icons

- `assets/icons/` contains 56 PNGs. The RmlUI `RenderInterface::LoadTexture`
  now decodes them with `stbi_load` (already linked by `assets/stb_image_impl.c`),
  premultiplies alpha for the UI shader and registers them in the texture
  registry at document load. Paths are resolved from the project root even
  though RmlUI resolves `<img src>` relative to the `.rml` file.
- Toolbar, panel titles, dock tabs, tree chevrons and hierarchy visibility
  marks use the real icons. Smoke run reports **0 "icon not found" warnings**.
  SVG remains unsupported because there is no rasterizer; CSS-drawn fallbacks
  stay for anything without a PNG.

- Second icon pass: hierarchy rows use camera/cube/hierarchy PNGs, asset tiles
  use folder/file PNGs, inspector section headers and component heads use
  arrows-move/camera/layers/circle-dot, action buttons use plus/minus/unlink,
  debug controls use player icons and console rows show level icons. Smoke run:
  zero "icon not found" warnings in scene, console and inspector captures.

- Inspector ordering is now Transform → Physics → Sprite Renderer → Script
  Outline; headers collapse on click, the empty state shows a clear hint and
  action buttons are hidden until something is selected. The code workspace
  has icon-only Edit/Save/Reload actions aligned at the right of the tab row,
  a Lua footer with real line count and path, and the change-to-save path is
  exercised by the 78-control probe. Cache was removed and rewarmed with
  `bash scripts/warm-cache.sh`; all checks stayed green.

- Code editor now compiles the source in a throwaway Lua VM on load/save and
  shows `Lua: no syntax issues` (or the real parser error) in a colour-coded
  diagnostics strip; goto-line highlights the requested line in the coloured
  markup, and the footer shows the real behaviour path. The action probe is
  now **79 MUTATED / 0 no-change**. Cache was cleaned and rewarmed again with
  all checks green afterwards.

- Inspector adds a live component strip (Transform / Sprite / Body / Collider /
  Script) with on-state badges, component heads with status badges, and clean
  action labels. Code footer includes the real Lua error count. Cache was
  cleaned and rewarmed again; the 79-control probe stayed fully green.
  A scene-view axis gizmo (X/Y/hub) was also added to the viewport overlay,
  matching the reference editors' bottom-right orientation indicator; verified
  in `/tmp/opencode/axis-check.png`. No Dear ImGui code remains.

---

## 8. Budgets (explicit; proposed, to confirm in spike)

| Spec | Change |
|---|---|
| §3.1 zero alloc | UI from persistent/frame arenas; no system malloc in frame; assert. |
| §4 draws | + UI: ≤16 HUD, ≤32 menu (game); editor counted; total GPU ≤6 ms. |
| §4 staging | + UI ≤512 KB/frame steady; doc load outside steady-state. |
| §3.6/§10 GPU | UI textures/geometry at load; in-frame = assert/log. |
| overlay | editor overlay ≤2 ms preserved under RmlUI. |

---

## 9. Phases (keep `zig build test` + `zig build` green each phase)

0. **Spike + fundation:** vendor pinned RmlUI+FreeType; same clang+libc++;
   `rmlui_mod`; C shim; custom allocator; FreeType hooks; render offscreen
   static doc; **measure allocs/GPU/draws/Web early**; revise this doc.
1. **Renderer UI pass** + `ui.wgsl`, scissor, pool, texture registry, stats,
   skip-when-empty; **editor + game contexts** skeleton; render one doc.
2. **Input/fonts/hot reload:** GLFW→RmlUI mapping, focus/modal router,
   `pointer_over_ui`/`keyboard_captured`, prewarm, hot reload safe point.
3. **Facade + components + Lua:** `ember.ui`, `UiViewport`/`UiDocument`,
   registry append + schema, events, stubs/metadata/docs; `samples/rml-ui`.
4. **Editor chrome migration (the reversal):** shell→RmlUI; inspector;
   hierarchy; **file explorer**; asset browser; menus/toolbar; code pane
   chrome; dialogs; **docking equivalent**; **gizmo reimplementation**;
   reconnect **multi-select + shape handles**; keep typed ops + undo; no
   `set_field`. Close the 9 auditor findings in RmlUI. **`ember-editor`
   builds on RmlUI only.**
5. **M14 + ImGui removal + hardening:** `ember migrate-ui`, `legacy_ui`
   shim/`-Dlegacy_ui`, then remove M14 components/systems/bindings/tests/docs,
   `samples/ui-hud`→`samples/rml-ui`; **delete `cimgui`, `pinned_imgui`,
   `ember_imgui_shim`, `libs/imgui`, `ui_mod` ImGui, `editor_ui_mod` ImGui,
   ImGuizmo-on-ImGui; remove ImGui C++ from `build.zig`**; schema bump; Windows
   + Web; benches; docs/license (RmlUI MIT + FreeType FTL); spec budgets.

Each phase is verified with `zig build test`, `zig build`, `zig build test-ui`,
`zig build test-editor`, `zig build bench`, and no "system malloc in frame".

---

## 10. Out of scope for v1 (explicit; not "for later" silently)

World-space/diegetic UI; visual `.rml/.rcss` WYSIWYG editor; **RmlUI Lua
plugin / raw DOM in Lua** (typed `ember.ui` only; optional `ui.raw` behind
project flag); JavaScript; full CSS Grid (RmlUI flexbox); web fonts beyond
FreeType; accessibility/screen readers, IME, bidi/RTL for v1 (documented); a
second UI toolkit; **any remaining ImGui**.

---

## 11. Prior work to reuse

- `docs/RMLUI-PLAN.md` original two-toolkit plan (archived).
- `docs/EDITOR-SURFACE.md` typed editor contract; `docs/reference/game-ui.md`;
  `samples/ui-hud` (port source); `session/` bit-exact snapshot + undo journal;
  `metadata.zig`/`meta/ember.lua` generated stubs; `viewport.zig` geometry;
  `render/backend_dawn.zig` `endScene`; `ecs/` components; `reactive.zig`.

### Unreal-level pass (9 reference images saved)

- The nine reference images supplied by the user were extracted from the
  session message and saved permanently as `docs/reference/ui/ref1.png` …
  `ref9.png` (also mirrored in `/tmp/opencode/references/`). A README in that
  folder maps each image to its UI surface.
- **Black icons fixed at the root:** the bundled PNGs are black-on-alpha
  (54 of 55 have mean RGB < 0.02). `RenderInterface::LoadTexture` now detects
  monochrome icons, normalises them to white, box-filters 240×240 → 32×32,
  premultiplies alpha and caches one texture per path. RmlUI `image-color`
  then tints them per state (normal / hover / active / selected / disabled).
  Smoke run reports zero `ui icon not found` warnings.
- **Theme:** all raw hex colours were consolidated into the neutral Unreal
  palette (window `#121212`, panel `#1b1b1b`, header `#232323`, border
  `#333333`, text `#d6d6d6`, accent `#2f8fff`); the saturated blue/green/
  brown/purple section headers were removed.
- **Inspector:** panel width 360 px, consistent 18 px rows, 72 px inputs,
  component strip wraps, all sections visible without clipping. Discovered
  that `flex` shorthand / auto margins overflow the row and corrupt the UI
  scissor; the layout uses plain fixed widths instead.
- **Content Browser:** absolute sources/grid columns replace the flex layout
  that pushed tiles to the bottom of the dock; tiles now start under the
  breadcrumb and names are legible.
- **Viewport:** clear colour changed to a neutral `#202020` and the axis gizmo
  moved to the bottom-left, matching the Unreal references.
- `scripts/ui-signoff.sh` now pairs all **nine** references with workspace
  captures and writes `/tmp/opencode/reference-signoff.png`.
- `scripts/ui-audit.sh` gates builds, RCSS parsing, icon resolution, the
  action probe (79/79) and the existence of the sign-off sheet. Full plan in
  `docs/UI-UNREAL-PLAN.md`. Cache cleaned and rewarmed with all checks green.

### F3 / F4 — Details widgets, component registry, dynamic DOM

- `src/engine/ecs/component_meta.zig` is the single source of truth for
  Inspector fields (label, kind, default, enum labels, owning component).
  `UiDriver` reads it for search filtering, defaults and enum spellings.
- Details panel now has real bool toggles (`on`/`off`), an enum cycle for Body
  type (Static/Dynamic/Kinematic) and reset-to-default buttons; all seven new
  controls are wired to the typed setter/undo journal. Action probe grew from
  79 to **86 controls, 86 MUTATED / 0 no-change**.
- Multi-selection is reflected in the Inspector header (`N objects`) via
  `editor_state.Editor.selectedCount()`.
- RmlUI ABI gained `ember_rmlui_create/append/remove/set_attr`; `rmlui_ui.zig`
  exposes them and `test-rmlui-ui` creates, attaches, writes and removes a
  runtime row. This is the foundation for registry-generated panels.
- **Found and fixed a real rendering bug:** `box-shadow` decorations on the
  gizmo elements corrupted RmlUI's scissor stack, making the whole right dock
  and bottom dock disappear whenever an actor was selected. All eight
  `box-shadow` declarations on gizmo elements were removed; selections render
  correctly again. Evidence: `/tmp/opencode/noshadow2.png` before/after.
- Also unblocked latent compile errors in `viewport_data.zig` (`**` lint and
  `Entity !=`) and restored the lost `norm2()` helper in `ui_driver.zig`.

### F5 — Outliner, Console, Debug

- Outliner gained a Name/Type column header and four type filters
  (All / Sprite / Physics / Camera) that hide rows by real component
  membership; active filter state is reflected in the button theme.
- Console gained a severity filter bar (All / Info / Warn / Error), a text
  search and a `shown/total entries` counter. Filtering happens in the same
  pass that renders the rows, so the count always matches what is visible.
- Debug panel gained a `Debug / Lua` header with a live state badge
  (running / stopped / halted) and SESSION / WATCHES-FRAMES section labels.
- Eight new controls are wired into the action probe: **94 MUTATED / 0
  no-change**. New smoke flags: `--demo-outliner-physics` and
  `--demo-console-warn` for deterministic captures.

### F6 — Code editor

- The code pane now has a real gutter (line numbers separated by a rule), a
  blue current-line highlight and a red error-line marker parsed from the Lua
  compiler message (`file:line: message`). The highlight is applied to the
  generated, escaped markup in `UiDriver.renderHighlighted()`.
- Find/replace controls (`code_find`, `code_find_next`, `code_replace`,
  `code_replace_one`) are wired: find jumps to the next matching line; replace
  edits `script_edit` in place while in Edit mode.
- A dirty dot (`*`) shows unsaved edits; the footer reports
  `Lua | N lines | Ln X | N errors | path`.
- Ctrl+S saves and Ctrl+F focuses find **even while the textarea owns the
  keyboard** (`applyScriptShortcuts` runs outside the keyboard-capture gate).
- Fixed an unconditional `setText("code_pane", ...)` that was overwriting the
  highlighted markup every frame. Also renamed shadowing parameters in
  `math3d.zig` that blocked a fresh compile.
- Action probe: **96 MUTATED / 0 no-change**. New smoke flag
  `--demo-code-error` produces a deterministic syntax error for capture.

### F7–F9 — Viewport, icons, closeout

- Viewport gained a live stats overlay (`actors / sel / gpu ms / grid / snap`)
  under the breadcrumb, with a fixed width so the text never overlaps.
- Gizmo arrow heads now use the real `arrows-move.png` icon tinted by axis
  colour; the rest of the gizmo stays geometric (no box-shadow, which breaks
  RmlUI's scissor stack).
- Added five missing monochrome PNG icons (`unlock`, `magnet`, `bug`, `world`,
  `file-code`) and wired `magnet` to Snap, `bug` to the Debug dock, `file-code`
  to Script Outline and `cube` to the Inspector header. All 60 icons are
  alpha-shaped and every referenced icon resolves.
- `scripts/check-icons.sh` now gates the catalogue from `scripts/ui-audit.sh`.
- Final smoke: all workspace captures regenerated and paired with the nine
  saved references in `/tmp/opencode/reference-signoff.png`.

### Registry-driven rows + command/panel/theme registries

- Sprite Renderer rows are now created at runtime from `component_meta` via
  `ember_rmlui_create/append/set_attr`; the static RML rows are hidden. Labels,
  inputs and values all come from the registry, so a new sprite property is a
  one-line registry change.
- New `theme.zig` (20 colour tokens), `command_registry.zig` (16 menu commands)
  and `panel_registry.zig` (4 panels + 4 layout presets), each with a test.
- Toolbar tooltips go through a typed `mouseover` callback into the status bar.
- Five more monochrome PNGs (`scene`, `sphere`, `map`, `terminal`, `wrench`) and
  tab icons for Scene/Game/Script. Icon catalogue: 65 PNGs, all valid.
- Outliner context menu (Focus / Rename / Delete / Close) opens on right-click
  and routes through the same command handlers; probe now 100 controls.
- Transform, Physics and Sprite rows are ALL generated at runtime from
  `component_meta` through the DOM ABI (including bool/enum buttons and reset
  buttons); the static RML rows are hidden. `componentValue`/`applyField` were
  extended so registry indices cover every property.
- `theme.zig` now drives live RCSS properties, `command_registry.zig` supplies
  menu tooltips, and `panel_registry.zig` supplies preset geometry used by
  `setPreset`.
- Responsive breakpoints clamp side panels at 1200px and 900px window widths.
- Probe remains 100 MUTATED / 0 no-change.
- Dock tabs can be reordered by dragging one tab onto another; reordering uses
  DOM `append` on the real tab elements and is covered by the probe.
- Floating tooltips appear near the pointer on toolbar/menu hover and hide on
  mouseout (`float_tip` element in editor.rml).
- Probe: **101 MUTATED / 0 no-change**.
### Click routing fix

- Found the root cause of intermittent dead clicks: hidden dropdown menus with
  absolutely positioned items remained hit-testable in RmlUI and silently
  swallowed clicks on the controls underneath them.
- `UiDriver` now sets `pointer-events: none` on closed dropdowns and the closed
  Outliner context menu, restoring `auto` only while open. `float_tip` is also
  explicitly non-interactive.
- `test-rmlui-ui` gained a real-pointer audit over 22 primary controls (21
  visible): every one must receive a click through the full input → RmlUI →
  callback chain. Added `ember_rmlui_element_at()` for hit-test diagnostics.
- Full real-pointer audit with the live `UiDriver`: all visible controls and
  all eight menus (open → item hit → real click → close) are checked with
  `elementAt()`; result **60/60 targets OK**, wired into `ui-audit.sh`.
- Click audit expanded to nine live scenarios (scene/game/script/sprite, all
  three dock states, floating inspector, 1000px and 1600px widths): **399/399**
  pointer targets. The detached OS window adds **16/16** rows.
- Also fixed a gizmo transform string clobbering the shared style buffer, which
  produced invalid inline `transform: Npx` declarations.
- End-to-end platform pointer test: `Window.syntheticCursor/syntheticButton`
  enter the REAL GLFW cursor/button callbacks (including DPI conversion), feed
  `UiDriver.pumpInput` and hit-test RmlUI after a real context resize to
  1000x700. Result **6/6 controls**, with logged logical→input coordinate
  mapping. Added as a blocking gate in `ui-audit.sh`.

